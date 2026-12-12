import AppKit
import Testing
import MarkdownCore
import MarkdownRender
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct ExportSnapshotTests {
    @Test(arguments: [(10.0, 60), (100.0, 100), (120.0, 120)])
    func exportedMeasureUsesTheSupportedRange(requested: Double, expected: Int) {
        var theme = ThemeStore.shared.current
        theme.typography.measureCharacters = requested
        let html = HTMLExporter(document: MarkdownParser.parse("Body"), theme: theme,
                                title: "Measure", baseDirectory: nil, imageProvider: nil).html()
        #expect(html.contains("max-width: \(expected)ch;"))
    }

    @Test func softNewlinesBecomeBreaksInHTMLWhenEnabled() {
        let document = MarkdownParser.parse("one\ntwo\nthree\n")
        let theme = ThemeStore.shared.current
        let on = HTMLExporter(
            document: document, theme: theme, title: "Breaks",
            baseDirectory: nil, imageProvider: nil, preserveSoftLineBreaks: true
        ).html()
        let off = HTMLExporter(
            document: document, theme: theme, title: "Joined",
            baseDirectory: nil, imageProvider: nil
        ).html()

        #expect(on.components(separatedBy: "<br>").count == 3, "two soft breaks, each a <br>")
        #expect(!off.contains("<br>"))
    }

    /// Swift sees a quote followed by a combining mark as one character that is
    /// not a quote. A browser sees the quote.
    @Test func aQuoteWithACombiningMarkCannotEndAnAttribute() {
        let source = "[x](https://example.com \"t\\\"\u{301} onmouseover=alert(1) x\")\n"
        let html = HTMLExporter(document: MarkdownParser.parse(source), theme: .fallback,
                                title: "Quote", baseDirectory: nil, imageProvider: nil).html()
        #expect(html.range(of: "&quot;\u{301}", options: .literal) != nil)
        #expect(html.range(of: "\"\u{301}", options: .literal) == nil)
    }

    @Test func fullWidthExportHasNoCharacterCap() {
        var theme = ThemeStore.shared.current
        theme.typography.measureCharacters = TypographyConfig.fullWidthMeasure
        let html = HTMLExporter(document: MarkdownParser.parse("Body"), theme: theme,
                                title: "Measure", baseDirectory: nil, imageProvider: nil).html()
        #expect(html.contains("max-width: none;"))
        #expect(!html.contains("max-width: 1000ch;"))
    }

    @Test func htmlExportEmitsOnlyRecognizedHTMLBreaks() {
        let source = """
            | Name | Text |
            | --- | --- |
            | A | x<Br />y<br>z `<br>` <br class="x"> <script> |
            """
        let html = HTMLExporter(document: MarkdownParser.parse(source), theme: .fallback,
                                title: "Breaks", baseDirectory: nil, imageProvider: nil).html()
        #expect(html.contains("x<br>y<br>z <code>&lt;br&gt;</code> &lt;br class=&quot;x&quot;&gt; &lt;script&gt;"))
    }

    @Test(arguments: [false, true])
    func exportIncludesEditsBeforeAsyncParsingFinishes(forPrint: Bool) {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.adopt(text: "# Original\n", displayURL: nil)
        document.storage.replaceCharacters(in: NSRange(location: 2, length: 8), with: "Current")
        #expect(document.lastParse.text != document.text)

        let html = controller.exporter(forPrint: forPrint).html()
        #expect(html.contains(">Current</h1>"))
        #expect(!html.contains(">Original</h1>"))
        #expect(document.text == "# Current\n")
    }

    @Test func copySectionIncludesEditsBeforeAsyncParsingFinishes() {
        _ = NSApplication.shared
        let controller = DocumentWindowController()
        defer { controller.close() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let document = controller.markdownDocument
        document.adopt(text: "# First\n\nBody.\n\n# Next\n", displayURL: nil)
        document.storage.replaceCharacters(in: NSRange(location: 14, length: 0), with: " More.")
        #expect(document.lastParse.text != document.text)

        controller.copyCurrentSection(to: pasteboard)

        #expect(pasteboard.string(forType: .string) == "# First\n\nBody. More.\n\n")
    }

    @Test func codeBlockIncludesEditsBeforeAsyncParsingFinishes() {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.adopt(text: "```\nold\n```\n", displayURL: nil)
        document.storage.replaceCharacters(in: NSRange(location: 7, length: 0), with: "er line")
        #expect(document.lastParse.text != document.text)

        let code = controller.codeBlockContents(for: NSRange(location: 0, length: document.storage.length))

        #expect(code.trimmingCharacters(in: .newlines) == "older line")
    }

    @Test func copyingWithoutACurrentSectionPreservesClipboard() {
        _ = NSApplication.shared
        let controller = DocumentWindowController()
        defer { controller.close() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("Keep this", forType: .string)
        let document = controller.markdownDocument
        document.adopt(text: "# Old heading\n\nBody.\n", displayURL: nil)
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "A")
        #expect(document.lastParse.text != document.text)

        controller.copyCurrentSection(to: pasteboard)

        #expect(pasteboard.string(forType: .string) == "Keep this")
    }
}
