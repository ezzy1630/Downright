import AppKit

@MainActor
final class WhatsNewCoordinator {
    private let window: () -> NSWindow?
    private let showChanges: (_ since: String) -> Void
    private let didAnnounce: () -> Void
    private let preferences: Preferences
    private var timer: ForegroundTimer?

    init(
        preferences: Preferences,
        window: @escaping () -> NSWindow?,
        showChanges: @escaping (_ since: String) -> Void,
        didAnnounce: @escaping () -> Void = {}
    ) {
        self.preferences = preferences
        self.window = window
        self.showChanges = showChanges
        self.didAnnounce = didAnnounce
    }

    func start() {
        guard timer == nil, let running = WhatsNew.runningVersion, let whatsNew = WhatsNew.bundled,
              let previous = pendingVersion(running: running, whatsNew: whatsNew) else { return }
        timer = ForegroundTimer(interval: 2) { [weak self] in
            self?.present(running: running, previous: previous)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func pendingVersion(running: String, whatsNew: WhatsNew) -> String? {
        let recorded = preferences.values.lastSeenVersion
        let previous = WhatsNew.previousVersion(
            recorded: recorded, running: running, settings: preferences.load
        )
        if let previous, !whatsNew.releases(after: previous, through: running).isEmpty { return previous }
        if recorded.isEmpty || previous != nil { record(running) }
        return nil
    }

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
        didAnnounce()
    }
}
