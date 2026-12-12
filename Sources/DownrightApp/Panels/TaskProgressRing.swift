import AppKit
import CoreText
import MarkdownCore
import MarkdownRender

final class TaskProgressRing: NSView {
    static let morphSide: CGFloat = 22
    var progress: (done: Int, total: Int) = (0, 0) {
        didSet {
            guard progress.done != oldValue.done || progress.total != oldValue.total else { return }
            let hadTasks = oldValue.total > 0
            animateArc(to: fraction)
            updateCount(animated: window != nil)
            let complete = isComplete
            if complete, !didCelebrateCompletion {
                didCelebrateCompletion = true
                celebrateCompletion()
            } else if !complete {
                didCelebrateCompletion = false
            }
            updateAccessibility()
            applyStyle()
            // The item's label and tooltip change when a document gains or
            // loses its plan; the toolbar caches both until it revalidates.
            if hadTasks != (progress.total > 0) { onVisibilityChange?(false) }
        }
    }

    var styleSheet: StyleSheet {
        didSet {
            applyStyle()
            needsLayout = true
        }
    }

    var isActive: Bool = false {
        didSet {
            guard isActive != oldValue else { return }
            updateCount(animated: window != nil)
            applyStyle(animated: true)
        }
    }

    var onActivate: (() -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?

    private enum Metrics {
        static let ring: CGFloat = 22
        static let control: CGFloat = PanelMetrics.toolbarControlSide
        static let lineWidth: CGFloat = 2.5
        static let plateRadius: CGFloat = PanelMetrics.surfaceRadius
        static let countSize: CGFloat = 9.5
    }

    private static let countFont = NSFont.monospacedDigitSystemFont(
        ofSize: Metrics.countSize, weight: .semibold
    )

    private let feedbackLayer = CALayer()
    private let glyphLayer = CALayer()
    private let discLayer = CAShapeLayer()
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let checkLayer = CAShapeLayer()
    private let countLayer = CATextLayer()
    private let pingLayer = CAShapeLayer()
    private var animatedFraction: CGFloat = 0
    private var didCelebrateCompletion = false
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var isPressedForFeedback = false

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: NSRect(x: 0, y: 0, width: Metrics.control, height: Metrics.control))
        wantsLayer = true

        feedbackLayer.opacity = 0
        layer?.insertSublayer(feedbackLayer, at: 0)
        glyphLayer.actions = ["position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(glyphLayer)
        for sub in [discLayer, trackLayer, arcLayer, checkLayer] {
            sub.fillColor = NSColor.clear.cgColor
            glyphLayer.addSublayer(sub)
        }
        pingLayer.fillColor = NSColor.clear.cgColor
        pingLayer.opacity = 0
        pingLayer.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull()]
        layer?.addSublayer(pingLayer)
        countLayer.alignmentMode = .center
        countLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        glyphLayer.addSublayer(countLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateAccessibility()
        updateCount(animated: false)
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Metrics.control, height: Metrics.control)
    }

    /// A toolbar lives inside the titlebar's draggable region. Explicitly
    /// claiming the pointer prevents a double-click on this custom NSView from
    /// leaking through to the titlebar and miniaturizing the window.
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feedbackLayer.frame = bounds.insetBy(dx: 1, dy: 1)
        feedbackLayer.cornerRadius = Metrics.plateRadius
        glyphLayer.frame = bounds
        placeLayers()
        CATransaction.commit()
    }

    private func placeLayers() {
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = (min(Metrics.ring, min(bounds.width, bounds.height)) - Metrics.lineWidth) / 2
        guard radius > 0 else { return }
        let square = NSRect(x: centre.x - radius, y: centre.y - radius,
                            width: radius * 2, height: radius * 2)

        for sub in [discLayer, trackLayer, arcLayer, checkLayer] { sub.frame = glyphLayer.bounds }

        pingLayer.frame = bounds
        pingLayer.lineWidth = Metrics.lineWidth

        discLayer.path = CGPath(
            ellipseIn: square.insetBy(dx: Metrics.lineWidth / 2, dy: Metrics.lineWidth / 2),
            transform: nil
        )

        let track = NSBezierPath()
        track.appendArc(withCenter: centre, radius: radius, startAngle: 0, endAngle: 360)
        trackLayer.path = track.cgPath
        trackLayer.lineWidth = Metrics.lineWidth
        pingLayer.path = track.cgPath

        let arc = NSBezierPath()
        arc.appendArc(withCenter: centre, radius: radius,
                      startAngle: 90, endAngle: 90 - 360, clockwise: true)
        arcLayer.path = arc.cgPath
        arcLayer.lineWidth = Metrics.lineWidth
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = animatedFraction

        checkLayer.path = Self.checkPath(in: square.insetBy(dx: radius * 0.34, dy: radius * 0.34))
        checkLayer.lineWidth = 1.8
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        checkLayer.strokeStart = 0
        checkLayer.strokeEnd = isComplete ? 1 : 0

        // A `CATextLayer` draws from the top of its bounds, so the count is
        // centred by giving the layer exactly one line and centring that —
        // not by nudging a taller box half a point at a time.  The frame spans
        // the glyph's full width so the centred numeral shares the arc's axis.
        let font = Self.countFont
        let lineHeight = ceil(font.ascender - font.descender)
        countLayer.frame = NSRect(
            x: 0,
            y: (centre.y - lineHeight / 2).rounded(),
            width: glyphLayer.bounds.width,
            height: lineHeight
        )
    }

    private static func checkPath(in rect: NSRect) -> CGPath {
        let path = NSBezierPath()
        for (index, unit) in PanelCheckbox.Geometry.tick.enumerated() {
            let point = NSPoint(x: rect.minX + unit.x * rect.width,
                                y: rect.minY + unit.y * rect.height)
            if index == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        return path.cgPath
    }

    private var fraction: CGFloat {
        guard progress.total > 0 else { return 0 }
        return min(1, max(0, CGFloat(progress.done) / CGFloat(progress.total)))
    }

    private var isComplete: Bool { progress.total > 0 && progress.done >= progress.total }

    private var remaining: Int { max(0, progress.total - progress.done) }

    private var countText: String {
        guard progress.total > 0, !isComplete, !isActive else { return "" }
        return remaining > 99 ? "99+" : "\(remaining)"
    }

    var countTextForTesting: String { countText }

    private func applyStyle(animated: Bool = false) {
        CATransaction.begin()
        if animated, !styleSheet.reduceMotion, window != nil {
            CATransaction.setAnimationDuration(Motion.quick)
            CATransaction.setAnimationTimingFunction(Motion.timing(.easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        defer { CATransaction.commit() }

        let contrast = styleSheet.increaseContrast
        let complete = isComplete
        let hasTasks = progress.total > 0

        feedbackLayer.backgroundColor = FloatingPanelSurface.glassTint(styleSheet).cgColor
        feedbackLayer.borderWidth = contrast ? 1 : 0.5
        feedbackLayer.borderColor = styleSheet.text
            .panelAlpha(contrast ? 0.55 : 0.18, increaseContrast: false).cgColor

        discLayer.fillColor = styleSheet.accent
            .panelAlpha(isActive ? 0.13 : 0, increaseContrast: contrast).cgColor
        discLayer.opacity = isActive ? 1 : 0

        trackLayer.strokeColor = isActive
            ? styleSheet.accent.panelAlpha(0.34, increaseContrast: contrast).cgColor
            : styleSheet.text.panelAlpha(hasTasks ? 0.20 : 0.12, increaseContrast: contrast).cgColor
        trackLayer.opacity = 1

        arcLayer.strokeColor = styleSheet.accent.cgColor
        arcLayer.opacity = animatedFraction > 0 ? 1 : 0

        checkLayer.strokeColor = styleSheet.accent.cgColor
        checkLayer.opacity = complete ? 1 : 0

        countLayer.foregroundColor = (contrast ? styleSheet.text : styleSheet.textSecondary).cgColor
        countLayer.font = Self.countFont as CTFont
        countLayer.fontSize = Metrics.countSize
    }

    private func animateArc(to target: CGFloat) {
        let previous = animatedFraction
        animatedFraction = target
        guard !styleSheet.reduceMotion, window != nil else {
            arcLayer.removeAnimation(forKey: "arc")
            arcLayer.strokeEnd = target
            arcLayer.opacity = target > 0 ? 1 : 0
            return
        }
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = arcLayer.presentation()?.strokeEnd ?? previous
        animation.toValue = target
        animation.duration = Motion.standard
        animation.timingFunction = Motion.timing(.decelerate)
        arcLayer.add(animation, forKey: "arc")
        arcLayer.strokeEnd = target
        arcLayer.opacity = target > 0 ? 1 : 0
    }

    private func updateCount(animated: Bool) {
        let text = countText
        guard countLayer.string as? String != text else { return }
        guard animated, !styleSheet.reduceMotion else {
            countLayer.removeAnimation(forKey: "count")
            countLayer.string = text
            return
        }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.quick
        countLayer.add(fade, forKey: "count")
        countLayer.string = text
    }

    private func celebrateCompletion() {
        guard !styleSheet.reduceMotion, window != nil else {
            checkLayer.strokeEnd = 1
            checkLayer.opacity = 1
            return
        }
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.beginTime = CACurrentMediaTime() + Motion.quick
        draw.duration = Motion.standard
        draw.timingFunction = Motion.timing(.easeOut)
        draw.fillMode = .backwards
        checkLayer.removeAnimation(forKey: "completion-check")
        checkLayer.add(draw, forKey: "completion-check")
        checkLayer.strokeEnd = 1
        checkLayer.opacity = 1

        let pop = Motion.pop(
            from: 0.9,
            overshoot: 1.08,
            duration: Motion.deliberate,
            travelAxis: CGVector(dx: 0, dy: 1)
        )
        pop.beginTime = CACurrentMediaTime() + Motion.quick
        pop.fillMode = .backwards
        glyphLayer.add(pop, forKey: "completion-pop")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(&trackingArea, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited])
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
    }

    override func mouseDragged(with event: NSEvent) {
        setPressedFeedback(bounds.contains(convert(event.locationInWindow, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside {
            releasePressedFeedbackForActivation()
            playReleaseMoment()
            onActivate?()
        } else {
            setPressedFeedback(false)
        }
    }

    private func playReleaseMoment() {
        guard !styleSheet.reduceMotion, window != nil else {
            glyphLayer.transform = CATransform3DIdentity
            return
        }

        let pop = Motion.pop(
            from: ToolbarChromePolicy.ringPressedScale,
            overshoot: 1.08,
            travelAxis: CGVector(dx: 0, dy: 1),
            cornerRadius: Metrics.plateRadius
        )
        glyphLayer.removeAnimation(forKey: "press-transform")
        glyphLayer.add(pop, forKey: "press-transform")
        glyphLayer.transform = CATransform3DIdentity

        pingLayer.removeAnimation(forKey: "ping-grow")
        pingLayer.removeAnimation(forKey: "ping-fade")
        pingLayer.strokeColor = styleSheet.accent.cgColor
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak pingLayer] in
            pingLayer?.opacity = 0
            pingLayer?.transform = CATransform3DIdentity
        }
        CATransaction.setDisableActions(true)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1
        grow.toValue = 2.1
        grow.duration = Motion.deliberate
        grow.timingFunction = Motion.timing(.structural)
        pingLayer.add(grow, forKey: "ping-grow")
        pingLayer.transform = CATransform3DMakeScale(2.1, 2.1, 1)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.5
        fade.toValue = 0
        fade.duration = Motion.deliberate
        fade.timingFunction = Motion.timing(.easeOut)
        pingLayer.add(fade, forKey: "ping-fade")
        pingLayer.opacity = 0
        CATransaction.commit()
    }

    /// Gated on Full Keyboard Access, like every AppKit control that is not a
    /// text field.  Without the gate the window makes the ring first responder
    /// on the click that opens the panel, and the ring then wears a system
    /// focus ring — a cobalt rectangle around the one round glyph in the
    /// toolbar, which is what made the button look mis-placed.
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 1) }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1),
            xRadius: Metrics.plateRadius, yRadius: Metrics.plateRadius
        ).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch KeyBinding.key(for: event) {
        case "space", "return":
            playReleaseMoment()
            onActivate?()
        default:
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        playReleaseMoment()
        onActivate?()
        return true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private func setPressedFeedback(_ pressed: Bool) {
        guard pressed != isPressedForFeedback else { return }
        isPressedForFeedback = pressed
        refreshInteractionFeedback(animated: true)
        updatePressTransform(animated: true)
    }

    private func releasePressedFeedbackForActivation() {
        guard isPressedForFeedback else { return }
        isPressedForFeedback = false
        refreshInteractionFeedback(animated: true)
    }

    private func refreshInteractionFeedback(animated: Bool) {
        let state: ToolbarChromePolicy.InteractionState =
            isPressedForFeedback || isPointerInside ? .hover : .idle
        let targetOpacity = ToolbarChromePolicy.feedbackOpacity(
            for: state,
            increaseContrast: styleSheet.increaseContrast
        )
        animateFeedbackOpacity(to: targetOpacity, animated: animated)
    }

    private func animateFeedbackOpacity(to opacity: Float, animated: Bool) {
        guard animated, !styleSheet.reduceMotion else {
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
        let scale = isPressedForFeedback ? ToolbarChromePolicy.ringPressedScale : 1
        let transform = CATransform3DMakeScale(scale, scale, 1)
        guard animated, !styleSheet.reduceMotion else {
            glyphLayer.transform = transform
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = glyphLayer.presentation()?.transform ?? glyphLayer.transform
        animation.toValue = transform
        animation.duration = isPressedForFeedback
            ? ToolbarChromePolicy.pressInDuration
            : ToolbarChromePolicy.pressOutDuration
        animation.timingFunction = ToolbarChromePolicy.timingFunction()
        glyphLayer.add(animation, forKey: "press-transform")
        glyphLayer.transform = transform
    }

    private func updateAccessibility() {
        guard progress.total > 0 else {
            setAccessibilityLabel(L10n.tr("No tasks"))
            setAccessibilityValueDescription(L10n.tr("No tasks"))
            toolTip = L10n.tr("No tasks — Open Tasks")
            return
        }
        let progressLabel = L10n.tr("%lld of %lld tasks complete", progress.done, progress.total)
        let tail = isComplete
            ? L10n.tr("all done")
            : (remaining == 1 ? L10n.tr("1 left") : L10n.tr("%lld left", remaining))
        setAccessibilityLabel(progressLabel)
        setAccessibilityValueDescription(progressLabel)
        toolTip = L10n.tr("%@, %@ — Open Tasks", progressLabel, tail)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        countLayer.contentsScale = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}
