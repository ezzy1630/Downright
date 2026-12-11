import AppKit
import MarkdownCore

final class CalloutFragment: DownrightFragment {
    private let kind: CalloutKind?
    private let title: String

    override init(textElement: NSTextElement, range: NSTextRange?, payload: FragmentPayload, context: FragmentContext) {
        let parts = payload.detail.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        self.kind = parts.first.flatMap { CalloutKind(token: String($0)) }
        self.title = parts.count > 1 ? String(parts[1]) : ""
        super.init(textElement: textElement, range: range, payload: payload, context: context)
    }

    required init?(coder: NSCoder) { nil }

    override var verticalPadding: (top: CGFloat, bottom: CGFloat) {
        guard kind != nil else { return (0, 0) }
        return (
            isHeaderElement ? RenderMetrics.calloutInsetY : 0,
            isFooterElement ? RenderMetrics.calloutInsetY : 0
        )
    }

    private var isHeaderElement: Bool {
        elementSourceRange.location <= payload.sourceRange.location
    }

    private var isFooterElement: Bool {
        elementSourceRange.upperBound >= payload.sourceRange.upperBound
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard let style = styleSheet else { return }
        let reservedInset = kind == nil
            ? RenderMetrics.calloutInsetX
            : RenderMetrics.calloutIconInsetX
        let color = kind.map { style.calloutColor($0) } ?? style.quoteRule
        let ruleWidth = kind == nil ? RenderMetrics.quoteRuleWidth : RenderMetrics.calloutRuleWidth
        let band = bandRect(at: point, reservedInset: reservedInset)

        if kind != nil {
            let tintAlpha: CGFloat = style.theme.appearance == .light ? 0.042 : 0.060
            cg.fillRect(continuous(band), color: color.withAlphaComponent(tintAlpha),
                        radius: RenderMetrics.calloutCornerRadius)
        }
        cg.fillRect(ruleRect(band, width: ruleWidth), color: color, radius: ruleWidth / 2)

        guard let kind, isHeaderElement, headerRowIsBlank else { return }
        drawHeader(kind: kind, band: band, reservedInset: reservedInset,
                   ruleWidth: ruleWidth, color: color, at: point, style: style, in: cg)
    }

    ///   * **`point` is the origin, not the column.** At draw time TextKit
    ///     hands every fragment `point == .zero` with the context already
    ///     translated to the fragment's own origin — and that origin carries
    ///     the paragraph's head indent, which for a callout *is* the icon
    ///     column. An absolute `x: 0` therefore painted the band exactly on
    ///     the glyph edge, so body text sat flush against the coloured rule
    ///     while the header, which adds `reservedInset` on top, was the only
    ///     part correctly inset. Everything here is relative to `point`, the
    ///     same way `CodeBlockFragment` does it.
    func bandRect(at point: CGPoint, reservedInset: CGFloat) -> CGRect {
        let indent = max(0, (blockHeadIndent ?? reservedInset) - reservedInset)
        let rowIndent = paragraphStyle?.headIndent ?? blockHeadIndent ?? reservedInset
        let blockIndent = blockHeadIndent ?? reservedInset
        return CGRect(
            x: point.x + (blockIndent - rowIndent) - reservedInset,
            y: point.y,
            width: max(1, proseContentWidth - indent),
            height: layoutFragmentFrame.height
        )
    }

    private var blockHeadIndent: CGFloat? {
        guard let storage = context?.storage else { return nil }
        let location = payload.sourceRange.location
        guard location >= 0, location < storage.length else { return nil }
        let style = storage.attribute(.paragraphStyle, at: location, effectiveRange: nil)
        return (style as? NSParagraphStyle)?.headIndent
    }

    private func continuous(_ band: CGRect) -> CGRect {
        let radius = RenderMetrics.calloutCornerRadius
        var rect = band
        if !isHeaderElement {
            rect.origin.y -= radius
            rect.size.height += radius
        }
        if !isFooterElement { rect.size.height += radius }
        return rect
    }

    private func ruleRect(_ band: CGRect, width: CGFloat) -> CGRect {
        let end: CGFloat = kind == nil ? 0 : 4
        let top = isHeaderElement ? end : 0
        let bottom = isFooterElement ? end : 0
        return CGRect(x: band.minX, y: band.minY + top,
                      width: width, height: max(1, band.height - top - bottom))
    }

    private var headerRowIsBlank: Bool {
        guard context?.isSourceFocused(payload.sourceRange) != true,
              let line = textLineFragments.first else { return false }
        let text = line.attributedString.string as NSString
        let range = NSIntersectionRange(line.characterRange,
                                        NSRange(location: 0, length: text.length))
        guard range.length > 0 else { return true }
        return text.substring(with: range).unicodeScalars.allSatisfy(Self.isBlank)
    }

    private static func isBlank(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\u{2060}" || scalar == "\u{200B}" || scalar == "\u{FEFF}"
            || CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private func drawHeader(
        kind: CalloutKind,
        band: CGRect,
        reservedInset: CGFloat,
        ruleWidth: CGFloat,
        color: NSColor,
        at point: CGPoint,
        style: StyleSheet,
        in cg: CGContext
    ) {
        let rowY = point.y + RenderMetrics.calloutInsetY
        let rowHeight = textLineFragments.first.map { max(1, $0.typographicBounds.height) }
            ?? style.lineHeight

        if let icon = NSImage(systemSymbolName: style.calloutSymbol(kind), accessibilityDescription: nil) {
            let configured = icon.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: style.bodyFont().pointSize, weight: .medium)) ?? icon
            let tinted = NSImage(size: configured.size, flipped: false) { rect in
                configured.draw(in: rect)
                color.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            draw(
                image: tinted,
                in: CGRect(x: band.minX + ruleWidth + 7,
                           y: rowY + max(0, (rowHeight - configured.size.height) / 2),
                           width: configured.size.width, height: configured.size.height),
                in: cg
            )
        }

        let label = NSAttributedString(string: title.isEmpty ? Self.defaultLabel(kind) : title, attributes: [
            .font: NSFont.systemFont(ofSize: style.bodyFont().pointSize * 0.94, weight: .semibold),
            .foregroundColor: color,
        ])
        let labelHeight = min(rowHeight, ceil(label.size().height))
        cg.drawText(
            label,
            in: CGRect(x: band.minX + reservedInset,
                       y: rowY + max(0, (rowHeight - labelHeight) / 2),
                       width: max(40, band.width - reservedInset),
                       height: labelHeight),
            flipped: true
        )
    }

    private static func defaultLabel(_ kind: CalloutKind) -> String {
        switch kind {
        case .note: return "Note"
        case .tip: return "Tip"
        case .important: return "Important"
        case .warning: return "Warning"
        case .caution: return "Caution"
        case .info: return "Info"
        case .success: return "Success"
        case .question: return "Question"
        case .danger: return "Danger"
        case .example: return "Example"
        case .quote: return "Quote"
        case .abstract: return "Abstract"
        case .bug: return "Bug"
        case .todo: return "To do"
        }
    }
}
