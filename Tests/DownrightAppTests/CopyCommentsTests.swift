import AppKit
import MarkdownCore
import Testing

@testable import DownrightApp

@Suite("Copy Comments", .serialized)
@MainActor
struct CopyCommentsTests {
    private let source = """
    # Guide

    Opening words.

    ## Setup

    Run the old
    command twice.

    Goodbye.
    """

    private func review(
        _ kind: ReviewKind, on passage: String, _ body: String, replacement: String? = nil, state: ReviewState = .open
    ) throws -> ReviewItem {
        var item = try #require(ReviewSidecarEngine.makeReview(
            kind: kind, in: source, range: (source as NSString).range(of: passage), body: body, replacement: replacement
        ))
        item.state = state
        return item
    }

    private func export(_ reviews: [ReviewItem], in text: String) -> String? {
        ReviewExport.markdown(
            reviews, documentURL: URL(fileURLWithPath: "/work/guide.md"), document: MarkdownParser.parse(text)
        )
    }

    @Test func aCommentKeepsItsWordsEvenWhenTheyMatchAnEmptySuggestion() throws {
        let text = try #require(export([try review(.comment, on: "Goodbye", "Suggested replacement")], in: source))
        #expect(text.hasSuffix("> Goodbye\n\nSuggested replacement\n"))
    }

    @Test func openItemsReadOnTheirOwnInDocumentOrder() throws {
        let text = export([
            try review(.suggestion, on: "old\ncommand", "It was renamed.", replacement: "new `run`\n```\ncommand"),
            try review(.comment, on: "Goodbye", "Dealt with already.", state: .resolved),
            try review(.suggestion, on: "Goodbye.", "Suggested replacement", replacement: ""),
            try review(.comment, on: "Opening words", "Say more."),
        ], in: source)
        #expect(text == """
        # Comments on guide.md

        `/work/guide.md`

        ## 1. Comment

        Line 3, under “Guide”

        > Opening words

        Say more.

        ## 2. Suggestion

        Lines 7–8, under “Setup”

        > old
        > command

        It was renamed.

        Replace it with:

        ````
        new `run`
        ```
        command
        ````

        ## 3. Suggestion

        Line 10, under “Setup”

        > Goodbye.

        Delete it.

        """)
    }

    @Test func passagesThatNoLongerMatchSaySo() throws {
        let reviews = [try review(.comment, on: "Opening words", "Say more.")]
        let elsewhere = try #require(export(reviews, in: "# Other\n\nOpening words, changed.\n"))
        #expect(elsewhere.contains("\nLine 3, under “Other”. The text around this passage has changed.\n"))
        let repeated = try #require(export(reviews, in: "Opening words, Opening words\n"))
        #expect(repeated.contains("this passage is now in more than one place"))
        let gone = try #require(export(reviews, in: "# Other\n"))
        #expect(gone.contains("\nThis passage is no longer in the document.\n\n> Opening words\n\nSay more.\n"))
    }

    @Test func nothingOpenIsNothingToCopy() throws {
        #expect(export([], in: source) == nil)
        #expect(export([try review(.comment, on: "Goodbye", "Done.", state: .rejected)], in: source) == nil)
    }

    @Test func theCommandCopiesWhatTheReviewFileHolds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("copy-comments-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("guide.md")
        try Data(source.utf8).write(to: file)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live)
        func isOffered() -> Bool { Command.copyComments.isEnabled(in: controller.commandContext) }
        #expect(!isOffered())
        #expect(!controller.copyComments(to: pasteboard))
        #expect(pasteboard.string(forType: .string) == nil)

        controller.showReviewPanel()
        let panel = try #require(controller.reviewPanel)
        func button() throws -> NSButton {
            try #require(descendants(of: panel).first { $0.title == Command.copyComments.title })
        }
        #expect(try !button().isEnabled)

        controller.containerTextView.setSourceSelectedRanges([(source as NSString).range(of: "Goodbye")])
        _ = try #require(controller.addReview(kind: .comment, body: "Too soon."))
        #expect(isOffered())
        #expect(try button().isEnabled)

        #expect(controller.copyComments(to: pasteboard))
        let copied = try #require(pasteboard.string(forType: .string))
        #expect(copied.contains("> Goodbye\n\nToo soon.\n"))
        let labels = descendants(of: panel, NSTextField.self).map(\.stringValue)
        #expect(labels.contains("Copied 1 comment"))

        let item = try #require(panel.reviews.first)
        controller.reviewPanel(panel, didResolve: item)
        #expect(!isOffered())
        #expect(try !button().isEnabled)
    }

    @Test func aDocumentOpenedFromALinkReadsOnlyAnOrdinaryReviewFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("copy-comments-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("guide.md")
        try Data(source.utf8).write(to: file)
        // Reading it would wait forever for something to write to it.
        try #require(mkfifo(LocalReviewSidecarStore.sidecarURL(for: file).path, 0o600) == 0)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live, linkData: Data(source.utf8))
        #expect(!Command.copyComments.isEnabled(in: controller.commandContext))
        #expect(!controller.copyComments(to: pasteboard))
        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test func theMenuAndPaletteOfferIt() throws {
        _ = NSApplication.shared
        let edit = try #require(MainMenu.build().items.compactMap(\.submenu).first { $0.title == "Edit" })
        #expect(edit.items.contains { MainMenu.command(for: $0) == .copyComments })
        var palette = CommandPaletteModel(bindings: { _ in [] })
        palette.updateQuery("Copy Comments")
        #expect(palette.results.first?.command == .copyComments)
        palette.updateQuery("review")
        #expect(palette.results.first?.command == .reviewPanel)
    }

    @Test(arguments: ["en", "zh-Hans"])
    func thePanelsButtonsFit(language: String) throws {
        try L10n.withLanguage(language) {
            let panel = ReviewPanelView(styleSheet: .current)
            panel.frame = NSRect(x: 0, y: 0, width: panel.preferredWidth, height: 300)
            panel.sourceText = source
            panel.reviews = [try review(.suggestion, on: "Goodbye", "Softer.", replacement: "See you")]
            panel.report(L10n.tr("Copied %lld comments", 12))
            panel.layoutSubtreeIfNeeded()
            let buttons = descendants(of: panel, NSButton.self)
            #expect(buttons.count == 4)
            for button in buttons {
                let frame = button.convert(button.bounds, to: panel)
                #expect(panel.bounds.insetBy(dx: 8, dy: 0).contains(frame), "\(button.title) \(frame)")
                #expect(button.frame.width >= button.intrinsicContentSize.width, "\(button.title) is squeezed")
            }
            let status = try #require(descendants(of: panel, NSTextField.self)
                .first { $0.stringValue == L10n.tr("Copied %lld comments", 12) })
            #expect(status.frame.width >= status.intrinsicContentSize.width)
        }
    }

    private func descendants<View: NSView>(of view: NSView, _ type: View.Type = NSButton.self) -> [View] {
        view.subviews.flatMap { ($0 as? View).map { [$0] } ?? [] + descendants(of: $0, type) }
    }
}
