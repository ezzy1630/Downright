import Foundation
import MarkdownCore

/// The result of a bounded Quick Look load.  A file that was small when the
/// preview request began can grow before its handle is opened; in that case it
/// is treated exactly like the large-file path instead of being read whole.
enum QuickLookLoadedContent: Equatable, Sendable {
    case full(String)
    case prefix(String)
}

/// Reads preview input without ever materialising more than the policy allows.
///
/// The initial stat is only a hint.  The handle read is independently capped,
/// so replacing a small file with a large one between stat and open cannot
/// turn the full path into an unbounded allocation.
enum QuickLookLoader {
    static func load(
        contentsOf url: URL,
        hintedByteCount: Int,
        beforeRead: (@Sendable () -> Void)? = nil
    ) -> QuickLookLoadedContent? {
        let hintedPresentation = QuickLookPolicy.presentation(forByteCount: hintedByteCount)
        let limit: Int
        switch hintedPresentation {
        case .full:
            limit = QuickLookPolicy.fullReadLimitBytes
        case .prefix:
            limit = QuickLookPolicy.prefixReadLimitBytes
        }

        beforeRead?()
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        // One sentinel byte tells us whether the file exceeded the cap while
        // keeping the allocation strictly bounded (limit + 1 bytes).
        let boundedData: Data
        do { boundedData = try handle.read(upToCount: limit + 1) ?? Data() }
        catch { return nil }
        let didExceedLimit = boundedData.count > limit
        let data = didExceedLimit ? Data(boundedData.prefix(limit)) : boundedData
        guard let text = decode(data, nextByte: didExceedLimit ? boundedData.last : nil) else { return nil }

        switch hintedPresentation {
        case .prefix:
            return .prefix(text)
        case .full:
            return didExceedLimit ? .prefix(text) : .full(text)
        }
    }

    /// Reads the encoding the way `DocumentIO` does, so the preview agrees with
    /// the app; only a bounded read's torn last character is handled here.
    private static func decode(_ data: Data, nextByte: UInt8?) -> String? {
        let bom = DocumentIO.detectBOM(data)
        let encoding = bom?.encoding ?? DocumentIO.sniffBOMlessUTF16or32(data)
        let text: String?
        switch encoding {
        case nil:
            // An otherwise UTF-8 prefix can end partway through a scalar.
            // Recover it before treating the whole file as Latin-1.
            text = decodeUTF8(data, nextByte: nextByte) ?? String(data: data, encoding: .isoLatin1)
        case .utf8:
            // The BOM settles the encoding, so a scalar torn at the end of the
            // file (not only at the cap) is trimmed rather than failing.
            // The decoder consumes the BOM itself; without it, it would take
            // a second U+FEFF, which is text.
            text = decodeUTF8(data, nextByte: nextByte, encodingIsKnown: true)
        case let encoding?:
            let body = data.dropFirst(bom?.length ?? 0)
            let whole = Data(body.prefix(body.count - body.count % encoding.codeUnitWidth))
            text = decodeWide(whole, as: encoding, wasCut: nextByte != nil)
        }
        return text.map { DocumentIO.normalizingLineEndings($0).text }
    }

    private static func decodeWide(_ data: Data, as encoding: TextEncodingKind, wasCut: Bool) -> String? {
        if let text = String(data: data, encoding: encoding.stringEncoding) { return text }
        // A UTF-16 cap can land on a whole code unit but leave its partner
        // surrogate unread. Remove the high surrogate only at a known cut.
        guard wasCut, encoding.codeUnitWidth == 2,
              let highByte = encoding == .utf16LE ? data.last : data.suffix(2).first,
              (0xD8...0xDB).contains(highByte) else { return nil }
        return String(data: data.dropLast(2), encoding: encoding.stringEncoding)
    }

    private static func decodeUTF8(_ data: Data, nextByte: UInt8?, encodingIsKnown: Bool = false) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        // Without a BOM, trim only at a known cut: the sentinel continues the
        // torn scalar.  Otherwise the bytes may simply be Latin-1.
        guard encodingIsKnown || nextByte.map({ (0x80...0xBF).contains($0) }) == true else { return nil }
        for count in 1...min(3, data.count) {
            let suffix = data.suffix(count)
            guard let lead = suffix.first, (0xC2...0xF4).contains(lead),
                  suffix.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }) else { continue }
            let scalarWidth = lead < 0xE0 ? 2 : (lead < 0xF0 ? 3 : 4)
            if count < scalarWidth {
                return String(data: data.dropLast(count), encoding: .utf8)
            }
        }
        return nil
    }
}
