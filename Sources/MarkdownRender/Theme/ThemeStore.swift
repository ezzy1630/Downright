import AppKit
import Foundation

public final class ThemeStore {
    public static let shared = ThemeStore()

    public private(set) var themes: [Theme] = []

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

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedName = defaults.string(forKey: ThemeStore.selectionDefaultsKey) ?? "Paper Light"
        bundledThemes = ThemeStore.loadBundledThemes()
        rebuild()
        reloadUserThemes()
    }

    public func select(named name: String) {
        guard themes.contains(where: { $0.name == name }), name != selectedName else { return }
        selectedName = name
        defaults.set(name, forKey: ThemeStore.selectionDefaultsKey)
        bumpAndNotify()
    }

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
            Bundle.main.resourceURL,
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

    private static let maximumThemeFileBytes = 8 * 1024 * 1024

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

    private func startWatching(_ directory: URL) {
        if let watcher, watcher.isRunning { return }
        self.watcher = DirectoryWatcher(url: directory) { [weak self] in
            guard let self, let directory = ThemeStore.userThemesDirectory else { return }
            self.userThemes = ThemeStore.loadThemes(in: directory)
            self.rebuild()
            self.bumpAndNotify()
        }
    }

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
    private var retryDelay: TimeInterval = 0.5

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        if !start() { scheduleStartRetry() }
    }

    deinit { stop() }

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
        source?.cancel()
        stateLock.unlock()
    }

    private func scheduleReload() {
        stateLock.lock()
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
}

private final class BundleToken {}
