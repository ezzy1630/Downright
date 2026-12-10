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

    @Test @MainActor func secondRecoveryKeepsTheFirstBackup() throws {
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

    @Test @MainActor func unreadableReaderProfilesFileIsRecoveredAsideNotAbsent() throws {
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
    @Test @MainActor func saveIsHeldWhileTheUnmovedProfilesFileIsTheOnlyCopy() throws {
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
        #expect(store.save(.upsert(profile)) == nil)
        #expect(store.save(.upsert(profile)) == nil)

        #expect((try? Data(contentsOf: url)) == Data("garbage profiles".utf8))
        #expect(store.loadState == .recovered(backup: nil))
        #expect(store.lastPersistenceError != nil)
        #expect(failureReports == 1)
    }

    @Test @MainActor func missingReaderProfilesFileIsAbsent() {
        let url = tempURL("reader-profiles.json")
        let store = JSONReaderProfileStore(url: url)
        #expect(store.loadCustomProfiles().isEmpty)
        #expect(store.loadState == .absent)
    }

    @Test func settingsChangePreservesTheUnmovedPreferencesFile() throws {
        var original = Preferences.Values()
        original.themeName = "Original theme"
        let bytes = try JSONEncoder().encode(original)
        try withBlockedDirectory(file: "preferences.json", contents: bytes) { url, restoreAccess in
            var publishedPreview = false
            let preferences = Preferences(fileURL: url) { _ in publishedPreview = true }
            #expect(preferences.load == .recovered(backup: nil))
            try restoreAccess()
            preferences.update { $0.launchCount += 1 }
            preferences.update { $0.showInvisibles = true }
            #expect(try Data(contentsOf: url) == bytes)
            #expect(preferences.values.showInvisibles)
            #expect(!publishedPreview)

            let reopened = Preferences(fileURL: url)
            #expect(reopened.values.themeName == original.themeName)
            reopened.update { $0.showInvisibles = true }
            #expect(Preferences.read(contentsOf: url).0?.showInvisibles == true)
        }
    }

    @Test @MainActor func untraversableProfilesDirectoryDoesNotPermitReplacingItsFile() throws {
        let original = ReaderProfile.custom(name: "Original")
        let bytes = try JSONEncoder().encode([original])
        try withBlockedDirectory(file: "reader-profiles.json", contents: bytes) { url, restoreAccess in
            let store = JSONReaderProfileStore(url: url)
            #expect(store.loadCustomProfiles().isEmpty)
            #expect(store.loadState == .recovered(backup: nil))

            try restoreAccess()
            let new = ReaderProfile.custom(name: "New")
            #expect(store.save(.upsert(new)) == nil)
            #expect(try Data(contentsOf: url) == bytes)
            let loaded = store.loadCustomProfiles()
            #expect(loaded == [original])
            #expect(store.save(.upsert(new)) == [original, new])
            #expect(store.loadCustomProfiles() == [original, new])
        }
    }

    private func withBlockedDirectory(
        file: String, contents: Data, _ body: (URL, () throws -> Void) throws -> Void
    ) throws {
        let url = tempURL(file)
        let directory = url.deletingLastPathComponent()
        let manager = FileManager.default
        func restoreAccess() throws {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? restoreAccess()
            try? manager.removeItem(at: directory)
        }
        try contents.write(to: url)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.path)
        try body(url, restoreAccess)
    }

}
