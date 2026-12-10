import AppKit
import Darwin
import drdownright
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct DocumentLinkCommandTests {
    @Test func fileMenuAndPaletteOfferTheFileBackedCommand() throws {
        _ = NSApplication.shared
        let menu = try #require(MainMenu.build().items.compactMap(\.submenu).first { $0.title == "File" })
        let pathIndex = try #require(menu.items.firstIndex { MainMenu.command(for: $0) == .copyPath })
        #expect(MainMenu.command(for: menu.items[pathIndex + 1]) == .copyDocumentLink)

        var palette = CommandPaletteModel(bindings: { _ in [] })
        palette.updateQuery("Copy Link to Document")
        #expect(palette.results.first?.command == .copyDocumentLink)
        #expect(Command.copyDocumentLink.isEnabled(in: CommandContext(hasDocument: true, documentHasFile: true)))
        #expect(!Command.copyDocumentLink.isEnabled(in: CommandContext(hasDocument: true)))
    }

    @Test func copiesTheSourceLineFromASavedDocumentToANamedPasteboard() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("copy-document-link-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Plan #1 café.md")
        try Data("# First\r\nSecond\rThird".utf8).write(to: file)
        let pasteboard = NSPasteboard(name: .init("downright-test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let controller = DocumentWindowController()
        defer { controller.close() }
        #expect(!controller.copyDocumentLink(to: pasteboard))
        try controller.open(file, mode: .live)

        for (offset, line) in [(0, nil), (16, 3)] as [(Int, Int?)] {
            controller.primaryContainer.textView.setSourceSelectedRanges([NSRange(location: offset, length: 0)])
            #expect(controller.copyDocumentLink(to: pasteboard))
            let text = try #require(pasteboard.string(forType: .string))
            let url = try #require(URL(string: text))
            let link = try #require(DocumentLink(url: url))
            #expect(FileIdentity.sameFile(URL(fileURLWithPath: link.path), file))
            #expect(link.line == line)
        }

        let target = ContextTarget(kind: .plain, sourceRange: NSRange(location: 0, length: 0))
        let editor = controller.markdownTextView(controller.primaryContainer.textView, wantsContextMenuFor: target)
        let title = controller.toolbarDocumentIdentityView?.makePathMenu()
        #expect(editor?.items.contains { MainMenu.command(for: $0) == .copyDocumentLink } == false)
        #expect(title?.items.contains { MainMenu.command(for: $0) == .copyDocumentLink } == false)
    }

    @Test func publicReviewReadsOnlyRegularLocalSidecars() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("link-review-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = directory.appendingPathComponent("plan.md")
        let store = LocalReviewSidecarStore()
        let review = try #require(ReviewSidecarEngine.makeReview(
            kind: .comment, in: "Plan", range: NSRange(location: 0, length: 4), body: "Check plan"
        ))
        let expected = ReviewSidecar(reviews: [review])
        try store.save(expected, for: document)
        #expect(try store.load(for: document, localOnly: true) == expected)

        let sidecar = LocalReviewSidecarStore.sidecarURL(for: document)
        try FileManager.default.removeItem(at: sidecar)
        try #require(mkfifo(sidecar.path, 0o600) == 0)
        #expect(try store.load(for: document, localOnly: true).reviews.isEmpty)
    }
}
