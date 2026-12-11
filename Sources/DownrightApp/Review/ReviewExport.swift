import Foundation
import MarkdownCore

/// Open comments as Markdown that makes sense away from Downright: what each
/// one is about and where, in document order.
enum ReviewExport {
    /// Nil when nothing is open.
    static func markdown(_ reviews: [ReviewItem], documentURL: URL, document: ParsedDocument) -> String? {
        let places = reviews.filter { $0.state == .open }.map { ($0, place(of: $0.anchor, in: document)) }
            .sorted { $0.1.order < $1.1.order }
        guard !places.isEmpty else { return nil }
        let sections = places.enumerated().map { index, entry in
            section(number: index + 1, entry.0, at: entry.1.description)
        }
        return (["# " + L10n.tr("Comments on %@", documentURL.lastPathComponent), "`\(documentURL.path)`"] + sections)
            .joined(separator: "\n\n") + "\n"
    }

    private static func section(number: Int, _ review: ReviewItem, at place: String) -> String {
        let isSuggestion = review.kind == .suggestion
        var parts = [
            "## \(number). " + (isSuggestion ? L10n.tr("Suggestion") : L10n.tr("Comment")),
            place,
            review.anchor.selectedText.trimmingCharacters(in: .newlines)
                .components(separatedBy: .newlines)
                .map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n"),
        ]
        // What a suggestion's empty reason is saved as, which says nothing.
        if !isSuggestion || review.body != "Suggested replacement" {
            parts.append(review.body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if isSuggestion, let replacement = review.replacement {
            parts += replacement.isEmpty ? [L10n.tr("Delete it.")] : [L10n.tr("Replace it with:"), fenced(replacement)]
        }
        return parts.joined(separator: "\n\n")
    }

    private static func place(of anchor: ReviewAnchor, in document: ParsedDocument) -> (order: Int, description: String) {
        let resolution = ReviewAnchorResolver.resolve(anchor, in: document.text)
        if let range = resolution.range {
            return (range.location, position(of: range, in: document))
        }
        if resolution.status == .stale, let range = onlyMatch(of: anchor.selectedText, in: document.text) {
            let warning = L10n.tr("The text around this passage has changed.")
            return (range.location, position(of: range, in: document) + ". " + warning)
        }
        let warning = resolution.status == .stale
            ? L10n.tr("The document has changed, and this passage is now in more than one place.")
            : L10n.tr("This passage is no longer in the document.")
        return (anchor.range.location, warning)
    }

    private static func position(of range: NSRange, in document: ParsedDocument) -> String {
        let first = document.line(at: range.location)
        let last = document.line(at: max(range.location, range.upperBound - 1))
        let lines = first == last ? L10n.tr("Line %lld", first) : L10n.tr("Lines %lld–%lld", first, last)
        guard let heading = document.headings.last(where: { $0.range.upperBound <= range.location }) else { return lines }
        return L10n.tr("%@, under “%@”", lines, heading.title)
    }

    private static func onlyMatch(of passage: String, in text: String) -> NSRange? {
        let source = text as NSString
        let match = source.range(of: passage)
        guard match.location != NSNotFound else { return nil }
        return source.range(of: passage, options: .backwards) == match ? match : nil
    }

    /// In a fence longer than any the text has itself.
    private static func fenced(_ text: String) -> String {
        var longest = 0
        var run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return "\(fence)\n\(text)\n\(fence)"
    }
}
