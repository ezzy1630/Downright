import AppKit
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct WhatsNewTests {
    private static let changelog = """
    # Changelog

    ## [Unreleased]

    - Not shipped yet.

    ## [1.0.32] - 2026-12-20

    ### Added

    - Third.

    ## [1.0.31]

    - Second.

    ## [1.0.30] - 2026-12-02

    - First.

    ## Earlier main-channel notes

    - Before versions.
    """

    private var notes: WhatsNew { WhatsNew(changelog: Self.changelog) }

    @Test func onlyReleasedVersionsAreRead() {
        #expect(notes.releases.map(\.version) == ["1.0.32", "1.0.31", "1.0.30"])
        #expect(notes.releases.first?.notes == "### Added\n\n- Third.")
        #expect(notes.releases.last?.notes == "- First.")
    }

    @Test func notesCoverEveryVersionSinceTheOneTheyHad() {
        let skipped = notes.releases(after: "1.0.30", through: "1.0.32")
        #expect(skipped.map(\.version) == ["1.0.32", "1.0.31"])
        #expect(WhatsNew.markdown(for: skipped) == "## 1.0.32\n\n### Added\n\n- Third.\n\n## 1.0.31\n\n- Second.")
        #expect(notes.releases(after: "1.0.30", through: "1.0.31").map(\.version) == ["1.0.31"])
        #expect(WhatsNew.markdown(for: notes.releases(after: "1.0.30", through: "1.0.31")) == "- Second.")
        #expect(notes.releases(after: "1.0.9", through: "1.0.30").map(\.version) == ["1.0.30"])
    }

    @Test func theHelpItemShowsTheRunningVersion() {
        #expect(notes.latest(through: "1.0.31")?.version == "1.0.31")
        #expect(notes.latest(through: "1.0.99")?.version == "1.0.32")
        #expect(notes.latest(through: nil)?.version == "1.0.32")
    }

    @Test func theProjectChangelogCanBeRead() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CHANGELOG.md")
        let notes = WhatsNew(changelog: try String(contentsOf: url, encoding: .utf8))
        #expect(notes.releases.contains { $0.version == "1.0.30" })
        #expect(notes.releases.allSatisfy { !$0.notes.isEmpty })
    }

    private func preferences(file: String?) throws -> (Preferences, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("preferences.json")
        try file?.write(to: url, atomically: true, encoding: .utf8)
        return (Preferences(fileURL: url), folder)
    }

    private func pending(_ preferences: Preferences, running: String) -> String? {
        WhatsNewCoordinator(preferences: preferences, window: { nil }, showChanges: { _ in })
            .pendingVersion(running: running, whatsNew: notes)
    }

    @Test func aFirstInstallIsNeverTold() throws {
        let (preferences, folder) = try preferences(file: nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pending(preferences, running: "1.0.31") == nil)
        #expect(preferences.values.lastSeenVersion == "1.0.31")

        let relaunched = Preferences(fileURL: folder.appendingPathComponent("preferences.json"))
        #expect(relaunched.load == .loaded)
        #expect(pending(relaunched, running: "1.0.31") == nil)
        #expect(pending(relaunched, running: "1.0.32") == "1.0.31")
    }

    @Test func someoneComingFrom1_0_30IsTold() throws {
        let (preferences, folder) = try preferences(file: #"{"launchCount": 4}"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pending(preferences, running: "1.0.31") == "1.0.30")
        #expect(preferences.values.lastSeenVersion.isEmpty)
    }

    @Test func theNoticeShowsOnce() throws {
        let (preferences, folder) = try preferences(file: #"{"launchCount": 4}"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        WhatsNewCoordinator(preferences: preferences, window: { nil }, showChanges: { _ in }).record("1.0.31")
        #expect(pending(preferences, running: "1.0.31") == nil)
        let relaunched = Preferences(fileURL: folder.appendingPathComponent("preferences.json"))
        #expect(pending(relaunched, running: "1.0.31") == nil)
    }

    @Test func settingsThatCouldNotBeReadCountAsUnknown() throws {
        let (preferences, folder) = try preferences(file: "not json")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pending(preferences, running: "1.0.31") == nil)
    }

    @Test func runningAnOlderCopyChangesNothing() throws {
        let (preferences, folder) = try preferences(file: #"{"lastSeenVersion": "1.0.32"}"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pending(preferences, running: "1.0.31") == nil)
        #expect(preferences.values.lastSeenVersion == "1.0.32")
    }

    @Test func aVersionWithNoNotesIsRecordedWithoutANotice() throws {
        let (preferences, folder) = try preferences(file: #"{"lastSeenVersion": "1.0.32"}"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pending(preferences, running: "1.0.33") == nil)
        #expect(preferences.values.lastSeenVersion == "1.0.33")
    }

    @Test func recordingAVersionDoesNotRedrawDocuments() throws {
        let (preferences, folder) = try preferences(file: "{}")
        defer { try? FileManager.default.removeItem(at: folder) }
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Preferences.didChange, object: preferences, queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        preferences.update { $0.lastSeenVersion = "1.0.31" }
        #expect(notifications == 0)
    }

    private func text(in view: NSView) -> String {
        view.subviews.reduce((view as? NSTextView)?.string ?? "") { $0 + text(in: $1) }
    }

    @Test func theWindowListsSkippedVersionsAndCanShowTheRest() throws {
        let view = WhatsNewView(notes: notes, running: "1.0.32", since: "1.0.30")
        #expect(text(in: view).contains("Third."))
        #expect(text(in: view).contains("Second."))
        #expect(!text(in: view).contains("First."))
        let earlier = try #require(view.subviews.compactMap { $0 as? UpdatePanelButton }
            .first { $0.accessibilityLabel() == "Earlier Versions" })
        #expect(!earlier.isHidden)
        earlier.performClick(nil)
        #expect(text(in: view).contains("First."))
        #expect(earlier.isHidden)
    }

    @Test(arguments: [480.0, 540.0])
    func theStarAskSitsBetweenTheNotesAndDone(width: Double) throws {
        var opened = 0
        let view = WhatsNewView(notes: notes, running: "1.0.32", since: "1.0.31", star: { opened += 1 })
        view.frame = NSRect(x: 0, y: 0, width: width, height: 340)
        view.layoutSubtreeIfNeeded()
        let row = try #require(view.subviews.compactMap { $0 as? WhatsNewStarRow }.first)
        let card = try #require(view.subviews.compactMap { $0 as? UpdateNotesCard }.first)
        let done = try #require(view.subviews.compactMap { $0 as? UpdatePanelButton }
            .first { $0.accessibilityLabel() == "Done" })
        #expect(row.frame.maxY <= card.frame.minY)
        #expect(row.frame.minY >= done.frame.maxY)
        let message = try #require(row.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(message.frame.maxX <= row.star.frame.minX)
        #expect(message.frame.height >= message.intrinsicContentSize.height - 0.5)
        row.star.performClick(nil)
        #expect(opened == 1)
        #expect(WhatsNewView(notes: notes, running: "1.0.32", since: nil).subviews.allSatisfy { !($0 is WhatsNewStarRow) })
    }

    @Test func theNoticeFitsItsWords() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let notice = WhatsNewNotice(parent: window, version: "10.20.30", showChanges: {})
        notice.body.layoutSubtreeIfNeeded()
        #expect(notice.panel.frame.height == 40)
        for label in notice.body.subviews.compactMap({ $0 as? NSTextField }) {
            #expect(label.frame.width >= label.intrinsicContentSize.width - 0.5)
        }
        #expect(notice.close.frame.maxX <= notice.body.bounds.maxX)
    }
}
