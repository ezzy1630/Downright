import AppKit
import Foundation
import Testing

@testable import DownrightApp

/// Restoring a session builds only the document on screen. The others hold a
/// tab with their name and are built the first time they are shown, so launch
/// cost follows the visible document rather than the size of the session.
@Suite("Lazy session restore", .serialized)
@MainActor
struct LazySessionRestoreTests {
    @MainActor
    private struct Session {
        let directory: URL
        let urls: [URL]
        let previous: Data?

        init(
            names: [String], selected: Int,
            frame: String = NSStringFromRect(NSRect(x: 120, y: 120, width: 900, height: 600))
        ) throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
            self.directory = directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let urls = names.map { directory.appendingPathComponent($0) }
            self.urls = urls
            for url in urls {
                try Data("# \(url.lastPathComponent)\n\nBody.\n".utf8).write(to: url)
            }
            previous = try? Data(contentsOf: AppPaths.sessionFile)
            let entries = urls.enumerated().map { index, url -> [String: Any] in
                ["path": url.path, "frame": frame, "mode": "live",
                 "tabGroup": 0, "tabOrder": index, "selectedTab": index == selected]
            }
            try FileManager.default.createDirectory(
                at: AppPaths.sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONSerialization.data(withJSONObject: entries).write(to: AppPaths.sessionFile)
        }

        var controllers: [DocumentWindowController] {
            NSApp.windows.compactMap { $0.windowController as? DocumentWindowController }
                .filter { $0.window?.representedURL?.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL }
        }

        func controller(_ url: URL) -> DocumentWindowController? {
            controllers.first { $0.window?.representedURL?.standardizedFileURL == url.standardizedFileURL }
        }

        func close() {
            for controller in controllers {
                controller.onClose = nil
                controller.window?.isDocumentEdited = false
                controller.close()
            }
            if let previous {
                try? previous.write(to: AppPaths.sessionFile)
            } else {
                try? FileManager.default.removeItem(at: AppPaths.sessionFile)
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func onlyTheSelectedTabIsBuiltAndTheOthersBuildWhenShown() async throws {
        let session = try Session(names: ["a.md", "b.md", "c.md", "d.md"], selected: 2)
        defer { session.close() }
        let app = AppDelegate()

        #expect(app.restoreSession())

        let controllers = session.urls.compactMap(session.controller)
        try #require(controllers.count == 4, "every document has a tab")
        let group = try #require(controllers[0].window?.tabGroup)
        #expect(group.windows.map(\.title) == ["a.md", "b.md", "c.md", "d.md"], "the tabs keep their order")
        #expect(group.selectedWindow === controllers[2].window)
        #expect(controllers.map { $0.primaryContainer != nil } == [false, false, true, false],
                "only the document on screen has a surface")
        #expect(controllers[2].markdownDocument.url?.standardizedFileURL == session.urls[2].standardizedFileURL)

        let next = try #require(controllers[0].window)
        DocumentTabs.select(next)
        #expect(await waitForAppKitState("the selected tab to build") {
            controllers[0].primaryContainer != nil
        })
        #expect(controllers[0].markdownDocument.url?.standardizedFileURL == session.urls[0].standardizedFileURL)
        #expect(controllers[1].primaryContainer == nil && controllers[3].primaryContainer == nil)
    }

    @Test func savingKeepsTheDocumentsThatWereNeverShown() throws {
        let session = try Session(names: ["a.md", "b.md", "c.md"], selected: 0)
        defer { session.close() }
        let app = AppDelegate()
        #expect(app.restoreSession())

        app.saveSession()

        let saved = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.sessionFile)) as? [[String: Any]]
        )
        let paths = Set(saved.compactMap { $0["path"] as? String }.map { URL(fileURLWithPath: $0).standardizedFileURL })
        #expect(paths == Set(session.urls.map(\.standardizedFileURL)), "a tab that was never shown stays in the session")
    }

    @Test func aFileThatWentMissingIsReportedNotShownEmpty() async throws {
        let session = try Session(names: ["a.md", "b.md"], selected: 0)
        defer { session.close() }
        let app = AppDelegate()
        #expect(app.restoreSession())
        let missing = try #require(session.controller(session.urls[1]))
        let window = try #require(missing.window)
        var reported: URL?
        missing.onRestoreFailure = { _, url in reported = url }
        missing.onClose = nil
        try FileManager.default.removeItem(at: session.urls[1])

        DocumentTabs.select(window)

        #expect(await waitForAppKitState("the failure to be reported") { reported != nil })
        #expect(reported?.standardizedFileURL == session.urls[1].standardizedFileURL)
        #expect(!window.isVisible, "the tab closes instead of showing an empty document")
        #expect(!FileManager.default.fileExists(atPath: session.urls[1].path), "nothing recreates the file")
    }

    @Test func openingADocumentWhoseTabWasNeverShownBuildsIt() throws {
        let session = try Session(names: ["a.md", "b.md", "c.md"], selected: 0)
        defer { session.close() }
        let app = AppDelegate()
        #expect(app.restoreSession())
        let hidden = try #require(session.controller(session.urls[2]))
        try #require(hidden.primaryContainer == nil)

        let opened = app.open(session.urls[2])

        #expect(opened === hidden, "the existing tab is reused")
        #expect(hidden.primaryContainer != nil, "a caller never gets a tab without its document")
        #expect(hidden.markdownDocument.url?.standardizedFileURL == session.urls[2].standardizedFileURL)
    }

    @Test func aSavedFrameThatCannotBeUsedStillOpensNearTheTop() throws {
        let session = try Session(names: ["a.md"], selected: 0, frame: "")
        defer { session.close() }
        let app = AppDelegate()
        #expect(app.restoreSession())
        let window = try #require(session.controller(session.urls[0])?.window)
        let screen = try #require(window.screen ?? NSScreen.main)

        #expect(window.frame.maxY > screen.visibleFrame.maxY - 120,
                "the window cascades from the top like a new one instead of sitting at the screen's corner")
    }
}
