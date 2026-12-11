import AppKit

/// Chords are chosen so nothing shadows a macOS convention: ⌘0 is Actual Size,
/// ⌘⇧P is Page Setup, ⌘⇧V is Paste and Match Style, ⌃⌘F is Enter Full Screen,
/// and ⌘T / ⌘⇧T stay free for the tab chords users reach for reflexively.
enum KeybindingDefaults {
    static let table: [Command: [KeyBinding]] = [
        .sourceMode:          [KeyBinding("e", [.command, .shift])],
        .useSelectionForFind: [KeyBinding("e", .command)],
        .versionTimeline:     [KeyBinding("v", [.command, .option])],
        .commandPalette:      [KeyBinding("k", [.command, .shift])],
        .nextChange:          [KeyBinding("down", [.option, .shift])],
        .previousChange:      [KeyBinding("up", [.option, .shift])],
        .markChangesReviewed: [KeyBinding("r", [.command, .shift])],
        .find:                [KeyBinding("f", .command)],
        .findNext:            [KeyBinding("g", .command)],
        .findPrevious:        [KeyBinding("g", [.command, .shift])],
        .findInSiblings:      [KeyBinding("f", [.command, .shift])],
        .findReplace:         [KeyBinding("f", [.command, .option])],
        .promoteHeading:      [KeyBinding("[", .command)],
        .demoteHeading:       [KeyBinding("]", .command)],
        .headingToBody:       [KeyBinding("0", [.command, .option])],
        .headingLevel1:       [KeyBinding("1", [.command, .option])],
        .headingLevel2:       [KeyBinding("2", [.command, .option])],
        .headingLevel3:       [KeyBinding("3", [.command, .option])],
        .headingLevel4:       [KeyBinding("4", [.command, .option])],
        .headingLevel5:       [KeyBinding("5", [.command, .option])],
        .headingLevel6:       [KeyBinding("6", [.command, .option])],
        .moveBlockUp:         [KeyBinding("up", [.command, .option])],
        .moveBlockDown:       [KeyBinding("down", [.command, .option])],
        .splitView:           [KeyBinding("backslash", .command)],
        .copyAsMarkdown:      [KeyBinding("c", [.command, .option, .shift])],
        .copySection:         [KeyBinding("c", [.command, .option])],
        .printDocument:       [KeyBinding("p", .command)],
        .exportHTML:          [KeyBinding("e", [.command, .control])],
        .share:               [KeyBinding("s", [.command, .control])],

        .documentLens:        [KeyBinding("2", [.command, .option, .shift])],
        .taskPanel:           [KeyBinding("3", [.command, .option, .shift])],

        .zoomLevel1:          [KeyBinding("1", [.command, .control, .option])],
        .zoomLevel2:          [KeyBinding("2", [.command, .control, .option])],
        .zoomLevel3:          [KeyBinding("3", [.command, .control, .option])],
        .zoomLevel4:          [KeyBinding("4", [.command, .control, .option])],
        .zoomLevel5:          [KeyBinding("5", [.command, .control, .option])],
        .zoomIn:              [KeyBinding("=", [.command, .control, .option])],
        .zoomOut:             [KeyBinding("-", [.command, .control, .option])],
        .nextHeading:         [KeyBinding("n", [.command, .control, .option])],
        .previousHeading:     [KeyBinding("p", [.command, .control, .option])],
        .followLinkAtCaret:   [KeyBinding("return", .command)],
        .nextLink:            [KeyBinding("]", [.command, .option])],
        .previousLink:        [KeyBinding("[", [.command, .option])],

        .pageDown:            [KeyBinding("space", .option)],
        .pageUp:              [KeyBinding("space", [.option, .shift])],
        .scrollDown:          [KeyBinding("down", [.control, .option])],
        .scrollUp:            [KeyBinding("up", [.control, .option])],
        .documentStart:       [KeyBinding("up", .command)],
        .documentEnd:         [KeyBinding("down", .command)],

        .newDocument:         [KeyBinding("n", .command)],
        .open:                [KeyBinding("o", .command)],
        .save:                [KeyBinding("s", .command)],
        .saveAs:              [KeyBinding("s", [.command, .shift])],
        .close:               [KeyBinding("w", .command)],
        .quickLook:           [KeyBinding("y", .command)],
        .toggleBold:          [KeyBinding("b", .command)],
        .toggleItalic:        [KeyBinding("i", .command)],
        .insertLink:          [KeyBinding("k", [.command, .option])],
        .toggleTaskAtCaret:   [KeyBinding("l", .command)],
        .indentList:          [KeyBinding("tab")],
        .outdentList:         [KeyBinding("tab", .shift)],
        // ⌘⇧= reports "+" on a US layout, so the second chord needs ⇧ to match.
        .increaseTextSize:    [KeyBinding("=", .command), KeyBinding("+", [.command, .shift])],
        .decreaseTextSize:    [KeyBinding("-", .command)],
        .resetTextSize:       [KeyBinding("0", .command)],
        .preferences:         [KeyBinding(",", .command)],
        .goBack:              [KeyBinding("[", [.command, .control])],
        .goForward:           [KeyBinding("]", [.command, .control])],
        .exportPDF:           [KeyBinding("p", [.command, .option])],
        .compareFiles:        [KeyBinding("d", [.command, .shift])],
        .tidyDocument:        [KeyBinding("t", [.command, .control])],
        .focusMode:           [KeyBinding("return", [.command, .shift])],
        .goToLine:            [KeyBinding("j", .command)],
    ]

}

enum KeybindingLoad {
    case absent
    case loaded(vimKeysEnabled: Bool, overrides: [Command: [KeyBinding]])
    case unreadable(Error)

    struct Stored: Codable {
        var vimKeysEnabled: Bool
        var overrides: [String: [KeyBinding]]
    }

    static func read(contentsOf url: URL) -> KeybindingLoad {
        switch SavedFile.read(url, decode: { $0 }) {
        case .missing: return .absent
        case .unreadable(let error): return .unreadable(error)
        case .loaded(let data): return decode(data)
        }
    }

    static func decode(_ data: Data) -> KeybindingLoad {
        do {
            let stored = try JSONDecoder().decode(Stored.self, from: data)
            var overrides: [Command: [KeyBinding]] = [:]
            for (name, bindings) in stored.overrides {
                guard let command = Command(rawValue: name) else { continue }
                overrides[command] = bindings
            }
            return .loaded(vimKeysEnabled: stored.vimKeysEnabled, overrides: overrides)
        } catch {
            return .unreadable(error)
        }
    }
}

final class KeybindingStore {
    static let shared = KeybindingStore()

    private(set) var bindings: [Command: [KeyBinding]] = [:]
    private var lookup: [CommandScope: [KeyBinding: Command]] = [:]
    private var overrides: [Command: [KeyBinding]] = [:]

    private(set) var loadFailure: Error?
    private(set) var lastPersistenceError: Error?

    var onLoadFailure: ((Error) -> Void)? {
        didSet {
            if let loadFailure { onLoadFailure?(loadFailure) }
        }
    }

    var vimKeysEnabled: Bool = false {
        didSet { guard vimKeysEnabled != oldValue else { return }; rebuild(); persist() }
    }

    private var isLoading = false

    private init() {
        isLoading = true
        load()
        isLoading = false
        rebuild()
    }

    func bindings(for command: Command) -> [KeyBinding] {
        bindings[command] ?? []
    }

    func primaryBinding(for command: Command) -> KeyBinding? {
        bindings[command]?.first
    }

    func command(for event: NSEvent, scope: CommandScope) -> Command? {
        guard let key = KeyBinding.key(for: event) else { return nil }
        let binding = KeyBinding(key, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        return lookup[scope]?[binding]
    }

    func setBinding(_ binding: KeyBinding?, for command: Command) {
        if let binding {
            overrides[command] = [binding]
        } else {
            overrides[command] = []
        }
        rebuild()
        loadFailure = nil
        persist()
    }

    func resetToDefaults() {
        overrides.removeAll()
        rebuild()
        loadFailure = nil
        persist()
    }

    func isOverridden(_ command: Command) -> Bool { overrides[command] != nil }

    func conflicts(for binding: KeyBinding, excluding command: Command) -> [Command] {
        Command.allCases.filter { other in
            other != command
                && !other.scopes.isDisjoint(with: command.scopes)
                && bindings(for: other).contains(binding)
        }
    }

    private func rebuild() {
        var resolved = KeybindingDefaults.table
        for (command, override) in overrides {
            resolved[command] = override
        }
        bindings = resolved

        var built: [CommandScope: [KeyBinding: Command]] = [:]
        for scope in CommandScope.allCases { built[scope] = [:] }
        for command in Command.allCases {
            for binding in resolved[command] ?? [] {
                for scope in command.scopes where built[scope]?[binding] == nil {
                    built[scope]?[binding] = command
                }
            }
        }
        lookup = built
    }

    private func load() {
        switch KeybindingLoad.read(contentsOf: AppPaths.keybindingsFile) {
        case .absent:
            return
        case .loaded(let vim, let stored):
            overrides = stored
            vimKeysEnabled = vim
        case .unreadable(let error):
            loadFailure = error
            onLoadFailure?(error)
        }
    }

    private func persist() {
        guard !isLoading, loadFailure == nil else { return }
        AppPaths.ensure(AppPaths.supportDirectory)
        let stored = KeybindingLoad.Stored(
            vimKeysEnabled: vimKeysEnabled,
            overrides: overrides.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(stored).write(to: AppPaths.keybindingsFile, options: .atomic)
            lastPersistenceError = nil
        } catch {
            lastPersistenceError = error
        }
    }
}
