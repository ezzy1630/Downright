import AppKit
import MarkdownRender

@MainActor
final class UpdateNotesPopover {
    static let hoverInDelay: TimeInterval = 0.25
    static let dismissGrace: TimeInterval = 0.14
    private static let pointerPollInterval: TimeInterval = 0.1

    fileprivate enum Layout {
        static let width = PanelMetrics.detailWidth
        static let bridgeHeight: CGFloat = 6
        static let inset: CGFloat = 14
        static let screenMargin: CGFloat = 12
        static let notesMinimumHeight: CGFloat = 54
        static let maximumHeight: CGFloat = 460
        static let minimumRoom: CGFloat = 180
        static let shadowMargin = PanelMetrics.floatingShadowMargin
    }

    private static var current: UpdateNotesPopover?

    private let panel: NSPanel
    private let surface: UpdateNotesSurface
    private let content: UpdateNotesContentView
    private weak var anchor: NSView?
    private var pointerTimer: Timer?
    private let bodyWindowRect: NSRect
    private var outsideSince: Date?
    private var isDismissing = false
    var onDismiss: (() -> Void)?

    @discardableResult
    static func present(
        from anchor: NSView,
        metadata: UpdateMetadata?,
        isReady: Bool,
        sheet: StyleSheet
    ) -> UpdateNotesPopover? {
        current?.dismiss(animated: false)
        guard let window = anchor.window, window.isVisible, let screen = window.screen,
              let metadata
        else {
            return nil
        }
        let pill = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let room = pill.minY - screen.visibleFrame.minY - Layout.bridgeHeight - Layout.screenMargin
        guard room >= Layout.minimumRoom else { return nil }
        let popover = UpdateNotesPopover(
            anchor: anchor, window: window, metadata: metadata, isReady: isReady, sheet: sheet,
            maximumHeight: min(Layout.maximumHeight, room)
        )
        current = popover
        popover.show()
        return popover
    }

    static func dismissCurrent(animated: Bool = true) {
        current?.dismiss(animated: animated)
    }

    private init(
        anchor: NSView,
        window: NSWindow,
        metadata: UpdateMetadata,
        isReady: Bool,
        sheet: StyleSheet,
        maximumHeight: CGFloat
    ) {
        self.anchor = anchor

        let content = UpdateNotesContentView(metadata: metadata, isReady: isReady, sheet: sheet)
        let anchorFrame = anchor.convert(anchor.bounds, to: nil)
        let anchorOnScreen = window.convertToScreen(anchorFrame)
        let bodyHeight = content.preferredHeight(width: Layout.width, maximum: maximumHeight)
        self.content = content
        surface = UpdateNotesSurface(content: content, sheet: sheet)

        let windowSize = NSSize(
            width: Layout.width + Layout.shadowMargin * 2,
            height: bodyHeight + Layout.bridgeHeight + Layout.shadowMargin
        )
        var origin = NSPoint(
            x: anchorOnScreen.maxX - Layout.width - Layout.shadowMargin,
            y: anchorOnScreen.minY - windowSize.height
        )
        if let screen = window.screen {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX - Layout.shadowMargin), visible.maxX - windowSize.width + Layout.shadowMargin)
            origin.y = max(origin.y, visible.minY - Layout.shadowMargin)
        }

        panel = NSPanel(
            contentRect: NSRect(origin: origin, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the body draws its own; a window shadow would
                                 // need re-invalidating on every frame of the pour
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .transient]
        panel.animationBehavior = .none
        panel.setAccessibilityRole(.popover)
        panel.setAccessibilityLabel(L10n.tr("Release notes for %@", metadata.displayVersionString))

        let root = UpdateNotesRootView(liveInset: Layout.shadowMargin)
        root.frame = NSRect(origin: .zero, size: windowSize)
        surface.frame = NSRect(
            x: Layout.shadowMargin,
            y: Layout.shadowMargin,
            width: Layout.width,
            height: bodyHeight
        )
        bodyWindowRect = surface.frame.union(
            NSRect(
                x: surface.frame.minX,
                y: surface.frame.maxY,
                width: surface.frame.width,
                height: Layout.bridgeHeight
            )
        )
        root.liveRegion = bodyWindowRect
        root.addSubview(surface)
        panel.contentView = root
    }

    deinit {
        pointerTimer?.invalidate()
    }

    private func show() {
        guard let host = anchor?.window else { return }
        host.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        surface.refreshGlassAfterWindowAttach()
        surface.present()
        content.flashScrollersIfNeeded()
        startPointerTracking()
    }

    func dismiss(animated: Bool = true) {
        guard !isDismissing else { return }
        isDismissing = true
        if UpdateNotesPopover.current === self { UpdateNotesPopover.current = nil }
        onDismiss?()
        onDismiss = nil
        pointerTimer?.invalidate()
        pointerTimer = nil
        guard animated, !surface.reducesMotion else {
            close()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.quick
            context.timingFunction = Motion.timing(.easeOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    private func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
    }

    private var liveScreenRegion: NSRect? {
        guard let anchor, let host = anchor.window else { return nil }
        let anchorOnScreen = host.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return anchorOnScreen.union(panel.convertToScreen(bodyWindowRect))
    }

    private func startPointerTracking() {
        pointerTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.pointerPollInterval, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func checkPointer() {
        guard let host = anchor?.window, host.isVisible, NSApp.isActive else {
            dismiss()
            return
        }
        guard let region = liveScreenRegion else {
            dismiss()
            return
        }
        if region.contains(NSEvent.mouseLocation) {
            outsideSince = nil
            return
        }
        let since = outsideSince ?? Date()
        outsideSince = since
        if Date().timeIntervalSince(since) >= Self.dismissGrace { dismiss() }
    }
}

private final class UpdateNotesRootView: NSView {
    var liveRegion: NSRect = .zero
    private let liveInset: CGFloat

    init(liveInset: CGFloat) {
        self.liveInset = liveInset
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard liveRegion.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
private final class UpdateNotesSurface: Motion.SpringSurfaceView {
    private static let sliverHeight: CGFloat = 20

    let reducesMotion: Bool

    private let glass: ChromeGlass
    private let revealMask = CAShapeLayer()
    private var reveal: Motion.SpringScalar
    private var revealTarget: CGFloat = 0

    init(content: NSView, sheet: StyleSheet) {
        reducesMotion = sheet.reduceMotion
        glass = ChromeGlass(
            styleSheet: sheet,
            cornerRadius: PanelMetrics.surfaceRadius,
            tint: .panel
        )
        reveal = Motion.SpringScalar(
            value: 0, perceptualDuration: Motion.springStandard, bounce: 0.06
        )
        super.init(frame: .zero)

        wantsLayer = true
        revealMask.fillColor = NSColor.black.cgColor
        revealMask.actions = ["path": NSNull(), "frame": NSNull()]
        layer?.mask = revealMask

        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        content.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])

        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func refreshGlassAfterWindowAttach() {
        glass.frame = bounds
        glass.layoutSubtreeIfNeeded()
        applyReveal()
    }

    func present() {
        revealTarget = 1
        guard !reducesMotion else {
            reveal.snap(to: 1)
            applyReveal()
            return
        }
        reveal.snap(to: 0)
        applyReveal()
        reveal.target(1)
        armSprings()
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        applyReveal()
    }

    override func springTick(dt: CGFloat) -> Bool {
        reveal.advance(dt: dt)
    }

    override func springApply() { applyReveal() }

    override func springsSettleImmediately() {
        reveal.snap(to: revealTarget)
        applyReveal()
    }

    private func applyReveal() {
        let full = bounds.height
        guard full > 1, bounds.width > 1 else { return }
        let sliver = min(Self.sliverHeight, full)
        let fraction = min(max(reveal.value, 0), 1)
        let height = sliver + (full - sliver) * fraction
        let rect = CGRect(x: 0, y: full - height, width: bounds.width, height: height)
        let radius = min(PanelMetrics.surfaceRadius, height / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        revealMask.path = CGPath(
            roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil
        )
        CATransaction.commit()

        let presence = min(1, fraction / max(Motion.floatingSurfacePresenceFraction, 0.001))
        alphaValue = Motion.floatingSurfaceSliverOpacity
            + (1 - Motion.floatingSurfaceSliverOpacity) * presence
    }
}

@MainActor
final class UpdateNotesContentView: NSView {
    private let stack = NSStackView()
    let notesScroll = NSScrollView()
    private let metadata: UpdateMetadata
    private let sheet: StyleSheet
    private var notesHeight: NSLayoutConstraint!

    init(metadata: UpdateMetadata, isReady: Bool, sheet: StyleSheet) {
        self.metadata = metadata
        self.sheet = sheet
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UpdateNotesPopover.Layout.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UpdateNotesPopover.Layout.inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .firstBaseline
        header.spacing = 8
        let title = NSTextField(labelWithString: "Downright \(metadata.displayVersionString)")
        title.font = PanelFont.title
        title.textColor = sheet.text
        let status = NSTextField(labelWithString: Self.statusText(metadata, isReady: isReady))
        status.font = PanelFont.secondary
        status.textColor = sheet.textFaint
        status.setContentHuggingPriority(.required, for: .horizontal)
        header.distribution = .fill
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.lineBreakMode = .byTruncatingTail
        header.addArrangedSubview(title)
        header.addArrangedSubview(status)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let rule = NSBox()
        rule.boxType = .separator
        stack.addArrangedSubview(rule)
        rule.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        notesScroll.translatesAutoresizingMaskIntoConstraints = false
        notesScroll.hasVerticalScroller = true
        notesScroll.drawsBackground = false
        notesScroll.borderType = .noBorder
        notesScroll.autohidesScrollers = true
        notesScroll.scrollerStyle = .overlay
        stack.addArrangedSubview(notesScroll)
        notesScroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        notesHeight = notesScroll.heightAnchor.constraint(
            equalToConstant: UpdateNotesPopover.Layout.notesMinimumHeight
        )
        notesHeight.isActive = true

        if let notesURL = metadata.fullReleaseNotesURL ?? metadata.infoURL, notesURL.scheme == "https" {
            let link = UpdateNotesLinkButton(title: L10n.tr("Full notes"), url: notesURL, sheet: sheet)
            stack.addArrangedSubview(link)
        }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func preferredHeight(width: CGFloat, maximum: CGFloat) -> CGFloat {
        let notesWidth = width - UpdateNotesPopover.Layout.inset * 2
        let notes = UpdateNotes.relevant(from: metadata.itemDescription)
        if notes.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: L10n.tr("No release notes for this build."))
            empty.font = PanelFont.row
            empty.textColor = sheet.textFaint
            empty.preferredMaxLayoutWidth = notesWidth
            empty.frame = NSRect(
                x: 0, y: 0, width: notesWidth, height: empty.fittingSize.height
            )
            notesScroll.documentView = empty
        } else {
            notesScroll.documentView = UpdateNotes.textView(for: notes, width: notesWidth, sheet: sheet)
        }
        let needed = ceil(notesScroll.documentView?.frame.height ?? 0)
        notesHeight.constant = needed
        widthAnchor.constraint(equalToConstant: width).isActive = true
        layoutSubtreeIfNeeded()
        let natural = ceil(fittingSize.height)
        guard natural > maximum else { return natural }
        notesHeight.constant = max(
            needed - (natural - maximum), UpdateNotesPopover.Layout.notesMinimumHeight
        )
        layoutSubtreeIfNeeded()
        return ceil(fittingSize.height)
    }

    func flashScrollersIfNeeded() {
        guard let document = notesScroll.documentView,
              document.frame.height > notesScroll.contentSize.height + 1
        else { return }
        notesScroll.flashScrollers()
    }

    private static func statusText(_ metadata: UpdateMetadata, isReady: Bool) -> String {
        if isReady { return L10n.tr("Ready to install") }
        guard metadata.contentLength > 0 else { return "" }
        return L10n.formatByteCount(Int64(metadata.contentLength))
    }

}

@MainActor
private final class UpdateNotesLinkButton: NSButton {
    private let url: URL

    init(title: String, url: URL, sheet: StyleSheet) {
        self.url = url
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        attributedTitle = NSAttributedString(
            string: "\(title) ↗",
            attributes: [
                .font: PanelFont.secondary,
                .foregroundColor: sheet.link,
            ]
        )
        target = self
        action = #selector(open)
        setAccessibilityRole(.link)
        toolTip = url.absoluteString
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    @objc private func open() {
        NSWorkspace.shared.open(url)
        UpdateNotesPopover.dismissCurrent(animated: false)
    }
}
