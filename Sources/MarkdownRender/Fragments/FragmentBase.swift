import AppKit
import MarkdownCore


/// Identity of a resolved `StyleSheet`, for caching rendered output.
///
/// `StyleSheet.revision` follows the theme *store*, so it does not move when
/// the same theme resolves differently — a light/dark switch, a new accent
/// colour, Increase Contrast.  Cached images have to invalidate on those, so
/// the token folds in the values that actually changed the drawing.
public enum StyleToken {
    public static func of(_ styleSheet: StyleSheet) -> Int {
        var hasher = Hasher()
        hasher.combine(styleSheet.revision)
        hasher.combine(styleSheet.theme.name)
        hasher.combine(styleSheet.bodyFont().pointSize)
        hasher.combine(styleSheet.bodyFont().fontName)
        hasher.combine(styleSheet.increaseContrast)
        for color in [styleSheet.background, styleSheet.text, styleSheet.accent, styleSheet.codeBackground] {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            hasher.combine(resolved.redComponent)
            hasher.combine(resolved.greenComponent)
            hasher.combine(resolved.blueComponent)
        }
        return hasher.finalize()
    }
}

/// A checkbox toggle that is still confirming itself on screen (§7.1).
public struct CheckboxPulse {
    /// Total animation time, short enough to feel like an answer, not a scene.
    public static let duration: CFTimeInterval = 0.4
    /// The list block that holds the box, stable across a toggle because
    /// `- [ ]` and `- [x]` are the same length.
    public let sourceRange: NSRange
    public let started: CFAbsoluteTime
    /// The state the box just entered.
    public let checked: Bool
}

struct TableLayoutKey: Hashable {
    var location: Int
    var width: Int
    var textRevision: Int
}

/// View-side state the fragments read while drawing.  A class so a fragment
/// can hold it weakly and never keep the view alive.
public final class FragmentContext {
    public weak var textView: MarkdownTextView?
    public var styleSheet: StyleSheet { didSet { styleToken = StyleToken.of(styleSheet) } }
    /// Cache token for rendered images; see `StyleToken`.
    public private(set) var styleToken: Int
    public var mode: RenderMode = .read
    /// Explicit block/selection source lens.  Full-document source continues
    /// to use `mode == .source`; this range lets one object become writable
    /// while surrounding content stays rendered.
    public var sourceFocusRange: NSRange?
    /// Source range of the fragment under the pointer, for hover affordances
    /// (§7.1: copy button, zebra row).
    public var hoveredFragmentRange: NSRange?
    /// Code block that just copied, for short visual confirmation.
    public var copiedCodeRange: NSRange?
    /// Row the pointer is over inside a hovered table.
    public var hoveredTableRow: NSRange?
    /// A checkbox the user just toggled, for the brief confirm pop (§7.1).
    public var checkboxPulses: [CheckboxPulse] = []
    /// Primary caret in source coordinates, or `nil` in Read mode.
    public var caret: Int?
    var mathSourcePayload: FragmentPayload?
    /// Width of the text column, for objects that fill the measure.
    public var contentWidth: CGFloat = 640
    /// Directory images and diagrams resolve against (§3.4 — unsandboxed, so
    /// this is a plain path, not a security-scoped bookmark).
    public var documentURL: URL?
    /// Existing app trust, if any. Rendering never prompts; a `false`/`nil`
    /// decision leaves unsafe image destinations visibly blocked.
    public var localAssetAuthorizer: ((URL) -> Bool)?
    /// Host-owned, explicit opt-in. Quick Look leaves this nil.
    public var remoteImageLoader: RemoteImageLoading?
    public var plantUMLRenderer: PlantUMLRendering?
    var paragraphIndex: ParagraphIndex = .empty
    var elision: ElisionPlan = .none
    var cueElision: ElisionPlan = .none
    var collapseOverrides: [Int: Bool] = [:]
    var frontMatterFields: [(key: String, value: String)] = []
    var documentHasH1 = false
    var tableLayouts: [TableLayoutKey: TableLayout] = [:]
    var textRevision: Int = 0

    public init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        self.styleToken = StyleToken.of(styleSheet)
    }

    func invalidateDerivedLayout() {
        textRevision &+= 1
        tableLayouts.removeAll(keepingCapacity: true)
    }

    func beginCheckboxPulse(_ range: NSRange, checked: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        checkboxPulses.removeAll { now - $0.started > CheckboxPulse.duration }
        checkboxPulses.append(CheckboxPulse(sourceRange: range, started: now, checked: checked))
    }

    var storage: NSTextStorage? { textView?.textStorage }

    func isCaretInside(_ range: NSRange) -> Bool {
        guard let caret, range.length > 0 else { return false }
        return caret > range.location && caret < range.upperBound
    }

    func isSourceFocused(_ range: NSRange) -> Bool {
        guard let sourceFocusRange else { return false }
        return NSIntersectionRange(sourceFocusRange, range).length > 0
            || sourceFocusRange.contains(offset: range.location)
    }
}

/// Base for every drawing fragment: carries the payload and the context, and
/// centralises the geometry overrides so a subclass only says how tall it is
/// and what it draws.
public class DownrightFragment: NSTextLayoutFragment {
    let payload: FragmentPayload
    weak var context: FragmentContext?

    init(textElement: NSTextElement, range: NSTextRange?, payload: FragmentPayload, context: FragmentContext) {
        self.payload = payload
        self.context = context
        super.init(textElement: textElement, range: range)
    }

    /// Downright never archives its text surface; fragments are always built
    /// by the layout manager delegate.
    public required init?(coder: NSCoder) { nil }

    var styleSheet: StyleSheet? { context?.styleSheet }

    var styleToken: Int { context?.styleToken ?? 0 }

    var verticalPadding: (top: CGFloat, bottom: CGFloat) { (0, 0) }

    var suppressesText: Bool { false }

    var overrideHeight: CGFloat? { nil }

    var contentWidth: CGFloat {
        if let width = context?.contentWidth, width > 1 { return width }
        return max(1, super.layoutFragmentFrame.width)
    }

    var proseContentWidth: CGFloat {
        max(1, contentWidth - RenderMetrics.codeBleed)
    }

    public override var layoutFragmentFrame: CGRect {
        var frame = super.layoutFragmentFrame
        if let height = overrideHeight {
            frame.size.height = height
        } else {
            let padding = verticalPadding
            frame.size.height += padding.top + padding.bottom
        }
        return frame
    }

    public override var renderingSurfaceBounds: CGRect {
        let frame = layoutFragmentFrame
        let natural = super.renderingSurfaceBounds
        let object = CGRect(x: -RenderMetrics.revealSlack, y: 0,
                            width: contentWidth + RenderMetrics.revealSlack * 2, height: frame.height)
        return natural.union(object)
    }

    public override func draw(at point: CGPoint, in context: CGContext) {
        drawObject(at: point, in: context)
        guard !suppressesText else { return }
        let padding = verticalPadding
        if let styleSheet {
            drawInlineCodePills(at: point, textOffset: padding.top, styleSheet: styleSheet, in: context)
        }
        if padding.top == 0 {
            super.draw(at: point, in: context)
        } else {
            super.draw(at: CGPoint(x: point.x, y: point.y + padding.top), in: context)
        }
        if let styleSheet {
            drawInvisibleMarks(at: point, textOffset: padding.top, styleSheet: styleSheet, in: context)
        }
    }

    func drawObject(at point: CGPoint, in context: CGContext) {}


    func bounds(at point: CGPoint) -> CGRect {
        CGRect(x: point.x, y: point.y, width: contentWidth, height: layoutFragmentFrame.height)
    }

    func sourceText(_ range: NSRange) -> String {
        guard let storage = context?.storage, range.upperBound <= storage.length, range.length > 0 else { return "" }
        return storage.attributedSubstring(from: range).string
    }

    var paragraphStyle: NSParagraphStyle? {
        let range = elementSourceRange
        guard let storage = context?.storage, range.location < storage.length else { return nil }
        return storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
    }

    var elementSourceRange: NSRange {
        guard let element = textElement, let range = element.elementRange,
              let manager = element.textContentManager else { return payload.sourceRange }
        let location = manager.offset(from: manager.documentRange.location, to: range.location)
        let end = manager.offset(from: manager.documentRange.location, to: range.endLocation)
        return NSRange(location: location, length: max(0, end - location))
    }

    var isFirstParagraphOfBlock: Bool {
        guard let context else { return elementSourceRange.location <= payload.sourceRange.location }
        return context.paragraphIndex.index(containing: elementSourceRange.location)
            == context.paragraphIndex.index(containing: payload.sourceRange.location)
    }
}

/// Ordinary prose: a paragraph TextKit lays out and draws itself.
///
/// It exists so that *every* fragment carrying glyphs has a place to paint the
/// marks that belong behind and among them — inline-code pills, invisibles —
/// in the same pass, in the same coordinate space, as the glyphs they annotate.
/// The alternative is measuring absolute rectangles from the view and painting
/// them separately, which is how those marks came to be drawn where the text
/// used to be (see `NSTextLayoutFragment.inlineCodePillBands(at:textOffset:)`).
public final class ProseFragment: NSTextLayoutFragment {
    private weak var context: FragmentContext?

    init(textElement: NSTextElement, range: NSTextRange?, context: FragmentContext?) {
        self.context = context
        super.init(textElement: textElement, range: range)
    }

    public required init?(coder: NSCoder) { nil }

    /// A pill overhangs the code run it bounds, so the surface has to be wider
    /// than the glyphs or the first and last few points of it are clipped away.
    public override var renderingSurfaceBounds: CGRect {
        super.renderingSurfaceBounds.insetBy(
            dx: -(NSTextLayoutFragment.inlineCodePillPadX + 1), dy: 0
        )
    }

    public override func draw(at point: CGPoint, in context: CGContext) {
        if let styleSheet = self.context?.styleSheet {
            drawInlineCodePills(at: point, styleSheet: styleSheet, in: context)
            super.draw(at: point, in: context)
            drawInvisibleMarks(at: point, styleSheet: styleSheet, in: context)
        } else {
            super.draw(at: point, in: context)
        }
    }
}

/// Zero height, draws nothing.  The one mechanism behind every collapse in the
/// app: structural zoom (§5.2), heading folding (§7.1), long code blocks
/// (§5.1), and the continuation paragraphs of any multi-paragraph object.
///
/// Note what it deliberately is *not*: the characters remain in the storage
/// and in the display string, so find still matches inside a collapsed region
/// and `ElisionPlan` can force it back into view (§14's four-way interaction).
public final class ElidedFragment: NSTextLayoutFragment {
    public required init?(coder: NSCoder) { nil }

    public override init(textElement: NSTextElement, range: NSTextRange?) {
        super.init(textElement: textElement, range: range)
    }

    public override var layoutFragmentFrame: CGRect {
        var frame = super.layoutFragmentFrame
        frame.size.height = 0
        return frame
    }

    public override var renderingSurfaceBounds: CGRect { .zero }

    public override func draw(at point: CGPoint, in context: CGContext) {}
}

/// First row of a structurally hidden run. Continuation rows remain zero
/// height, while this row makes the omission and expansion path explicit.
public final class ElisionCueFragment: NSTextLayoutFragment {
    private let hiddenRange: NSRange
    private weak var context: FragmentContext?

    init(
        textElement: NSTextElement,
        range: NSTextRange?,
        hiddenRange: NSRange,
        context: FragmentContext
    ) {
        self.hiddenRange = hiddenRange
        self.context = context
        super.init(textElement: textElement, range: range)
    }

    public required init?(coder: NSCoder) { nil }

    public override var layoutFragmentFrame: CGRect {
        var frame = super.layoutFragmentFrame
        frame.size.height = 28
        return frame
    }

    public override var renderingSurfaceBounds: CGRect { layoutFragmentFrame }

    public override func draw(at point: CGPoint, in cg: CGContext) {
        guard let context, let storage = context.storage else { return }
        let source = storage.string as NSString
        let clamped = NSIntersectionRange(hiddenRange, NSRange(location: 0, length: source.length))
        let count = source.substring(with: clamped).components(separatedBy: .newlines).count
        let lines = max(1, count - 1)
        let style = context.styleSheet
        let label = NSAttributedString(string: "⋯  \(lines) line\(lines == 1 ? "" : "s")", attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: style.textFaint,
        ])
        let frame = layoutFragmentFrame
        let size = label.size()
        let y = point.y + max(0, (frame.height - size.height) / 2)
        let center = point.x + frame.width / 2
        let gap: CGFloat = 9
        style.rule.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        path.move(to: NSPoint(x: point.x, y: y + size.height / 2))
        path.line(to: NSPoint(x: center - size.width / 2 - gap, y: y + size.height / 2))
        path.move(to: NSPoint(x: center + size.width / 2 + gap, y: y + size.height / 2))
        path.line(to: NSPoint(x: point.x + frame.width, y: y + size.height / 2))
        path.stroke()
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        label.draw(at: NSPoint(x: center - size.width / 2, y: y))
        NSGraphicsContext.current = previous
    }
}


extension NSAttributedString {
    func clipped(toHeight maxHeight: CGFloat, width: CGFloat) -> NSAttributedString {
        guard length > 0, width > 1, maxHeight > 0 else { return self }
        func height(_ string: NSAttributedString) -> CGFloat {
            string.boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height
        }
        guard height(self) > maxHeight + 0.5 else { return self }

        func candidate(_ prefix: Int) -> NSAttributedString {
            let head = NSMutableAttributedString(
                attributedString: attributedSubstring(from: NSRange(location: 0, length: prefix)))
            while head.length > 0,
                  let last = head.string.unicodeScalars.last,
                  CharacterSet.whitespacesAndNewlines.contains(last) {
                head.deleteCharacters(in: NSRange(location: head.length - 1, length: 1))
            }
            head.append(NSAttributedString(
                string: "…",
                attributes: attributes(at: Swift.max(0, Swift.min(prefix, length - 1)), effectiveRange: nil)))
            return head
        }

        var low = 0
        var high = length
        while low < high {
            let mid = (low + high + 1) / 2
            if height(candidate(mid)) <= maxHeight + 0.5 { low = mid } else { high = mid - 1 }
        }
        return candidate(low)
    }
}


struct FailedObject {
    var label: String
    var source: String

    static let insetX: CGFloat = 14
    static let insetY: CGFloat = 12
    static let sourceLineLimit = 12
}

extension DownrightFragment {
    private func failedObjectText(_ object: FailedObject, style: StyleSheet)
        -> (label: NSAttributedString, source: NSAttributedString) {
        let size = style.bodyFont().pointSize
        let labelParagraph = NSMutableParagraphStyle()
        labelParagraph.lineBreakMode = .byWordWrapping
        let label = NSAttributedString(string: object.label, attributes: [
            .font: style.emphasisFont(bold: true, italic: false).withSize(size * 0.86),
            .foregroundColor: style.pathMissing,
            .paragraphStyle: labelParagraph,
        ])
        guard !object.source.isEmpty else { return (label, NSAttributedString()) }
        let sourceParagraph = NSMutableParagraphStyle()
        sourceParagraph.lineBreakMode = .byCharWrapping
        let source = NSAttributedString(string: object.source, attributes: [
            .font: style.monoFont(size: size * 0.82),
            .foregroundColor: style.textSecondary,
            .paragraphStyle: sourceParagraph,
        ])
        return (label, source.clipped(
            toHeight: style.lineHeight * CGFloat(FailedObject.sourceLineLimit),
            width: max(80, contentWidth - FailedObject.insetX * 2)))
    }

    private func failedObjectMetrics(_ object: FailedObject, style: StyleSheet)
        -> (label: CGFloat, source: CGFloat, width: CGFloat) {
        let width = max(80, contentWidth - FailedObject.insetX * 2)
        let text = failedObjectText(object, style: style)
        let bounds = { (string: NSAttributedString) -> CGFloat in
            guard string.length > 0 else { return 0 }
            return ceil(string.boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height)
        }
        return (bounds(text.label), bounds(text.source), width)
    }

    func failedObjectHeight(_ object: FailedObject, style: StyleSheet) -> CGFloat {
        let metrics = failedObjectMetrics(object, style: style)
        let gap = metrics.source > 0 ? RenderMetrics.imageCaptionGap : 0
        return metrics.label + gap + metrics.source + FailedObject.insetY * 2
    }

    func drawFailedObject(
        _ object: FailedObject,
        in rect: CGRect,
        style: StyleSheet,
        in cg: CGContext
    ) {
        cg.fillRect(rect, color: style.codeBackground, radius: RenderMetrics.imageCornerRadius)
        cg.saveGState()
        cg.setStrokeColor(style.pathMissing.withAlphaComponent(0.55).cgColor)
        cg.setLineWidth(1)
        cg.addPath(CGPath(
            roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: RenderMetrics.imageCornerRadius,
            cornerHeight: RenderMetrics.imageCornerRadius,
            transform: nil))
        cg.strokePath()
        cg.restoreGState()

        let metrics = failedObjectMetrics(object, style: style)
        let text = failedObjectText(object, style: style)
        let x = rect.minX + FailedObject.insetX
        cg.drawText(text.label,
                    in: CGRect(x: x, y: rect.minY + FailedObject.insetY,
                               width: metrics.width, height: metrics.label),
                    flipped: true)
        guard metrics.source > 0 else { return }
        cg.drawText(text.source,
                    in: CGRect(x: x,
                               y: rect.minY + FailedObject.insetY + metrics.label
                                   + RenderMetrics.imageCaptionGap,
                               width: metrics.width, height: metrics.source),
                    flipped: true)
    }
}


extension NSColor {
    func mixed(with other: NSColor, amount: CGFloat) -> NSColor {
        let a = usingColorSpace(.sRGB) ?? self
        let b = other.usingColorSpace(.sRGB) ?? other
        let t = Swift.max(0, Swift.min(1, amount))
        return NSColor(
            srgbRed: a.redComponent + (b.redComponent - a.redComponent) * t,
            green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
            blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t,
            alpha: a.alphaComponent + (b.alphaComponent - a.alphaComponent) * t)
    }
}

func drawNSImage(_ image: NSImage, in target: CGRect, in cg: CGContext, cornerRadius: CGFloat = 0) {
    var proposed = target
    let drawingContext = NSGraphicsContext(cgContext: cg, flipped: true)
    guard let cgImage = image.cgImage(forProposedRect: &proposed, context: drawingContext, hints: nil) else { return }
    cg.saveGState()
    if cornerRadius > 0 {
        cg.addPath(CGPath(roundedRect: target, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
        cg.clip()
    }
    cg.translateBy(x: 0, y: target.midY)
    cg.scaleBy(x: 1, y: -1)
    cg.translateBy(x: 0, y: -target.midY)
    cg.draw(cgImage, in: target)
    cg.restoreGState()
}

struct RectCorners: OptionSet {
    let rawValue: Int
    static let topLeft = RectCorners(rawValue: 1 << 0)
    static let topRight = RectCorners(rawValue: 1 << 1)
    static let bottomLeft = RectCorners(rawValue: 1 << 2)
    static let bottomRight = RectCorners(rawValue: 1 << 3)
    static let all: RectCorners = [.topLeft, .topRight, .bottomLeft, .bottomRight]
}

extension CGContext {
    func fillRect(_ rect: CGRect, color: NSColor, radius: CGFloat = 0) {
        guard rect.width > 0, rect.height > 0 else { return }
        setFillColor(color.cgColor)
        if radius > 0 {
            addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            fillPath()
        } else {
            fill(rect)
        }
    }

    func fillRect(_ rect: CGRect, color: NSColor, radius: CGFloat, corners: RectCorners) {
        guard rect.width > 0, rect.height > 0 else { return }
        guard radius > 0, !corners.isEmpty else { fillRect(rect, color: color); return }
        setFillColor(color.cgColor)
        let r = min(radius, min(rect.width, rect.height) / 2)
        let path = CGMutablePath()
        let tl = corners.contains(.topLeft) ? r : 0
        let tr = corners.contains(.topRight) ? r : 0
        let br = corners.contains(.bottomRight) ? r : 0
        let bl = corners.contains(.bottomLeft) ? r : 0
        let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        path.move(to: CGPoint(x: minX + tl, y: minY))
        path.addLine(to: CGPoint(x: maxX - tr, y: minY))
        if tr > 0 { path.addArc(center: CGPoint(x: maxX - tr, y: minY + tr), radius: tr,
                                startAngle: -.pi / 2, endAngle: 0, clockwise: false) }
        path.addLine(to: CGPoint(x: maxX, y: maxY - br))
        if br > 0 { path.addArc(center: CGPoint(x: maxX - br, y: maxY - br), radius: br,
                                startAngle: 0, endAngle: .pi / 2, clockwise: false) }
        path.addLine(to: CGPoint(x: minX + bl, y: maxY))
        if bl > 0 { path.addArc(center: CGPoint(x: minX + bl, y: maxY - bl), radius: bl,
                                startAngle: .pi / 2, endAngle: .pi, clockwise: false) }
        path.addLine(to: CGPoint(x: minX, y: minY + tl))
        if tl > 0 { path.addArc(center: CGPoint(x: minX + tl, y: minY + tl), radius: tl,
                                startAngle: .pi, endAngle: .pi * 1.5, clockwise: false) }
        path.closeSubpath()
        addPath(path)
        fillPath()
    }

    func drawText(_ string: NSAttributedString, in rect: CGRect, flipped: Bool) {
        guard string.length > 0, rect.width > 1 else { return }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: self, flipped: flipped)
        string.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.current = previous
    }
}
