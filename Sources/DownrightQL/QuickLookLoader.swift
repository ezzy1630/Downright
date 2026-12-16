import Foundation
import MarkdownCore

enum QuickLookLoadedContent: Equatable, Sendable {
    case full(String)
    case prefix(String)
}

enum QuickLookLoader {
    /// Classify the bytes from one open handle, not an earlier file-size hint.
    /// A single lookahead byte distinguishes a full file from a truncated read.
    static func load(contentsOf url: URL) -> QuickLookLoadedContent? {
        let limit = QuickLookPolicy.fullReadLimitBytes
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let data: Data
        do { data = try handle.read(upToCount: limit + 1) ?? Data() }
        catch { return nil }
        guard !Task.isCancelled else { return nil }

        switch QuickLookPolicy.presentation(forByteCount: data.count) {
        case .full:
            return decode(data, nextByte: nil).map(QuickLookLoadedContent.full)
        case .prefix:
            guard let head = decode(Data(data.prefix(limit)), nextByte: data.last),
                  !Task.isCancelled else { return nil }
            // Enforce both budgets before even the structure-only parse.
            return .prefix(boundedPrefix(
                head, utf16Limit: QuickLookPolicy.prefixRenderLimitUTF16,
                byteLimit: QuickLookPolicy.prefixRenderLimitBytes
            ))
        }
    }

    static func boundedPrefix(_ text: String, utf16Limit: Int, byteLimit: Int) -> String {
        guard utf16Limit > 0, byteLimit > 0 else { return "" }
        var utf16Count = 0
        var byteCount = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let character = text[end..<next]
            let characterUTF16Count = character.utf16.count
            let characterByteCount = character.utf8.count
            guard utf16Count + characterUTF16Count <= utf16Limit,
                  byteCount + characterByteCount <= byteLimit else { break }
            utf16Count += characterUTF16Count
            byteCount += characterByteCount
            end = next
        }
        return String(text[..<end])
    }

    /// Reads the encoding the way `DocumentIO` does, so the preview agrees with
    /// the app; only a bounded read's torn last character is handled here.
    private static func decode(_ data: Data, nextByte: UInt8?) -> String? {
        let bom = DocumentIO.detectBOM(data)
        let encoding = bom?.encoding ?? DocumentIO.sniffBOMlessUTF16or32(data)
        let text: String?
        switch encoding {
        case nil:
            text = decodeUTF8(data, nextByte: nextByte) ?? String(data: data, encoding: .isoLatin1)
        case .utf8:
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
        guard wasCut, encoding.codeUnitWidth == 2,
              let highByte = encoding == .utf16LE ? data.last : data.suffix(2).first,
              (0xD8...0xDB).contains(highByte) else { return nil }
        return String(data: data.dropLast(2), encoding: encoding.stringEncoding)
    }

    private static func decodeUTF8(_ data: Data, nextByte: UInt8?, encodingIsKnown: Bool = false) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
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
