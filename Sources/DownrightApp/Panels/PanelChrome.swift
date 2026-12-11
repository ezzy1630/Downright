import AppKit
import CoreText
import MarkdownCore
import MarkdownRender

enum PanelMetrics {
    static let listWidth: CGFloat = 300
    static let detailWidth: CGFloat = 336
    static let wideWidth: CGFloat = 520

    static let listRowHeight: CGFloat = 30
    static let detailRowHeight: CGFloat = 46
    static let wideRowHeight: CGFloat = 60
    static let groupRowHeight: CGFloat = 22

    static let gutterWidth: CGFloat = 14
    static let barHeight: CGFloat = 32
    static let reviewBarHeight: CGFloat = 30
    static let inset: CGFloat = 10
    static let headerTopPadding: CGFloat = 8
    static let cornerRadius: CGFloat = 6
    static let surfaceRadius: CGFloat = 20
    static let floatingSurfaceRadius: CGFloat = 26
    static let floatingMargin: CGFloat = 22
    static let floatingShadowMargin: CGFloat = 40
    static let nestedSurfaceRadius: CGFloat = 10
    static let chromePillRadius: CGFloat = 16
    static let bandCornerRadius: CGFloat = 12
    static let toolbarControlSide: CGFloat = 34
    static let hairline: CGFloat = 1

    static func rowSurface(in bounds: NSRect) -> NSRect {
        bounds.insetBy(dx: 3, dy: 1)
    }

    static let rowSurfaceRadius: CGFloat = 10

    /// A cubic superellipse approximation for masks that must match a
    /// `.continuous` layer corner. `CGPath(roundedRect:)` is circular and
    /// leaves a visible mismatch between the glass edge and its reveal mask.
    static func continuousRoundedPath(rect: CGRect, radius: CGFloat) -> CGPath {
        let r = min(max(0, radius), min(rect.width, rect.height) / 2)
        guard r > 0 else { return CGPath(rect: rect, transform: nil) }
        let control = r * 0.447_715
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + r),
            control1: CGPoint(x: rect.maxX - control, y: rect.minY),
            control2: CGPoint(x: rect.maxX, y: rect.minY + control)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addCurve(
            to: CGPoint(x: rect.maxX - r, y: rect.maxY),
            control1: CGPoint(x: rect.maxX, y: rect.maxY - control),
            control2: CGPoint(x: rect.maxX - control, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - r),
            control1: CGPoint(x: rect.minX + control, y: rect.maxY),
            control2: CGPoint(x: rect.minX, y: rect.maxY - control)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addCurve(
            to: CGPoint(x: rect.minX + r, y: rect.minY),
            control1: CGPoint(x: rect.minX, y: rect.minY + control),
            control2: CGPoint(x: rect.minX + control, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }

    static func capsuleRadius(forHeight height: CGFloat) -> CGFloat {
        max(0, height / 2)
    }

    static func controlRadius(forHeight height: CGFloat) -> CGFloat {
        min(nestedSurfaceRadius, capsuleRadius(forHeight: height))
    }
}

private final class PanelStatusBadge: NSTextField {
    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + 12, height: 20)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
}

@MainActor
protocol PanelSurface: NSView {
    var preferredWidth: CGFloat { get }
}

@MainActor
protocol FloatingContentMeasuring: NSView {
    var fittedContentHeight: CGFloat { get }
    var prefersFullFloatingHeight: Bool { get }
    var minimumFloatingContentHeight: CGFloat { get }
}

extension FloatingContentMeasuring {
    var prefersFullFloatingHeight: Bool { false }
    var minimumFloatingContentHeight: CGFloat { 0 }
}

enum PanelFont {
    private static var adjustment: CGFloat { Preferences.shared.values.textSizeAdjustment }
    private static func size(_ base: CGFloat) -> CGFloat { max(11, min(22, base + adjustment)) }
    static func system(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size(base), weight: weight)
    }
    static func monospaced(_ base: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size(base), weight: weight)
    }
    static var row: NSFont { .systemFont(ofSize: size(12.5)) }
    static var taskRow: NSFont { .systemFont(ofSize: size(13.5)) }
    static var rowEmphasised: NSFont { .systemFont(ofSize: size(12.5), weight: .semibold) }
    static var secondary: NSFont { .systemFont(ofSize: size(11.5)) }
    static var header: NSFont { .systemFont(ofSize: size(12), weight: .semibold) }
    static var group: NSFont { .systemFont(ofSize: size(11.5), weight: .semibold) }
    static var title: NSFont { .systemFont(ofSize: size(13), weight: .semibold) }
    static var floatingTitle: NSFont { .systemFont(ofSize: size(13), weight: .regular) }
}

enum PanelAnimation {
    static func run(
        reduceMotion: Bool,
        duration: TimeInterval = Motion.standard,
        _ changes: (NSAnimationContext) -> Void,
        completion: (() -> Void)? = nil
    ) {
        Motion.run(reduceMotion: reduceMotion, duration: duration,
                   changes: changes, completion: completion)
    }
}

enum RelativeTime {
    private static let lock = NSLock()
    private static var abbreviatedFormatters: [String: RelativeDateTimeFormatter] = [:]
    private static var namedFormatters: [String: RelativeDateTimeFormatter] = [:]
    private static var stampFormatters: [String: DateFormatter] = [:]

    private static func abbreviatedFormatter(for localeID: String) -> RelativeDateTimeFormatter {
        lock.lock()
        defer { lock.unlock() }
        if let cached = abbreviatedFormatters[localeID] { return cached }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        f.locale = Locale(identifier: localeID)
        abbreviatedFormatters[localeID] = f
        return f
    }

    private static func namedFormatter(for localeID: String) -> RelativeDateTimeFormatter {
        lock.lock()
        defer { lock.unlock() }
        if let cached = namedFormatters[localeID] { return cached }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        f.dateTimeStyle = .named
        f.locale = Locale(identifier: localeID)
        namedFormatters[localeID] = f
        return f
    }

    private static func stampFormatter(for localeID: String) -> DateFormatter {
        lock.lock()
        defer { lock.unlock() }
        if let cached = stampFormatters[localeID] { return cached }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.locale = Locale(identifier: localeID)
        stampFormatters[localeID] = f
        return f
    }

    static func short(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return L10n.tr("now") }
        return abbreviatedFormatter(for: L10n.locale.identifier).localizedString(for: date, relativeTo: now)
    }

    static func long(_ date: Date, now: Date = Date()) -> String {
        namedFormatter(for: L10n.locale.identifier).localizedString(for: date, relativeTo: now)
    }

    static func stamp(_ date: Date) -> String {
        stampFormatter(for: L10n.locale.identifier).string(from: date)
    }
}

/// Panel background: native vibrancy, or a flat themed fill where Reduce
/// Transparency or Increase Contrast is on (§11.4). The fill is drawn rather
/// than set on a layer so a dynamic
/// `NSColor` re-resolves when the effective appearance changes.
final class PanelBackdrop: NSView {
    var styleSheet: StyleSheet { didSet { applyStyle() } }
    var opaqueSurfaceColor: NSColor? { didSet { applyStyle() } }
    var usesSurfaceFill = false { didSet { applyStyle() } }
    var blendsWithinWindow = false {
        didSet {
            effect.blendingMode = blendsWithinWindow ? .withinWindow : .behindWindow
            applyStyle()
        }
    }
    var veilAlpha: CGFloat = 0 {
        didSet {
            veilLayer.opacity = Float(min(max(veilAlpha, 0), 1))
            applyStyle()
        }
    }

    /// `NSGlassEffectView` is deliberately not used as a detached background.
    /// AppKit only guarantees z-order for its `contentView`; using it behind
    /// arbitrary sibling controls made whole panel rows disappear on macOS 26.
    /// This view's contract is background-only, so vibrancy is the safe native
    /// material until panel content is hosted inside glass content views.
    private let effect = NSVisualEffectView()
    private let veilLayer = CALayer()

    init(
        styleSheet: StyleSheet,
        material: NSVisualEffectView.Material = .sidebar,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)
        wantsLayer = true
        effect.material = material
        effect.blendingMode = blendingMode
        effect.state = .followsWindowActiveState
        effect.autoresizingMask = [.width, .height]
        effect.frame = bounds
        addSubview(effect)
        veilLayer.actions = [
            "position": NSNull(), "bounds": NSNull(), "opacity": NSNull(),
            "backgroundColor": NSNull(),
        ]
        layer?.addSublayer(veilLayer)
        veilLayer.opacity = Float(min(max(veilAlpha, 0), 1))
        applyStyle()
    }

    override func layout() {
        super.layout()
        veilLayer.frame = bounds
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var prefersOpaque: Bool {
        styleSheet.reduceTransparency || styleSheet.increaseContrast
    }

    private var isInsideDetachedGlass = false

    private func applyStyle() {
        let hidden = prefersOpaque || usesSurfaceFill || isInsideDetachedGlass
        // A hidden NSVisualEffectView can still participate in the window's
        // compositor on macOS 26. Remove the child entirely while the parent
        // surface owns the material; reinsert it when the backdrop becomes a
        // standalone panel again.
        if hidden {
            effect.removeFromSuperview()
        } else if effect.superview !== self {
            effect.frame = bounds
            addSubview(effect, positioned: .below, relativeTo: nil)
        }
        veilLayer.isHidden = hidden
        veilLayer.backgroundColor = styleSheet.background.cgColor
        needsDisplay = true
    }

    private func resolveDetachedGlassVisibility() {
        var ancestor = superview
        var resolved = false
        while let view = ancestor {
            if view is FloatingPanelSurface || view is ChromeGlass {
                // The floating surface owns the one material that composites
                // against the document. Nested panel backdrops are detached
                // visual-effect siblings on macOS 26 and can blank the
                // document even when the outer surface uses the fallback, so
                // they stand down for both material modes.
                resolved = true
                break
            }
            ancestor = view.superview
        }
        isInsideDetachedGlass = resolved
        applyStyle()
    }

    static func resolveDetachedGlass(in root: NSView) {
        if let backdrop = root as? PanelBackdrop {
            backdrop.resolveDetachedGlassVisibility()
        }
        for child in root.subviews {
            resolveDetachedGlass(in: child)
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        resolveDetachedGlassVisibility()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resolveDetachedGlassVisibility()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isInsideDetachedGlass, prefersOpaque || usesSurfaceFill else { return }
        (opaqueSurfaceColor ?? (usesSurfaceFill ? styleSheet.surface : styleSheet.background)).setFill()
        dirtyRect.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelTableView: NSTableView {
    var onActivate: (() -> Void)?
    var onKeyEvent: ((NSEvent) -> Bool)?
    var onRowMouseDown: ((Int) -> Bool)?
    var onKeyDown: ((String) -> Bool)?
    var onMenu: ((Int) -> NSMenu?)?

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event) == true { return }
        guard let key = KeyBinding.key(for: event) else {
            super.keyDown(with: event)
            return
        }
        if onKeyDown?(key) == true { return }
        if key == "return", selectedRow >= 0 {
            onActivate?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onKeyEvent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if onRowMouseDown?(row) == true { return }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        return onMenu?(row)
    }
}

final class PanelOutlineView: NSOutlineView {
    var onActivate: ((Int) -> Void)?
    private(set) var isClickingDisclosure = false

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        isClickingDisclosure = row >= 0 && frameOfOutlineCell(atRow: row).contains(point)
        defer { isClickingDisclosure = false }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if KeyBinding.key(for: event) == "return", selectedRow >= 0 {
            onActivate?(selectedRow)
        } else {
            super.keyDown(with: event)
        }
    }
}

enum PanelList {
    static func makeScrollView(documentView: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.setAccessibilityRole(.scrollArea)
        scroll.documentView = documentView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    static func selectionRow(
        in tableView: NSTableView,
        owner: Any?,
        styleSheet: StyleSheet
    ) -> PanelSelectionRowView {
        let identifier = NSUserInterfaceItemIdentifier("panelSelectionRow")
        let view = tableView.makeView(withIdentifier: identifier, owner: owner) as? PanelSelectionRowView
            ?? PanelSelectionRowView()
        view.identifier = identifier
        view.styleSheet = styleSheet
        return view
    }

    static func makeTableView(identifier: String) -> PanelTableView {
        let table = PanelTableView()
        configure(table, identifier: identifier)
        table.setAccessibilityRole(.list)
        return table
    }

    static func makeOutlineView(identifier: String) -> PanelOutlineView {
        let outline = PanelOutlineView()
        outline.outlineTableColumn = configure(outline, identifier: identifier)
        outline.autoresizesOutlineColumn = false
        return outline
    }

    @discardableResult
    private static func configure(_ table: NSTableView, identifier: String) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.floatsGroupRows = false
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .default
        return column
    }

}

/// A container rather than a bare `NSTextField`: a table sets its cell views'
/// frames directly, so a cell view must keep its autoresizing translation on
/// and inset its own contents.
final class PanelGroupRowView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        label.font = PanelFont.group
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let leadingConstraint = label.leadingAnchor.constraint(
            equalTo: leadingAnchor, constant: PanelMetrics.inset
        )
        NSLayoutConstraint.activate([
            leadingConstraint,
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -PanelMetrics.inset),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        leading = leadingConstraint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(text: String, color: NSColor) {
        label.stringValue = text
        label.textColor = color
        setAccessibilityRole(.row)
        setAccessibilityLabel(text)
    }
}

final class ButtonAction: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) { self.handler = handler }

    @objc func fire(_ sender: Any?) { handler() }
}

enum PanelButton {
    private static let symbolConfiguration = NSImage.SymbolConfiguration(
        pointSize: 13,
        weight: .medium
    )

    static func symbol(
        _ name: String,
        label: String,
        action: ButtonAction,
        pointSize: CGFloat = 13,
        weight: NSFont.Weight = .medium,
        firesOnMouseDown: Bool = false
    ) -> NSButton {
        let symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: pointSize,
            weight: weight
        )
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(symbolConfiguration)
        let button = PanelSymbolButton(image: image ?? NSImage(), target: action, action: #selector(ButtonAction.fire(_:)))
        button.firesOnMouseDown = firesOnMouseDown
        button.isBordered = false
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageOnly
        button.focusRingType = .default
        button.setAccessibilityLabel(label)
        button.setAccessibilityRole(.button)
        button.toolTip = label
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    static func text(_ title: String, action: ButtonAction, isDefault: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: action, action: #selector(ButtonAction.fire(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = PanelFont.system(12)
        if isDefault { button.keyEquivalent = "\r" }
        button.focusRingType = .default
        button.setAccessibilityLabel(title)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    static func setImmediatePressHandler(
        on button: NSButton,
        _ handler: @escaping () -> Void
    ) {
        (button as? PanelSymbolButton)?.immediatePressHandler = handler
    }

    static func toggle(_ title: String, label: String, action: ButtonAction) -> NSButton {
        let button = NSButton(title: title, target: action, action: #selector(ButtonAction.fire(_:)))
        button.setButtonType(.pushOnPushOff)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = PanelFont.system(12)
        button.focusRingType = .default
        button.setAccessibilityLabel(label)
        button.setAccessibilityRole(.checkBox)
        button.toolTip = label
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }
}

private final class PanelSymbolButton: NSButton {
    var styleSheet: StyleSheet = .current
    var firesOnMouseDown = false
    var immediatePressHandler: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: max(28, size.width), height: max(28, size.height))
    }

    private var isHovered = false
    private var hoverTracking: NSTrackingArea?

    private var wash = Motion.SpringScalar(value: 0, perceptualDuration: Motion.hover)
    private var washDriver: Motion.SpringDriver?

    private var washTarget: CGFloat {
        guard isHovered, isEnabled else { return 0 }
        let boost = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        return isHighlighted ? (boost ? 0.18 : 0.12) : (boost ? 0.12 : 0.07)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(
            &hoverTracking,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]
        )
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        retargetWash()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        retargetWash()
    }

    override func mouseDown(with event: NSEvent) {
        animatePress(scale: 0.90, duration: Motion.pressIn)
        if firesOnMouseDown {
            guard isEnabled else { return }
            if let immediatePressHandler { immediatePressHandler() }
            else { _ = sendAction(action, to: target) }
            DispatchQueue.main.async { [weak self] in
                self?.animatePress(scale: 1, duration: Motion.pressOut)
            }
            return
        }
        defer { animatePress(scale: 1, duration: Motion.pressOut) }
        super.mouseDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        if let immediatePressHandler {
            immediatePressHandler()
            return true
        }
        return super.accessibilityPerformPress()
    }

    private func animatePress(scale: CGFloat, duration: TimeInterval) {
        wantsLayer = true
        let transform = CATransform3DMakeScale(scale, scale, 1)
        guard !styleSheet.reduceMotion else {
            layer?.transform = transform
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = layer?.presentation()?.transform ?? layer?.transform
        animation.toValue = transform
        animation.duration = duration
        animation.timingFunction = Motion.timing(.decelerate)
        layer?.transform = transform
        layer?.add(animation, forKey: "panel-button-press")
    }

    /// Press and enablement are the cell's state, not this view's, and the
    /// cell can change them without any setter here being called.  Rather than
    /// guess which mutations are observable, notice on the way to the screen
    /// that the wash is aimed at the wrong place: a redraw is exactly what
    /// those changes do cause, and this is the last moment before one.
    override func viewWillDraw() {
        super.viewWillDraw()
        if wash.target != washTarget { retargetWash() }
    }

    private func retargetWash() {
        // No theme motion, or nowhere for a display link to tick: arrive.
        guard !styleSheet.reduceMotion, let window,
              window.isVisible, window.screen != nil else {
            washDriver?.park()
            wash.snap(to: washTarget)
            needsDisplay = true
            return
        }
        wash.target(washTarget)
        let driver = washDriver ?? makeWashDriver()
        if !driver.arm() {
            wash.snap(to: washTarget)
            needsDisplay = true
        }
    }

    private func makeWashDriver() -> Motion.SpringDriver {
        let driver = Motion.SpringDriver(
            view: self,
            advance: { [weak self] dt in self?.wash.advance(dt: dt) ?? false },
            apply: { [weak self] in self?.needsDisplay = true }
        )
        washDriver = driver
        return driver
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        washDriver?.viewDidMoveToWindow(window: window)
    }

    deinit { washDriver?.park() }

    override func draw(_ dirtyRect: NSRect) {
        let alpha = wash.value
        if alpha > 0.001, isEnabled {
            (contentTintColor ?? .labelColor).withAlphaComponent(alpha).setFill()
            NSBezierPath(
                roundedRect: bounds.insetBy(dx: 2, dy: 2),
                xRadius: PanelMetrics.rowSurfaceRadius,
                yRadius: PanelMetrics.rowSurfaceRadius
            ).fill()
        }
        super.draw(dirtyRect)
    }
}

class MessageBarView: NSView {
    var styleSheet: StyleSheet { didSet { applyStyle() } }

    var message: String = "" {
        didSet {
            label.stringValue = message
            setAccessibilityLabel(message)
            invalidateIntrinsicContentSize()
        }
    }

    var fittedWidth: CGFloat {
        let labelWidth = ceil(label.attributedStringValue.size().width)
        let actionsWidth = ceil(actionStack.fittingSize.width)
        return PanelMetrics.inset + stripeWidth + labelWidth + 12 + actionsWidth + 8 + 28 + PanelMetrics.inset
    }

    var stripeColor: NSColor { didSet { needsDisplay = true } }

    var onDismiss: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private let statusLabel = PanelStatusBadge(labelWithString: "")
    private let actionStack = NSStackView()
    private var actions: [ButtonAction] = []
    private var closeButton: NSButton?
    private let stripeWidth: CGFloat = 2

    init(styleSheet: StyleSheet, stripeColor: NSColor) {
        self.styleSheet = styleSheet
        self.stripeColor = stripeColor
        super.init(frame: .zero)

        label.font = PanelFont.row
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)

        statusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = styleSheet.textFaint
        statusLabel.alignment = .center
        statusLabel.wantsLayer = true
        statusLabel.isHidden = true
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        actionStack.orientation = .horizontal
        actionStack.spacing = 4
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.addArrangedSubview(statusLabel)
        addSubview(actionStack)

        let dismiss = ButtonAction { [weak self] in self?.onDismiss?() }
        actions.append(dismiss)
        let close = PanelButton.symbol("xmark", label: L10n.tr("Dismiss"), action: dismiss)
        closeButton = close
        addSubview(close)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset + stripeWidth),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionStack.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            actionStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.leadingAnchor.constraint(equalTo: actionStack.trailingAnchor, constant: 8),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 28),
        ])

        setAccessibilityRole(.group)
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: PanelMetrics.barHeight)
    }

    override var acceptsFirstResponder: Bool { false }

    @discardableResult
    func addAction(_ title: String, handler: @escaping () -> Void) -> NSButton {
        let action = ButtonAction(handler)
        actions.append(action)
        let button = PanelButton.text(title, action: action)
        actionStack.addArrangedSubview(button)
        return button
    }

    @discardableResult
    func addSymbolAction(
        _ symbol: String,
        label: String,
        handler: @escaping () -> Void
    ) -> NSButton {
        let action = ButtonAction(handler)
        actions.append(action)
        let button = PanelButton.symbol(symbol, label: label, action: action)
        actionStack.addArrangedSubview(button)
        return button
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.isHidden = text.isEmpty
        statusLabel.setAccessibilityLabel(text)
    }

    func useReviewBarLayout() {
        label.font = PanelFont.system(12.5, weight: .medium)
        actionStack.spacing = 3
        invalidateIntrinsicContentSize()
    }

    func setActionSpacing(_ spacing: CGFloat, after button: NSButton) {
        actionStack.setCustomSpacing(spacing, after: button)
        invalidateIntrinsicContentSize()
    }

    func applyStyle() {
        label.textColor = styleSheet.text
        statusLabel.textColor = styleSheet.textFaint
        statusLabel.layer?.backgroundColor = styleSheet.text
            .withAlphaComponent(styleSheet.increaseContrast ? 0.11 : 0.06)
            .cgColor
        closeButton?.contentTintColor = styleSheet.textFaint
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        styleSheet.background.setFill()
        bounds.fill()
        styleSheet.text.withAlphaComponent(styleSheet.increaseContrast ? 0.08 : 0.035).setFill()
        bounds.fill()

        stripeColor.setFill()
        NSRect(x: 0, y: 0, width: stripeWidth, height: bounds.height).fill()

        styleSheet.rule.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: PanelMetrics.hairline).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }
}

@MainActor
final class PanelSegmentedControl: NSView {
    private let items: [String]
    var styleSheet: StyleSheet { didSet { applyStyle() } }
    private(set) var selectedIndex: Int
    var onChange: ((Int) -> Void)?

    static let controlHeight: CGFloat = 26
    private static let minimumSegmentWidth: CGFloat = 46
    private static let labelPadding: CGFloat = 20
    private static var labelFont: NSFont { PanelFont.system(11.5, weight: .semibold) }

    private static func trackRadius(forHeight height: CGFloat) -> CGFloat {
        max(5, min(8, PanelMetrics.capsuleRadius(forHeight: height) - 5))
    }

    private let backgroundLayer = CALayer()
    private let thumbLayer = CALayer()
    private var textLayers: [CATextLayer] = []
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var hoveredIndex: Int?
    private var isScrubbing = false
    private var thumbIdleColor: NSColor = .clear
    private var disabledIndices: Set<Int> = []
    private let naturalWidths: [CGFloat]

    override var intrinsicContentSize: NSSize {
        NSSize(width: naturalWidths.reduce(0, +), height: Self.controlHeight)
    }

    private var laidOutWidths: [CGFloat] {
        let natural = naturalWidths.reduce(0, +)
        guard natural > 0, bounds.width > 0 else { return naturalWidths }
        let scale = bounds.width / natural
        return naturalWidths.map { $0 * scale }
    }

    private func segmentOrigin(_ index: Int) -> CGFloat {
        laidOutWidths.prefix(index).reduce(0, +)
    }

    func setEnabled(_ enabled: Bool, forSegment index: Int) {
        guard items.indices.contains(index) else { return }
        if enabled { disabledIndices.remove(index) } else { disabledIndices.insert(index) }
        applySelectionColors()
    }

    func isEnabled(segment index: Int) -> Bool { !disabledIndices.contains(index) }

    init(items: [String], selectedIndex: Int = 0, styleSheet: StyleSheet) {
        self.items = items
        self.selectedIndex = min(max(selectedIndex, 0), max(0, items.count - 1))
        self.styleSheet = styleSheet
        self.naturalWidths = items.map { item in
            let width = (item as NSString).size(withAttributes: [.font: Self.labelFont]).width
            return max(Self.minimumSegmentWidth, ceil(width) + Self.labelPadding)
        }
        super.init(frame: .zero)
        wantsLayer = true

        backgroundLayer.cornerRadius = PanelMetrics.capsuleRadius(forHeight: Self.controlHeight)
        layer?.addSublayer(backgroundLayer)

        thumbLayer.cornerRadius = PanelMetrics.capsuleRadius(forHeight: Self.controlHeight) - 2
        layer?.addSublayer(thumbLayer)

        for item in items {
            let textLayer = CATextLayer()
            textLayer.alignmentMode = .center
            textLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            textLayer.string = item
            layer?.addSublayer(textLayer)
            textLayers.append(textLayer)
        }

        applyStyle()
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(items.joined(separator: "/"))
        setAccessibilityValue(items[selectedIndex])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setSelectedIndex(_ index: Int, animated: Bool = true) {
        let normalized = min(max(index, 0), max(0, items.count - 1))
        guard normalized != selectedIndex else { return }
        selectedIndex = normalized
        setAccessibilityValue(items[selectedIndex])
        updateThumb(animated: animated)
        applySelectionColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let widths = laidOutWidths
        backgroundLayer.frame = bounds
        backgroundLayer.cornerRadius = Self.trackRadius(forHeight: bounds.height)
        thumbLayer.frame = thumbFrame()
        thumbLayer.cornerRadius = Self.trackRadius(forHeight: bounds.height) - 2
        // A `CATextLayer` draws its first line from the *top* of its bounds, so
        // a layer sized to the control sits the label high inside the track —
        // which is what made every filter in the app look a point or two off
        // its thumb.  Give the layer exactly one line and centre that.
        let lineHeight = ceil(Self.labelFont.ascender - Self.labelFont.descender)
        var x: CGFloat = 0
        for (index, textLayer) in textLayers.enumerated() {
            let width = widths.element(at: index) ?? 0
            textLayer.frame = NSRect(
                x: x,
                y: ((bounds.height - lineHeight) / 2).rounded(),
                width: width,
                height: lineHeight
            )
            x += width
        }
        CATransaction.commit()
    }

    private func thumbFrame() -> NSRect {
        let widths = laidOutWidths
        return NSRect(
            x: segmentOrigin(selectedIndex) + 1,
            y: 1,
            width: max(0, (widths.element(at: selectedIndex) ?? 0) - 2),
            height: bounds.height - 2
        )
    }

    private func updateThumb(animated: Bool) {
        let target = thumbFrame()
        guard animated, !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = target
            CATransaction.commit()
            return
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.standard)
        CATransaction.setAnimationTimingFunction(Motion.timing(.structural))
        thumbLayer.frame = target
        CATransaction.commit()
    }

    private func applySelectionColors() {
        for (index, textLayer) in textLayers.enumerated() {
            let selected = index == selectedIndex
            textLayer.font = (selected
                ? Self.labelFont
                : PanelFont.system(11.5, weight: .medium)) as CTFont
            textLayer.fontSize = Self.labelFont.pointSize
            let alpha: CGFloat = disabledIndices.contains(index)
                ? (styleSheet.increaseContrast ? 0.45 : 0.30)
                : (selected ? 1 : dimmedAlpha(for: index))
            textLayer.foregroundColor = color(forSegment: index, selected: selected)
                .withAlphaComponent(alpha).cgColor
        }
    }

    private func color(forSegment index: Int, selected: Bool) -> NSColor {
        selected ? styleSheet.text : styleSheet.textSecondary
    }

    private func dimmedAlpha(for index: Int) -> CGFloat {
        let contrast = styleSheet.increaseContrast
        if isPointerInside, hoveredIndex == index { return contrast ? 0.92 : 0.78 }
        return contrast ? 0.82 : 0.62
    }

    private func applyStyle() {
        let contrast = styleSheet.increaseContrast
        backgroundLayer.backgroundColor = styleSheet.text
            .panelAlpha(0.06, increaseContrast: contrast).cgColor
        thumbIdleColor = styleSheet.text.panelAlpha(0.13, increaseContrast: contrast)
        thumbLayer.backgroundColor = thumbIdleColor.cgColor
        applySelectionColors()
        needsDisplay = true
    }

    private func setThumbPressed(_ pressed: Bool) {
        let contrast = styleSheet.increaseContrast
        let pressedColor = styleSheet.text.panelAlpha(
            contrast ? 0.22 : 0.18,
            increaseContrast: contrast
        )
        guard !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.transform = CATransform3DIdentity
            thumbLayer.backgroundColor = thumbIdleColor.cgColor
            CATransaction.commit()
            return
        }

        if pressed {
            let press = CABasicAnimation(keyPath: "transform")
            press.fromValue = thumbLayer.presentation()?.transform ?? thumbLayer.transform
            press.toValue = CATransform3DMakeScale(0.92, 0.92, 1)
            press.duration = ToolbarChromePolicy.pressInDuration
            press.timingFunction = ToolbarChromePolicy.timingFunction()
            let color = CABasicAnimation(keyPath: "backgroundColor")
            color.fromValue = thumbLayer.backgroundColor
            color.toValue = pressedColor.cgColor
            color.duration = ToolbarChromePolicy.pressInDuration
            thumbLayer.removeAnimation(forKey: "thumb-settle")
            thumbLayer.add(press, forKey: "thumb-press")
            thumbLayer.add(color, forKey: "thumb-press-color")
            thumbLayer.transform = CATransform3DMakeScale(0.92, 0.92, 1)
            thumbLayer.backgroundColor = pressedColor.cgColor
        } else {
            let from = thumbLayer.presentation()?.transform ?? thumbLayer.transform
            let settle = CAKeyframeAnimation(keyPath: "transform")
            settle.values = [
                NSValue(caTransform3D: from),
                NSValue(caTransform3D: CATransform3DMakeScale(1.06, 1.06, 1)),
                NSValue(caTransform3D: CATransform3DIdentity),
            ]
            settle.keyTimes = [0, 0.45, 1]
            settle.duration = Motion.standard
            settle.timingFunctions = [Motion.timing(.decelerate), Motion.timing(.easeOut)]
            let color = CABasicAnimation(keyPath: "backgroundColor")
            color.fromValue = thumbLayer.backgroundColor
            color.toValue = thumbIdleColor.cgColor
            color.duration = Motion.quick
            thumbLayer.removeAnimation(forKey: "thumb-press")
            thumbLayer.removeAnimation(forKey: "thumb-press-color")
            thumbLayer.add(settle, forKey: "thumb-settle")
            thumbLayer.add(color, forKey: "thumb-color-settle")
            thumbLayer.transform = CATransform3DIdentity
            thumbLayer.backgroundColor = thumbIdleColor.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(
            &trackingArea,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited]
        )
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        hoveredIndex = segment(at: convert(event.locationInWindow, from: nil).x)
        applySelectionColors()
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        hoveredIndex = nil
        applySelectionColors()
    }

    override func mouseDown(with event: NSEvent) {
        isScrubbing = true
        setThumbPressed(true)
        selectIfChanged(convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        hoveredIndex = segment(at: convert(event.locationInWindow, from: nil).x)
        applySelectionColors()
        selectIfChanged(convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        isScrubbing = false
        setThumbPressed(false)
        hoveredIndex = nil
        isPointerInside = bounds.contains(convert(event.locationInWindow, from: nil))
        selectIfChanged(convert(event.locationInWindow, from: nil).x)
        applySelectionColors()
    }

    private func segment(at x: CGFloat) -> Int {
        guard bounds.width > 0 else { return 0 }
        var offset: CGFloat = 0
        for (index, width) in laidOutWidths.enumerated() {
            offset += width
            if x < offset { return index }
        }
        return max(0, items.count - 1)
    }

    private func selectIfChanged(_ x: CGFloat) {
        let index = segment(at: x)
        guard !disabledIndices.contains(index) else { return }
        let previous = selectedIndex
        setSelectedIndex(index)
        if selectedIndex != previous {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            onChange?(selectedIndex)
        }
    }

    private func step(_ delta: Int) -> Bool {
        var candidate = selectedIndex + delta
        while items.indices.contains(candidate), disabledIndices.contains(candidate) {
            candidate += delta
        }
        guard items.indices.contains(candidate) else { return false }
        setSelectedIndex(candidate, animated: true)
        onChange?(selectedIndex)
        return true
    }

    override func accessibilityPerformIncrement() -> Bool { step(1) }

    override func accessibilityPerformDecrement() -> Bool { step(-1) }

    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        let radius = Self.trackRadius(forHeight: bounds.height)
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch KeyBinding.key(for: event) {
        case "left", "up":
            if step(-1) { return }
        case "right", "down", "space":
            if step(1) { return }
        default:
            break
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for textLayer in textLayers {
            textLayer.contentsScale = scale
        }
    }
}

@MainActor
final class PanelCheckbox: NSView {
    enum CheckState: Equatable { case off, on, mixed }

    enum Geometry {
        static let panelSide: CGFloat = 16
        static let hitInset: CGFloat = 6

        static let cornerRatio = RenderMetrics.taskBoxCornerRatio
        static let openStrokeRatio = RenderMetrics.taskBoxStrokeRatio
        static let checkStrokeRatio = RenderMetrics.taskTickStrokeRatio

        static let tick = RenderMetrics.taskTick
        static let dashInset: CGFloat = 0.28
    }

    var onToggle: (() -> Void)?
    var onPressChange: ((Bool) -> Void)?

    private var styleSheet: StyleSheet = .current
    private let borderLayer = CAShapeLayer()
    private let fillLayer = CAShapeLayer()
    private let checkLayer = CAShapeLayer()
    private let rippleLayer = CAShapeLayer()
    private let dashLayer = CAShapeLayer()
    private(set) var state: CheckState = .off
    private var isFilled: Bool { state != .off }
    private var isHovering = false
    private var isPressed = false
    private let side: CGFloat
    private let cornerRatio: CGFloat

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    init(side: CGFloat = Geometry.panelSide, cornerRatio: CGFloat = Geometry.cornerRatio) {
        self.side = side
        self.cornerRatio = cornerRatio
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        for layer in [fillLayer, borderLayer, rippleLayer, checkLayer, dashLayer] {
            layer.fillColor = NSColor.clear.cgColor
            layer.actions = ["position": NSNull(), "bounds": NSNull()]
            self.layer?.addSublayer(layer)
        }
        rippleLayer.opacity = 0
        focusRingType = .default
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityValue(L10n.tr("Unchecked"))
    }

    var hitBounds: NSRect {
        bounds.insetBy(dx: -Geometry.hitInset, dy: -Geometry.hitInset)
    }

    /// A view whose frame is the drawn box can still claim the slack around it:
    /// the superview hands every subview the point and lets each decide.  The
    /// gap to the label is wider than the inset, so nothing is stolen from it.
    /// `hitTest` reports the point in the *superview's* space (AppKit feeds
    /// the chain unconverted), and the box sits at an inset inside the row —
    /// testing it against `hitBounds` without the conversion would leave the
    /// actual drawn box unclickable and hand the whole row to selection.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        return hitBounds.contains(convert(point, from: superview)) ? self : nil
    }

    /// Gated on Full Keyboard Access for the same reason every AppKit control
    /// is: a view that accepts first responder becomes it on the click that
    /// presses it, and then wears a focus ring nobody asked for.  Ticking a
    /// task must not look like focusing a text field (§11.4).
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: -2.5, dy: -2.5) }

    override func drawFocusRingMask() {
        let rect = bounds.insetBy(dx: -2.5, dy: -2.5)
        let radius = side * cornerRatio + 2.5
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard KeyBinding.key(for: event) == "space" else {
            super.keyDown(with: event)
            return
        }
        performToggle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setStyleSheet(_ styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        applyVisual(animated: false)
    }

    func setChecked(_ checked: Bool, animated: Bool) {
        setState(checked ? .on : .off, animated: animated)
    }

    func setState(_ newState: CheckState, animated: Bool) {
        guard newState != state else { return }
        state = newState
        applyVisual(animated: animated)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = min(bounds.width, bounds.height)
        let inset = side * Geometry.openStrokeRatio / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = side * cornerRatio
        let box = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        for layer in [fillLayer, borderLayer, checkLayer, dashLayer, rippleLayer] {
            layer.frame = bounds
        }
        borderLayer.path = box
        fillLayer.path = box
        fillLayer.cornerRadius = radius

        checkLayer.path = Self.tickPath(side: side)
        checkLayer.lineWidth = side * Geometry.checkStrokeRatio
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        checkLayer.strokeStart = 0
        checkLayer.strokeEnd = state == .on ? 1 : 0

        dashLayer.path = Self.dashPath(side: side)
        dashLayer.lineWidth = side * Geometry.checkStrokeRatio
        dashLayer.lineCap = .round

        rippleLayer.path = box
        rippleLayer.lineWidth = max(1, side * Geometry.checkStrokeRatio * 0.9)
        rippleLayer.strokeColor = styleSheet.accent.cgColor
        CATransaction.commit()
    }

    private static func dashPath(side: CGFloat) -> CGPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: side * Geometry.dashInset, y: side / 2))
        path.line(to: NSPoint(x: side * (1 - Geometry.dashInset), y: side / 2))
        return path.cgPath
    }

    private static func tickPath(side: CGFloat) -> CGPath {
        let path = NSBezierPath()
        for (index, point) in Geometry.tick.enumerated() {
            let scaled = NSPoint(x: point.x * side, y: point.y * side)
            if index == 0 { path.move(to: scaled) } else { path.line(to: scaled) }
        }
        return path.cgPath
    }

    private var ringColor: NSColor {
        guard !(isHovering && !isFilled) else {
            let contrast = styleSheet.increaseContrast
            return styleSheet.accent.panelAlpha(contrast ? 1 : 0.85, increaseContrast: false)
        }
        return styleSheet.taskRingColor(checked: isFilled)
    }

    private func applyVisual(animated: Bool) {
        let side = min(bounds.width, bounds.height)
        let targetBorder = ringColor
        let targetFillAlpha: Float = isFilled ? 1 : (isHovering ? 0.09 : 0)
        let checkEnd: CGFloat = state == .on ? 1 : 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dashLayer.strokeColor = styleSheet.taskTickColor.cgColor
        checkLayer.strokeColor = styleSheet.taskTickColor.cgColor
        fillLayer.backgroundColor = styleSheet.taskFieldColor.cgColor
        CATransaction.commit()

        guard animated, !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in [fillLayer, checkLayer, borderLayer, dashLayer] { layer.removeAllAnimations() }
            borderLayer.strokeColor = targetBorder.cgColor
            borderLayer.lineWidth = side * Geometry.openStrokeRatio
            fillLayer.opacity = targetFillAlpha
            fillLayer.transform = CATransform3DIdentity
            checkLayer.strokeEnd = checkEnd
            checkLayer.opacity = Float(checkEnd)
            dashLayer.opacity = state == .mixed ? 1 : 0
            CATransaction.commit()
            return
        }

        let dashFade = CABasicAnimation(keyPath: "opacity")
        dashFade.fromValue = dashLayer.presentation()?.opacity ?? dashLayer.opacity
        dashFade.toValue = state == .mixed ? 1 : 0
        dashFade.duration = Motion.quick
        dashLayer.removeAllAnimations()
        dashLayer.add(dashFade, forKey: "dash-fade")
        dashLayer.opacity = state == .mixed ? 1 : 0

        let border = CABasicAnimation(keyPath: "strokeColor")
        border.fromValue = borderLayer.presentation()?.strokeColor ?? borderLayer.strokeColor
        border.toValue = targetBorder.cgColor
        border.duration = Motion.quick
        border.timingFunction = Motion.timing(.easeOut)
        borderLayer.strokeColor = targetBorder.cgColor
        borderLayer.lineWidth = side * Geometry.openStrokeRatio
        borderLayer.add(border, forKey: "border")

        if isFilled {
            let pop = Motion.pop(
                from: 0.7,
                overshoot: 1.07,
                duration: Motion.standard,
                travelAxis: CGVector(dx: 1, dy: 0),
                cornerRadius: bounds.height / 2
            )
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0
            fadeIn.toValue = 1
            fadeIn.duration = Motion.quick

            fillLayer.removeAllAnimations()
            fillLayer.add(pop, forKey: "fill-pop")
            fillLayer.add(fadeIn, forKey: "fill-fade")
            fillLayer.opacity = 1

            checkLayer.removeAllAnimations()
            if state == .on {
                let draw = CABasicAnimation(keyPath: "strokeEnd")
                draw.fromValue = 0
                draw.toValue = 1
                draw.duration = Motion.standard
                draw.timingFunction = Motion.timing(.easeOut)
                checkLayer.add(draw, forKey: "check-draw")
            }
            checkLayer.strokeEnd = checkEnd
            checkLayer.opacity = Float(checkEnd)
        } else {
            let retract = CABasicAnimation(keyPath: "strokeEnd")
            retract.fromValue = checkLayer.presentation()?.strokeEnd ?? 1
            retract.toValue = 0
            retract.duration = Motion.quick
            retract.timingFunction = Motion.timing(.easeOut)
            checkLayer.removeAllAnimations()
            checkLayer.add(retract, forKey: "check-retract")
            checkLayer.strokeEnd = 0
            checkLayer.opacity = 0

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fillLayer.presentation()?.opacity ?? fillLayer.opacity
            fade.toValue = targetFillAlpha
            fade.duration = Motion.quick
            fillLayer.removeAllAnimations()
            fillLayer.add(fade, forKey: "fill-fade-out")
            fillLayer.opacity = targetFillAlpha
        }
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateTransform(animated: true)
        onPressChange?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = hitBounds.contains(convert(event.locationInWindow, from: nil))
        guard inside != isPressed else { return }
        isPressed = inside
        updateTransform(animated: true)
        onPressChange?(isPressed)
    }

    override func mouseUp(with event: NSEvent) {
        let inside = hitBounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateTransform(animated: true)
        onPressChange?(false)
        if inside {
            performToggle()
        }
    }

    func performToggle() {
        state = state == .on ? .off : .on
        applyVisual(animated: true)
        setAccessibilityValue(state == .on ? L10n.tr("Checked") : (state == .mixed ? L10n.tr("Mixed") : L10n.tr("Unchecked")))
        if isFilled {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            pulseRipple()
        }
        onToggle?()
    }

    private func pulseRipple() {
        guard window != nil, !styleSheet.reduceMotion else {
            rippleLayer.opacity = 0
            return
        }
        rippleLayer.removeAllAnimations()
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.85
        scale.toValue = 1.6
        scale.duration = Motion.deliberate
        scale.timingFunction = Motion.timing(.structural)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.5
        fade.toValue = 0
        fade.duration = Motion.deliberate
        fade.timingFunction = Motion.timing(.easeOut)

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = Motion.deliberate
        rippleLayer.add(group, forKey: "ripple")
        rippleLayer.opacity = 0
    }

    private func updateTransform(animated: Bool) {
        let scale: CGFloat = isPressed ? 0.9 : (isHovering ? 1.06 : 1)
        let target = CATransform3DMakeScale(scale, scale, 1)
        guard animated, !styleSheet.reduceMotion else {
            layer?.removeAnimation(forKey: "press")
            layer?.transform = target
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = layer?.presentation()?.transform ?? layer?.transform
        animation.toValue = target
        animation.duration = isPressed
            ? ToolbarChromePolicy.pressInDuration
            : ToolbarChromePolicy.pressOutDuration
        animation.timingFunction = ToolbarChromePolicy.timingFunction()
        layer?.add(animation, forKey: "press")
        layer?.transform = target
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: hitBounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHovering else { return }
        isHovering = true
        applyVisual(animated: true)
        updateTransform(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovering else { return }
        isHovering = false
        applyVisual(animated: true)
        updateTransform(animated: true)
    }

    override func accessibilityPerformPress() -> Bool {
        performToggle()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisual(animated: false)
    }
}

final class PanelSelectionRowView: NSTableRowView {
    var styleSheet: StyleSheet = .current {
        didSet { needsDisplay = true }
    }

    override func drawBackground(in dirtyRect: NSRect) {
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let contrast = styleSheet.increaseContrast
        styleSheet.selection.panelAlpha(contrast ? 1 : 0.85, increaseContrast: false).setFill()
        NSBezierPath(
            roundedRect: PanelMetrics.rowSurface(in: bounds),
            xRadius: PanelMetrics.rowSurfaceRadius,
            yRadius: PanelMetrics.rowSurfaceRadius
        ).fill()
    }
}

@MainActor
final class PanelEmptyStateView: NSView {
    private let discLayer = CALayer()
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")

    var title: String { titleLabel.stringValue }
    var subtitle: String { subtitleLabel.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.contentTintColor = .clear
        addSubview(symbolView)

        discLayer.opacity = 0
        layer?.addSublayer(discLayer)

        titleLabel.font = PanelFont.system(12.5, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = PanelFont.secondary
        subtitleLabel.alignment = .center
        subtitleLabel.maximumNumberOfLines = 3
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        NSLayoutConstraint.activate([
            symbolView.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 36),
            symbolView.heightAnchor.constraint(equalToConstant: 36),
            titleLabel.topAnchor.constraint(equalTo: symbolView.bottomAnchor, constant: 14),
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            subtitleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            subtitleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let symbol = symbolView.alignmentRect(forFrame: symbolView.frame)
        discLayer.frame = NSRect(x: symbol.midX - 23, y: symbol.midY - 23, width: 46, height: 46)
        discLayer.cornerRadius = discLayer.bounds.width / 2
        CATransaction.commit()
    }

    func configure(symbol: String, title: String, subtitle: String, styleSheet: StyleSheet) {
        let contrast = styleSheet.increaseContrast
        discLayer.backgroundColor = styleSheet.textFaint
            .panelAlpha(0.12, increaseContrast: contrast).cgColor
        discLayer.opacity = 1

        symbolView.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: title
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        symbolView.contentTintColor = styleSheet.textSecondary

        titleLabel.stringValue = title
        titleLabel.textColor = styleSheet.text
        subtitleLabel.stringValue = subtitle
        subtitleLabel.textColor = styleSheet.textSecondary
        setAccessibilityRole(.group)
        setAccessibilityLabel(subtitle.isEmpty ? title : "\(title): \(subtitle)")
    }

    func install(in panel: NSView, over list: NSView, verticalBias: CGFloat = 1.0) {
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        panel.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: PanelMetrics.inset),
            trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -PanelMetrics.inset),
            NSLayoutConstraint(
                item: self, attribute: .centerY,
                relatedBy: .equal,
                toItem: list, attribute: .centerY,
                multiplier: verticalBias, constant: 0
            ),
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

struct SourceLineIndex {
    private let starts: [Int]

    init(text: String) {
        var starts: [Int] = [0]
        let string = text as NSString
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length),
                                   options: [.byLines, .substringNotRequired]) { _, _, enclosing, _ in
            let next = enclosing.location + enclosing.length
            if next < string.length { starts.append(next) }
        }
        self.starts = starts
    }

    func line(at offset: Int) -> Int {
        guard offset > 0 else { return 1 }
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }

    func caption(for range: NSRange) -> String {
        let first = line(at: range.location)
        let last = line(at: max(range.location, range.upperBound - 1))
        return first == last ? L10n.tr("Line %lld", first) : L10n.tr("Lines %lld–%lld", first, last)
    }
}

extension Command {
    var panelTitle: String {
        title.hasSuffix("…") ? String(title.dropLast()) : title
    }
}

extension Array {
    func element(at index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension NSView {
    var enclosingInspectorHost: InspectorHostView? {
        var candidate = superview
        while let view = candidate {
            if let host = view as? InspectorHostView { return host }
            candidate = view.superview
        }
        return nil
    }

    func installBackdrop(_ backdrop: PanelBackdrop) {
        backdrop.autoresizingMask = [.width, .height]
        backdrop.frame = bounds
        addSubview(backdrop)
    }
}
