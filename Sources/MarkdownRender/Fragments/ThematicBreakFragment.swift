import AppKit
import MarkdownCore

final class ThematicBreakFragment: DownrightFragment {

    override var suppressesText: Bool { true }

    override var overrideHeight: CGFloat? {
        guard isFirstParagraphOfBlock else { return 0 }
        guard let style = styleSheet else { return nil }
        return RenderMetrics.snap(RenderMetrics.thematicBreakSpace * 2, grid: max(1, style.baselineGrid))
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard isFirstParagraphOfBlock, let style = styleSheet else { return }
        let height = layoutFragmentFrame.height
        let bodySize = style.bodyFont().pointSize
        let diameter = max(2, (bodySize * 0.18).rounded())
        let gap = RenderMetrics.snap(bodySize * 1.9, grid: max(1, style.baselineGrid))
        let centre = point.x + proseContentWidth / 2
        let y = point.y + height / 2 - diameter / 2
        cg.setFillColor(style.textFaint.cgColor)
        for offset in [-gap, 0, gap] as [CGFloat] {
            cg.fillEllipse(in: CGRect(x: centre + offset - diameter / 2, y: y,
                                      width: diameter, height: diameter))
        }
    }
}
