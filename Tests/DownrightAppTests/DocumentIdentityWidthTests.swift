import AppKit
import Foundation
import Testing

@testable import DownrightApp

/// The titlebar identity is sized by its own text. It used to be pinned at 220
/// points, so a short name floated in empty space and every document looked
/// the same width.
@Suite("Document identity width", .serialized)
@MainActor
struct DocumentIdentityWidthTests {
    private func identity(title: String, context: String) -> (window: NSWindow, view: ToolbarDocumentIdentityView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable], backing: .buffered, defer: true
        )
        let view = ToolbarDocumentIdentityView(window: window)
        window.title = title
        window.subtitle = context
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    @Test func aShortNameDoesNotTakeTheWideDefault() {
        let short = identity(title: "a.md", context: "")
        let medium = identity(title: "A longer document name.md", context: "home-inventory")

        #expect(short.view.intrinsicContentSize.width < 200, "a short name must not sit in a fixed 220 point box")
        #expect(medium.view.intrinsicContentSize.width > short.view.intrinsicContentSize.width)
        #expect(medium.view.intrinsicContentSize.width < 220)
    }

    @Test func aLongNameGrowsAndThenTruncates() {
        let long = identity(
            title: String(repeating: "a-very-long-document-name-", count: 8) + ".md",
            context: "a-folder-with-a-long-name"
        )

        #expect(long.view.intrinsicContentSize.width > 220)
        #expect(long.view.intrinsicContentSize.width <= 360, "the item stops growing at its ceiling")
    }

    @Test func aDocumentStateWidensTheIdentity() {
        let plain = identity(title: "AGENTS.md", context: "home-inventory")
        let edited = identity(title: "AGENTS.md", context: "home-inventory")
        edited.view.documentState = .init(phase: .changedOnDisk, provenance: nil, detail: nil)

        #expect(edited.view.intrinsicContentSize.width > plain.view.intrinsicContentSize.width)
    }

    @Test func theVerticalTabsButtonAddsToTheMeasuredWidth() {
        let plain = identity(title: "a.md", context: "")
        let withButton = identity(title: "a.md", context: "")
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        withButton.view.leadingAccessory = button

        let added = withButton.view.intrinsicContentSize.width - plain.view.intrinsicContentSize.width
        #expect(added == button.intrinsicContentSize.width + 6, "the accessory sits beside the text, not inside its clamp")
        #expect(withButton.view.intrinsicContentSize.width < 200)
    }

    @Test func theToolbarItemFollowsTheWidth() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("identity-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("a-document-with-a-longer-name-than-most.md")
        try Data("# Doc\n\nBody.\n".utf8).write(to: url)

        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(url, mode: .live)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        let item = try #require(
            window.toolbar?.items.first { $0.view is ToolbarDocumentIdentityView }
        )
        let wide = try #require(item.view?.frame.width)

        window.title = "a.md"
        window.subtitle = ""
        window.layoutIfNeeded()
        window.toolbar?.validateVisibleItems()
        window.layoutIfNeeded()
        let narrow = try #require(item.view?.frame.width)

        #expect(narrow < wide, "the item must shrink with a shorter title")
    }
}
