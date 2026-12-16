import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@Suite("Autosave and close lifetime", .serialized)
struct AutosaveLifecycleTests {
    @Test @MainActor
    func closedDocumentRefusesImplicitAndExplicitSaves() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "after\n",
            actionName: "Replace"
        ))
        document.close()

        guard case .success = document.saveIfNeeded() else {
            Issue.record("saving a closed document must not surface an error")
            return
        }
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "before\n")

        try document.save()
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "before\n")
    }

    @Test @MainActor
    func occlusionSaveBelongsToTheAutosaveSetting() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let original = Preferences.shared.values.autosaveEnabled
        defer { Preferences.shared.update { $0.autosaveEnabled = original } }

        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(fixture.url, mode: .live)
        #expect(controller.markdownDocument.replace(
            NSRange(location: 0, length: controller.markdownDocument.storage.length),
            with: "after\n",
            actionName: "Replace"
        ))

        Preferences.shared.update { $0.autosaveEnabled = false }
        controller.windowDidChangeOcclusionState(Notification(
            name: NSWindow.didChangeOcclusionStateNotification, object: controller.window
        ))
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "before\n")
        #expect(controller.markdownDocument.isDirty)

        Preferences.shared.update { $0.autosaveEnabled = true }
        controller.windowDidChangeOcclusionState(Notification(
            name: NSWindow.didChangeOcclusionStateNotification, object: controller.window
        ))
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "after\n")
        #expect(!controller.markdownDocument.isDirty)
    }

    @Test @MainActor
    func autosaveWaitsForTheCurrentSettingAndTheEndOfComposition() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let original = Preferences.shared.values.autosaveEnabled
        defer { Preferences.shared.update { $0.autosaveEnabled = original } }
        Preferences.shared.update { $0.autosaveEnabled = true }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(fixture.url, mode: .source)
        let document = controller.markdownDocument
        try #require(document.replace(NSRange(location: 0, length: 6), with: "note", actionName: "Edit"))
        Preferences.shared.update { $0.autosaveEnabled = false }
        controller.autosaveIfNeeded()
        #expect(try Data(contentsOf: fixture.url) == Data("before\n".utf8))
        #expect(document.isDirty)

        Preferences.shared.update { $0.autosaveEnabled = true }
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        view.setSourceSelectedRanges([NSRange(location: 4, length: 0)])
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                           replacementRange: view.sourceSelectedRange)
        try #require(view.hasMarkedText())
        controller.autosaveIfNeeded()
        #expect(try Data(contentsOf: fixture.url) == Data("before\n".utf8))
        #expect(document.isDirty)
        view.insertText("中", replacementRange: view.markedRange())
        view.unmarkText()
        controller.autosaveIfNeeded()
        #expect(try Data(contentsOf: fixture.url) == Data("note中\n".utf8))
        #expect(!document.isDirty)
    }

    @Test @MainActor
    func pathTokenActionsStayInertForMissingPaths() throws {
        let fixture = try Fixture(text: "see `src/gone.ts:42` and [link](notes.md)\n")
        defer { fixture.remove() }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(fixture.url, mode: .live)

        let missing = PathToken(rawPath: "src/gone.ts", line: 42)
        #expect(controller.pathResolver?.resolve(missing).exists == false)
        #expect(!controller.openPathTokenInEditor(missing))
        #expect(!controller.revealPathTokenInFinder(missing))
    }
}

private struct Fixture {
    let root: URL
    let url: URL

    init(text: String) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-autosave-lifetime-\(UUID().uuidString)", isDirectory: true)
        url = root.appendingPathComponent("note.md")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
