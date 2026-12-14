import AppKit
import MarkdownRender

enum ToolbarChromePolicy {
    enum InteractionState {
        case idle
        case hover
        case pressed
    }

    struct ScrubState: Equatable {
        let indicatorCenterX: CGFloat
        let segment: Int
    }

    static let hoverDuration: CFTimeInterval = Motion.hover
    static let pressInDuration: CFTimeInterval = Motion.pressIn
    static let pressOutDuration: CFTimeInterval = Motion.pressOut
    static let emphasisDuration: CFTimeInterval = Motion.emphasis
    static let pressedScale: CGFloat = 0.985
    static let ringPressedScale: CGFloat = 0.86

    static func timingFunction() -> CAMediaTimingFunction {
        Motion.timing(.snap)
    }

    static func feedbackOpacity(
        for state: InteractionState,
        increaseContrast: Bool
    ) -> Float {
        switch (state, increaseContrast) {
        case (.idle, _): 0
        case (.hover, false): 0.075
        case (.hover, true): 0.11
        case (.pressed, false): 0.14
        case (.pressed, true): 0.19
        }
    }

    static func indicatorOpacity(isWindowActive: Bool, increaseContrast: Bool) -> Float {
        switch (isWindowActive, increaseContrast) {
        case (true, false): 0.82
        case (true, true): 1
        case (false, false): 0.38
        case (false, true): 0.56
        }
    }

    static func scrubState(
        position: CGFloat,
        leftCenterX: CGFloat,
        rightCenterX: CGFloat
    ) -> ScrubState {
        let travelled = min(max(position, 0), 1)
        return scrubState(
            pointerX: leftCenterX + (rightCenterX - leftCenterX) * travelled,
            leftCenterX: leftCenterX,
            rightCenterX: rightCenterX
        )
    }

    static func scrubState(
        pointerX: CGFloat,
        leftCenterX: CGFloat,
        rightCenterX: CGFloat
    ) -> ScrubState {
        let lowerBound = min(leftCenterX, rightCenterX)
        let upperBound = max(leftCenterX, rightCenterX)
        let centerX = min(max(pointerX, lowerBound), upperBound)
        return ScrubState(
            indicatorCenterX: centerX,
            segment: centerX < ((lowerBound + upperBound) / 2) ? 0 : 1
        )
    }
}

enum ToolbarScrubPhase {
    case began
    case changed
    case ended
    case cancelled
}

@MainActor
final class ToolbarDocumentIdentityView: NSView {
    private enum Metrics {
        /// The identity sizes to its own text between these bounds; a fixed
        /// width left a short name floating in an empty pill and clipped a long
        /// one in the same place.
        static let minWidth: CGFloat = 120
        static let maxWidth: CGFloat = 360
        static let height: CGFloat = 36
        static let proxySize: CGFloat = 16
        static let titleSize: CGFloat = 12.5
        static let stateSize: CGFloat = 9.5
        static let contextSize: CGFloat = 10
        static let lineGap: CGFloat = 1
    }

    private weak var hostWindow: NSWindow?
    private let proxyButton = ToolbarInteractiveButton(frame: .zero)
    private let stateLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let contextLabel = NSTextField(labelWithString: "")
    private let titleRow = NSStackView()
    private let secondaryRow = NSStackView()
    private let textColumn = NSStackView()
    private var titleObservation: NSKeyValueObservation?
    private var subtitleObservation: NSKeyValueObservation?
    private var editedObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var activationObservers: [NSObjectProtocol] = []
    private lazy var proxyLeading = proxyButton.leadingAnchor.constraint(equalTo: leadingAnchor)

    var leadingAccessory: NSView? {
        didSet {
            guard leadingAccessory !== oldValue else { return }
            oldValue?.removeFromSuperview()
            proxyLeading.constant = leadingAccessoryWidth
            updatePreferredWidth()
            guard let leadingAccessory else { return }
            leadingAccessory.translatesAutoresizingMaskIntoConstraints = false
            addSubview(leadingAccessory)
            NSLayoutConstraint.activate([
                leadingAccessory.leadingAnchor.constraint(equalTo: leadingAnchor),
                leadingAccessory.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    private var leadingAccessoryWidth: CGFloat {
        leadingAccessory.map { $0.intrinsicContentSize.width + 6 } ?? 0
    }

    var isEdited: Bool = false {
        didSet {
            guard isEdited != oldValue, documentState.externalReadFailure == nil else { return }
            if isEdited, documentState.phase == .neutral {
                documentState = .init(phase: .edited, provenance: "Edit", detail: nil)
            } else if !isEdited, documentState.phase == .edited {
                documentState = .neutral
            }
        }
    }

    var hasExternalChanges: Bool = false {
        didSet {
            guard hasExternalChanges != oldValue, documentState.externalReadFailure == nil else { return }
            if hasExternalChanges, documentState.phase == .neutral {
                documentState = .init(phase: .changedOnDisk, provenance: nil, detail: nil)
            }
        }
    }

    var documentState: MarkdownDocument.PresentationState = .neutral {
        didSet {
            guard documentState != oldValue else { return }
            refreshDocumentState()
        }
    }

    /// Called when the natural width changes (title, subtitle, state or the
    /// leading accessory), so the toolbar item can follow it.
    var onPreferredWidthChange: ((CGFloat) -> Void)?

    override var intrinsicContentSize: NSSize {
        NSSize(width: preferredWidth, height: Metrics.height)
    }

    private var preferredWidth: CGFloat {
        // Measured from the labels, not the stack: a just-unhidden arranged
        // subview is detached for one layout pass and would report a stale
        // width.
        let title = ceil(titleLabel.intrinsicContentSize.width)
        let state = stateLabel.isHidden ? 0 : ceil(stateLabel.intrinsicContentSize.width) + 5
        let context = contextLabel.isHidden ? 0 : ceil(contextLabel.intrinsicContentSize.width)
        let text = max(title, state + context) + Metrics.proxySize + 2 + 5 + 4
        return min(max(text, Metrics.minWidth), Metrics.maxWidth) + leadingAccessoryWidth
    }

    private func updatePreferredWidth() {
        invalidateIntrinsicContentSize()
        onPreferredWidthChange?(preferredWidth)
    }

    init(window: NSWindow) {
        hostWindow = window
        super.init(frame: .zero)

        proxyButton.feedbackInsetX = 1
        proxyButton.feedbackInsetY = 1
        proxyButton.feedbackCornerRadius = 3
        proxyButton.image = NSImage(
            systemSymbolName: "doc.text",
            accessibilityDescription: L10n.tr("Document path")
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        proxyButton.imagePosition = .imageOnly
        proxyButton.imageScaling = .scaleProportionallyDown
        proxyButton.isBordered = false
        proxyButton.bezelStyle = .inline
        proxyButton.focusRingType = .default
        proxyButton.setAccessibilityRole(.button)
        proxyButton.setAccessibilityLabel(L10n.tr("Document path"))
        proxyButton.toolTip = L10n.tr("Show document path")
        proxyButton.target = self
        proxyButton.action = #selector(showPathMenu(_:))

        stateLabel.font = .systemFont(ofSize: Metrics.stateSize, weight: .medium)
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.maximumNumberOfLines = 1
        stateLabel.isHidden = true
        stateLabel.setContentHuggingPriority(.required, for: .horizontal)
        stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.font = .systemFont(ofSize: Metrics.titleSize, weight: .semibold)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        contextLabel.lineBreakMode = .byTruncatingMiddle
        contextLabel.maximumNumberOfLines = 1
        contextLabel.font = .systemFont(ofSize: Metrics.contextSize, weight: .medium)
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contextLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.detachesHiddenViews = true
        titleRow.addArrangedSubview(titleLabel)

        secondaryRow.orientation = .horizontal
        secondaryRow.alignment = .centerY
        secondaryRow.spacing = 5
        secondaryRow.detachesHiddenViews = true
        secondaryRow.addArrangedSubview(stateLabel)
        secondaryRow.addArrangedSubview(contextLabel)

        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = Metrics.lineGap
        textColumn.addArrangedSubview(titleRow)
        textColumn.addArrangedSubview(secondaryRow)

        proxyButton.translatesAutoresizingMaskIntoConstraints = false
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(proxyButton)
        addSubview(textColumn)

        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)

        NSLayoutConstraint.activate([
            proxyLeading,
            proxyButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            proxyButton.widthAnchor.constraint(equalToConstant: Metrics.proxySize + 2),
            proxyButton.heightAnchor.constraint(equalToConstant: Metrics.proxySize + 2),

            textColumn.leadingAnchor.constraint(equalTo: proxyButton.trailingAnchor, constant: 5),
            textColumn.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            textColumn.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        titleObservation = window.observe(\.title, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.update(title: window.title, context: window.subtitle) }
        }
        subtitleObservation = window.observe(\.subtitle, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.update(title: window.title, context: window.subtitle) }
        }
        editedObservation = window.observe(\.isDocumentEdited, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.isEdited = window.isDocumentEdited }
        }
        urlObservation = window.observe(\.representedURL, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.updateProxyIcon(for: window.representedURL) }
        }
        activationObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshEmphasis() }
            }
        }
        refreshEmphasis()
        refreshDocumentState()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        titleObservation?.invalidate()
        subtitleObservation?.invalidate()
        editedObservation?.invalidate()
        urlObservation?.invalidate()
        for observer in activationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var mouseDownCanMoveWindow: Bool { hostWindow?.representedURL == nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let pointInSelf = convert(point, from: superview)
        guard !isHidden, bounds.contains(pointInSelf) else { return nil }
        if let leadingAccessory, leadingAccessory.frame.contains(pointInSelf) {
            return leadingAccessory
        }
        if proxyButton.frame.insetBy(dx: -2, dy: -2).contains(pointInSelf) {
            return proxyButton
        }
        return self
    }

    private func updateProxyIcon(for url: URL?) {
        hostWindow?.invalidateCursorRects(for: self)
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            proxyButton.image = NSImage(
                systemSymbolName: "doc.text", accessibilityDescription: L10n.tr("Document path")
            )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
            proxyButton.contentTintColor = hostWindow?.isKeyWindow == true
                ? .secondaryLabelColor
                : .tertiaryLabelColor
            return
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: Metrics.proxySize, height: Metrics.proxySize)
        proxyButton.image = icon
        proxyButton.contentTintColor = nil
    }

    override func mouseDragged(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        guard proxyButton.frame.insetBy(dx: -2, dy: -2).contains(start),
              let url = hostWindow?.representedURL,
              FileManager.default.fileExists(atPath: url.path) else {
            super.mouseDragged(with: event)
            return
        }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 32, height: 32)
        item.setDraggingFrame(
            NSRect(x: start.x - 16, y: start.y - 16, width: 32, height: 32),
            contents: icon
        )
        beginDraggingSession(with: [item], event: event, source: self)
    }

    @objc private func showPathMenu(_ sender: Any?) {
        guard let menu = makePathMenu() else {
            NSSound.beep()
            return
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.minY), in: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard hostWindow?.representedURL != nil, let window else {
            super.mouseDown(with: event)
            return
        }
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            guard next.type == .leftMouseDragged else {
                showPathMenu(nil)
                return
            }
            let start = event.locationInWindow
            if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 3 {
                window.performDrag(with: event)
                return
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if hostWindow?.representedURL != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    func makePathMenu() -> NSMenu? {
        guard let window = hostWindow, let url = window.representedURL,
              let controller = window.windowController as? DocumentWindowController,
              controller.markdownDocument.url != nil else { return nil }
        let menu = NSMenu(title: L10n.tr("Document Path"))
        controller.addFileCopyItems(to: menu)
        menu.addItem(.separator())
        var current = url.absoluteURL
        var urls: [URL] = []
        while current.path != "/" {
            urls.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        for pathURL in urls {
            let item = NSMenuItem(
                title: pathURL.lastPathComponent,
                action: #selector(openPathComponent(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = pathURL
            item.image = NSWorkspace.shared.icon(forFile: pathURL.path)
            item.image?.size = NSSize(width: 16, height: 16)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let reveal = NSMenuItem(
            title: L10n.tr("Reveal in Finder"),
            action: #selector(openPathComponent(_:)),
            keyEquivalent: ""
        )
        reveal.target = self
        reveal.representedObject = url
        menu.addItem(reveal)
        return menu
    }

    @objc private func openPathComponent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if url == hostWindow?.representedURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
        }
    }

    private func update(title: String, context: String) {
        titleLabel.stringValue = title
        contextLabel.stringValue = context
        contextLabel.isHidden = context.isEmpty
        updatePreferredWidth()
        refreshToolTip()
        refreshAccessibility()
    }

    private var identityDescription: String {
        contextLabel.stringValue.isEmpty
            ? titleLabel.stringValue
            : "\(titleLabel.stringValue), \(contextLabel.stringValue)"
    }

    private func refreshAccessibility() {
        let base = identityDescription
        let state = stateDescription
        let label = state == nil ? base : "\(base), \(state!)"
        setAccessibilityRole(.group)
        setAccessibilityLabel(label)
    }

    private var stateDescription: String? {
        guard let title = stateTitle else { return nil }
        if let error = documentState.externalReadFailure { return "\(title): \(error)" }
        let provenance = documentState.provenance.map { " — \($0)" } ?? ""
        let detail = documentState.detail.flatMap { $0 == title ? nil : ": \($0)" } ?? ""
        return title + provenance + detail
    }

    private var stateTitle: String? {
        if documentState.externalReadFailure != nil { return L10n.tr("Couldn’t load external changes") }
        switch documentState.phase {
        case .neutral, .edited, .saving, .saved:
            return nil
        case .changedOnDisk:
            return documentState.detail == "File missing" || documentState.detail == L10n.tr("File missing")
                ? L10n.tr("File missing")
                : L10n.tr("Changed externally")
        case .conflict: return L10n.tr("Conflict")
        case .saveFailed: return L10n.tr("Save failed")
        }
    }

    private func refreshDocumentState() {
        if let stateTitle {
            stateLabel.stringValue = stateTitle
            stateLabel.isHidden = false
        } else {
            stateLabel.stringValue = ""
            stateLabel.isHidden = true
        }
        updatePreferredWidth()
        refreshToolTip()
        refreshEmphasis()
        refreshAccessibility()
    }

    private func refreshToolTip() {
        let base = identityDescription
        guard let state = stateDescription else {
            toolTip = base.isEmpty ? nil : base
            return
        }
        toolTip = base.isEmpty ? state : "\(base) — \(state)"
    }

    private func refreshEmphasis() {
        titleLabel.textColor = hostWindow?.isKeyWindow == true ? .labelColor : .secondaryLabelColor
        contextLabel.textColor = .tertiaryLabelColor
        stateLabel.textColor = stateColor
        updateProxyIcon(for: hostWindow?.representedURL)
    }

    private var stateColor: NSColor {
        if documentState.externalReadFailure != nil { return .systemRed }
        switch documentState.phase {
        case .conflict, .saveFailed:
            return .systemRed
        case .changedOnDisk:
            return StyleSheet.current.accent
        case .neutral, .edited, .saving, .saved:
            return .tertiaryLabelColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshEmphasis()
    }
}

extension ToolbarDocumentIdentityView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link] : .copy
    }
}

/// Label colours for the Document/Source control.
///
/// The system label colours are translucent (label 0.85, secondary 0.50,
/// tertiary 0.26) and are tuned for system backgrounds, not for this control's
/// glass pill: unselected + inactive text measured 1.9:1 in light and 2.3:1 in
/// dark. These colours are opaque blends of the theme's own text colour toward
/// the pill colour, dimmed only as far as the target contrast allows, so the
/// glass behind them cannot change the result.
@MainActor
enum ToolbarPresentationPalette {
    static func targetContrast(windowActive: Bool, selected: Bool, increaseContrast: Bool) -> CGFloat {
        if increaseContrast { return 7 }
        guard windowActive else { return selected ? 4.5 : 3.0 }
        return 4.5
    }

    /// How far a state may fade even if more dimming would still meet the
    /// floor. Without this the selected and unselected segments would both sit
    /// exactly on 4.5:1 and the selection would disappear.
    static func maximumDim(windowActive: Bool, selected: Bool, increaseContrast: Bool) -> CGFloat {
        if increaseContrast { return 0 }
        if selected { return windowActive ? 0 : 0.2 }
        return windowActive ? 0.75 : 0.85
    }

    static func titleColor(
        sheet: StyleSheet,
        windowActive: Bool,
        selected: Bool,
        increaseContrast: Bool
    ) -> NSColor {
        let pill = ChromeGlass.opaqueFallbackColor(sheet, tint: .control)
        let band = ChromeGlass.opaqueFallbackColor(sheet, tint: .band)
        let base = composited(sheet.text, over: pill)
        let target = targetContrast(
            windowActive: windowActive,
            selected: selected,
            increaseContrast: increaseContrast
        )
        func acceptable(_ color: NSColor) -> Bool {
            contrast(color, over: pill) >= target && contrast(color, over: band) >= target
        }
        // A theme that cannot reach the target keeps its text colour rather
        // than becoming unreadable in the other direction.
        guard !increaseContrast, acceptable(base) else { return base }

        // The largest dim that still satisfies the target, capped per state so
        // selection stays visible instead of every state landing on the floor.
        var dimmed: CGFloat = 0
        var limit = maximumDim(
            windowActive: windowActive,
            selected: selected,
            increaseContrast: increaseContrast
        )
        for _ in 0..<24 {
            let mid = (dimmed + limit) / 2
            if acceptable(blend(base, toward: pill, fraction: mid)) {
                dimmed = mid
            } else {
                limit = mid
            }
        }
        return blend(base, toward: pill, fraction: dimmed)
    }

    static func contrast(_ color: NSColor, over background: NSColor) -> CGFloat {
        contrastRatio(composited(color, over: background), background)
    }

    static func contrastRatio(_ first: NSColor, _ second: NSColor) -> CGFloat {
        let a = luminance(first)
        let b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func composited(_ foreground: NSColor, over background: NSColor) -> NSColor {
        let f = foreground.usingColorSpace(.sRGB) ?? foreground
        let b = background.usingColorSpace(.sRGB) ?? background
        let alpha = f.alphaComponent
        return NSColor(
            srgbRed: f.redComponent * alpha + b.redComponent * (1 - alpha),
            green: f.greenComponent * alpha + b.greenComponent * (1 - alpha),
            blue: f.blueComponent * alpha + b.blueComponent * (1 - alpha),
            alpha: 1
        )
    }

    static func blend(_ color: NSColor, toward target: NSColor, fraction: CGFloat) -> NSColor {
        let a = color.usingColorSpace(.sRGB) ?? color
        let b = target.usingColorSpace(.sRGB) ?? target
        return NSColor(
            srgbRed: a.redComponent + (b.redComponent - a.redComponent) * fraction,
            green: a.greenComponent + (b.greenComponent - a.greenComponent) * fraction,
            blue: a.blueComponent + (b.blueComponent - a.blueComponent) * fraction,
            alpha: 1
        )
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        func channel(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb.redComponent)
            + 0.7152 * channel(rgb.greenComponent)
            + 0.0722 * channel(rgb.blueComponent)
    }
}

@MainActor
final class ToolbarPresentationControl: Motion.SpringSurfaceView {
    var styleSheet: StyleSheet = .current {
        didSet {
            glass.styleSheet = styleSheet
            documentButton.styleSheet = styleSheet
            sourceButton.styleSheet = styleSheet
            selectionIndicator.backgroundColor = styleSheet.accent.cgColor
        }
    }
    private enum Metrics {
        static let width: CGFloat = 184
        static let height: CGFloat = 34
        static let segmentWidth: CGFloat = 91
        static let indicatorWidth: CGFloat = 34
        static let indicatorHeight: CGFloat = 2
    }

    private let glass: ChromeGlass
    private let documentButton: ToolbarModeButton
    private let sourceButton: ToolbarModeButton
    private let selectionIndicator = CALayer()
    private var indicatorCenter = Motion.SpringScalar(
        value: 0,
        perceptualDuration: Motion.springQuick,
        bounce: 0.08
    )
    private var activationObservers: [NSObjectProtocol] = []
    private var accessibilityObserver: NSObjectProtocol?
    private var scrubbedSegment: Int?
    private var indicatorLayoutWidth: CGFloat?
    private(set) var selectedSegment = -1

    let onChange: (Int) -> Void
    let performHapticFeedback: () -> Void

    override var intrinsicContentSize: NSSize {
        NSSize(width: Metrics.width, height: Metrics.height)
    }

    var segmentTitles: [String] {
        [documentButton.displayTitle, sourceButton.displayTitle]
    }

    init(
        onChange: @escaping (Int) -> Void,
        performHapticFeedback: @escaping () -> Void = {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    ) {
        glass = ChromeGlass(
            styleSheet: .current,
            cornerRadius: 12,
            tint: .control
        )
        documentButton = ToolbarModeButton(
            title: L10n.tr("Document", context: "renderMode"),
            typography: .document,
            accessibilityLabel: L10n.tr("Document", context: "renderMode")
        )
        sourceButton = ToolbarModeButton(
            title: L10n.tr("Source", context: "renderMode"),
            typography: .source,
            accessibilityLabel: L10n.tr("Source", context: "renderMode")
        )
        self.onChange = onChange
        self.performHapticFeedback = performHapticFeedback
        super.init(frame: .zero)

        wantsLayer = true
        glass.shadowRadius = 8
        glass.shadowOffset = NSSize(width: 0, height: -2)
        glass.shadowOpacity = 0.08
        glass.autoresizingMask = [.width, .height]
        glass.frame = bounds
        addSubview(glass)
        glass.contentView.wantsLayer = true
        selectionIndicator.cornerRadius = Metrics.indicatorHeight / 2
        glass.contentView.layer?.addSublayer(selectionIndicator)

        documentButton.tag = 0
        sourceButton.tag = 1
        documentButton.target = self
        sourceButton.target = self
        documentButton.action = #selector(segmentPressed(_:))
        sourceButton.action = #selector(segmentPressed(_:))
        documentButton.onNavigate = { [weak self] target in self?.selectFromKeyboard(target) }
        sourceButton.onNavigate = { [weak self] target in self?.selectFromKeyboard(target) }
        addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(scrubSelection(_:))))

        for button in [documentButton, sourceButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView.addSubview(button)
        }

        NSLayoutConstraint.activate([
            documentButton.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 1),
            documentButton.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 1),
            documentButton.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -1),
            sourceButton.topAnchor.constraint(equalTo: documentButton.topAnchor),
            sourceButton.bottomAnchor.constraint(equalTo: documentButton.bottomAnchor),
            sourceButton.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -1),
            sourceButton.leadingAnchor.constraint(equalTo: documentButton.trailingAnchor),
            documentButton.widthAnchor.constraint(equalToConstant: Metrics.segmentWidth),
            sourceButton.widthAnchor.constraint(equalTo: documentButton.widthAnchor),
        ])

        setSelectedSegment(0)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Source Focus"))
        setAccessibilityHelp(L10n.tr("Switch between rendered Document and Source Focus"))
        documentButton.toolTip = L10n.tr("Rendered document")
        sourceButton.toolTip = L10n.tr("Source Focus — show raw Markdown")
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshWindowEmphasis(animated: false) }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        for observer in activationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObservingWindowActivation()
        guard let window else { return }
        activationObservers = [
            (NSWindow.didBecomeKeyNotification, window),
            (NSWindow.didResignKeyNotification, window),
            // Cmd-Tab away often leaves the window "key" inside an inactive app;
            // the control follows the app's state as well as the window's.
            (NSApplication.didBecomeActiveNotification, NSApp),
            (NSApplication.didResignActiveNotification, NSApp),
        ].map { name, object in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshWindowEmphasis(animated: true) }
            }
        }
        refreshWindowEmphasis(animated: false)
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        if scrubbedSegment == nil,
           indicatorLayoutWidth.map({ abs($0 - bounds.width) > 0.01 }) ?? true
        {
            // Button layout happens below this view in AppKit's layout pass.
            // Derive the indicator from our stable capsule geometry instead
            // of sampling child frames before Auto Layout has placed them.
            indicatorLayoutWidth = bounds.width
            settleIndicatorOnLayout()
        }
    }

    override func springTick(dt: CGFloat) -> Bool {
        indicatorCenter.advance(dt: dt)
    }

    override func springApply() {
        placeSelectionIndicator(centerX: indicatorCenter.value)
    }

    override func springsSettleImmediately() {
        indicatorCenter.snap(to: indicatorCenterX(for: selectedSegment))
        springApply()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        selectionIndicator.backgroundColor = styleSheet.accent.cgColor
        refreshWindowEmphasis(animated: false)
    }

    func setSelectedSegment(_ segment: Int) {
        let normalized = min(max(segment, 0), 1)
        guard normalized != selectedSegment else { return }
        selectedSegment = normalized
        applyVisualSelection(normalized)
        setAccessibilityValue(segmentTitles[normalized])
        updateSelectionIndicator(animated: window != nil)
    }

    @objc private func segmentPressed(_ sender: NSButton) {
        guard sender.tag != selectedSegment else { return }
        setSelectedSegment(sender.tag)
        onChange(sender.tag)
    }

    private func selectFromKeyboard(_ target: Int) {
        guard target != selectedSegment else { return }
        setSelectedSegment(target)
        onChange(target)
        window?.makeFirstResponder(target == 0 ? documentButton : sourceButton)
    }

    @objc private func scrubSelection(_ recognizer: NSPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            updateScrub(at: recognizer.location(in: self).x, phase: .began)
        case .changed:
            updateScrub(at: recognizer.location(in: self).x, phase: .changed)
        case .ended:
            updateScrub(at: recognizer.location(in: self).x, phase: .ended)
        case .cancelled, .failed:
            updateScrub(at: recognizer.location(in: self).x, phase: .cancelled)
        case .possible:
            break
        @unknown default:
            updateScrub(at: recognizer.location(in: self).x, phase: .cancelled)
        }
    }

    func updateScrub(at pointerX: CGFloat, phase: ToolbarScrubPhase) {
        let centers = segmentCenters
        let state = ToolbarChromePolicy.scrubState(
            pointerX: pointerX,
            leftCenterX: centers.left,
            rightCenterX: centers.right
        )

        switch phase {
        case .began, .changed:
            let previousSegment = scrubbedSegment
            scrubbedSegment = state.segment
            applyVisualSelection(state.segment)
            updateSelectionIndicator(centerX: state.indicatorCenterX)
            if let previousSegment, previousSegment != state.segment {
                performHapticFeedback()
            }
        case .ended:
            scrubbedSegment = nil
            commitScrubbedSegment(state.segment)
        case .cancelled:
            scrubbedSegment = nil
            applyVisualSelection(selectedSegment)
            updateSelectionIndicator(animated: true)
        }
    }

    func trackSwipe(position: CGFloat) {
        let centers = segmentCenters
        let state = ToolbarChromePolicy.scrubState(
            position: position,
            leftCenterX: centers.left,
            rightCenterX: centers.right
        )
        let previousSegment = scrubbedSegment
        scrubbedSegment = state.segment
        applyVisualSelection(state.segment)
        updateSelectionIndicator(centerX: state.indicatorCenterX)
        if let previousSegment, previousSegment != state.segment {
            performHapticFeedback()
        }
    }

    func settleSwipe(at segment: Int) {
        let normalized = min(max(segment, 0), 1)
        scrubbedSegment = nil
        selectedSegment = normalized
        setAccessibilityValue(segmentTitles[normalized])
        applyVisualSelection(normalized)
        updateSelectionIndicator(animated: window != nil)
    }

    private func applyVisualSelection(_ segment: Int) {
        documentButton.isSelected = segment == 0
        sourceButton.isSelected = segment == 1
    }

    private func commitScrubbedSegment(_ segment: Int) {
        guard segment != selectedSegment else {
            applyVisualSelection(selectedSegment)
            updateSelectionIndicator(animated: true)
            return
        }
        setSelectedSegment(segment)
        onChange(segment)
    }

    private func updateSelectionIndicator(centerX: CGFloat) {
        parkSprings()
        indicatorCenter.snap(to: centerX)
        springApply()
    }

    private func updateSelectionIndicator(animated: Bool) {
        guard selectedSegment >= 0 else { return }
        let centerX = indicatorCenterX(for: selectedSegment)
        selectionIndicator.backgroundColor = styleSheet.accent.cgColor
        guard animated, window != nil, !styleSheet.reduceMotion else {
            parkSprings()
            indicatorCenter.snap(to: centerX)
            springApply()
            return
        }
        indicatorCenter.target(centerX)
        if !armSprings() {
            indicatorCenter.snap(to: centerX)
            springApply()
        }
    }

    private var segmentCenters: (left: CGFloat, right: CGFloat) {
        let inset: CGFloat = 1
        let availableWidth = max(0, bounds.width - 2 * inset)
        let segmentWidth = availableWidth / 2
        return (
            inset + segmentWidth / 2,
            inset + segmentWidth * 1.5
        )
    }

    private func indicatorCenterX(for segment: Int) -> CGFloat {
        segment == 0 ? segmentCenters.left : segmentCenters.right
    }

    private func settleIndicatorOnLayout() {
        guard selectedSegment >= 0 else { return }
        parkSprings()
        indicatorCenter.snap(to: indicatorCenterX(for: selectedSegment))
        springApply()
    }

    private func placeSelectionIndicator(centerX: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionIndicator.frame = NSRect(
            x: centerX - Metrics.indicatorWidth / 2,
            y: 4,
            width: Metrics.indicatorWidth,
            height: Metrics.indicatorHeight
        )
        CATransaction.commit()
    }

    private func refreshWindowEmphasis(animated: Bool) {
        let active = NSApp.isActive && window?.isKeyWindow == true
        documentButton.setWindowActive(active)
        sourceButton.setWindowActive(active)
        let opacity = ToolbarChromePolicy.indicatorOpacity(
            isWindowActive: active,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        guard animated, !styleSheet.reduceMotion else {
            selectionIndicator.removeAnimation(forKey: "window-emphasis")
            selectionIndicator.opacity = opacity
            return
        }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = selectionIndicator.presentation()?.opacity ?? selectionIndicator.opacity
        animation.toValue = opacity
        animation.duration = ToolbarChromePolicy.emphasisDuration
        animation.timingFunction = ToolbarChromePolicy.timingFunction()
        selectionIndicator.add(animation, forKey: "window-emphasis")
        selectionIndicator.opacity = opacity
    }

    private func stopObservingWindowActivation() {
        for observer in activationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        activationObservers.removeAll(keepingCapacity: true)
    }

    var selectionIndicatorFrameForTesting: NSRect { selectionIndicator.frame }
    var selectedSegmentCenterForTesting: CGFloat { indicatorCenterX(for: selectedSegment) }
}

@MainActor
class ToolbarInteractiveButton: NSButton {
    var styleSheet: StyleSheet = .current { didSet { styleSheetDidChange() } }
    func styleSheetDidChange() {}
    var feedbackInsetX: CGFloat = 5
    var feedbackInsetY: CGFloat = 3
    var feedbackCornerRadius: CGFloat = 5
    var permitsHoverFeedback: Bool { true }

    private let feedbackLayer = CALayer()
    private var isPointerInside = false
    private var isPressedForFeedback = false
    private var accessibilityObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        feedbackLayer.opacity = 0
        layer?.insertSublayer(feedbackLayer, at: 0)
        refreshFeedbackColor()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshInteractionFeedback(animated: false) }
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feedbackLayer.frame = bounds.insetBy(dx: feedbackInsetX, dy: feedbackInsetY)
        feedbackLayer.cornerRadius = feedbackCornerRadius
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFeedbackColor()
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        refreshInteractionFeedback(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        refreshInteractionFeedback(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        setPressedFeedback(true)
        defer { setPressedFeedback(false) }
        super.mouseDown(with: event)
    }

    func setPressedFeedback(_ pressed: Bool) {
        guard pressed != isPressedForFeedback else { return }
        isPressedForFeedback = pressed
        refreshInteractionFeedback(animated: true)
        updatePressTransform(animated: true)
    }

    func refreshInteractionFeedback(animated: Bool) {
        let state: ToolbarChromePolicy.InteractionState = if isPressedForFeedback {
            .pressed
        } else if isPointerInside, permitsHoverFeedback {
            .hover
        } else {
            .idle
        }
        let targetOpacity = ToolbarChromePolicy.feedbackOpacity(
            for: state,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        animateFeedbackOpacity(to: targetOpacity, animated: animated)
    }

    private func refreshFeedbackColor() {
        feedbackLayer.backgroundColor = NSColor.labelColor.cgColor
    }

    private func animateFeedbackOpacity(to opacity: Float, animated: Bool) {
        let reduceMotion = styleSheet.reduceMotion
        guard animated, !reduceMotion else {
            feedbackLayer.removeAnimation(forKey: "feedback-opacity")
            feedbackLayer.opacity = opacity
            return
        }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = feedbackLayer.presentation()?.opacity ?? feedbackLayer.opacity
        animation.toValue = opacity
        animation.duration = ToolbarChromePolicy.hoverDuration
        animation.timingFunction = ToolbarChromePolicy.timingFunction()
        feedbackLayer.add(animation, forKey: "feedback-opacity")
        feedbackLayer.opacity = opacity
    }

    private func updatePressTransform(animated: Bool) {
        let scale = isPressedForFeedback ? ToolbarChromePolicy.pressedScale : 1
        let transform = CATransform3DMakeScale(scale, scale, 1)
        let reduceMotion = styleSheet.reduceMotion
        guard animated, !reduceMotion else {
            layer?.transform = transform
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = layer?.presentation()?.transform ?? layer?.transform
        animation.toValue = transform
        animation.duration = isPressedForFeedback
            ? ToolbarChromePolicy.pressInDuration
            : ToolbarChromePolicy.pressOutDuration
        animation.timingFunction = ToolbarChromePolicy.timingFunction()
        layer?.add(animation, forKey: "press-transform")
        layer?.transform = transform
    }
}

@MainActor
private final class ToolbarModeButton: ToolbarInteractiveButton {
    enum Typography {
        case document
        case source
    }

    let displayTitle: String
    private let typography: Typography
    private var isWindowActive = true
    var onNavigate: ((Int) -> Void)?

    override var permitsHoverFeedback: Bool { !isSelected }

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            updateTitle()
            setAccessibilityValue(isSelected ? L10n.tr("Selected") : L10n.tr("Not selected"))
            refreshInteractionFeedback(animated: true)
        }
    }

    init(title: String, typography: Typography, accessibilityLabel: String) {
        displayTitle = title
        self.typography = typography
        super.init(frame: .zero)

        self.title = title
        bezelStyle = .regularSquare
        controlSize = .small
        isBordered = false
        alignment = .center
        focusRingType = .default
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(accessibilityLabel)
        toolTip = accessibilityLabel
        updateTitle()
    }

    required init?(coder: NSCoder) { nil }

    private func updateTitle() {
        let font: NSFont = switch typography {
        case .document:
            .systemFont(ofSize: 12, weight: isSelected ? .semibold : .medium)
        case .source:
            .monospacedSystemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium)
        }
        attributedTitle = NSAttributedString(
            string: displayTitle,
            attributes: [
                .font: font,
                .foregroundColor: titleColor,
            ]
        )
    }

    private var titleColor: NSColor {
        ToolbarPresentationPalette.titleColor(
            sheet: styleSheet,
            windowActive: isWindowActive,
            selected: isSelected,
            increaseContrast: styleSheet.increaseContrast
        )
    }

    // The title colour comes from the theme, so a theme or appearance change
    // has to redraw it.
    override func styleSheetDidChange() { updateTitle() }

    func setWindowActive(_ active: Bool) {
        guard active != isWindowActive else { return }
        isWindowActive = active
        updateTitle()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123:
            onNavigate?(0)
        case 124:
            onNavigate?(1)
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        // Running the switch inside the press makes AppKit report the press
        // as failed (AXPress -25200) even though it takes effect, because
        // segmentPressed swaps the editor mid-press. Defer the action one
        // main-runloop tick so it lands after the press has completed.
        guard isEnabled else { return false }
        let buttonAction = action
        let buttonTarget = target
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            _ = self.sendAction(buttonAction, to: buttonTarget)
        }
        return true
    }

}

/// Compact trailing menu button.  `NSMenuToolbarItem` adds a second pill and
/// chevron around the symbol; this keeps one deliberate icon and lets the
/// menu itself provide the disclosure affordance when opened.
@MainActor
final class ToolbarMenuButton: ToolbarInteractiveButton {
    private enum Metrics {
        static let width: CGFloat = PanelMetrics.toolbarControlSide
        static let height: CGFloat = PanelMetrics.toolbarControlSide
        static let cornerRadius: CGFloat = 7
    }

    private let popupMenu: NSMenu

    var popupMenuItems: [NSMenuItem] { popupMenu.items }

    init(menu: NSMenu) {
        popupMenu = menu
        super.init(frame: .zero)
        feedbackInsetX = 1
        feedbackInsetY = 1
        feedbackCornerRadius = Metrics.cornerRadius
        image = NSImage(
            systemSymbolName: "ellipsis",
            accessibilityDescription: L10n.tr("More actions")
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        bezelStyle = .accessoryBarAction
        controlSize = .regular
        isBordered = false
        focusRingType = .default
        target = self
        action = #selector(showMenu(_:))
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(L10n.tr("More actions"))
        setAccessibilityHelp(L10n.tr("Open document actions"))
        toolTip = L10n.tr("More document actions")
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Metrics.width, height: Metrics.height)
    }

    override func mouseDown(with event: NSEvent) {
        presentMenu()
    }

    @objc private func showMenu(_ sender: Any?) {
        presentMenu()
    }

    override func accessibilityPerformPress() -> Bool {
        presentMenu()
        return true
    }

    private func presentMenu() {
        setPressedFeedback(true)
        defer { setPressedFeedback(false) }
        popupMenu.popUp(positioning: nil, at: NSPoint(x: bounds.maxX, y: bounds.minY), in: self)
    }
}

final class ToolbarActionButton: ToolbarInteractiveButton {
    private enum Metrics {
        static let side: CGFloat = PanelMetrics.toolbarControlSide
        static let cornerRadius: CGFloat = 7
    }

    private var glass: ChromeGlass?
    private let symbolView = NSImageView()

    var isOn: Bool = false {
        didSet {
            guard isOn != oldValue else { return }
            refreshInteractionFeedback(animated: window != nil)
            applyTint()
            needsDisplay = true
        }
    }

    override func styleSheetDidChange() { applyTint() }

    init(
        symbol: String,
        label: String,
        help: String,
        target: AnyObject?,
        action: Selector,
        usesGlassSurface: Bool = false
    ) {
        super.init(frame: .zero)
        feedbackInsetX = 1
        feedbackInsetY = 1
        feedbackCornerRadius = Metrics.cornerRadius
        let configuredImage = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(
                pointSize: usesGlassSurface ? 15 : 13,
                weight: .medium
            ))
        image = usesGlassSurface ? nil : configuredImage
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        bezelStyle = .accessoryBarAction
        controlSize = .regular
        isBordered = false
        self.target = target
        self.action = action
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)
        toolTip = help
        if usesGlassSurface {
            feedbackInsetX = 0
            feedbackInsetY = 0
            feedbackCornerRadius = Metrics.side / 2
            let glass = ChromeGlass(
                styleSheet: styleSheet,
                cornerRadius: PanelMetrics.toolbarControlSide / 2,
                tint: .control
            )
            glass.passesThroughHits = true
            glass.shadowRadius = 8
            glass.shadowOffset = NSSize(width: 0, height: -2)
            glass.shadowOpacity = 0.10
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            symbolView.image = configuredImage
            symbolView.imageScaling = .scaleProportionallyDown
            symbolView.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView.addSubview(symbolView)
            NSLayoutConstraint.activate([
                symbolView.centerXAnchor.constraint(equalTo: glass.contentView.centerXAnchor),
                symbolView.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            ])
            self.glass = glass
        }
        applyTint()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Metrics.side, height: Metrics.side)
    }

    override func layout() {
        super.layout()
        glass?.frame = bounds
    }

    private func applyTint() {
        let tint = isOn ? styleSheet.accent : styleSheet.text
        contentTintColor = tint
        symbolView.contentTintColor = tint
        glass?.styleSheet = styleSheet
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    var usesGlassSurfaceForTesting: Bool { glass != nil }
}

@MainActor
final class ToolbarTrailingCluster: NSStackView {
    private enum Metrics {
        static let spacing: CGFloat = 8
    }

    init(views: [NSView]) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = Metrics.spacing
        detachesHiddenViews = true
        for view in views { addArrangedSubview(view) }
    }

    required init?(coder: NSCoder) { nil }
}
