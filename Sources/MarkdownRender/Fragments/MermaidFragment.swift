import AppKit
import MarkdownCore

/// Mermaid diagrams (§11.3), rendered natively by `beautiful-mermaid-swift`
/// and themed from the active palette so diagrams and code blocks share one
/// look (§11.2).
///
/// Rendered lazily — the first time the fragment is actually asked to draw,
/// which is the first time it enters the viewport — and held in a shared,
/// cost-bounded cache.  §10's memory discipline depends on this laziness and
/// bounded retention holding in the Quick Look extension too.
final class MermaidFragment: ImagePlaceholderFragment {

    /// A diagram that will not render is agent output, not a crash — but it is
    /// also not two clipped lines of grey source, which is what a fixed
    /// two-line box gave it.  Same trust instrument as a missing image (§8.4).
    override var failureLabel: String { "Diagram could not be rendered" }

    // The bridge returns the diagram cropped to its own ink, so all the air
    // around it is decided here: one line height, split above and below by the
    // centring in drawObject.
    override var imageHeightPadding: CGFloat { 1 }

    /// Point size, not pixel size: the renderer draws at backing scale, so the
    /// image's own `size` is already in points but a wide diagram still has to
    /// be brought inside the measure.
    override func fittedSize(_ image: NSImage) -> CGSize {
        let natural = image.size
        guard natural.width > contentWidth, natural.width > 0 else { return natural }
        let scale = contentWidth / natural.width
        return CGSize(width: contentWidth, height: (natural.height * scale).rounded())
    }

    override func renderedImage() -> NSImage? {
        guard let style = styleSheet else { return nil }
        return MermaidRendererBridge.image(source: payload.detail, styleSheet: style)
    }
}
