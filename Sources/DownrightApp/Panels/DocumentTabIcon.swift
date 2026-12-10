import AppKit
import MarkdownCore
import MarkdownRender

/// The shapes a document opens with, for drawing it very small.
struct DocumentSketch: Equatable {
    enum Kind: Equatable {
        case title, heading, text, item, task(isDone: Bool), quote, callout(CalloutKind), code, table, picture

        /// Whether the two could be lines of one block.
        func isLike(_ other: Kind) -> Bool {
            if case .task = self, case .task = other { return true }
            return self == other
        }
    }

    struct Row: Equatable {
        var kind: Kind
        /// Part of the text column the line fills.
        var width: CGFloat = 1
    }

    /// More than the icon can show, so none are missing from it.
    private static let limit = 12
    private static let lineLength: CGFloat = 60

    private(set) var rows: [Row] = []

    init() {}

    init(_ document: ParsedDocument) {
        for block in document.root.children {
            guard rows.count < Self.limit else { break }
            switch block.content {
            case .heading(let level):
                // Set larger, so a line of it holds less.
                let isTitle = level == 1
                add(isTitle ? .title : .heading, length: block.contentRange.length * (isTitle ? 3 : 2))
            case .paragraph:
                if Self.isPicture(block.inlines.first) { addPicture() } else { addLines(.text, of: block, upTo: 3) }
            case .htmlBlock:
                let source = Self.opening(of: block.range, in: document)
                if source.contains("<img") || source.contains("<picture") { addPicture() }
            case .blockQuote:
                addLines(.quote, of: block, upTo: 2)
            case .callout(let kind, _):
                addLines(.callout(kind), of: block, upTo: 3)
            case .list:
                for item in block.children.prefix(5) {
                    guard case .listItem(_, let checkbox) = item.content else { continue }
                    add(checkbox.map { .task(isDone: $0.isChecked) } ?? .item, length: item.contentRange.length)
                }
            case .codeBlock, .mermaid, .mathBlock:
                let lines = Self.opening(of: block.contentRange, in: document).split(separator: "\n")
                for line in lines.prefix(3) { add(.code, length: line.count + 8) }
            case .table(let table):
                for _ in table.rows.prefix(4) { rows.append(Row(kind: .table)) }
            case .document, .listItem, .thematicBreak, .frontMatter, .footnoteDefinition:
                break
            }
        }
        rows = Array(rows.prefix(Self.limit))
    }

    /// A block can be most of a very large file.
    private static func opening(of range: NSRange, in document: ParsedDocument) -> String {
        document.substring(NSRange(location: range.location, length: min(range.length, 1_000)))
    }

    private mutating func add(_ kind: Kind, length: Int) {
        rows.append(Row(kind: kind, width: min(1, max(0.25, CGFloat(length) / Self.lineLength))))
    }

    private mutating func addLines(_ kind: Kind, of block: MDBlock, upTo limit: Int) {
        var length = block.contentRange.length
        for _ in 0..<limit where length > 0 {
            add(kind, length: length)
            length -= Int(Self.lineLength)
        }
    }

    /// A row of badges is one picture.
    private mutating func addPicture() {
        if rows.last?.kind != .picture { rows.append(Row(kind: .picture)) }
    }

    private static func isPicture(_ span: InlineSpan?) -> Bool {
        switch span?.kind {
        case .image: return true
        case .link: return isPicture(span?.children.first)
        default: return false
        }
    }
}

/// A page showing the shape of the document's own first lines, so no two tabs
/// look alike unless their documents do.
final class DocumentTabIcon: NSView {
    static let pageSize = NSSize(width: 24, height: 28)
    /// Room around the page for its shadow and the unsaved badge.
    static let overhang: CGFloat = 4

    private enum Metrics {
        static let radius: CGFloat = 3
        static let inset: CGFloat = 3
        static let badge: CGFloat = 8
        static let badgeGap: CGFloat = 1.5
    }

    private var tab: DocumentTab?
    private var styleSheet = StyleSheet.current
    private var isActive = false

    func configure(_ tab: DocumentTab, styleSheet: StyleSheet, isActive: Bool) {
        self.tab = tab
        self.styleSheet = styleSheet
        self.isActive = isActive
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let tab, let context = NSGraphicsContext.current else { return }
        let page = bounds.insetBy(dx: Self.overhang, dy: Self.overhang)
        if tab.isEdited { drawBadge(on: page, clippingIn: context) }
        drawPaper(page, in: context)
        NSBezierPath(roundedRect: page, xRadius: Metrics.radius, yRadius: Metrics.radius).addClip()
        drawInk(tab.sketch, in: page.insetBy(dx: Metrics.inset, dy: Metrics.inset))
    }

    /// Unsaved. The page leaves a gap around the badge rather than the badge
    /// carrying a ring, which would need to know what the row is painted.
    private func drawBadge(on page: NSRect, clippingIn context: NSGraphicsContext) {
        let side = Metrics.badge
        let badge = NSRect(x: page.maxX - side / 2 - 1, y: page.minY - side / 2 + 1, width: side, height: side)
        styleSheet.accent.setFill()
        NSBezierPath(ovalIn: badge).fill()
        let outside = NSBezierPath(rect: bounds)
        outside.appendOval(in: badge.insetBy(dx: -Metrics.badgeGap, dy: -Metrics.badgeGap))
        outside.windingRule = .evenOdd
        outside.addClip()
    }

    private func drawPaper(_ page: NSRect, in context: NSGraphicsContext) {
        context.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.5 : 0.16)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        paper.setFill()
        NSBezierPath(roundedRect: page, xRadius: Metrics.radius, yRadius: Metrics.radius).fill()
        context.restoreGraphicsState()

        let width: CGFloat = isActive || styleSheet.increaseContrast ? 1 : 1 / max(1, window?.backingScaleFactor ?? 2)
        let edge = NSBezierPath(
            roundedRect: page.insetBy(dx: width / 2, dy: width / 2), xRadius: Metrics.radius, yRadius: Metrics.radius
        )
        edge.lineWidth = width
        (isActive ? styleSheet.accent
            : styleSheet.increaseContrast ? styleSheet.textSecondary
            : styleSheet.text.withAlphaComponent(0.16)).setStroke()
        edge.stroke()
    }

    private func drawInk(_ sketch: DocumentSketch, in column: NSRect) {
        let x = column.minX
        let width = column.width
        var y = column.minY
        var previous: DocumentSketch.Kind?
        for row in sketch.rows {
            // Air above a heading and between different kinds of block.
            if let previous, previous != .title, previous != .heading, !previous.isLike(row.kind) { y += 1 }
            previous = row.kind
            guard y < column.maxY else { break }
            switch row.kind {
            case .title:
                bar(x, y, width * max(0.4, row.width), styleSheet.headingColor(level: 1), height: 2)
                y += 4
            case .heading:
                bar(x, y, width * max(0.3, row.width * 0.8), ink)
                y += 2.5
            case .text:
                bar(x, y, width * row.width, body)
                y += 2
            case .item:
                bar(x, y, 1, ink)
                bar(x + 2.5, y, (width - 2.5) * row.width, body)
                y += 2
            case .task(let isDone):
                bar(x, y, 2, styleSheet.accent.withAlphaComponent(isDone ? 1 : 0.5), height: 2)
                bar(x + 3.5, y + 0.5, (width - 3.5) * row.width, body)
                y += 3
            case .quote:
                bar(x, y, 1, styleSheet.quoteRule, height: 2)
                bar(x + 2.5, y, (width - 2.5) * row.width, body)
                y += 2
            case .callout(let kind):
                let color = styleSheet.calloutColor(kind)
                bar(x, y - 0.5, width, color.withAlphaComponent(0.22), height: 2)
                bar(x, y - 0.5, 1, color, height: 2)
                bar(x + 2.5, y, (width - 4) * row.width, color)
                y += 2
            case .code:
                bar(x, y - 0.5, width, styleSheet.text.withAlphaComponent(0.1), height: 2)
                bar(x + 1.5, y, (width - 3) * row.width, styleSheet.calloutColor(.important))
                y += 2
            case .table:
                let cell = (width - 2) / 3
                for index in 0..<3 { bar(x + CGFloat(index) * (cell + 1), y, cell, body) }
                y += 2
            case .picture:
                bar(x, y, width, styleSheet.calloutColor(.note).withAlphaComponent(0.55), height: 6)
                y += 7.5
            }
        }
    }

    private func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ color: NSColor, height: CGFloat = 1) {
        color.setFill()
        // Half a point is a whole pixel on every Retina screen; anywhere else
        // lines have to land on points to stay sharp.
        let step: CGFloat = (window?.backingScaleFactor ?? 2) >= 2 ? 2 : 1
        func snap(_ value: CGFloat) -> CGFloat { (value * step).rounded() / step }
        NSRect(x: snap(x), y: snap(y), width: max(1, snap(width)), height: height).fill(using: .sourceOver)
    }

    private var ink: NSColor { styleSheet.text.withAlphaComponent(0.85) }
    private var body: NSColor { styleSheet.text.withAlphaComponent(isDark ? 0.42 : 0.34) }

    private var isDark: Bool { Self.lightness(styleSheet.background) < 0.5 }

    /// Lifted off the list: the lightest paper the theme has, and in the dark
    /// its background brought toward its text.
    private var paper: NSColor {
        if isDark { return styleSheet.background.blended(withFraction: 0.16, of: styleSheet.text) ?? styleSheet.surface }
        return Self.lightness(styleSheet.surface) > Self.lightness(styleSheet.background)
            ? styleSheet.surface : styleSheet.background
    }

    private static func lightness(_ color: NSColor) -> CGFloat {
        color.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 1
    }
}
