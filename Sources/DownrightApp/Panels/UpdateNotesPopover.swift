import AppKit
import MarkdownCore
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
        static let notesMinimumHeight: CGFloat = 54
        static let notesMaximumHeight: CGFloat = 244
        static let shadowMargin = PanelMetrics.floatingShadowMargin
    }

    private static var current: UpdateNotesPopover?

    private let panel: NSPanel
    private let surface: UpdateNotesSurface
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
        guard let window = anchor.window, window.isVisible, window.screen != nil,
              let metadata
        else {
            return nil
        }
        let popover = UpdateNotesPopover(
            anchor: anchor, window: window, metadata: metadata, isReady: isReady, sheet: sheet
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
        sheet: StyleSheet
    ) {
        self.anchor = anchor

        let content = UpdateNotesContentView(metadata: metadata, isReady: isReady, sheet: sheet)
        let bodyHeight = content.preferredHeight(width: Layout.width)
        surface = UpdateNotesSurface(content: content, sheet: sheet)

        let windowSize = NSSize(
            width: Layout.width + Layout.shadowMargin * 2,
            height: bodyHeight + Layout.bridgeHeight + Layout.shadowMargin
        )
        let anchorFrame = anchor.convert(anchor.bounds, to: nil)
        let anchorOnScreen = window.convertToScreen(anchorFrame)
        var origin = NSPoint(
            x: anchorOnScreen.maxX - Layout.width - Layout.shadowMargin,
            y: anchorOnScreen.minY - windowSize.height
        )
        if let screen = window.screen {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX - Layout.shadowMargin), visible.maxX - windowSize.width + Layout.shadowMargin)
            origin.y = max(origin.y, visible.minY)
        }

        panel = NSPanel(
            contentRect: NSRect(origin: origin, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .transient]
        panel.animationBehavior = .none
        panel.setAccessibilityRole(.popover)
        panel.setAccessibilityLabel("Release notes for \(metadata.displayVersionString)")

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
private final class UpdateNotesContentView: NSView {
    private let stack = NSStackView()
    private let notesScroll = NSScrollView()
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
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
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

        if let infoURL = metadata.infoURL, infoURL.scheme == "https" {
            let link = UpdateNotesLinkButton(title: "Full notes", url: infoURL, sheet: sheet)
            stack.addArrangedSubview(link)
        }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let notesWidth = width - 28
        let summary = UpdateNotesSummary.summary(from: metadata.itemDescription)
        if summary.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: "No release notes for this build.")
            empty.font = PanelFont.row
            empty.textColor = sheet.textFaint
            empty.preferredMaxLayoutWidth = notesWidth
            notesScroll.documentView = empty
            empty.frame = NSRect(
                x: 0, y: 0, width: notesWidth, height: empty.fittingSize.height
            )
            notesHeight.constant = UpdateNotesPopover.Layout.notesMinimumHeight
        } else {
            let cap = UpdateNotesPopover.Layout.notesMaximumHeight
            var text = summary
            var measured = Self.measure(text, width: notesWidth, sheet: sheet)
            var guardCount = 0
            while measured > cap, guardCount < 12,
                  let shorter = UpdateNotesSummary.droppingLastLine(text) {
                text = shorter
                measured = Self.measure(text, width: notesWidth, sheet: sheet)
                guardCount += 1
            }
            let textView = UpdateNotesView.markdownTextView(for: text, sheet: sheet)
            textView.frame = NSRect(x: 0, y: 0, width: notesWidth, height: max(measured, 1))
            textView.update(document: MarkdownParser.parse(text), dirty: .wholesale)
            notesScroll.documentView = textView
            notesHeight.constant = min(
                max(measured, UpdateNotesPopover.Layout.notesMinimumHeight), cap
            )
        }
        widthAnchor.constraint(equalToConstant: width).isActive = true
        layoutSubtreeIfNeeded()
        return ceil(fittingSize.height)
    }

    private static func measure(_ text: String, width: CGFloat, sheet: StyleSheet) -> CGFloat {
        let textView = UpdateNotesView.markdownTextView(for: text, sheet: sheet)
        textView.frame = NSRect(x: 0, y: 0, width: width, height: 1)
        textView.update(document: MarkdownParser.parse(text), dirty: .wholesale)
        guard let layoutManager = textView.textLayoutManager else {
            return UpdateNotesPopover.Layout.notesMaximumHeight
        }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        return ceil(layoutManager.usageBoundsForTextContainer.height) + 12
    }

    private static func statusText(_ metadata: UpdateMetadata, isReady: Bool) -> String {
        if isReady { return "Ready to install" }
        guard metadata.contentLength > 0 else { return "" }
        return ByteCountFormatter.string(
            fromByteCount: Int64(metadata.contentLength), countStyle: .file
        )
    }

}

enum UpdateNotesSummary {
    static func summary(from markdown: String?) -> String {
        guard let markdown else { return "" }
        let maximumLines = 10
        let maximumCharacters = 700
        var kept: [String] = []
        var characters = 0
        var truncated = false
        var seenContent = false
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !seenContent {
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("# ") { seenContent = true; continue }
                seenContent = true
            }
            if kept.count >= maximumLines || characters + trimmed.count > maximumCharacters {
                truncated = !trimmed.isEmpty
                break
            }
            kept.append(line)
            characters += trimmed.count
        }
        while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            kept.removeLast()
        }
        guard !kept.isEmpty else { return "" }
        if truncated { kept.append("") ; kept.append("…") }
        return kept.joined(separator: "\n")
    }

    static func droppingLastLine(_ text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        func dropTrailingNoise() {
            while let last = lines.last {
                let trimmed = last.trimmingCharacters(in: .whitespaces)
                guard trimmed.isEmpty || trimmed == "…" else { return }
                lines.removeLast()
            }
        }
        dropTrailingNoise()
        guard lines.count > 1 else { return nil }
        lines.removeLast()
        dropTrailingNoise()
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n") + "\n\n…"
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
