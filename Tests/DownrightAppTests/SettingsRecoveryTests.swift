import Foundation
import Testing
@testable import DownrightApp

/// An unreadable settings/profiles file is not an absent one: both stores
/// must move the original aside under a backup name and report the
/// recovery, never silently start from defaults over the top of it.
struct SettingsRecoveryTests {
    private func tempURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-recovery-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
    }

    @Test func missingPreferencesFileIsAbsent() throws {
        let url = tempURL("preferences.json")
        let (values, load) = Preferences.read(contentsOf: url)
        #expect(values == nil)
        #expect(load == .absent)
    }

    @Test func validPreferencesFileLoads() throws {
        let url = tempURL("preferences.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try JSONEncoder().encode(Preferences.Values()).write(to: url)
        let (values, load) = Preferences.read(contentsOf: url)
        #expect(values != nil)
        #expect(load == .loaded)
    }

    @Test func undecodablePreferencesFileIsRecoveredAside() throws {
        let url = tempURL("preferences.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("not json".utf8).write(to: url)

        let (values, load) = Preferences.read(contentsOf: url)
        #expect(values == nil)
        guard case .recovered(let backup) = load else {
            Issue.record("expected recovered, got \(load)")
            return
        }
        let backupURL = try #require(backup)
        #expect(backupURL.lastPathComponent == "preferences.json.bad")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect((try? Data(contentsOf: backupURL)) == Data("not json".utf8))
    }

    @Test func unreadablePreferencesFileIsRecoveredAsideNotAbsent() throws {
        // A directory where the file belongs: reading it fails with
        // something other than "no such file", which used to be treated
        // as a first run and then overwritten by the next settings change.
        let url = tempURL("preferences.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let (values, load) = Preferences.read(contentsOf: url)
        #expect(values == nil)
        guard case .recovered(let backup) = load else {
            Issue.record("expected recovered, got \(load)")
            return
        }
        #expect(backup != nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func secondRecoveryKeepsTheFirstBackup() throws {
        let url = tempURL("reader-profiles.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = JSONReaderProfileStore(url: url)

        try Data("garbage one".utf8).write(to: url)
        #expect(store.loadCustomProfiles().isEmpty)
        guard case .recovered(let firstBackup) = store.loadState else {
            Issue.record("expected recovered, got \(store.loadState)")
            return
        }
        let first = try #require(firstBackup)

        try Data("garbage two".utf8).write(to: url)
        #expect(store.loadCustomProfiles().isEmpty)
        guard case .recovered(let secondBackup) = store.loadState else {
            Issue.record("expected recovered, got \(store.loadState)")
            return
        }
        let second = try #require(secondBackup)
        #expect(first != second)
        #expect((try? Data(contentsOf: first)) == Data("garbage one".utf8))
        #expect((try? Data(contentsOf: second)) == Data("garbage two".utf8))
    }

    @Test func unreadableReaderProfilesFileIsRecoveredAsideNotAbsent() throws {
        let url = tempURL("reader-profiles.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = JSONReaderProfileStore(url: url)

        #expect(store.loadCustomProfiles().isEmpty)
        guard case .recovered = store.loadState else {
            Issue.record("expected recovered, got \(store.loadState)")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// When the unreadable profiles file could not be moved aside it is
    /// still the only copy, so a save must be held — not written over it —
    /// even once the directory is writable again.  The hold reports through
    /// the same edge-triggered persistence failure as a failed write.
    @Test func saveIsHeldWhileTheUnmovedProfilesFileIsTheOnlyCopy() throws {
        let url = tempURL("reader-profiles.json")
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try Data("garbage profiles".utf8).write(to: url)
        let store = JSONReaderProfileStore(url: url)
        var failureReports = 0
        store.onPersistenceFailure = { _ in failureReports += 1 }

        // A read-only directory makes the move-aside fail, leaving the
        // original in place with no backup.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        #expect(store.loadCustomProfiles().isEmpty)
        guard case .recovered(let backup) = store.loadState else {
            Issue.record("expected recovered, got \(store.loadState)")
            return
        }
        #expect(backup == nil)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // Restore writability so the save below *could* overwrite the file:
        // only the hold should stop it.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let profile = ReaderProfile.custom(name: "Keep Me")
        store.saveCustomProfiles([profile])
        store.saveCustomProfiles([profile])

        #expect((try? Data(contentsOf: url)) == Data("garbage profiles".utf8))
        #expect(store.loadState == .recovered(backup: nil))
        #expect(store.lastPersistenceError != nil)
        #expect(failureReports == 1)
    }

    @Test func missingReaderProfilesFileIsAbsent() {
        let url = tempURL("reader-profiles.json")
        let store = JSONReaderProfileStore(url: url)
        #expect(store.loadCustomProfiles().isEmpty)
        #expect(store.loadState == .absent)
    }

    /// The launch-count increment at startup runs through the same `update`
    /// entry point as a settings change, but it is bookkeeping the app
    /// records for itself — before the load fault has even been reported —
    /// so it must never clear the hold that protects an unreadable file
    /// that could not be moved aside.
    @Test func launchBookkeepingDoesNotClearTheUnreadableFileHold() {
        let old = Preferences.Values()

        var launched = old
        launched.launchCount += 1
        #expect(!Preferences.clearsUnreadableFileHold(old: old, new: launched))

        var prompted = old
        prompted.starPrompt.recordOpen(origin: .user)
        #expect(!Preferences.clearsUnreadableFileHold(old: old, new: prompted))

        var registered = old
        registered.lastRegisteredBundlePath = "/Applications/Downright.app"
        #expect(!Preferences.clearsUnreadableFileHold(old: old, new: registered))

        #expect(!Preferences.clearsUnreadableFileHold(old: old, new: old))
    }

    /// A real settings change is the user choosing new values over the
    /// unreadable file, so it clears the hold — including when the same
    /// update also records launch bookkeeping.
    @Test func settingsChangesClearTheUnreadableFileHold() {
        let old = Preferences.Values()

        var themed = old
        themed.themeName = "Other Theme"
        #expect(Preferences.clearsUnreadableFileHold(old: old, new: themed))

        var launchedAndThemed = old
        launchedAndThemed.launchCount += 1
        launchedAndThemed.themeName = "Other Theme"
        #expect(Preferences.clearsUnreadableFileHold(old: old, new: launchedAndThemed))
    }
}
