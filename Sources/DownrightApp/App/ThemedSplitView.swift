import AppKit
import MarkdownRender

final class ThemedSplitView: NSSplitView, NSSplitViewDelegate {
    private enum Grip {
        static let length: CGFloat = 26
        static let slop: CGFloat = 3
    }

    var styleSheet: StyleSheet {
        didSet { needsDisplay = true }
    }

    private let minimumPaneLength: CGFloat
    private var hoveredBand: NSRect?
    private var hoverTracking: NSTrackingArea?

    init(styleSheet: StyleSheet, isVertical: Bool = true, minimumPaneLength: CGFloat = 0) {
        self.styleSheet = styleSheet
        self.minimumPaneLength = minimumPaneLength
        super.init(frame: .zero)
        self.isVertical = isVertical
        dividerStyle = .thin
        if minimumPaneLength > 0 { delegate = self }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        let available = max(0, (isVertical ? bounds.width : bounds.height) - dividerThickness)
        let minimum = min(minimumPaneLength, available / 2)
        return min(available - minimum, max(minimum, proposedPosition))
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let panes = arrangedSubviews
        guard panes.count == 2 else {
            panes.first?.frame = bounds
            return
        }
        let available = max(0, (isVertical ? bounds.width : bounds.height) - dividerThickness)
        let previousAvailable = (isVertical ? oldSize.width : oldSize.height) - dividerThickness
        let firstLength = isVertical ? panes[0].frame.width : panes[0].frame.height
        let fraction = previousAvailable > 0 ? firstLength / previousAvailable : 0.5
        let resolvedLength = self.splitView(self, constrainSplitPosition: available * fraction, ofSubviewAt: 0)
        let secondLength = max(0, available - resolvedLength)
        if isVertical {
            panes[0].frame = NSRect(x: 0, y: 0, width: resolvedLength, height: bounds.height)
            panes[1].frame = NSRect(x: resolvedLength + dividerThickness, y: 0,
                                    width: secondLength, height: bounds.height)
        } else {
            panes[0].frame = NSRect(x: 0, y: 0, width: bounds.width, height: resolvedLength)
            panes[1].frame = NSRect(x: 0, y: resolvedLength + dividerThickness,
                                    width: bounds.width, height: secondLength)
        }
    }

    override var dividerColor: NSColor { styleSheet.rule }

    override func drawDivider(in rect: NSRect) {
        super.drawDivider(in: rect)
        guard let hoveredBand, hoveredBand.intersects(rect) else { return }
        styleSheet.marker.setFill()
        let grip = gripRect(in: rect)
        let radius = min(grip.width, grip.height) / 2
        NSBezierPath(roundedRect: grip, xRadius: radius, yRadius: radius).fill()
    }

    private func gripRect(in divider: NSRect) -> NSRect {
        if isVertical {
            let height = min(Grip.length, divider.height)
            return NSRect(
                x: divider.minX, y: divider.midY - height / 2,
                width: divider.width, height: height
            )
        }
        let width = min(Grip.length, divider.width)
        return NSRect(
            x: divider.midX - width / 2, y: divider.minY,
            width: width, height: divider.height
        )
    }

    private var dividerBands: [NSRect] {
        let panes = arrangedSubviews.filter { !isSubviewCollapsed($0) }
        guard panes.count > 1 else { return [] }
        return zip(panes, panes.dropFirst()).map { lead, follow in
            if isVertical {
                let start = min(lead.frame.maxX, follow.frame.minX)
                let end = max(lead.frame.maxX, follow.frame.minX)
                return NSRect(
                    x: start, y: bounds.minY,
                    width: max(dividerThickness, end - start), height: bounds.height
                )
            }
            let start = min(lead.frame.maxY, follow.frame.minY)
            let end = max(lead.frame.maxY, follow.frame.minY)
            return NSRect(
                x: bounds.minX, y: start,
                width: bounds.width, height: max(dividerThickness, end - start)
            )
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Remove only our own: `NSSplitView` installs areas of its own for the
        // divider cursor, and clearing the lot takes the resize cursor with it.
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHover(at: nil)
    }

    private func updateHover(at point: NSPoint?) {
        let band = point.flatMap { location in
            dividerBands.first {
                $0.insetBy(
                    dx: isVertical ? -Grip.slop : 0,
                    dy: isVertical ? 0 : -Grip.slop
                ).contains(location)
            }
        }
        guard band != hoveredBand else { return }
        hoveredBand = band
        needsDisplay = true
    }
}
