import AppKit

/// How open documents are listed beside the page. Off by default.
struct VerticalTabsSettings: Codable, Equatable {
    enum Side: String, Codable, CaseIterable {
        case left, right

        var title: String {
            switch self {
            case .left: return L10n.tr("Left", context: "windowSide")
            case .right: return L10n.tr("Right", context: "windowSide")
            }
        }
    }

    var isOn = false
    var side = Side.left
    var isCollapsed = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isOn = (try? c.decode(Bool.self, forKey: .isOn)) ?? false
        side = (try? c.decode(Side.self, forKey: .side)) ?? .left
        isCollapsed = (try? c.decode(Bool.self, forKey: .isCollapsed)) ?? false
    }
}

/// One row of the vertical tab list: an open document's window, described.
struct DocumentTab: Equatable, Identifiable {
    let id: ObjectIdentifier
    var name: String
    /// Set only when another listed document has the same name.
    var folder: String?
    var path: String?
    var isEdited: Bool

    /// The letters on the row's page icon. Every document here is Markdown, so
    /// a file-type icon would make the collapsed list a column of twins.
    var monogram: String {
        let stem = (name as NSString).deletingPathExtension
        let words = (stem.isEmpty ? name : stem).split { !$0.isLetter && !$0.isNumber }
        let lettered = words.filter { $0.contains(where: \.isLetter) }
        let initials = (lettered.isEmpty ? words : lettered).prefix(2).compactMap(\.first)
        return initials.isEmpty ? "#" : String(initials).uppercased()
    }
}

/// The tab list's view of AppKit's tab groups. AppKit still owns the tabs;
/// this only reads their order and asks for changes.
@MainActor
enum DocumentTabs {
    static func windows(inGroupOf window: NSWindow) -> [NSWindow] {
        (window.tabGroup?.windows ?? [window]).filter { $0.windowController is DocumentWindowController }
    }

    static func tabs(for windows: [NSWindow]) -> [DocumentTab] {
        let folders = folderLabels(windows.map { ($0.title, $0.representedURL) })
        return zip(windows, folders).map { window, folder in
            DocumentTab(
                id: ObjectIdentifier(window),
                name: window.title,
                folder: folder,
                path: window.representedURL.map { ($0.path as NSString).abbreviatingWithTildeInPath },
                isEdited: window.isDocumentEdited
            )
        }
    }

    /// For each document that shares its name, the shortest trailing part of
    /// its folder path that the others with that name don't also have.
    nonisolated static func folderLabels(_ documents: [(name: String, url: URL?)]) -> [String?] {
        documents.enumerated().map { index, document in
            guard let url = document.url else { return nil }
            let rivals = documents.enumerated().compactMap { other, candidate in
                other != index && candidate.name.caseInsensitiveCompare(document.name) == .orderedSame
                    ? candidate.url.map { folderComponents($0) } : nil
            }
            guard !rivals.isEmpty else { return nil }
            let own = folderComponents(url)
            for length in 1...max(1, own.count) {
                let suffix = Array(own.suffix(length))
                if !rivals.contains(where: { Array($0.suffix(length)) == suffix }) {
                    return suffix.joined(separator: "/")
                }
            }
            return own.joined(separator: "/")
        }
    }

    private nonisolated static func folderComponents(_ url: URL) -> [String] {
        url.deletingLastPathComponent().pathComponents.filter { $0 != "/" }
    }

    /// The inserts that move one tab. Re-inserting the selected window makes
    /// AppKit select and show another, so a selected tab stays put while its
    /// neighbours step over it.
    nonisolated static func reorderSteps(
        from: Int, to: Int, selected: Int
    ) -> [(from: Int, to: Int)] {
        guard from != to else { return [] }
        guard from == selected else { return [(from, to)] }
        return from < to
            ? (from + 1...to).map { ($0, $0 - 1) }
            : (to..<from).reversed().map { ($0, $0 + 1) }
    }

    /// Puts `window` at `index` of `group`, from this group or another one.
    static func move(_ window: NSWindow, to index: Int, in group: NSWindowTabGroup) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            guard let from = group.windows.firstIndex(of: window) else {
                group.insertWindow(window, at: min(index, group.windows.count))
                return
            }
            let selected = group.windows.firstIndex { $0 === group.selectedWindow } ?? -1
            for step in reorderSteps(from: from, to: min(index, group.windows.count - 1), selected: selected) {
                group.insertWindow(group.windows[step.from], at: step.to)
            }
        }
    }

    static func select(_ window: NSWindow) {
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
    }
}

/// Says when the tab list for one window may be out of date. It exists only
/// while vertical tabs are on.
@MainActor
final class DocumentTabObserver {
    private static let tabsDidChange = Notification.Name("com.ezzy.downright.documentTabsDidChange")

    private weak var window: NSWindow?
    private weak var group: NSWindowTabGroup?
    private let onChange: () -> Void
    private var windowObservations: [NSKeyValueObservation] = []
    private var groupObservation: NSKeyValueObservation?
    private var tokens: [NSObjectProtocol] = []
    private var isScheduled = false

    init(window: NSWindow, onChange: @escaping () -> Void) {
        self.window = window
        self.onChange = onChange
        // Each window reports its own facts; every open list hears them.
        windowObservations = [
            window.observe(\.title) { _, _ in Self.announce() },
            window.observe(\.representedURL) { _, _ in Self.announce() },
            window.observe(\.isDocumentEdited) { _, _ in Self.announce() },
        ]
        // A window can change groups without its group saying so (dragged out,
        // merged), but it always becomes main or closes.
        for name in [Self.tabsDidChange, NSWindow.didBecomeMainNotification, NSWindow.willCloseNotification] {
            tokens.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            })
        }
        observeGroup()
        Self.announce()
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }

    private nonisolated static func announce() {
        NotificationCenter.default.post(name: MainActor.assumeIsolated { tabsDidChange }, object: nil)
    }

    private func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScheduled = false
            self.observeGroup()
            self.onChange()
        }
    }

    private func observeGroup() {
        guard let current = window?.tabGroup, current !== group else { return }
        group = current
        groupObservation = current.observe(\.windows) { _, _ in Self.announce() }
    }
}
