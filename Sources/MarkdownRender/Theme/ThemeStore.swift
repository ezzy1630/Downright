import AppKit
import Foundation

/// Themes: the six bundled ones, plus anything the user drops in
/// `~/Library/Application Support/Downright/Themes`, hot-reloading while it is
/// being edited (§11.2).
///
/// Mutation is main-thread confined — the directory watcher hops to main before
/// touching state, and observers are always called there.  The decoration
/// engine should snapshot a `StyleSheet` on main and pass *that* to background
/// work rather than reading the store off-thread.
public final class ThemeStore {
    public static let shared = ThemeStore()

    /// Bundled first, then user-only themes; both alphabetical.  A user theme
    /// whose `name` matches a bundled one replaces it in place, which is how
    /// "edit a copy of Paper Light" works without a second entry appearing.
    public private(set) var themes: [Theme] = []

    /// Monotonic token bumped on every theme change; fragment caches compare
    /// against it (§11.2, `FragmentPayload.cachedThemeToken`).
    public private(set) var revision: Int = 1

    public var current: Theme {
        themes.first { $0.name == selectedName } ?? themes.first ?? .fallback
    }

    private var bundledThemes: [Theme] = []
    private var userThemes: [Theme] = []
    private var selectedName: String
    private var observers: [ObjectIdentifier: (Theme) -> Void] = [:]
    private var watcher: DirectoryWatcher?

    private static let selectionDefaultsKey = "downright.theme.selected"

    private let defaults: UserDefaults

    /// `defaults` exists so a test (or an alternate host) can isolate theme
    /// selection from the user's real preferences; the default keeps the
    /// long-standing standard-defaults behaviour.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedName = defaults.string(forKey: ThemeStore.selectionDefaultsKey) ?? "Paper Light"
        bundledThemes = ThemeStore.loadBundledThemes()
        rebuild()
        reloadUserThemes()
    }

    // MARK: - Selection

    public func select(named name: String) {
        guard themes.contains(where: { $0.name == name }), name != selectedName else { return }
        selectedName = name
        defaults.set(name, forKey: ThemeStore.selectionDefaultsKey)
        bumpAndNotify()
    }

    // MARK: - Loading

    /// User themes live in ~/Library/Application Support/Downright/Themes.
    public func reloadUserThemes() {
        guard let directory = ThemeStore.userThemesDirectory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        userThemes = ThemeStore.loadThemes(in: directory)
        startWatching(directory)
        rebuild()
        bumpAndNotify()
    }

    private func rebuild() {
        var overrides: [String: Theme] = [:]
        for theme in userThemes { overrides[theme.name] = theme }
        let bundledNames = Set(bundledThemes.map(\.name))
        let bundled = bundledThemes
            .map { overrides[$0.name] ?? $0 }
            .sorted { $0.name < $1.name }
        let userOnly = userThemes
            .filter { !bundledNames.contains($0.name) }
            .sorted { $0.name < $1.name }
        themes = bundled + userOnly
    }

    /// SwiftPM's generated `Bundle.module` looks for the resource bundle beside
    /// `Bundle.main.bundleURL` and then falls back to an absolute path inside
    /// the build directory.  Neither is right once the code ships: a macOS
    /// bundle keeps resources in `Contents/Resources`, so `Bundle.module`
    /// resolves only via the build-directory fallback — which exists on the
    /// machine that compiled it and nowhere else.  Inside the sandboxed Quick
    /// Look extension it is unreachable even there, and the fallback traps.
    ///
    /// So resolve the bundle against the layouts we actually ship before
    /// deferring to `Bundle.module` for `swift run` and `swift test`.
    private static let resourceBundle: Bundle = {
        let name = "Downright_MarkdownRender.bundle"
        let token = Bundle(for: BundleToken.self)
        let roots = [
            Bundle.main.resourceURL,       // Downright.app, DownrightQL.appex
            token.resourceURL,
            token.bundleURL.deletingLastPathComponent(),
            Bundle.main.bundleURL,
        ]
        for root in roots.compactMap({ $0 }) {
            if let bundle = Bundle(url: root.appendingPathComponent(name)) {
                return bundle
            }
        }
        return .module
    }()

    static func loadBundledThemes() -> [Theme] {
        guard let urls = resourceBundle.urls(forResourcesWithExtension: "json", subdirectory: "Themes") else {
            return []
        }
        return decode(urls)
    }

    private static func loadThemes(in directory: URL) -> [Theme] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return decode(contents.filter { $0.pathExtension.lowercased() == "json" })
    }

    /// A theme is a palette, not a data set. Bound every read so a runaway
    /// file in the hot-reloaded user folder cannot turn each reload event —
    /// one per editor save burst in that directory — into an unbounded
    /// allocation on the watch queue.
    private static let maximumThemeFileBytes = 8 * 1024 * 1024

    /// A theme that fails to decode is skipped rather than surfaced: with hot
    /// reload the file is very often half-written, and the next event brings
    /// the good version a moment later.
    private static func decode(_ urls: [URL]) -> [Theme] {
        let decoder = JSONDecoder()
        return urls
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]
                )
                // unreadable-ok: half-written themes are skipped; see above.
                guard values?.isRegularFile == true,
                      let size = values?.fileSize,
                      size > 0, size <= maximumThemeFileBytes,
                      let data = try? Data(contentsOf: url)
                else { return nil }
                return try? decoder.decode(Theme.self, from: data)
            }
    }

    /// Honors `DOWNRIGHT_SUPPORT_DIRECTORY` exactly like the app's `AppPaths`,
    /// so isolated launches and the test gate never read or write the user's
    /// real themes (a running Downright hot-reloads that folder).
    public static var userThemesDirectory: URL? {
        if let override = ProcessInfo.processInfo.environment["DOWNRIGHT_SUPPORT_DIRECTORY"],
           !override.isEmpty
        {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
                .appendingPathComponent("Themes", isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Downright/Themes", isDirectory: true)
    }

    // MARK: - Hot reload (§11.2)

    private func startWatching(_ directory: URL) {
        // A watcher whose failed start left it with no live source must
        // not block a fresh attempt on the next reload: holding on to the
        // dead instance is what made one failed restart permanent.
        if let watcher, watcher.isRunning { return }
        self.watcher = DirectoryWatcher(url: directory) { [weak self] in
            guard let self, let directory = ThemeStore.userThemesDirectory else { return }
            self.userThemes = ThemeStore.loadThemes(in: directory)
            self.rebuild()
            self.bumpAndNotify()
        }
    }

    /// Hot-reload: fires whenever the selected theme's file changes on disk (§11.2).
    public func observe(_ handler: @escaping (Theme) -> Void) -> ThemeObservation {
        let observation = ThemeObservation(store: self)
        observers[ObjectIdentifier(observation)] = handler
        return observation
    }

    func removeObserver(_ observation: ThemeObservation) {
        observers.removeValue(forKey: ObjectIdentifier(observation))
    }

    private func bumpAndNotify() {
        revision &+= 1
        let theme = current
        for handler in observers.values { handler(theme) }
    }

    // MARK: - Import / export

    /// Imports a VS Code / Shiki theme and installs it as a user theme, so code
    /// blocks and mermaid diagrams end up sharing one palette (§11.2).
    @discardableResult
    public func importVSCodeTheme(at url: URL) throws -> Theme {
        // unreadable-ok: thrown to the caller.
        guard let data = try? Data(contentsOf: url) else { throw ThemeStoreError.unreadable(url) }
        let theme = try VSCodeThemeImporter.theme(from: data, fallbackName: url.deletingPathExtension().lastPathComponent)
        guard let directory = ThemeStore.userThemesDirectory else {
            throw ThemeStoreError.userThemesUnavailable
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try export(theme, to: directory.appendingPathComponent(ThemeStore.slug(theme.name) + ".json"))
        reloadUserThemes()
        return theme
    }

    public func export(_ theme: Theme, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(theme).write(to: url, options: .atomic)
    }

    static func slug(_ name: String) -> String {
        let allowed = name.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        let collapsed = String(allowed).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return collapsed.isEmpty ? "theme" : collapsed
    }

}

extension Theme {
    /// The theme to draw with when nothing else is available — a broken install
    /// rather than a supported state, but the app must still render something
    /// legible.  Built entirely from system colours so it is correct in both
    /// appearances without a file behind it.
    public static let fallback = Theme(
        name: "System",
        appearance: .auto,
        palette: ThemePalette(
            background: ThemeColor("system:textBackground"), surface: ThemeColor("system:controlBackground"),
            text: ThemeColor("system:label"), textSecondary: ThemeColor("system:secondaryLabel"),
            textFaint: ThemeColor("system:tertiaryLabel"), heading: ThemeColor("system:label"),
            marker: ThemeColor("system:quaternaryLabel"), accent: ThemeColor("system:accent"),
            link: ThemeColor("system:link"), rule: ThemeColor("system:separator"),
            selection: ThemeColor("system:selectedTextBackground"),
            codeBackground: ThemeColor("system:controlBackground"),
            inlineCodeBackground: ThemeColor("system:controlBackground"),
            codeRule: ThemeColor("system:separator"),
            railTick: ThemeColor("system:tertiaryLabel"), railTickCurrent: ThemeColor("system:label"),
            quoteRule: ThemeColor("system:quaternaryLabel"), changeAdded: ThemeColor("system:systemGreen"),
            changeRemoved: ThemeColor("system:systemRed"), changeModified: ThemeColor("system:systemBlue"),
            pathMissing: ThemeColor("system:systemRed"), searchHit: ThemeColor("system:systemBlue"),
            searchHitCurrent: ThemeColor("system:systemBlue"), calloutNote: ThemeColor("system:systemBlue"),
            calloutWarning: ThemeColor("system:systemOrange"), calloutSuccess: ThemeColor("system:systemGreen"),
            calloutDanger: ThemeColor("system:systemRed"),
            calloutImportant: ThemeColor("system:systemPurple")
        ),
        code: CodeTheme(
            keyword: ThemeColor("system:systemPink"), string: ThemeColor("system:systemRed"),
            number: ThemeColor("system:systemBlue"), comment: ThemeColor("system:systemGreen"),
            type: ThemeColor("system:systemTeal"), function: ThemeColor("system:systemBlue"),
            variable: ThemeColor("system:label"), constant: ThemeColor("system:systemPurple"),
            operator: ThemeColor("system:secondaryLabel"), punctuation: ThemeColor("system:tertiaryLabel"),
            attribute: ThemeColor("system:systemBlue"), diffAdded: ThemeColor("system:systemGreen"),
            diffRemoved: ThemeColor("system:systemRed"), diffHeader: ThemeColor("system:secondaryLabel")
        ),
        typography: .default
    )
}

public final class ThemeObservation {
    private weak var store: ThemeStore?

    fileprivate init(store: ThemeStore) { self.store = store }

    /// Dropping the token cancels the observation, so a caller that forgets to
    /// retain it leaks nothing.
    deinit { cancel() }

    public func cancel() {
        store?.removeObserver(self)
        store = nil
    }
}

public enum ThemeStoreError: LocalizedError, Equatable {
    case unreadable(URL)
    case notAVSCodeTheme
    case userThemesUnavailable

    public var errorDescription: String? {
        switch self {
        case .unreadable(let url): return "Could not read \(url.lastPathComponent)."
        case .notAVSCodeTheme: return "That file is not a VS Code colour theme."
        case .userThemesUnavailable: return "The Downright themes folder is unavailable."
        }
    }
}

// MARK: - Directory watching

/// A coarse vnode watch on the user themes directory.  Coarse on purpose: the
/// reload re-reads every file anyway, so per-file watches would cost descriptors
/// for no benefit, and an editor that saves by rename would defeat them.
final class DirectoryWatcher {
    private let url: URL
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "com.downright.theme-watch")
    /// Watch state is touched from three threads: `start()` runs on the
    /// constructing thread, source events and restarts run on `queue`, and
    /// `deinit` can land anywhere. Lock-guarded rather than queue-confined —
    /// `queue.sync` from `deinit` could deadlock if the last release ever
    /// happened inside a queue block.
    private let stateLock = NSLock()
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: CInt = -1
    private var pending: DispatchWorkItem?
    /// Delay before the next retry after a failed `start()`, doubled on
    /// each failure up to a cap and reset by the first success.
    private var retryDelay: TimeInterval = 0.5

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        if !start() { scheduleStartRetry() }
    }

    deinit { stop() }

    /// Whether a live dispatch source is currently watching.  Exposed so
    /// `ThemeStore` can tell a merely-idle watcher from a dead one.
    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return source != nil
    }

    @discardableResult
    private func start() -> Bool {
        stateLock.lock()
        if source != nil {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        let opened = open(url.path, O_EVTONLY)
        guard opened >= 0 else {
            // Clear watcher state so a later restart retries from nothing
            // instead of trusting a source/descriptor pairing that never
            // existed — and so `isRunning` honestly reports the failure.
            stateLock.lock()
            source = nil
            descriptor = -1
            stateLock.unlock()
            return false
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: opened,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // A rename or delete invalidates the descriptor: an editor that
            // saves atomically replaces the directory entry, and the watch has
            // to follow the new one or it goes quiet forever.
            if source.data.contains(.rename) || source.data.contains(.delete) {
                self.restart()
            }
            self.scheduleReload()
        }
        source.setCancelHandler { [opened] in close(opened) }
        stateLock.lock()
        if self.source != nil {
            // A racing start won; cancel ours rather than overwriting
            // (and leaking) its live source.
            stateLock.unlock()
            source.cancel()
            return true
        }
        descriptor = opened
        self.source = source
        retryDelay = 0.5
        source.resume()
        stateLock.unlock()
        return true
    }

    private func restart() {
        stop()
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.reattach()
        }
    }

    /// Schedules another start attempt after a failure — the directory may
    /// only be momentarily gone while an editor replaces it.  Retries back
    /// off to a 10-second cadence and stop with the watcher (`weak self`).
    private func scheduleStartRetry() {
        stateLock.lock()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 10)
        stateLock.unlock()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reattach()
        }
    }

    private func reattach() {
        if start() {
            scheduleReload()
        } else {
            scheduleStartRetry()
        }
    }

    private func stop() {
        stateLock.lock()
        let source = self.source
        self.source = nil
        descriptor = -1
        // Cancelling inside the lock keeps stop atomic against a racing
        // start(): the cancel handler closes exactly the descriptor that was
        // current when the decision to stop was made.
        source?.cancel()
        stateLock.unlock()
    }

    /// One save produces a burst of events; coalescing keeps the reload — and
    /// therefore the full redecorate it triggers — to one per burst.
    private func scheduleReload() {
        stateLock.lock()
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
}

/// Anchors `Bundle(for:)` to whichever bundle this module was loaded from.
private final class BundleToken {}
