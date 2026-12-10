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

    private func lineOrigins(_ source: String, of words: [String]) throws -> [CGPoint] {
        let pane = MarkdownContainerView(storage: NSTextStorage(string: source))
        pane.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        pane.layoutSubtreeIfNeeded()
        let view = pane.textView
        view.configuration = MarkdownRenderConfiguration(preserveSoftLineBreaks: true)
        view.update(document: MarkdownParser.parse(source), dirty: .wholesale)
        view.resizeToFitContent()
        return try words.map { word in
            try #require(view.rect(forOffset: (source as NSString).range(of: word).location)).origin
        }
    }

    @Test(arguments: [
        "alpha\nbeta\ngamma\n\nafter\n",
        "alpha\r\nbeta\r\ngamma\r\n\r\nafter\r\n",
        "- alpha\n  beta\n  gamma\n\nafter\n",
        "> alpha\n> beta\n> gamma\n\nafter\n",
        "1. one\n   - alpha\n     beta\n     gamma\n\nafter\n",
    ])
    func keptLinesStackEvenlyAndShareOneEdge(source: String) throws {
        let lines = try lineOrigins(source, of: ["alpha", "beta", "gamma"])
        #expect(lines[1].y > lines[0].y)
        #expect(abs((lines[2].y - lines[1].y) - (lines[1].y - lines[0].y)) < 1)
        #expect(lines[1].y - lines[0].y < StyleSheet.current.lineHeight * 1.5, "lines of one paragraph touch")
        #expect(abs(lines[1].x - lines[0].x) < 1)
        #expect(abs(lines[2].x - lines[0].x) < 1)
    }
}
