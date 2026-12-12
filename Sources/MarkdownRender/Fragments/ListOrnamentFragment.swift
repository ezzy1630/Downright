import AppKit

final class ListOrnamentFragment: DownrightFragment {
    static let taskBoxSide: CGFloat = RenderMetrics.taskBoxSide
    static let taskHitTargetSide: CGFloat = 28

    static func taskHitRect(textEdge: CGFloat, centreY: CGFloat, bodySize: CGFloat) -> CGRect {
        let box = taskBoxRect(textEdge: textEdge, centreY: centreY, bodySize: bodySize)
        return CGRect(
            x: box.midX - taskHitTargetSide / 2,
            y: box.midY - taskHitTargetSide / 2,
            width: taskHitTargetSide,
            height: taskHitTargetSide
        )
    }

    static func taskBoxRect(textEdge: CGFloat, centreY: CGFloat, bodySize: CGFloat) -> CGRect {
        CGRect(
            x: textEdge - taskBoxSide - RenderMetrics.taskBoxGap,
            y: centreY - taskBoxSide / 2,
            width: taskBoxSide,
            height: taskBoxSide
        )
    }

    /// Every block here has a fixed line height (`BlockStyleFactory` pins
    /// minimum and maximum), and TextKit places such a line's baseline so the
    /// descent rests on the box's bottom edge.  That gives the baseline from
    /// the line box alone — no glyph metrics needed — and the x-height centre
    /// follows from the font.
    static func ornamentCentreY(lineTop: CGFloat, lineHeight: CGFloat, font: NSFont) -> CGFloat {
        let baseline = lineTop + lineHeight + font.descender
        return baseline - font.xHeight / 2
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard isFirstParagraphOfBlock, let style = styleSheet else { return }
        // `point.x` is the layout fragment origin; TextKit has already
        // resolved paragraph indents inside the first line fragment. Adding
        // `headIndent` again places the ornament on top of the first word.
        // Read the actual glyph edge instead, so tasks, ordered markers, and
        // bullets all share the same hanging column at every nesting level.
        let firstLine = textLineFragments.first?.typographicBounds
        let textEdge = point.x + (firstLine?.minX ?? 0)
        let centreY = Self.ornamentCentreY(
            lineTop: point.y + (firstLine?.minY ?? 0),
            lineHeight: firstLine.map { max(1, $0.height) } ?? style.lineHeight,
            font: style.bodyFont()
        )

        if payload.detail.hasPrefix("task:") {
            drawTask(checked: payload.detail == "task:checked", textEdge: textEdge,
                     centreY: centreY, style: style, in: cg)
            return
        }

        let marker: String
        let color: NSColor
        let font: NSFont
        if payload.detail.hasPrefix("ordered:") {
            marker = String(payload.detail.dropFirst("ordered:".count)) + "."
            color = style.textSecondary
            font = NSFont.monospacedDigitSystemFont(ofSize: style.bodyFont().pointSize * 0.92,
                                                    weight: .regular)
        } else {
            let level = Int(payload.detail.dropFirst("unordered:".count)) ?? 1
            marker = level % 3 == 1 ? "●" : (level % 3 == 2 ? "○" : "▪")
            color = style.textFaint
            font = NSFont.systemFont(ofSize: style.bodyFont().pointSize * 0.30, weight: .regular)
        }
        let attributed = NSAttributedString(string: marker, attributes: [.font: font, .foregroundColor: color])
        let size = attributed.size()
        cg.drawText(attributed,
                    in: CGRect(x: textEdge - size.width - style.bodyFont().pointSize * 0.5,
                               y: centreY + font.capHeight / 2 - (size.height + font.descender),
                               width: size.width, height: size.height),
                    flipped: true)
    }

    private func drawTask(
        checked: Bool,
        textEdge: CGFloat,
        centreY: CGFloat,
        style: StyleSheet,
        in cg: CGContext
    ) {
        let side = Self.taskBoxSide
        var box = Self.taskBoxRect(
            textEdge: textEdge,
            centreY: centreY,
            bodySize: style.bodyFont().pointSize
        )

        var ring: (radius: CGFloat, alpha: CGFloat)?
        if let pulse = context?.checkboxPulses.first(where: { $0.sourceRange == payload.sourceRange }) {
            let elapsed = CFAbsoluteTimeGetCurrent() - pulse.started
            if elapsed < CheckboxPulse.duration {
                let t = elapsed / CheckboxPulse.duration
                let scale = 1.0 + 0.18 * sin(min(1, t * 2) * .pi)
                let center = CGPoint(x: box.midX, y: box.midY)
                box = CGRect(x: center.x - box.width * scale / 2,
                             y: center.y - box.height * scale / 2,
                             width: box.width * scale, height: box.height * scale)
                let eased = 1 - pow(1 - t, 2)
                ring = (side * (0.55 + 1.2 * eased), (1 - t) * 0.5)
            }
        }

        let radius = box.width * RenderMetrics.taskBoxCornerRatio
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if checked {
            cg.addPath(path)
            cg.setFillColor(style.taskFieldColor.cgColor)
            cg.fillPath()
        }
        cg.addPath(path)
        cg.setStrokeColor(style.taskRingColor(checked: checked).cgColor)
        cg.setLineWidth(box.width * RenderMetrics.taskBoxStrokeRatio)
        cg.strokePath()
        if checked {
            cg.setStrokeColor(style.taskTickColor.cgColor)
            cg.setLineWidth(box.width * RenderMetrics.taskTickStrokeRatio)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for (index, unit) in RenderMetrics.taskTick.enumerated() {
                let point = CGPoint(x: box.minX + unit.x * box.width,
                                    y: box.maxY - unit.y * box.height)
                if index == 0 { cg.move(to: point) } else { cg.addLine(to: point) }
            }
            cg.strokePath()
        }

        if let ring {
            let rect = CGRect(x: box.midX - ring.radius, y: box.midY - ring.radius,
                              width: ring.radius * 2, height: ring.radius * 2)
            cg.setStrokeColor(style.accent.withAlphaComponent(ring.alpha).cgColor)
            cg.setLineWidth(1.5)
            cg.strokeEllipse(in: rect)
        }
    }

}
