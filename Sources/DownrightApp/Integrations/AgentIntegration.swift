import Foundation
import drdownright

@available(macOS 14.0, *)
public enum AgentIntegration {
    public static var settingsURL: URL {
        AgentBridge.HookScope.user.settingsURL(
            home: URL(fileURLWithPath: NSHomeDirectory()),
            workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        )
    }

    /// A hook does not inherit an interactive shell's `PATH`, so an unqualified
    /// `down` can resolve when the user tests it in Terminal and then silently
    /// fail inside the agent.  Only an absolute path is trustworthy here.
    public static var executablePath: String? {
        ["/usr/local/bin/down", "/opt/homebrew/bin/down"]
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    public static var isInstalled: Bool {
        isInstalled(settingsURL: settingsURL, executable: executablePath)
    }

    static func isInstalled(settingsURL: URL, executable: String?) -> Bool {
        guard let executable else { return false }
        guard let settings = try? loadSettings(at: settingsURL) else { return false }
        return AgentBridge.isHookInstalled(in: settings, executable: executable)
    }

    public enum Failure: LocalizedError, Equatable {
        case commandLineToolMissing
        case cannotWrite(String)

        public var errorDescription: String? {
            switch self {
            case .commandLineToolMissing:
                return "Install the down command line tool first — the hook runs it."
            case .cannotWrite(let reason):
                return reason
            }
        }
    }

    @discardableResult
    public static func install() throws -> Bool {
        try install(settingsURL: settingsURL, executable: executablePath)
    }

    @discardableResult
    static func install(settingsURL: URL, executable: String?) throws -> Bool {
        guard let executable else { throw Failure.commandLineToolMissing }
        let result = AgentBridge.installingHook(into: try loadSettings(at: settingsURL), executable: executable)
        guard result.changed else { return false }
        try write(result.settings, to: settingsURL)
        return true
    }

    @discardableResult
    public static func uninstall() throws -> Bool {
        try uninstall(settingsURL: settingsURL, executable: executablePath)
    }

    @discardableResult
    static func uninstall(settingsURL: URL, executable: String?) throws -> Bool {
        guard let executable else { return false }
        let result = AgentBridge.removingHook(from: try loadSettings(at: settingsURL), executable: executable)
        guard result.changed else { return false }
        try write(result.settings, to: settingsURL)
        return true
    }

    private static func loadSettings(at url: URL) throws -> [String: Any] {
        do {
            return try MarkdownCLI.loadSettings(at: url)
        } catch {
            throw Failure.cannotWrite("\(error.localizedDescription). Fix or move it, then try again.")
        }
    }

    private static func write(_ settings: [String: Any], to url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try AgentBridge.encode(settings).write(to: url, options: .atomic)
        } catch {
            throw Failure.cannotWrite(error.localizedDescription)
        }
    }
}
