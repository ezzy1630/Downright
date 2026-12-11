import AppKit
import MarkdownCore
import MarkdownRender

enum LastDocumentCloseBehavior: String, Codable, CaseIterable {
    case showStartWindow, quit, doNothing

    var title: String {
        switch self {
        case .showStartWindow: return L10n.tr("Show start window")
        case .quit: return L10n.tr("Quit Downright")
        case .doNothing: return L10n.tr("Do nothing")
        }
    }
}

final class Preferences {
    static let shared = Preferences(fileURL: AppPaths.preferencesFile) { values in
        PreviewAppearanceStore.write(
            appearance: values.previewAppearance,
            lightThemeName: values.themeName,
            darkThemeName: values.darkThemeName,
            measureCharacters: values.typography.measureCharacters,
            language: values.language.rawValue
        )
    }

    private let fileURL: URL
    private let publishPreviewAppearance: (Values) -> Void

    struct Values: Codable, Equatable {
        var themeName: String = "Paper Light"
        var darkThemeName: String = "Warm Dark"
        var followsSystemAppearance: Bool = true
        var usesDarkTheme: Bool = false
        private var appearancePreferenceVersion: Int = 1
        var previewAppearance: PreviewAppearance = .system

        var typography: TypographyConfig = .default
        var textSizeAdjustment: CGFloat = 0

        var typographicSubstitution: Bool = false
        var showInvisibles: Bool = false
        var reflowHardWrappedParagraphs: Bool = true
        var preserveSoftLineBreaks: Bool = false
        var keepTablesRendered: Bool = false
        var typewriterScrolling: Bool = false
        var focusMode: Bool = false

        var codeBlockCollapseThreshold: Int = 20
        var defaultMode: RenderMode = .live
        var restoreSession: Bool = true
        var lastDocumentCloseBehavior: LastDocumentCloseBehavior = .showStartWindow
        var language: AppLanguage = .system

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
        var verticalTabs = VerticalTabsSettings()
        var largeFileThresholdMegabytes: Int = 5

        var launchCount: Int = 0
        var hasTakenTour: Bool = false
        var hasAnsweredSetup: Bool = false
        var starPrompt = StarPromptUsage()
        var lastSeenVersion: String = ""
        /// Where the bundle was when LaunchServices and `pluginkit` were last
        /// told about it.  Both record an absolute path, so a moved or renamed
        /// app silently loses its Quick Look extensions until it re-registers.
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
            usesDarkTheme = get(.usesDarkTheme, false)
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
            preserveSoftLineBreaks = get(.preserveSoftLineBreaks, false)
            keepTablesRendered = get(.keepTablesRendered, false)
            typewriterScrolling = get(.typewriterScrolling, false)
            focusMode = get(.focusMode, false)
            codeBlockCollapseThreshold = get(.codeBlockCollapseThreshold, 20)
            defaultMode = get(.defaultMode, RenderMode.live).normalizedForEditing
            restoreSession = get(.restoreSession, true)
            lastDocumentCloseBehavior = get(.lastDocumentCloseBehavior, .showStartWindow)
            language = get(.language, .system)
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
            verticalTabs = get(.verticalTabs, VerticalTabsSettings())
            largeFileThresholdMegabytes = get(.largeFileThresholdMegabytes, 5)
            launchCount = get(.launchCount, 0)
            hasTakenTour = get(.hasTakenTour, false)
            hasAnsweredSetup = get(.hasAnsweredSetup, false)
            starPrompt = get(.starPrompt, StarPromptUsage())
            lastSeenVersion = get(.lastSeenVersion, "")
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
            if values.language != oldValue.language {
                L10n.setPreferredLanguage(values.language, syncAppleLanguages: true)
            }
            persist()
            if values.verticalTabs != oldValue.verticalTabs {
                NotificationCenter.default.post(name: Preferences.verticalTabsDidChange, object: self)
            }
            var previousSettings = oldValue
            previousSettings.starPrompt = values.starPrompt
            previousSettings.verticalTabs = values.verticalTabs
            previousSettings.lastSeenVersion = values.lastSeenVersion
            guard values != previousSettings else { return }
            NotificationCenter.default.post(name: Preferences.didChange, object: self)
        }
    }

    let load: Load

    var isFirstRun: Bool { load == .absent }

    var onLoadFault: ((Load) -> Void)? {
        didSet {
            if case .recovered = load { onLoadFault?(load) }
        }
    }

    private(set) var lastPersistenceError: Error?

    var onPersistenceFailure: ((Error) -> Void)?

    static let didChange = Notification.Name("com.ezzy.downright.preferencesDidChange")
    static let verticalTabsDidChange = Notification.Name("com.ezzy.downright.verticalTabsDidChange")

    init(fileURL: URL, publishPreviewAppearance: @escaping (Values) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.publishPreviewAppearance = publishPreviewAppearance
        lastPersistenceError = nil
        let (loaded, load) = Preferences.read(contentsOf: fileURL)
        self.load = load
        if let loaded {
            values = loaded
        } else {
            values = Values()
            values.externalEditor = ExternalEditor.bestAvailable
        }
        L10n.setPreferredLanguage(values.language)
        if load != .recovered(backup: nil) {
            publishPreviewAppearance(values)
        }
        SnapshotStore.shared.maximumAge = TimeInterval(values.historyMaximumDays) * 86_400
        SnapshotStore.shared.maximumBytes = values.historyMaximumMegabytes * 1024 * 1024
    }

    static func read(contentsOf url: URL) -> (Values?, Load) {
        switch SavedFile.read(url, decode: { try JSONDecoder().decode(Values.self, from: $0) }) {
        case .missing: return (nil, .absent)
        case .loaded(let values): return (values, .loaded)
        case .unreadable: return (nil, .recovered(backup: FileManager.default.moveAside(url)))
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
        guard load != .recovered(backup: nil) else { return }
        AppPaths.ensure(fileURL.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(values)
            try data.write(to: fileURL, options: .atomic)
            publishPreviewAppearance(values)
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
        let isDark = values.followsSystemAppearance
            ? appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            : values.usesDarkTheme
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
        if !followsSystemAppearance { usesDarkTheme = slot == .dark }
    }

    mutating func setFollowsSystemAppearance(_ follows: Bool, showingDark: Bool) {
        if followsSystemAppearance, !follows { usesDarkTheme = showingDark }
        followsSystemAppearance = follows
    }

    mutating func showTheme(dark: Bool, isDarkTheme: (String) -> Bool?) {
        followsSystemAppearance = false
        usesDarkTheme = dark
        let defaults = Preferences.Values()
        if !dark, isDarkTheme(themeName) == true { themeName = defaults.themeName }
        if dark, isDarkTheme(darkThemeName) == false { darkThemeName = defaults.darkThemeName }
    }
}
