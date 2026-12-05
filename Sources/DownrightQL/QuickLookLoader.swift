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
        guard let decoded = DocumentIO.decodePrefix(
            data, nextByte: didExceedLimit ? boundedData.last : nil) else { return nil }
        let text = normalizeLineEndings(decoded)

        switch hintedPresentation {
        case .prefix:
            return .prefix(text)
        case .full:
            return didExceedLimit ? .prefix(text) : .full(text)
        }
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        switch DocumentIO.dominantLineEnding(text) {
        case .lf:
            return text
        case .crlf:
            return text.replacingOccurrences(of: "\r\n", with: "\n")
        case .cr:
            return text.replacingOccurrences(of: "\r", with: "\n")
        }
    }
}
