import AppKit

/// Says once, after an update, that there is something new to read.
@MainActor
final class WhatsNewCoordinator {
    private let window: () -> NSWindow?
    private let showChanges: (_ since: String) -> Void
    private let preferences: Preferences
    private var timer: Timer?

    init(
        preferences: Preferences,
        window: @escaping () -> NSWindow?,
        showChanges: @escaping (_ since: String) -> Void
    ) {
        self.preferences = preferences
        self.window = window
        self.showChanges = showChanges
    }

    func start() {
        guard timer == nil, let running = WhatsNew.runningVersion, let whatsNew = WhatsNew.bundled,
              let previous = pendingVersion(running: running, whatsNew: whatsNew) else { return }
        // Default run-loop mode defers the notice during menus, mouse
        // tracking, live resize, and modal interactions.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.present(running: running, previous: previous) }
        }
        timer?.tolerance = 1
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The version to show changes since.  A launch with nothing to announce
    /// records the running version, so the next update has something to
    /// compare with; an older app never rewrites a newer one's record.
    func pendingVersion(running: String, whatsNew: WhatsNew) -> String? {
        let recorded = preferences.values.lastSeenVersion
        let previous = WhatsNew.previousVersion(
            recorded: recorded, running: running, settings: preferences.load
        )
        if let previous, !whatsNew.releases(after: previous, through: running).isEmpty { return previous }
        if recorded.isEmpty || previous != nil { record(running) }
        return nil
    }

    /// Recorded as the notice appears, so closing the window or quitting
    /// without pressing anything still counts as having been told.
    func record(_ version: String) {
        preferences.update { $0.lastSeenVersion = version }
    }

    private func present(running: String, previous: String) {
        guard let window = window(), QuietNotice.current == nil,
              NSApp.isActive, window.isKeyWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, NSApp.modalWindow == nil, !window.inLiveResize,
              NSEvent.pressedMouseButtons == 0
        else { return }
        stop()
        record(running)
        WhatsNewNotice(parent: window, version: running) { [showChanges] in showChanges(previous) }.show()
    }
}
