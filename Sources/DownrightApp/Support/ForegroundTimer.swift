import AppKit

/// A repeating timer that runs only while Downright is the active app, for
/// work that has nothing to do when nobody is looking at a document.
///
/// Default run-loop mode, so menus, mouse tracking, live resize, and modal
/// interactions hold it off.
@MainActor
final class ForegroundTimer {
    private let interval: TimeInterval
    private let action: @MainActor () -> Void
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    init(interval: TimeInterval, action: @escaping @MainActor () -> Void) {
        self.interval = interval
        self.action = action
        for (name, isActive) in [(NSApplication.didBecomeActiveNotification, true),
                                 (NSApplication.didResignActiveNotification, false)] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.setRunning(isActive) }
            })
        }
        setRunning(NSApp.isActive)
    }

    func invalidate() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        setRunning(false)
    }

    private func setRunning(_ isRunning: Bool) {
        guard isRunning != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard isRunning else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.action() }
        }
        timer?.tolerance = interval / 4
    }
}
