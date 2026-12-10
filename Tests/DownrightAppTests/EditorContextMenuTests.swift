import AppKit
import MarkdownCore
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct EditorContextMenuTests {
    private static let source = "# Guide\n\nSome body text.\n\n| A | B |\n| - | - |\n| 1 | 2 |\n"

    private func withEditor(_ body: (DocumentWindowController, MarkdownTextView) throws -> Void) throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("menu-\(UUID()).md")
        try Self.source.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live)
        controller.markdownDocument.ensureParsedCurrent()
        try body(controller, controller.primaryContainer.textView)
    }

    private func titles(_ menu: NSMenu?) -> [String] { menu?.items.map(\.title) ?? [] }

    @Test func selectionOffersCutCopyAndPaste() throws {
        try withEditor { controller, view in
            let body = (Self.source as NSString).range(of: "body")
            view.setSourceSelectedRanges([body])
            let menu = try #require(controller.markdownTextView(
                view, wantsContextMenuFor: ContextTarget(kind: .selection, sourceRange: body, hitOffset: body.location)
            ))
            #expect(Array(titles(menu).prefix(3)) == ["Cut", "Copy", "Paste"])
            #expect(menu.items[3].isSeparatorItem)
            #expect(menu.items.prefix(3).allSatisfy { $0.target === view })
        }
    }

    @Test func selectedHeadingTextCanStillBeCopied() throws {
        try withEditor { controller, view in
            let word = (Self.source as NSString).range(of: "Guide")
            view.setSourceSelectedRanges([word])
            let heading = ContextTarget.Kind.heading(0)
            let inside = controller.markdownTextView(
                view, wantsContextMenuFor: ContextTarget(kind: heading, sourceRange: word, hitOffset: word.location + 1)
            )
            #expect(Array(titles(inside).prefix(3)) == ["Cut", "Copy", "Paste"])
            view.isEditable = false
            let reading = controller.markdownTextView(
                view, wantsContextMenuFor: ContextTarget(kind: heading, sourceRange: word, hitOffset: word.location + 1)
            )
            #expect(titles(reading).first == "Copy")
            #expect(!titles(reading).contains("Cut"))
            #expect(!titles(reading).contains("Paste"))
        }
    }

    @Test func pasteOutsideASelectionLandsWhereTheReaderClicked() throws {
        try withEditor { controller, view in
            let body = (Self.source as NSString).range(of: "body")
            view.setSourceSelectedRanges([NSRange(location: 2, length: 3)])
            let menu = try #require(controller.markdownTextView(
                view, wantsContextMenuFor: ContextTarget(
                    kind: .plain, sourceRange: NSRange(location: body.location, length: 0), hitOffset: body.location
                )
            ))
            #expect(titles(menu).first == "Paste")
            #expect(!titles(menu).contains("Cut"))
            // Read-only stops the paste itself, so this checks the caret
            // without touching the clipboard.
            view.isEditable = false
            let paste = menu.items[0]
            #expect(NSApp.sendAction(try #require(paste.action), to: paste.target, from: paste))
            #expect(view.sourceSelectedRanges == [NSRange(location: body.location, length: 0)])
            #expect((paste.target as? NSMenuItemValidation)?.validateMenuItem(paste) == false)
        }
    }

    @Test func tablesOfferTheTableEditor() throws {
        try withEditor { controller, view in
            let table = (Self.source as NSString).range(of: "| A | B |\n| - | - |\n| 1 | 2 |")
            view.setSourceSelectedRanges([NSRange(location: 0, length: 0)])
            let menu = controller.markdownTextView(
                view, wantsContextMenuFor: ContextTarget(kind: .table(table), sourceRange: table, hitOffset: table.location)
            )
            #expect(titles(menu).contains("Edit Table…"))
            #expect(!titles(menu).contains("Paste"))
        }
    }
}
