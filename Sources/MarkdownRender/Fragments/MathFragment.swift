import AppKit
import MarkdownCore

/// Block math (§11.3), typeset by SwiftMath and **sized optically against body
/// text**: the point size handed to the renderer is `styleSheet.mathPointSize`,
/// which is the body font measured by its x-height, not its raw point size.
/// Passing the raw point size is why most apps render formulas visibly too
/// large next to their prose, and it is one of the differences you notice
/// immediately.
///
/// The typeset image is held in a shared, cost-bounded cache keyed by source
/// and resolved style.  Fragments do not retain one image per payload, which
/// keeps long documents from turning relayout into permanent image memory.
final class MathFragment: ImagePlaceholderFragment {

    /// A formula that will not typeset is agent output, not an error state —
    /// but silent dimmed source reads as intentional.  Name the failure and
    /// keep the source under it, exactly as a broken diagram does.
    override var failureLabel: String { "Formula could not be typeset" }

    override var imageHeightPadding: CGFloat { 0.7 }

    override func renderedImage() -> NSImage? {
        guard let style = styleSheet else { return nil }
        let pointSize = style.mathPointSize * 1.12
        // SwiftMath crops tightly to the glyph bounds; the padded bitmap keeps
        // ≥ 8pt of air on every edge so a tall formula never clips through its
        // own line box (§11.3).
        return MathRenderer.image(latex: payload.detail, display: true,
                                  pointSize: pointSize, color: style.text, padding: 8)
    }
}
