import AppKit
import Testing
@testable import DownrightApp
import MarkdownRender

@Suite("Document lifetime", .serialized)
@MainActor
struct DocumentLifetimeTests {
    /// A closed window has to give back its document's text, attributes and
    /// layout. The key handler used to hold the text view that holds it.
    @Test func closingADocumentReleasesItsTextView() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifetime-\(UUID().uuidString).md")
        try "# Title\n\nSome text.\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        weak var closedTextView: MarkdownTextView?
        weak var closedController: DocumentWindowController?
        try autoreleasepool {
            let controller = DocumentWindowController()
            try controller.open(url, mode: .live)
            closedTextView = controller.primaryContainer.textView
            closedController = controller
            controller.close()
        }

        #expect(await waitForAppKitState("the closed window to be released") { closedController == nil })
        #expect(await waitForAppKitState("the closed document's text view to be released") { closedTextView == nil })
    }
}
