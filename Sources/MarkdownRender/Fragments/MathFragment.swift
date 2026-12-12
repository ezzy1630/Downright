import AppKit
import MarkdownCore

final class MathFragment: DownrightFragment {

    override var suppressesText: Bool { true }

    private var failure: FailedObject {
        FailedObject(label: "Formula could not be typeset", source: payload.detail)
    }

    override var overrideHeight: CGFloat? {
        guard isFirstParagraphOfBlock else { return 0 }
        guard let style = styleSheet else { return nil }
        let grid = max(1, style.baselineGrid)
        guard let image = renderedImage() else {
            return RenderMetrics.snap(
                failedObjectHeight(failure, style: style) + style.lineHeight * 0.5, grid: grid)
        }
        return RenderMetrics.snap(image.size.height + style.lineHeight * 0.7, grid: grid)
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard isFirstParagraphOfBlock, let style = styleSheet else { return }
        guard let image = renderedImage() else {
            drawFailedObject(
                failure,
                in: CGRect(x: point.x, y: point.y, width: contentWidth,
                           height: failedObjectHeight(failure, style: style)),
                style: style,
                in: cg
            )
            return
        }
        let frame = layoutFragmentFrame
        let origin = CGPoint(
            x: point.x + max(0, (contentWidth - image.size.width) / 2),
            y: point.y + max(0, (frame.height - image.size.height) / 2))
        draw(image: image, at: origin, in: cg)
    }

    private func renderedImage() -> NSImage? {
        guard let style = styleSheet else { return nil }
        let pointSize = style.mathPointSize * 1.12
        return MathRenderer.image(latex: payload.detail, display: true,
                                  pointSize: pointSize, color: style.text, padding: 8)
    }
}

extension DownrightFragment {
    func draw(image: NSImage, in target: CGRect, in cg: CGContext, cornerRadius: CGFloat = 0) {
        drawNSImage(image, in: target, in: cg, cornerRadius: cornerRadius)
    }

    func draw(image: NSImage, at origin: CGPoint, in cg: CGContext) {
        draw(image: image, in: CGRect(origin: origin, size: image.size), in: cg)
    }
}
