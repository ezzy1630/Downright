import AppKit
import MarkdownCore
import MarkdownRender
import QuartzCore

@MainActor
final class TaskSectionBarView: NSView {
    var segments: [TaskWorklist.Segment] = [] {
        didSet {
            var weight: CGFloat = 0
            precedingWeights = segments.map { segment in
                defer { weight += CGFloat(segment.weight) }
                return weight
            }
            refreshVisibleLayers()
            placeSegments(animated: window != nil)
            updateAccessibility()
        }
    }

    var styleSheet: StyleSheet {
        didSet { applyStyle() }
    }

    var onSelectSegment: ((Int) -> Void)?

    static let barHeight: CGFloat = 3
    static let hitHeight: CGFloat = 12
    static let gap: CGFloat = 2

    private struct SegmentLayers {
        let index: Int
        let track = CALayer()
        let fill = CALayer()
    }

    private var segmentLayers: [SegmentLayers] = []
    private var precedingWeights: [CGFloat] = []
    private var trackingAreaRef: NSTrackingArea?
    private var hoveredIndex: Int? {
        didSet {
            guard hoveredIndex != oldValue else { return }
            applyStyle()
            placeSegments(animated: window != nil, duration: Motion.quick)
        }
    }
    private var pressedIndex: Int? {
        didSet {
            guard pressedIndex != oldValue else { return }
            placeSegments(animated: window != nil, duration: Motion.quick)
        }
    }
    private var keyboardIndex = 0

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.hitHeight)
    }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(L10n.tr("Progress by section"))
        focusRingType = .default
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        refreshVisibleLayers()
        placeSegments(animated: false)
    }

    private func segmentFrame(for index: Int) -> NSRect {
        let count = segments.count
        guard count > 0, index < count else { return .zero }
        let gaps = CGFloat(count - 1) * Self.gap
        let available = max(0, bounds.width - gaps)
        let x = available * precedingWeights[index] + CGFloat(index) * Self.gap
        let width = max(Self.barHeight, available * CGFloat(segments[index].weight))
        let height = barHeight(for: index)
        let y = (bounds.height - height) / 2
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func barHeight(for index: Int) -> CGFloat {
        if index == pressedIndex { return Self.barHeight - 1 }
        if index == hoveredIndex { return Self.barHeight + 1.5 }
        return Self.barHeight
    }

    private func hitSegment(at point: NSPoint) -> Int? {
        guard !segments.isEmpty else { return nil }
        for index in segmentLayers.map(\.index)
        where segmentFrame(for: index).insetBy(dx: -Self.gap / 2, dy: -4).contains(point) {
            return index
        }
        return nil
    }

    private func refreshVisibleLayers() {
        let visible = segments.indices.filter { segmentFrame(for: $0).intersects(bounds) }
        guard visible != segmentLayers.map(\.index) else { return }
        for pair in segmentLayers {
            pair.track.removeFromSuperlayer()
            pair.fill.removeFromSuperlayer()
        }
        segmentLayers = visible.map { index in
            let pair = SegmentLayers(index: index)
            for layer in [pair.track, pair.fill] {
                layer.cornerRadius = PanelMetrics.capsuleRadius(forHeight: Self.barHeight)
                self.layer?.addSublayer(layer)
            }
            return pair
        }
        applyStyle()
    }

    private func placeSegments(animated: Bool, duration: TimeInterval = Motion.deliberate) {
        CATransaction.begin()
        if animated, !styleSheet.reduceMotion {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(Motion.timing(.structural))
        } else {
            CATransaction.setDisableActions(true)
        }
        let firstStart = CACurrentMediaTime() + 0.02
        for pair in segmentLayers {
            let index = pair.index
            let frame = segmentFrame(for: index)
            if animated, !styleSheet.reduceMotion, index > 0 {
                let start = firstStart + CGFloat(index) * Motion.previewStagger
                pair.track.setValue(start, forKey: "kCATransactionAnimationStartTime")
                pair.fill.setValue(start, forKey: "kCATransactionAnimationStartTime")
            }
            let radius = PanelMetrics.capsuleRadius(forHeight: frame.height)
            pair.track.cornerRadius = radius
            pair.fill.cornerRadius = radius
            pair.track.frame = frame
            // The fill keeps a minimum stub as soon as anything is done — a
            // full round cap, not a square sliver.  At zero the layer hides
            // outright: a 0-wide layer with a capsule corner radius still
            // rasterises its two semicircles, which meet as an hourglass
            // sliver in the gap between segments.
            let fraction = CGFloat(segments[index].completion)
            let fillWidth = fraction > 0 ? max(frame.height, frame.width * fraction) : 0
            pair.fill.isHidden = fillWidth == 0
            pair.fill.frame = NSRect(
                x: frame.minX, y: frame.minY, width: fillWidth, height: frame.height
            )
        }
        CATransaction.commit()
    }

    private func applyStyle() {
        let contrast = styleSheet.increaseContrast
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pair in segmentLayers {
            let index = pair.index
            let hovered = index == hoveredIndex
            pair.track.backgroundColor = styleSheet.text
                .panelAlpha(hovered ? 0.26 : 0.16, increaseContrast: contrast).cgColor
            pair.fill.backgroundColor = styleSheet.accent.cgColor
            pair.fill.opacity = 1
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(
            &trackingAreaRef,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow]
        )
    }

    override func mouseMoved(with event: NSEvent) {
        let index = hitSegment(at: convert(event.locationInWindow, from: nil))
        guard index != hoveredIndex else { return }
        hoveredIndex = index
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    override func mouseDown(with event: NSEvent) {
        pressedIndex = hitSegment(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let index = hitSegment(at: convert(event.locationInWindow, from: nil))
        if let index, index == pressedIndex { onSelectSegment?(index) }
        pressedIndex = nil
    }

    override func resetCursorRects() {
        for index in segmentLayers.map(\.index) {
            addCursorRect(segmentFrame(for: index).insetBy(dx: 0, dy: -4), cursor: .pointingHand)
        }
    }

    override var acceptsFirstResponder: Bool { !segments.isEmpty }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: keyboardIndex = max(0, keyboardIndex - 1)
        case 124: keyboardIndex = min(max(0, segments.count - 1), keyboardIndex + 1)
        case 36, 49:
            guard segments.indices.contains(keyboardIndex) else { return }
            onSelectSegment?(keyboardIndex)
        default: super.keyDown(with: event); return
        }
        setNeedsDisplay(bounds)
    }

    private func updateAccessibility() {
        let done = segments.reduce(0) { $0 + $1.doneCount }
        let total = segments.reduce(0) { $0 + $1.taskCount }
        setAccessibilityValue(total > 0 ? L10n.tr("%lld of %lld tasks done", done, total) : L10n.tr("No tasks"))
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        segments.indices.map { index in
            let segment = segments[index]
            let action = NSAccessibilityCustomAction(
                name: "Open \(segment.title)",
                handler: { [weak self] in self?.onSelectSegment?(index); return true }
            )
            return action
        }
    }
}
