import AppKit
import MarkdownCore
import MarkdownRender

/// App-wide settings.  Everything here is a deliberate default, not an accident
/// — the ones that matter are called out in the spec and carry a note here.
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
        /// When true the light/dark theme pair follows the system appearance.
        var followsSystemAppearance: Bool = true
        /// Which of the pair to show while not following macOS.
        var usesDarkTheme: Bool = false
        /// Tracks the one-time repair for settings written before following
        /// macOS appearance became the stable default. Keeping the marker
        /// lets a user opt out again after the repair without losing that
        /// choice on every launch.
        private var appearancePreferenceVersion: Int = 1
        /// Quick Look is a separate sandboxed process. Its default follows
        /// macOS, with an explicit override for readers who want a fixed mode.
        var previewAppearance: PreviewAppearance = .system

        var typography: TypographyConfig = .default
        /// Text size is app-wide rather than per document (§7.1).
        var textSizeAdjustment: CGFloat = 0

        /// Defaults **off**: agents and code hate smart quotes (§6.4).
        var typographicSubstitution: Bool = false
        var showInvisibles: Bool = false
        /// Source-wrapped prose reads as one paragraph while source bytes stay intact.
        var reflowHardWrappedParagraphs: Bool = true
        /// Single newlines inside a paragraph render as line breaks (the
        /// CommonMark "breaks" option) instead of joining with a space.
        var preserveSoftLineBreaks: Bool = false
        /// Clicking or selecting inside a table leaves it rendered instead of
        /// swapping the block to its Markdown source. Editing in place still
        /// reveals the source. Defaults off so Live mode keeps its full
        /// in-place-editing behaviour.
        var keepTablesRendered: Bool = false
        var typewriterScrolling: Bool = false
        var focusMode: Bool = false

        /// Auto-collapse code blocks longer than this in Read mode (§5.1).
        var codeBlockCollapseThreshold: Int = 20
        /// The rendered document stays editable; Source is an explicit choice.
        var defaultMode: RenderMode = .live
        var restoreSession: Bool = true
        var lastDocumentCloseBehavior: LastDocumentCloseBehavior = .showStartWindow
        var language: AppLanguage = .system

        var externalEditor: ExternalEditor = .systemDefault
        var resolvePathTokens: Bool = true
        /// Extra directories to scan for siblings, relative to the document (§8.7).
        var siblingScanDirectories: [String] = ["docs", "plans", ".claude", "notes", "specs"]

        var historyMaximumDays: Int = 30
        var historyMaximumMegabytes: Int = 500
        var watchFiles: Bool = true

        var vimKeys: Bool = false
        /// Off by default: autosave writes the document to disk on every change
        /// and during idle, which can interfere with agents also writing the
        /// same file.  Turn it on only when working alone.
        var autosaveEnabled: Bool = false
        /// §14's recommendation: reveal markers at the primary caret only.
        var revealMarkersAtAllCursors: Bool = false
        /// Defaults **off**.  DESIGN.md's "Avoid" list names a permanent status
        /// bar outright, and the two things such a bar would report are already
        /// answered elsewhere: word count and read time live in the density
        /// gutter's hover summary, and an unsaved document is marked in the
        /// window's own close button.  It stays available for anyone who wants
        /// a live line-and-column readout while editing, which nothing else in
        /// the app provides.
        var showStatusBar: Bool = false
        var verticalTabs = VerticalTabsSettings()
        /// Beyond this size Read mode switches to windowed rendering (§15 Q4).
        var largeFileThresholdMegabytes: Int = 5

        /// How many times the app has been launched, counting this one.  The
        /// start window uses it to retire first-run affordances on a schedule
        /// rather than leaving them up forever.
        var launchCount: Int = 0
        /// Set the first time the tour is opened, from anywhere.
        var hasTakenTour: Bool = false
        /// Set once the first-run setup panel has been answered, either way.
        /// "Not Now" is an answer: the panel does not come back uninvited.
        var hasAnsweredSetup: Bool = false
        var starPrompt = StarPromptUsage()
        /// The version whose changes this person has been told about.  Empty
        /// through 1.0.30, which kept no record.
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

    /// How the settings file was read at launch.  "Missing" and "unreadable"
    /// are different events and must not share a code path: the first is the
    /// ordinary first run, the second is a file that still holds the user's
    /// settings and must never be quietly overwritten by defaults.
    enum Load: Equatable {
        case absent
        case loaded
        /// The file existed but could not be read or decoded.  The original
        /// was moved aside so the user can inspect or repair it; a nil
        /// backup means even that failed and the file is still in place.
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
            // Local bookkeeping and the tab list must not
            // redecorate every document.
            var previousSettings = oldValue
            previousSettings.starPrompt = values.starPrompt
            previousSettings.verticalTabs = values.verticalTabs
            previousSettings.lastSeenVersion = values.lastSeenVersion
            guard values != previousSettings else { return }
            NotificationCenter.default.post(name: Preferences.didChange, object: self)
        }
    }

    /// What happened when the settings file was read.
    let load: Load

    /// True when this launch found no settings file at all — the signal the
    /// app uses to decide whether to offer the welcome document.
    var isFirstRun: Bool { load == .absent }

    /// Set when the settings file existed but could not be decoded.  Installed
    /// by the app so the fault reaches the user; assigning it after the fact
    /// reports immediately, which it must, because loading happens inside the
    /// singleton's initialiser.
    var onLoadFault: ((Load) -> Void)? {
        didSet {
            if case .recovered = load { onLoadFault?(load) }
        }
    }

    /// Last settings write failure, if any.  Settings changes remain available
    /// in memory; callers can surface this without losing the new values.
    private(set) var lastPersistenceError: Error?

    /// Called on the *first* failed write of a run of failures, never again
    /// until a write succeeds.  Dragging a stepper on a full disk is one fault,
    /// not one fault per increment.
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
            // No usable settings: adopt whichever editor the user actually has,
            // since "System Default" for a .ts file is rarely what they want
            // (§8.4).
            values.externalEditor = ExternalEditor.bestAvailable
        }
        L10n.setPreferredLanguage(values.language)
        if load != .recovered(backup: nil) {
            publishPreviewAppearance(values)
        }
        SnapshotStore.shared.maximumAge = TimeInterval(values.historyMaximumDays) * 86_400
        SnapshotStore.shared.maximumBytes = values.historyMaximumMegabytes * 1024 * 1024
    }

    /// Reads the settings file, preserving a file that exists but cannot be
    /// read or decoded.  Returning the outcome rather than swallowing it is
    /// the whole point: silently reverting to defaults loses every setting
    /// the user has ever changed, and the next change writes that loss to
    /// disk.  Only a genuinely missing file counts as absent — any other
    /// read failure (permissions, a directory in its place, an I/O error)
    /// takes the same recovered path as a decode failure.
    static func read(contentsOf url: URL) -> (Values?, Load) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let cocoa = error as NSError
            let missing = cocoa.domain == NSCocoaErrorDomain
                && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(cocoa.code)
            guard !missing else { return (nil, .absent) }
            return (nil, .recovered(backup: moveAside(url)))
        }
        if let decoded = try? JSONDecoder().decode(Values.self, from: data) {
            return (decoded, .loaded)
        }
        return (nil, .recovered(backup: moveAside(url)))
    }

    /// Moves an unreadable settings file to `preferences.json.bad` (or the
    /// next free `bad.N` name, so an earlier backup is never destroyed) so
    /// the next write does not destroy it.  Returns where it went, or nil
    /// if even that failed, in which case this instance leaves the file alone.
    private static func moveAside(_ url: URL) -> URL? {
        let manager = FileManager.default
        var backup = url.appendingPathExtension("bad")
        var counter = 1
        while manager.fileExists(atPath: backup.path) {
            backup = url.appendingPathExtension("bad.\(counter)")
            counter += 1
        }
        do {
            try manager.moveItem(at: url, to: backup)
            return backup
        } catch {
            return nil
        }
    }

    /// Single mutation point, so persistence and the change notification can
    /// never be forgotten at a call site.
    func update(_ mutate: (inout Values) -> Void) {
        var copy = values
        mutate(&copy)
        values = copy
        SnapshotStore.shared.maximumAge = TimeInterval(copy.historyMaximumDays) * 86_400
        SnapshotStore.shared.maximumBytes = copy.historyMaximumMegabytes * 1024 * 1024
    }

    private func persist() {
        // Restored permissions alone do not make these in-memory defaults
        // safe to write. The next launch reads or backs up the original.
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
            // Edge-triggered: report the first failure of a run and stay quiet
            // until a write succeeds again.  A stepper drag on a full disk is
            // dozens of writes and must not be dozens of warnings.
            let isFirstOfRun = lastPersistenceError == nil
            lastPersistenceError = error
            if isFirstOfRun { onPersistenceFailure?(error) }
        }
    }

    // MARK: - Derived

    /// Typography with the app-wide text size adjustment folded in (§7.1).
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
    /// Theme choice and appearance mode are separate decisions. A palette
    /// selection must never silently stop the app following macOS.
    mutating func selectTheme(named name: String, for slot: ThemePreferenceSlot) {
        switch slot {
        case .light: themeName = name
        case .dark: darkThemeName = name
        }
        // With one theme fixed on screen, picking a theme means "show me that".
        if !followsSystemAppearance { usesDarkTheme = slot == .dark }
    }

    /// Starts or stops following macOS.  Stopping keeps what is on screen.
    mutating func setFollowsSystemAppearance(_ follows: Bool, showingDark: Bool) {
        if followsSystemAppearance, !follows { usesDarkTheme = showingDark }
        followsSystemAppearance = follows
    }

    /// Fixes the light or dark theme on screen.  Both chosen themes stay
    /// chosen, so switching back returns to the reader's own.
    ///
    /// A slot whose theme would show the opposite gets the default instead:
    /// earlier versions toggled by copying the dark theme over the light one,
    /// and the System theme shows whatever macOS does.
    mutating func showTheme(dark: Bool, isDarkTheme: (String) -> Bool?) {
        followsSystemAppearance = false
        usesDarkTheme = dark
        let defaults = Preferences.Values()
        if !dark, isDarkTheme(themeName) == true { themeName = defaults.themeName }
        if dark, isDarkTheme(darkThemeName) == false { darkThemeName = defaults.darkThemeName }
    }
}
