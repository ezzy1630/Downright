import AppKit
import MarkdownCore

public final class GutterRailView: NSView {
    weak var textView: MarkdownTextView?

    private var markers: [(offset: Int, text: String, level: Int)] = []
    private var changeBars: [(kind: ChangeKind, range: NSRange)] = []
    private var headingMenuAction: HeadingMenuAction?
    private var trackingArea: NSTrackingArea?

    private static let markerInset: CGFloat = 8

    public override var isFlipped: Bool { true }

    public init(textView: MarkdownTextView) {
        self.textView = textView
        super.init(frame: .zero)
        // `clipsToBounds` defaults to *false* from macOS 14, and AppKit hands
        // `draw(_:)` a dirty rect that can be larger than the view during a
        // parent's `cacheDisplay(in:to:)`.  A rail that fills its dirty rect
        // unclipped therefore paints the page background over the entire
        // document — offscreen export, PDF, and the Quick Look thumbnail all
        // come out blank.  Clip, and fill `bounds`, never `dirtyRect`.
        clipsToBounds = true
        textView.gutterRail = self
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Document margin")
        setAccessibilityHelp("Heading level and change controls")
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Choose current heading level") { [weak self] in
                guard let self, let textView = self.textView else { return false }
                let offset = textView.primarySourceCaret ?? textView.topVisibleOffset
                let index = textView.hoveredHeadingIndex
                    ?? textView.parsedDocument.headings.lastIndex { $0.range.location <= offset }
                guard let index, index < textView.parsedDocument.headings.count else { return false }
                return self.presentHeadingMenu(for: index)
            },
            NSAccessibilityCustomAction(name: "Toggle current section fold") { [weak self] in
                guard let self, let textView = self.textView else { return false }
                let offset = textView.primarySourceCaret ?? textView.topVisibleOffset
                let index = textView.hoveredHeadingIndex
                    ?? textView.parsedDocument.headings.lastIndex { $0.range.location <= offset }
                guard let index, index < textView.parsedDocument.headings.count else { return false }
                textView.markdownDelegate?.markdownTextView(
                    textView,
                    didActivateHeadingAnchor: index,
                    modifiers: [.option]
                )
                return true
            },
        ])
        updateTrackingAreas()
    }

    public required init?(coder: NSCoder) { nil }

    public func reload() {
        guard let textView else { return }
        markers = textView.engine.gutterMarkers(document: textView.parsedDocument)
        changeBars = textView.changeMarks.map { ($0.kind, $0.range) }
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let textView else { return }
        let style = textView.styleSheet
        style.background.setFill()
        dirtyRect.intersection(bounds).fill()

        let visible = convert(textView.visibleRect, from: textView)

        if textView.mode == .source {
            drawLineNumbers(style: style, textView: textView)
        }

        let changeBarHeight = style.lineHeight
        for bar in changeBars {
            guard let rect = blockRect(for: bar.range, in: textView), rect.intersects(visible) else { continue }
            let color = style.changeColor(bar.kind)
            let height = max(changeBarHeight, rect.height)
            switch bar.kind {
            case .inserted:
                NSBezierPath(
                    roundedRect: NSRect(x: bounds.maxX - 5, y: rect.minY, width: 2.5, height: height),
                    xRadius: 1.25,
                    yRadius: 1.25
                ).fill(with: color)
            case .modified:
                color.setStroke()
                let path = NSBezierPath()
                path.lineWidth = 2
                path.setLineDash([3, 2], count: 2, phase: 0)
                path.move(to: NSPoint(x: bounds.maxX - 3.5, y: rect.minY))
                path.line(to: NSPoint(x: bounds.maxX - 3.5, y: rect.minY + height))
                path.stroke()
            case .deleted:
                let wedge = NSBezierPath()
                wedge.move(to: NSPoint(x: bounds.maxX - 7, y: rect.minY))
                wedge.line(to: NSPoint(x: bounds.maxX - 2, y: rect.minY + 4))
                wedge.line(to: NSPoint(x: bounds.maxX - 7, y: rect.minY + 8))
                wedge.close()
                color.setFill()
                wedge.fill()
            }
        }

        guard textView.mode != .source else { return }

        let activeIndex = activeHeadingIndex
        guard let index = textView.hoveredHeadingIndex ?? activeIndex,
              textView.parsedDocument.headings.indices.contains(index)
        else { return }
        let heading = textView.parsedDocument.headings[index]
        guard let rect = rowRect(for: heading.range, in: textView), rect.intersects(visible) else { return }

        let chip = headingChipRect(for: index, row: rect, in: textView)
        let title = headingChipTitle(for: heading, highlighted: textView.hoveredHeadingIndex == index)
        style.inlineCodeBackground.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()
        let size = title.size()
        title.draw(at: NSPoint(x: chip.minX + 5, y: chip.minY + (chip.height - size.height) / 2))

    }

    struct SourceRow {
        /// Only the first visual row of each physical source line is numbered.
        let number: Int?
        let midY: CGFloat
    }

    /// Row centers are in text-view coordinates. The visible text can use
    /// multiple fallback fonts; neither a prose line height nor the start of
    /// the next paragraph tells us where an individual wrap was drawn.
    func sourceRows(in visible: NSRect) -> [SourceRow] {
        guard let textView, textView.mode == .source, !visible.isEmpty,
              let layout = textView.textLayoutManager,
              let length = textView.textStorage?.length else { return [] }
        if length == 0 {
            guard let row = textView.rect(forOffset: 0), row.maxY > visible.minY,
                  row.minY < visible.maxY else { return [] }
            return [SourceRow(number: 1, midY: row.midY)]
        }

        let origin = textView.textContainerOrigin
        let viewport = NSRect(x: 0, y: max(0, visible.minY - origin.y),
                              width: visible.width, height: visible.height)
        layout.ensureLayout(for: viewport)
        let first = layout.textLayoutFragment(for: NSPoint(x: 1, y: viewport.minY))?.rangeInElement.location
            ?? layout.textViewportLayoutController.viewportRange?.location
        guard let first else { return [] }

        let document = textView.parsedDocument
        let map = textView.currentDisplayMap
        var rows: [SourceRow] = []
        layout.enumerateTextLayoutFragments(from: first, options: []) { fragment in
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            guard frame.minY < visible.maxY else { return false }
            guard fragment.state == .layoutAvailable, frame.maxY > visible.minY else { return true }
            let start = layout.offset(from: layout.documentRange.location, to: fragment.rangeInElement.location)
            guard start >= 0, start < length else { return true }
            let lines = fragment.textLineFragments
            // A single very long paragraph can itself span thousands of rows.
            var lower = 0, upper = lines.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if frame.minY + lines[middle].typographicBounds.maxY <= visible.minY {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            for line in lines[lower...] {
                let bounds = line.typographicBounds
                if frame.minY + bounds.minY >= visible.maxY { break }
                let range = line.characterRange
                // A blank physical paragraph still gets a number. An empty
                // trailing line fragment inside a nonempty paragraph does not.
                guard bounds.height > 0, range.location < length - start,
                      range.location == 0 || range.length > 0 else { continue }
                let offset = map.sourceOffset(forTextKit: start + range.location)
                guard offset >= 0, offset < length else { continue }
                let number: Int?
                if document.length == length {
                    let physicalLine = document.line(at: offset)
                    number = document.lineStarts[physicalLine - 1] == offset ? physicalLine : nil
                } else {
                    // The text view already owns the live paragraph index while
                    // a length-changing edit waits for its semantic parse.
                    let position = textView.sourcePosition(at: offset)
                    number = position.column == 1 ? position.line : nil
                }
                rows.append(SourceRow(number: number, midY: frame.minY + bounds.midY))
            }
            return true
        }
        return rows
    }

    private func drawLineNumbers(style: StyleSheet, textView: MarkdownTextView) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: style.monoFont(size: max(11, style.bodyFont().pointSize * 0.58)),
            .foregroundColor: style.marker.withAlphaComponent(0.72),
        ]
        let continuation = NSAttributedString(string: "↳", attributes: attributes)
        for row in sourceRows(in: textView.visibleRect) {
            let label = row.number.map { NSAttributedString(string: String($0), attributes: attributes) } ?? continuation
            let size = label.size()
            let center = convert(NSPoint(x: 0, y: row.midY), from: textView)
            label.draw(at: NSPoint(
                x: max(2, bounds.width - Self.markerInset - size.width),
                y: center.y - size.height / 2
            ))
        }
    }

    private var activeHeadingIndex: Int? {
        guard let textView, let caret = textView.primarySourceCaret else { return nil }
        return textView.parsedDocument.headings.firstIndex { $0.range.contains(offset: caret) }
    }

    private func rowRect(for range: NSRange, in textView: MarkdownTextView) -> NSRect? {
        guard let rect = textView.rect(forOffset: range.location) else { return nil }
        let converted = convert(rect, from: textView)
        return NSRect(x: 0, y: converted.minY, width: bounds.width, height: max(converted.height, 1))
    }

    private func headingChipTitle(
        for heading: HeadingNode,
        highlighted: Bool
    ) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let color = highlighted ? (textView?.styleSheet.accent ?? .controlAccentColor) : (textView?.styleSheet.textFaint ?? .secondaryLabelColor)
        return NSAttributedString(string: "H\(heading.level)", attributes: [
            .font: font,
            .foregroundColor: color,
        ])
    }

    private func headingChipRect(
        for index: Int,
        row: NSRect,
        in textView: MarkdownTextView
    ) -> NSRect {
        let heading = textView.parsedDocument.headings[index]
        let title = headingChipTitle(for: heading, highlighted: false)
        let size = title.size()
        return NSRect(
            x: bounds.maxX - Self.markerInset - size.width - 10,
            y: row.minY + max(0, (textView.styleSheet.lineHeight - 18) / 2),
            width: size.width + 10,
            height: 18
        )
    }

    func headingIndex(at point: NSPoint) -> Int? {
        guard let textView, textView.mode != .source else { return nil }
        guard let index = textView.hoveredHeadingIndex ?? activeHeadingIndex,
              textView.parsedDocument.headings.indices.contains(index),
              let row = rowRect(
                for: textView.parsedDocument.headings[index].range,
                in: textView
              )
        else { return nil }
        let chip = headingChipRect(for: index, row: row, in: textView)
        return chip.intersects(bounds) && chip.contains(point) ? index : nil
    }

    public override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect,
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    public override func mouseEntered(with event: NSEvent) {
        updateHeadingHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseMoved(with event: NSEvent) {
        updateHeadingHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        guard let textView, textView.hoveredHeadingIndex != nil else { return }
        textView.hoveredHeadingIndex = nil
        needsDisplay = true
    }

    private func updateHeadingHover(at point: NSPoint) {
        guard let textView else { return }
        let index = headingIndex(at: point)
        guard textView.hoveredHeadingIndex != index else { return }
        textView.hoveredHeadingIndex = index
        needsDisplay = true
        textView.needsDisplay = true
    }

    private func blockRect(for range: NSRange, in textView: MarkdownTextView) -> NSRect? {
        guard let start = textView.rect(forOffset: range.location) else { return nil }
        let last = textView.rect(forOffset: max(range.location, range.upperBound - 1)) ?? start
        let top = convert(start, from: textView)
        let bottom = convert(last, from: textView)
        let minY = min(top.minY, bottom.minY)
        let maxY = max(top.maxY, bottom.maxY)
        return NSRect(x: 0, y: minY, width: bounds.width, height: max(1, maxY - minY))
    }

    public override func mouseDown(with event: NSEvent) {
        guard let textView else { return }
        let point = convert(event.locationInWindow, from: nil)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        guard modifiers.isEmpty,
              let index = headingIndex(at: point),
              textView.parsedDocument.headings.indices.contains(index),
              let rect = rowRect(for: textView.parsedDocument.headings[index].range, in: textView),
              headingChipRect(for: index, row: rect, in: textView).contains(point)
        else { return }
        _ = presentHeadingMenu(for: index, at: point)
    }

    @discardableResult
    private func presentHeadingMenu(for index: Int, at requestedPoint: NSPoint? = nil) -> Bool {
        guard let textView,
              textView.parsedDocument.headings.indices.contains(index)
        else { return false }
        let action = HeadingMenuAction { [weak textView] level in
            guard let textView else { return }
            textView.markdownDelegate?.markdownTextView(
                textView, didRequestHeadingLevel: level, headingIndex: index
            )
        }
        headingMenuAction = action
        let menu = NSMenu(title: "Heading Level")
        for level in 1...6 {
            let item = NSMenuItem(title: "Heading \(level)", action: #selector(HeadingMenuAction.choose(_:)), keyEquivalent: "")
            item.target = action
            item.tag = level
            item.state = level == textView.parsedDocument.headings[index].level ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let body = NSMenuItem(title: "Body Text", action: #selector(HeadingMenuAction.chooseBody(_:)), keyEquivalent: "")
        body.target = action
        menu.addItem(body)
        let point: NSPoint
        if let requestedPoint {
            point = requestedPoint
        } else if let row = rowRect(for: textView.parsedDocument.headings[index].range, in: textView) {
            let chip = headingChipRect(for: index, row: row, in: textView)
            point = NSPoint(
                x: chip.midX,
                y: min(max(bounds.minY + 8, chip.maxY), bounds.maxY - 8)
            )
        } else {
            point = NSPoint(x: bounds.midX, y: bounds.midY)
        }
        menu.popUp(positioning: nil, at: point, in: self)
        return true
    }
}

private final class HeadingMenuAction: NSObject {
    private let handler: (Int?) -> Void
    init(_ handler: @escaping (Int?) -> Void) { self.handler = handler }
    @objc func choose(_ sender: NSMenuItem) { handler(sender.tag) }
    @objc func chooseBody(_ sender: NSMenuItem) { handler(nil) }
}

private extension NSBezierPath {
    func fill(with color: NSColor) {
        color.setFill()
        fill()
    }
}
