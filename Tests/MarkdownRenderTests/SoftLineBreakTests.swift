import AppKit
import MarkdownCore
import Testing
@testable import MarkdownRender

/// The CommonMark "breaks" option: a single newline inside a paragraph becomes
/// a line break instead of a space, without changing the bytes.
@Suite("Soft line breaks")
@MainActor
struct SoftLineBreakTests {
    private static let source = """
    **Created:** 2026-12-07
    **Applies to:** HK-07
    **Tooling:** fido2
    """

    @Test func keepingSoftBreaksUsesLineSeparators() {
        let storage = NSTextStorage(string: Self.source)
        let view = MarkdownTextView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            storage: storage
        )
        view.configuration = MarkdownRenderConfiguration(preserveSoftLineBreaks: true)
        view.update(document: MarkdownParser.parse(Self.source), dirty: .wholesale)

        let separators = view.currentDisplayMap.substitutions.filter {
            $0.replacement?.string.contains("\u{2028}") == true
        }
        #expect(separators.count == 2, "one line separator per soft break")
        #expect(separators.allSatisfy { $0.preservesSourceOffsets })
        #expect(separators.allSatisfy { $0.displayLength == $0.sourceRange.length })
        #expect(storage.string == Self.source, "the rendered option never rewrites the file")
    }

    @Test func theDefaultStillJoinsTheLines() {
        let storage = NSTextStorage(string: Self.source)
        let view = MarkdownTextView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            storage: storage
        )
        view.update(document: MarkdownParser.parse(Self.source), dirty: .wholesale)

        let separators = view.currentDisplayMap.substitutions.filter {
            $0.replacement?.string.contains("\u{2028}") == true
        }
        #expect(separators.isEmpty)
    }

    @Test func anExplicitHardBreakIsNotTreatedAsASoftOne() {
        let source = "first  \nsecond\n"
        let storage = NSTextStorage(string: source)
        let view = MarkdownTextView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            storage: storage
        )
        view.configuration = MarkdownRenderConfiguration(preserveSoftLineBreaks: true)
        view.update(document: MarkdownParser.parse(source), dirty: .wholesale)

        let separators = view.currentDisplayMap.substitutions.filter {
            $0.replacement?.string.contains("\u{2028}") == true
        }
        #expect(separators.isEmpty, "a two-space hard break already renders as a break")
    }
}
