import AppKit
import MarkdownCore

final class CodeBlockFragment: DownrightFragment {

    enum Role {
        case openChrome
        case body
        case closeChrome
        case collapsedChip
    }

    let role: Role
    let language: String
    let lineCount: Int

    init(
        textElement: NSTextElement,
        range: NSTextRange?,
        payload: FragmentPayload,
        context: FragmentContext,
        role: Role,
        lineCount: Int
    ) {
        self.role = role
        self.language = payload.detail
        self.lineCount = lineCount
        super.init(textElement: textElement, range: range, payload: payload, context: context)
    }

    required init?(coder: NSCoder) { nil }

    override var suppressesText: Bool {
        switch role {
        case .openChrome, .closeChrome, .collapsedChip: return true
        case .body: return false
        }
    }

    override var overrideHeight: CGFloat? {
        switch role {
        case .openChrome: return RenderMetrics.codeHeaderHeight + RenderMetrics.codeBlockGap
        case .closeChrome: return RenderMetrics.codeInsetY + RenderMetrics.codeBlockGap
        case .collapsedChip: return RenderMetrics.chipHeight
        case .body: return nil
        }
    }

    private var outerGap: (top: CGFloat, bottom: CGFloat) {
        switch role {
        case .openChrome: return (RenderMetrics.codeBlockGap, 0)
        case .closeChrome: return (0, RenderMetrics.codeBlockGap)
        case .body, .collapsedChip: return (0, 0)
        }
    }

    /// The band paints exactly its own frame.  TextKit 2 composites each layout
    /// fragment as an independent, lazily-rendered surface, so a fragment that
    /// paints *outside* its frame (a taller claimed surface) leaves a tinted
    /// rectangle behind when the neighbour it overlaps does not redraw in the
    /// same pass — the stray shading blocks that appear beside and below code.
    /// Keeping every fill inside the frame is what makes the band seam-tight.
    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard let style = styleSheet else { return }
        let band = bandRect(at: point)

        switch role {
        case .collapsedChip:
            drawCollapsedChip(band, style: style, in: cg)
        case .openChrome:
            cg.fillRect(band, color: style.codeBackground,
                        radius: RenderMetrics.codeCornerRadius,
                        corners: [.topLeft, .topRight])
            drawHorizontalEdge(band, atTop: true, style: style, in: cg)
            drawRule(band, style: style, in: cg)
            drawLanguageChip(band, style: style, in: cg)
        case .closeChrome:
            cg.fillRect(band, color: style.codeBackground,
                        radius: RenderMetrics.codeCornerRadius,
                        corners: [.bottomLeft, .bottomRight])
            drawHorizontalEdge(band, atTop: false, style: style, in: cg)
            drawRule(band, style: style, in: cg)
        case .body:
            // AppKit paints selection beneath each fragment surface. Leave
            // those native segments transparent instead of covering them with
            // the opaque code tint (including inactive-window selection).
            cg.saveGState()
            let background = CGMutablePath()
            background.addRect(band)
            for rect in selectionRects(at: point) {
                let cutout = rect.intersection(band)
                if !cutout.isNull { background.addRect(cutout) }
            }
            cg.addPath(background)
            cg.clip(using: .evenOdd)
            cg.fillRect(band, color: style.codeBackground)
            cg.restoreGState()
            drawRule(band, style: style, in: cg)
        }
    }

    private func selectionRects(at point: CGPoint) -> [CGRect] {
        guard let view = context?.textView,
              let manager = view.textLayoutManager,
              let content = manager.textContentManager else { return [] }
        var rects: [CGRect] = []
        for selection in view.sourceSelectedRanges where selection.length > 0 {
            let textKitRange = view.currentDisplayMap.textKitRange(forSource: selection)
            let intersection = NSIntersectionRange(textKitRange, elementSourceRange)
            guard intersection.length > 0,
                  let start = content.location(content.documentRange.location, offsetBy: intersection.location),
                  let end = content.location(start, offsetBy: intersection.length),
                  let range = NSTextRange(location: start, end: end) else { continue }
            manager.enumerateTextSegments(in: range, type: .selection, options: []) { _, frame, _, _ in
                rects.append(frame.offsetBy(
                    dx: point.x - self.layoutFragmentFrame.minX,
                    dy: point.y - self.layoutFragmentFrame.minY))
                return true
            }
        }
        return rects
    }

    private func drawHorizontalEdge(
        _ band: CGRect,
        atTop: Bool,
        style: StyleSheet,
        in cg: CGContext
    ) {
        let y = atTop ? band.minY + 0.5 : band.maxY - 1
        let edge = atTop
            ? style.surface.withAlphaComponent(0.72)
            : style.text.withAlphaComponent(0.10)
        cg.fillRect(
            CGRect(x: band.minX + RenderMetrics.codeCornerRadius,
                   y: y,
                   width: max(0, band.width - RenderMetrics.codeCornerRadius * 2),
                   height: 1),
            color: edge
        )
    }

    private func drawRule(_ band: CGRect, style: StyleSheet, in cg: CGContext) {
        let topInset: CGFloat = role == .openChrome ? 4 : 0
        let bottomInset: CGFloat = role == .closeChrome ? 4 : 0
        cg.fillRect(
            CGRect(
                x: band.minX,
                y: band.minY + topInset,
                width: RenderMetrics.codeRuleWidth,
                height: max(1, band.height - topInset - bottomInset)
            ),
            color: style.codeRule,
            radius: RenderMetrics.codeRuleWidth / 2
        )
    }

    private func drawLanguageChip(_ band: CGRect, style: StyleSheet, in cg: CGContext) {
        guard !language.isEmpty else { return }
        let chip = Self.chipRect(in: band, style: style, language: language)
        cg.fillRect(chip, color: style.codeRule.withAlphaComponent(0.22), radius: 4)
        cg.drawText(Self.chipText(language, style: style), in: chip.insetBy(dx: 6, dy: 2), flipped: true)
    }

    /// TextKit can reuse the fence's rendered surface as the pointer moves.
    /// Paint transient hover and copied feedback in the viewport overlay.
    func drawCopyControl(at origin: CGPoint, in dirtyRect: CGRect, context cg: CGContext) {
        guard let style = styleSheet, let button = copyButtonInTextContainer else { return }
        let copy = button.offsetBy(dx: origin.x, dy: origin.y)
        if role == .openChrome, !language.isEmpty {
            let band = bandInTextContainer.offsetBy(dx: origin.x, dy: origin.y)
            let chip = Self.chipRect(in: band, style: style, language: language)
            if dirtyRect.intersects(chip) { cg.fillRect(chip.insetBy(dx: -1, dy: -1), color: style.codeBackground) }
        }
        guard dirtyRect.intersects(copy) else { return }
        let copied = context?.copiedCodeRange == payload.sourceRange
        let bgColor = copied
            ? style.accent.withAlphaComponent(0.20)
            : style.codeRule.withAlphaComponent(0.22)
        cg.fillRect(copy, color: bgColor, radius: 6)
        let symbol = copied ? "checkmark" : "doc.on.doc"
        let description = copied ? "Copied" : "Copy code"
        let iconSide = min(12, max(0, copy.width - 4))
        if iconSide > 0,
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(pointSize: iconSide, weight: copied ? .bold : .medium)) {
            let iconColor = copied ? style.accent : style.textSecondary
            let tinted = image.tinted(iconColor)
            let inset = (copy.width - iconSide) / 2
            draw(image: tinted, in: copy.insetBy(dx: inset, dy: inset), in: cg)
        }
    }

    private func drawCollapsedChip(_ band: CGRect, style: StyleSheet, in cg: CGContext) {
        let chip = CGRect(x: band.minX, y: band.minY + 2, width: band.width, height: band.height - 4)
        cg.fillRect(chip, color: style.codeBackground, radius: RenderMetrics.codeCornerRadius)
        cg.fillRect(CGRect(x: chip.minX, y: chip.minY, width: RenderMetrics.codeRuleWidth, height: chip.height),
                    color: style.codeRule)

        let label = language.isEmpty ? "code" : language
        let text = "\(label) · \(lineCount) lines"
        let attributed = NSAttributedString(string: text, attributes: [
            .font: style.monoFont(size: 11),
            .foregroundColor: style.textSecondary,
        ])
        cg.drawText(attributed, in: chip.insetBy(dx: RenderMetrics.codeInsetX, dy: 6), flipped: true)
        if let triangle = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Expand code")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) {
            draw(image: triangle.tinted(style.textSecondary),
                 in: CGRect(x: chip.minX + 7, y: chip.midY - 5, width: 10, height: 10), in: cg)
        }
    }

    func bandRect(at point: CGPoint) -> CGRect {
        let indent = max(0, (paragraphStyle?.firstLineHeadIndent ?? 0) - RenderMetrics.codeInsetX)
        let gap = outerGap
        let frame = layoutFragmentFrame
        return CGRect(x: point.x + indent - RenderMetrics.codeInsetX * 2,
                      y: point.y + gap.top,
                      width: max(1, contentWidth - indent),
                      height: max(1, frame.height - gap.top - gap.bottom))
    }

    var bandInTextContainer: CGRect { bandRect(at: layoutFragmentFrame.origin) }

    static func chipText(_ string: String, style: StyleSheet) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: style.monoFont(size: 10),
            .foregroundColor: style.textSecondary,
        ])
    }

    static func chipRect(in band: CGRect, style: StyleSheet, language: String) -> CGRect {
        let width = chipText(language, style: style).size().width + 12
        let y = band.minY + max(0, (band.height - 17) / 2)
        return CGRect(x: band.maxX - width - RenderMetrics.codeInsetX, y: y, width: width, height: 17)
    }

    static let copyControlSide: CGFloat = 28

    var copyButtonInTextContainer: CGRect? {
        guard let styleSheet, role == .openChrome || role == .closeChrome else { return nil }
        return Self.copyButtonRect(in: bandInTextContainer, style: styleSheet, language: language)
    }

    static func copyButtonRect(in band: CGRect, style: StyleSheet, language: String) -> CGRect {
        let side = min(copyControlSide, max(0, band.height))
        let trailing = band.maxX - RenderMetrics.codeInsetX
        return CGRect(x: trailing - side, y: band.midY - side / 2, width: side, height: side)
    }
}

private extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
