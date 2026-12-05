import AppKit
import MarkdownCore
import MarkdownRender

enum LastDocumentCloseBehavior: String, Codable, CaseIterable {
    case showStartWindow, quit, doNothing

    var title: String {
        switch self {
        case .showStartWindow: return "Show start window"
        case .quit: return "Quit Downright"
        case .doNothing: return "Do nothing"
        }
    }
}

final class Preferences {
    static let shared = Preferences()

    struct Values: Codable, Equatable {
        var themeName: String = "Paper Light"
        var darkThemeName: String = "Warm Dark"
        var followsSystemAppearance: Bool = true
        private var appearancePreferenceVersion: Int = 1
        var previewAppearance: PreviewAppearance = .system

        var typography: TypographyConfig = .default
        var textSizeAdjustment: CGFloat = 0

        var typographicSubstitution: Bool = false
        var showInvisibles: Bool = false
        var reflowHardWrappedParagraphs: Bool = true
        var typewriterScrolling: Bool = false
        var focusMode: Bool = false

        var codeBlockCollapseThreshold: Int = 20
        var defaultMode: RenderMode = .live
        var restoreSession: Bool = true
        var lastDocumentCloseBehavior: LastDocumentCloseBehavior = .showStartWindow

        var externalEditor: ExternalEditor = .systemDefault
        var resolvePathTokens: Bool = true
        var siblingScanDirectories: [String] = ["docs", "plans", ".claude", "notes", "specs"]

        var historyMaximumDays: Int = 30
        var historyMaximumMegabytes: Int = 500
        var watchFiles: Bool = true

        var vimKeys: Bool = false
        var autosaveEnabled: Bool = false
        var revealMarkersAtAllCursors: Bool = false
        var showStatusBar: Bool = false
        var largeFileThresholdMegabytes: Int = 5

        var launchCount: Int = 0
        var hasTakenTour: Bool = false
        var hasAnsweredSetup: Bool = false
        var starPrompt = StarPromptUsage()
        var lastRegisteredBundlePath: String = ""

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func get<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
                (try? c.decodeIfPresent(T.self, forKey: key)) .flatMap { $0 } ?? fallback
            }
            themeName = get(.themeName, "Paper Light")
            darkThemeName = get(.darkThemeName, "Warm Dark")
            followsSystemAppearance = get(.followsSystemAppearance, true)
            appearancePreferenceVersion = get(.appearancePreferenceVersion, 0)
            if appearancePreferenceVersion < 1 {
                followsSystemAppearance = true
                appearancePreferenceVersion = 1
            }
            previewAppearance = get(.previewAppearance, .system)
            typography = get(.typography, TypographyConfig.default)
            textSizeAdjustment = get(.textSizeAdjustment, 0)
            typographicSubstitution = get(.typographicSubstitution, false)
            showInvisibles = get(.showInvisibles, false)
            reflowHardWrappedParagraphs = get(.reflowHardWrappedParagraphs, true)
            typewriterScrolling = get(.typewriterScrolling, false)
            focusMode = get(.focusMode, false)
            codeBlockCollapseThreshold = get(.codeBlockCollapseThreshold, 20)
            defaultMode = get(.defaultMode, RenderMode.live).normalizedForEditing
            restoreSession = get(.restoreSession, true)
            lastDocumentCloseBehavior = get(.lastDocumentCloseBehavior, .showStartWindow)
            externalEditor = get(.externalEditor, ExternalEditor.systemDefault)
            resolvePathTokens = get(.resolvePathTokens, true)
            siblingScanDirectories = get(.siblingScanDirectories, ["docs", "plans", ".claude", "notes", "specs"])
            historyMaximumDays = get(.historyMaximumDays, 30)
            historyMaximumMegabytes = get(.historyMaximumMegabytes, 500)
            watchFiles = get(.watchFiles, true)
            vimKeys = get(.vimKeys, false)
            autosaveEnabled = get(.autosaveEnabled, false)
            revealMarkersAtAllCursors = get(.revealMarkersAtAllCursors, false)
            showStatusBar = get(.showStatusBar, false)
            largeFileThresholdMegabytes = get(.largeFileThresholdMegabytes, 5)
            launchCount = get(.launchCount, 0)
            hasTakenTour = get(.hasTakenTour, false)
            hasAnsweredSetup = get(.hasAnsweredSetup, false)
            starPrompt = get(.starPrompt, StarPromptUsage())
            lastRegisteredBundlePath = get(.lastRegisteredBundlePath, "")
        }
    }

    enum Load: Equatable {
        case absent
        case loaded
        case recovered(backup: URL?)
    }

    private(set) var values: Values {
        didSet {
            guard values != oldValue else { return }
            persist()
            var previousSettings = oldValue
            previousSettings.starPrompt = values.starPrompt
            guard values != previousSettings else { return }
            NotificationCenter.default.post(name: Preferences.didChange, object: self)
        }
    }

    private(set) var load: Load = .absent

    var isFirstRun: Bool { load == .absent }

    var onLoadFault: ((Load) -> Void)? {
        didSet {
            if case .recovered = load { onLoadFault?(load) }
        }
    }

    private(set) var lastPersistenceError: Error?

    var onPersistenceFailure: ((Error) -> Void)?

    static let didChange = Notification.Name("com.ezzy.downright.preferencesDidChange")

    private init() {
        lastPersistenceError = nil
        let (loaded, load) = Preferences.read(contentsOf: AppPaths.preferencesFile)
        self.load = load
        if let loaded {
            values = loaded
        } else {
            values = Values()
            values.externalEditor = ExternalEditor.bestAvailable
        }
        PreviewAppearanceStore.write(
            appearance: values.previewAppearance,
            lightThemeName: values.themeName,
            darkThemeName: values.darkThemeName,
            measureCharacters: values.typography.measureCharacters
        )
        SnapshotStore.shared.maximumAge = TimeInterval(values.historyMaximumDays) * 86_400
        SnapshotStore.shared.maximumBytes = values.historyMaximumMegabytes * 1024 * 1024
    }

    private static func read(contentsOf url: URL) -> (Values?, Load) {
        guard let data = try? Data(contentsOf: url) else { return (nil, .absent) }
        if let decoded = try? JSONDecoder().decode(Values.self, from: data) {
            return (decoded, .loaded)
        }
        return (nil, .recovered(backup: moveAside(url)))
    }

    private static func moveAside(_ url: URL) -> URL? {
        let backup = url.appendingPathExtension("bad")
        let manager = FileManager.default
        try? manager.removeItem(at: backup)
        do {
            try manager.moveItem(at: url, to: backup)
            return backup
        } catch {
            return nil
        }
    }

    func update(_ mutate: (inout Values) -> Void) {
        var copy = values
        mutate(&copy)
        values = copy
        SnapshotStore.shared.maximumAge = TimeInterval(copy.historyMaximumDays) * 86_400
        SnapshotStore.shared.maximumBytes = copy.historyMaximumMegabytes * 1024 * 1024
    }

    private func persist() {
        AppPaths.ensure(AppPaths.supportDirectory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(values)
            try data.write(to: AppPaths.preferencesFile, options: .atomic)
            PreviewAppearanceStore.write(
                appearance: values.previewAppearance,
                lightThemeName: values.themeName,
                darkThemeName: values.darkThemeName,
                measureCharacters: values.typography.measureCharacters
            )
            lastPersistenceError = nil
        } catch {
            let isFirstOfRun = lastPersistenceError == nil
            lastPersistenceError = error
            if isFirstOfRun { onPersistenceFailure?(error) }
        }
    }


    var effectiveTypography: TypographyConfig {
        var typography = values.typography
        typography.bodySize = max(10, min(28, typography.bodySize + values.textSizeAdjustment))
        return typography
    }

    var largeFileThresholdBytes: Int { values.largeFileThresholdMegabytes * 1024 * 1024 }

    func themeName(for appearance: NSAppearance) -> String {
        guard values.followsSystemAppearance else { return values.themeName }
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark ? values.darkThemeName : values.themeName
    }
}

enum ThemePreferenceSlot: Equatable {
    case light
    case dark
}

extension Preferences.Values {
    mutating func selectTheme(named name: String, for slot: ThemePreferenceSlot) {
        switch slot {
        case .light: themeName = name
        case .dark: darkThemeName = name
        }
    }
}
