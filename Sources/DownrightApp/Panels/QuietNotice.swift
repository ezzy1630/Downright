import AppKit
import MarkdownRender

/// A small notice in a window's top-right corner.  A child window leaves
/// TextKit geometry, reading anchors, and first responder alone. It uses an
/// opaque themed surface, with no continuous animation.
@MainActor
class QuietNotice: NSObject {
    /// The notice on screen.  One at a time, so two can never stack in the
    /// same corner; this is also what keeps it alive until it's dismissed.
    private(set) static var current: QuietNotice?

    let panel: NSPanel
    let body = NSView()
    let close = NSButton(title: "", target: nil, action: nil)
    private(set) weak var parent: NSWindow?
    /// Whether leaving the app takes the notice with it, and how long a click
    /// elsewhere leaves it alone.
    private let dismissesWhenInactive: Bool
    private let ignoresOutsideClicksFor: TimeInterval
    private var shownAt: TimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var dismissalMonitor: Any?
    private var themeObservation: ThemeObservation?
    private var appearanceObservation: NSKeyValueObservation?

    init(
        parent: NSWindow, size: NSSize, label: String,
        dismissesWhenInactive: Bool = true, ignoresOutsideClicksFor: TimeInterval = 0
    ) {
        self.parent = parent
        self.dismissesWhenInactive = dismissesWhenInactive
        self.ignoresOutsideClicksFor = ignoresOutsideClicksFor
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.setAccessibilityRole(.popover)
        panel.setAccessibilityLabel(label)

        body.frame = NSRect(origin: .zero, size: panel.frame.size)
        body.wantsLayer = true
        body.layer?.cornerRadius = 10
        body.layer?.cornerCurve = .continuous
        body.layer?.borderWidth = 1
        panel.contentView = body

        close.target = self
        close.action = #selector(closeClicked)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.tr("Dismiss"))
        close.isBordered = false
        close.toolTip = L10n.tr("Dismiss")
        close.setAccessibilityLabel(L10n.tr("Dismiss"))
    }

    func show() {
        guard let parent else { return }
        QuietNotice.current?.dismiss()
        QuietNotice.current = self
        shownAt = ProcessInfo.processInfo.systemUptime
        reposition()
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        themeObservation = ThemeStore.shared.observe { [weak self] _ in self?.applyStyle() }
        appearanceObservation = parent.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.applyStyle() }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: parent, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.reposition() } })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.dismiss() } })
        if dismissesWhenInactive {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.dismiss() } })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: parent, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.panel.isKeyWindow else { return }
                guard self.dismissesWhenInactive || NSApp.isActive, !self.isIgnoringOutsideClicks else { return }
                self.dismiss()
            }
        })
        dismissalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            let consume = MainActor.assumeIsolated {
                guard let self else { return false }
                if event.type == .keyDown {
                    guard event.keyCode == 53,
                          event.window === self.parent || event.window === self.panel else { return false }
                    self.dismiss()
                    return true
                }
                guard event.window !== self.panel, !self.isIgnoringOutsideClicks else { return false }
                self.dismiss()
                return false // Keep the outside click's original action live.
            }
            return consume ? nil : event
        }
        NSAccessibility.post(element: panel, notification: .created)
    }

    private var isIgnoringOutsideClicks: Bool {
        ProcessInfo.processInfo.systemUptime - shownAt < ignoresOutsideClicksFor
    }

    func dismiss() {
        if QuietNotice.current === self { QuietNotice.current = nil }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let dismissalMonitor { NSEvent.removeMonitor(dismissalMonitor) }
        dismissalMonitor = nil
        themeObservation?.cancel()
        themeObservation = nil
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func apply(_ sheet: StyleSheet) {
        body.layer?.backgroundColor = sheet.background.cgColor
        body.layer?.borderColor = sheet.textFaint.withAlphaComponent(0.35).cgColor
        close.contentTintColor = sheet.text
    }

    final func applyStyle() {
        guard let parent else { return }
        // Native button chrome must use the same appearance as the themed body.
        panel.appearance = parent.effectiveAppearance
        apply(StyleSheet(theme: ThemeStore.shared.current, appearance: parent.effectiveAppearance))
    }

    private func reposition() {
        guard let parent, let content = parent.contentView else { return }
        let contentOnScreen = parent.convertToScreen(content.convert(content.bounds, to: nil))
        let top = contentOnScreen.maxY - content.safeAreaInsets.top - 8
        panel.setFrameOrigin(NSPoint(
            x: contentOnScreen.maxX - panel.frame.width - 12,
            y: top - panel.frame.height
        ))
    }

    @objc private func closeClicked() { dismiss() }
}
