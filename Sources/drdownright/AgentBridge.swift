import Foundation

public enum AgentBridge {
    public static let toolMatcher = "Write|Edit|MultiEdit|NotebookEdit"

    /// Claude Code delivers hook input as JSON on stdin, with the tool's own
    /// arguments under `tool_input`.  The key differs per tool (`file_path` for
    /// the editing tools, `notebook_path` for notebooks) and some tools echo the
    /// resolved path back under `tool_response`, so this checks each known
    /// location rather than assuming one shape.
    ///
    /// Returns `nil` for malformed input by design.  A hook that throws blocks
    /// the agent's turn, and no markdown file is worth stalling a coding session
    /// over — the caller treats `nil` as "nothing to do" and exits 0.
    public static func hookPayloadPaths(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var found: [String] = []
        func collect(_ container: Any?) {
            guard let container = container as? [String: Any] else { return }
            for key in ["file_path", "filePath", "notebook_path", "notebookPath", "path"] {
                if let value = container[key] as? String, !value.isEmpty { found.append(value) }
            }
        }
        collect(root["tool_input"])
        collect(root["tool_response"])
        collect(root)

        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }

    /// The existence check is not defensive padding: `Edit` fires its hook after
    /// the write, but a tool that failed still emits a payload, and asking
    /// `open` to launch the app for a path that is not there produces a Finder
    /// error dialog in front of somebody who is not even looking at the app.
    public static func openableTargets(
        in paths: [String],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [String] {
        paths.compactMap { path -> String? in
            let expanded = (path as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard MarkdownCLI.isMarkdownPath(standardized), fileExists(standardized) else { return nil }
            return standardized
        }
    }

    public enum HookScope: String, CaseIterable, Sendable {
        case user
        case project

        public var relativePath: String {
            switch self {
            case .user: return ".claude/settings.json"
            case .project: return ".claude/settings.json"
            }
        }

        public func settingsURL(home: URL, workingDirectory: URL) -> URL {
            switch self {
            case .user: return home.appendingPathComponent(relativePath)
            case .project: return workingDirectory.appendingPathComponent(relativePath)
            }
        }
    }

    /// The executable is POSIX single-quoted (with the usual `'\''` escape)
    /// rather than double-quoted: a double-quoted string still expands `$`,
    /// backticks, and backslashes when the agent's hook runner shells out, so
    /// an unusual install path could smuggle command substitution into
    /// settings.json.
    public static func hookCommand(executable: String = "down") -> String {
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "\(quoted) notify"
    }

    private static func legacyHookCommands(executable: String) -> [String] {
        [executable + " notify", "\"\(executable)\" notify"]
    }

    private static func ownedHookCommands(executable: String) -> Set<String> {
        var commands = Set(legacyHookCommands(executable: executable))
        commands.insert(hookCommand(executable: executable))
        return commands
    }

    public static func hookEntry(executable: String = "down") -> [String: Any] {
        [
            "matcher": toolMatcher,
            "hooks": [["type": "command", "command": hookCommand(executable: executable)]],
        ]
    }

    public static func isHookInstalled(in settings: [String: Any], executable: String = "down") -> Bool {
        let commands = ownedHookCommands(executable: executable)
        let entries = (settings["hooks"] as? [String: Any])?["PostToolUse"] as? [[String: Any]] ?? []
        return entries.contains { entry in
            entry["matcher"] as? String == toolMatcher
                && (entry["hooks"] as? [[String: Any]] ?? [])
                    .compactMap { $0["command"] as? String }
                    .contains { commands.contains($0) }
        }
    }

    public static func installingHook(
        into settings: [String: Any],
        executable: String = "down"
    ) -> (settings: [String: Any], changed: Bool) {
        var settings = settings
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        var postToolUse = hooks["PostToolUse"] as? [[String: Any]] ?? []

        let canonical = hookCommand(executable: executable)
        let legacy = Set(legacyHookCommands(executable: executable))
        func commands(in entry: [String: Any]) -> [String] {
            (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }

        if postToolUse.contains(where: { entry in
            entry["matcher"] as? String == toolMatcher && commands(in: entry).contains(canonical)
        }) {
            return (settings, false)
        }

        var migrated = false
        postToolUse = postToolUse.map { entry in
            guard entry["matcher"] as? String == toolMatcher,
                  commands(in: entry).contains(where: legacy.contains)
            else { return entry }
            migrated = true
            var updated = entry
            updated["hooks"] = (entry["hooks"] as? [[String: Any]] ?? []).map { hook -> [String: Any] in
                guard let command = hook["command"] as? String, legacy.contains(command) else {
                    return hook
                }
                var replacement = hook
                replacement["command"] = canonical
                return replacement
            }
            return updated
        }
        if migrated {
            hooks["PostToolUse"] = postToolUse
            settings["hooks"] = hooks
            return (settings, true)
        }

        postToolUse.append(hookEntry(executable: executable))
        hooks["PostToolUse"] = postToolUse
        settings["hooks"] = hooks
        return (settings, true)
    }

    public static func removingHook(
        from settings: [String: Any],
        executable: String = "down"
    ) -> (settings: [String: Any], changed: Bool) {
        var settings = settings
        guard var hooks = settings["hooks"] as? [String: Any],
              let postToolUse = hooks["PostToolUse"] as? [[String: Any]]
        else { return (settings, false) }

        let commands = ownedHookCommands(executable: executable)
        var changed = false
        var remaining: [[String: Any]] = []
        for var entry in postToolUse {
            guard entry["matcher"] as? String == toolMatcher else {
                remaining.append(entry)
                continue
            }
            let hooks = entry["hooks"] as? [[String: Any]] ?? []
            let kept = hooks.filter { hook in
                guard let command = hook["command"] as? String else { return true }
                return !commands.contains(command)
            }
            if kept.count != hooks.count { changed = true }
            guard !kept.isEmpty else { continue }
            entry["hooks"] = kept
            remaining.append(entry)
        }
        guard changed else { return (settings, false) }

        if remaining.isEmpty { hooks.removeValue(forKey: "PostToolUse") } else { hooks["PostToolUse"] = remaining }
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        return (settings, true)
    }

    public static func encode(_ settings: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        data.append(0x0A)
        return data
    }

    public static func hookSnippet(executable: String = "down") -> String {
        let object: [String: Any] = ["hooks": ["PostToolUse": [hookEntry(executable: executable)]]]
        guard let data = try? encode(object), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text.trimmingCharacters(in: .newlines)
    }
}
