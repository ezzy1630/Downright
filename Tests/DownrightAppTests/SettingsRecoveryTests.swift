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

    @Test func missingReaderProfilesFileIsAbsent() {
        let url = tempURL("reader-profiles.json")
        let store = JSONReaderProfileStore(url: url)
        #expect(store.loadCustomProfiles().isEmpty)
        #expect(store.loadState == .absent)
    }
}
