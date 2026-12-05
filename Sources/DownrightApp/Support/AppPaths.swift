import Foundation

enum AppPaths {
    static let bundleIdentifier = "com.ezzy.downright"

    static var supportDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["DOWNRIGHT_SUPPORT_DIRECTORY"],
           !override.isEmpty
        {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Downright", isDirectory: true)
    }

    static var historyDirectory: URL {
        supportDirectory.appendingPathComponent("history", isDirectory: true)
    }

    static var stateDirectory: URL {
        supportDirectory.appendingPathComponent("state", isDirectory: true)
    }

    static var themesDirectory: URL {
        supportDirectory.appendingPathComponent("Themes", isDirectory: true)
    }

    static var preferencesFile: URL {
        supportDirectory.appendingPathComponent("preferences.json")
    }

    static var keybindingsFile: URL {
        supportDirectory.appendingPathComponent("keybindings.json")
    }

    static var sessionFile: URL {
        supportDirectory.appendingPathComponent("session.json")
    }

    enum Purpose: CaseIterable {
        case support, history, state, themes

        var directory: URL {
            switch self {
            case .support: return supportDirectory
            case .history: return historyDirectory
            case .state: return stateDirectory
            case .themes: return themesDirectory
            }
        }

        var featureDescription: String {
            switch self {
            case .support: return "your settings, keyboard shortcuts, or the last session"
            case .history: return "version history, so change review has nothing to compare against"
            case .state: return "reading positions, folds, or the recent files list"
            case .themes: return "imported themes"
            }
        }
    }

    struct PreparationFailure {
        var purpose: Purpose
        var error: Error
    }

    static func create(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @discardableResult
    static func ensure(_ directory: URL) -> URL {
        try? create(directory)
        return directory
    }

    static func prepareAll() -> [PreparationFailure] {
        Purpose.allCases.compactMap { purpose in
            do {
                try create(purpose.directory)
                return nil
            } catch {
                return PreparationFailure(purpose: purpose, error: error)
            }
        }
    }
}
