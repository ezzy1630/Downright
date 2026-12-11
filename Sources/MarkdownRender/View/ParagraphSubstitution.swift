import AppKit

final class ParagraphSubstitution: NSObject, NSTextContentStorageDelegate {
    var displayMap: DisplayMap = .identity
    func textContentStorage(
        _ textContentStorage: NSTextContentStorage,
        textParagraphWith range: NSRange
    ) -> NSTextParagraph? {
        guard !displayMap.isIdentity, let storage = textContentStorage.textStorage else { return nil }
        guard displayMap.paragraphs.length == storage.length else { return nil }
        guard displayMap.paragraphs.paragraphRange(containing: range.location) == range else { return nil }
        guard let substituted = displayMap.displayString(forParagraphAt: range, in: storage) else { return nil }
        return NSTextParagraph(attributedString: substituted)
    }
}
