import AppKit
import MarkdownCore

final class MermaidFragment: DownrightFragment {

    override var suppressesText: Bool { true }

    private var failure: FailedObject {
        FailedObject(label: "Diagram could not be rendered", source: payload.detail)
    }

    override var overrideHeight: CGFloat? {
        guard isFirstParagraphOfBlock else { return 0 }
        guard let style = styleSheet else { return nil }
        let grid = max(1, style.baselineGrid)
        let size = renderedSize()
        guard size.height > 0 else {
            return RenderMetrics.snap(
                failedObjectHeight(failure, style: style) + style.lineHeight * 0.5, grid: grid)
        }
        return RenderMetrics.snap(size.height + style.lineHeight, grid: grid)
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
        let size = renderedSize()
        let origin = CGPoint(x: point.x + max(0, (contentWidth - size.width) / 2),
                             y: point.y + max(0, (layoutFragmentFrame.height - size.height) / 2))
        draw(image: image, in: CGRect(origin: origin, size: size), in: cg)
    }

    private func renderedSize() -> CGSize {
        guard let image = renderedImage() else { return .zero }
        let natural = image.size
        guard natural.width > contentWidth, natural.width > 0 else { return natural }
        let scale = contentWidth / natural.width
        return CGSize(width: contentWidth, height: (natural.height * scale).rounded())
    }

    private func renderedImage() -> NSImage? {
        guard let style = styleSheet else { return nil }
        return MermaidRendererBridge.image(source: payload.detail, styleSheet: style)
    }
}
