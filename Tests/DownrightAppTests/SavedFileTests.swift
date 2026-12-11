import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

/// A file the app can't read still holds the reader's data. Nothing may start
/// from defaults and then save those over it.
struct SavedFileTests {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func backups(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".bad") }.sorted()
    }

    @Test func missingAndUnreadableAreDifferentAnswers() throws {
        try withDirectory { directory in
            guard case .missing = SavedFile.read(directory.appendingPathComponent("none.json"), decode: { $0 }) else {
                Issue.record("a file that does not exist is missing")
                return
            }
            // A directory where the file should be exists but can't be read.
            guard case .unreadable = SavedFile.read(directory, decode: { $0 }) else {
                Issue.record("something that exists is never missing")
                return
            }
        }
    }

    @Test func openingADocumentKeepsADamagedRecentsList() throws {
        try withDirectory { directory in
            let store = DocumentStateStore(supportDirectory: directory)
            let recents = directory.appendingPathComponent("recents.json")
            try Data("[{\"path\": \"/a.md\", trunc".utf8).write(to: recents)
            let file = directory.appendingPathComponent("note.md")
            try Data("# Note\n".utf8).write(to: file)

            store.noteOpened(file, document: MarkdownParser.parse("# Note\n"))

            #expect(store.recents().map(\.displayName) == ["note"])
            #expect(try backups(in: directory) == ["recents.json.bad"])
            let kept = try String(contentsOf: recents.appendingPathExtension("bad"), encoding: .utf8)
            #expect(kept.contains("/a.md"))
        }
    }

    @Test func savingAReadingPositionKeepsADamagedOne() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("note.md")
            let states = directory.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
            let saved = states.appendingPathComponent(SnapshotStore.documentKey(for: file) + ".json")
            try Data("{ damaged".utf8).write(to: saved)

            let store = DocumentStateStore(supportDirectory: directory)
            store.save(store.state(for: file), for: file)

            let kept = try String(contentsOf: saved.appendingPathExtension("bad"), encoding: .utf8)
            #expect(kept == "{ damaged")
        }
    }

    @Test func aDamagedFileNeverReplacesAnEarlierBackup() throws {
        try withDirectory { directory in
            let file = directory.appendingPathComponent("x.json")
            for text in ["first", "second"] {
                try Data(text.utf8).write(to: file)
                #expect(SavedFile.readOrMoveAside(file, decode: { try JSONDecoder().decode([Int].self, from: $0) }) == nil)
            }
            #expect(try backups(in: directory) == ["x.json.bad", "x.json.bad.1"])
        }
    }

    @Test func installingTheAgentHookNeverReplacesSettingsItCannotRead() throws {
        try withDirectory { directory in
            let settings = directory.appendingPathComponent("settings.json")
            let original = Data("{\"permissions\": {\"allow\": [\"Bash(ls:*)\"]}}".utf8)
            try original.write(to: settings)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: settings.path)

            #expect(throws: (any Error).self) {
                _ = try AgentIntegration.install(settingsURL: settings, executable: "/usr/local/bin/down")
            }

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
            #expect(try Data(contentsOf: settings) == original)
        }
    }
}
