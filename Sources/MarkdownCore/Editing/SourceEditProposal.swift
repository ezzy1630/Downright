import Foundation

/// One source-local edit. `expected` is the text it was made from, so a stale
/// panel cannot change a newer buffer. Callers can apply it as one undo step.
public struct SourceEditProposal: Sendable {
    public let range: NSRange
    public let replacement: String
    public let summary: String
    public let expected: String

    public init(range: NSRange, replacement: String, summary: String, expected: String) {
        self.range = range
        self.replacement = replacement
        self.summary = summary
        self.expected = expected
    }

    public var edit: TextEdit { TextEdit(range: range, replacement: replacement, summary: summary) }

    public func applying(to source: String) -> String? {
        let ns = source as NSString
        guard range.location >= 0, range.upperBound <= ns.length,
              ns.substring(with: range) == expected else { return nil }
        let output = NSMutableString(string: source)
        output.replaceCharacters(in: range, with: replacement)
        return output as String
    }
}
