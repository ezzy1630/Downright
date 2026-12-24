import AppKit

@MainActor
final class StarPromptCoordinator {
    private var usage: StarPromptUsage
    private let save: (StarPromptUsage) -> Void
    private let document: () -> DocumentWindowController?
    private let updateAskWindow: () -> NSWindow?
    private let openRepository: () -> Void
    private var timer: ForegroundTimer?
    private var observers: [NSObjectProtocol] = []
    private var readingClock = StarPromptReadingClock()
    private var notice: StarPromptNotice?
    private var updateAskTimer: ForegroundTimer?
    private(set) var popup: StarPopupWindowController?

    init(
        usage: StarPromptUsage,
        save: @escaping (StarPromptUsage) -> Void,
        document: @escaping () -> DocumentWindowController?,
        updateAskWindow: @escaping () -> NSWindow?,
        openRepository: @escaping () -> Void
    ) {
        self.usage = usage
        self.save = save
        self.document = document
        self.updateAskWindow = updateAskWindow
        self.openRepository = openRepository
    }

    func start() {
        waitForUpdateAsk()
        guard timer == nil, !usage.hasBeenOffered else { return }
        readingClock = StarPromptReadingClock()
        timer = ForegroundTimer(interval: 4) { [weak self] in self?.sample() }
        for name in [NSApplication.didBecomeActiveNotification,
                     NSApplication.didResignActiveNotification,
                     NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sample(allowPresentation: false)
                    if !NSApp.isActive { self?.persist() }
                }
            })
        }
    }

    func recordOpen(origin: StarPromptUsage.OpenOrigin) {
        usage.recordOpen(origin: origin)
        persist()
    }

    /// The popup follows What's New, or a pause in input if the reader skips it.
    func recordUpdate() {
        usage.recordUpdate(at: Date())
        persist()
        waitForUpdateAsk()
    }

    private func waitForUpdateAsk() {
        guard usage.awaitsUpdateAsk, updateAskTimer == nil else { return }
        updateAskTimer = ForegroundTimer(interval: 2) { [weak self] in
            guard Self.isInputIdle else { return }
            self?.askAfterUpdate()
        }
    }

    func askAfterUpdate() {
        guard usage.awaitsUpdateAsk, QuietNotice.current == nil, NSEvent.pressedMouseButtons == 0,
              let window = updateAskWindow() else { return }
        usage.recordAsk(at: Date())
        persist()
        stopObserving()
        let popup = StarPopupWindowController(openRepository: { [weak self] in self?.openRepository() })
        self.popup = popup
        popup.show(over: window)
    }

    func recordRepositoryOpened() {
        usage.recordRepositoryOpened()
        retire()
        popup?.close()
    }

    private func retire() {
        persist()
        stopObserving()
        notice?.dismiss()
        notice = nil
    }

    func stop() {
        sample(allowPresentation: false)
        persist()
        stopObserving()
        notice?.dismiss()
        notice = nil
    }

    private func persist() { save(usage) }

    private func stopObserving() {
        timer?.invalidate()
        timer = nil
        updateAskTimer?.invalidate()
        updateAskTimer = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func sample(allowPresentation: Bool = true) {
        let now = ProcessInfo.processInfo.systemUptime
        let controller = document()
        let window = controller?.window
        let isReading = NSApp.isActive && window?.isKeyWindow == true
            && window?.occlusionState.contains(.visible) == true
            && window?.isMiniaturized == false && window?.attachedSheet == nil
            && NSApp.modalWindow == nil
        usage.recordForegroundTime(readingClock.sample(at: now, isReading: isReading))

        guard allowPresentation, usage.isEligible, !usage.awaitsUpdateAsk, isReading, QuietNotice.current == nil,
              let controller, let window,
              !controller.isFocusModeEnabled, controller.findBar == nil,
              controller.conflictBar == nil, controller.inspectorHost?.selectedSection == nil,
              !window.inLiveResize,
              controller.documentPanes.allSatisfy({ !$0.textView.hasMarkedText() }),
              NSEvent.pressedMouseButtons == 0,
              Self.isInputIdle
        else { return }

        let notice = StarPromptNotice(parent: window, openRepository: { [weak self] in
            self?.openRepository()
        })
        self.notice = notice
        notice.show()
        usage.recordAsk(at: Date())
        persist()
        stopObserving()
    }

    private static var isInputIdle: Bool {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel].allSatisfy {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 5
        }
    }
}
