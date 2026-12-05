import AppKit
import SwiftMath

/// LaTeX → image, via SwiftMath's pure Core Text typesetter.
///
/// §3.3 rules out a WebView anywhere, and this is the reason it is affordable
/// to: SwiftMath fits inside the Quick Look extension's memory budget where
/// KaTeX in a `WKWebView` does not.
///
/// The single cached path — fragments, HTML export, and PDF export all come
/// through here, so a formula is typeset once per (source, style) pair no
/// matter who asks for it.  Being the only door into SwiftMath is also what
/// makes `MathFontBundle` sufficient: one guard covers every caller.
public enum MathRenderer {

    /// Typeset LaTeX to an image.  `display` selects display vs inline style.
    ///
    /// `pointSize` should come from `StyleSheet.mathPointSize`, which is the
    /// body font measured against its x-height rather than its raw point size.
    /// §11.3: most apps render formulas visibly too large next to their body
    /// text because they pass the point size straight through.
    public static func image(
        latex: String,
        display: Bool,
        pointSize: CGFloat,
        color: NSColor,
        padding: CGFloat = 0
    ) -> NSImage? {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard MathFontBundle.isAvailable else { return nil }
        _ = SwiftMathDialect.registerSymbols
        let key = MathRendererCacheKey(
            source: trimmed,
            display: display,
            pointSize: (pointSize * 4).rounded() / 4,
            colorToken: colorToken(color),
            padding: (padding * 2).rounded())
        return MarkdownFragmentImageCaches.math.image(for: key, keyCost: key.source.utf8.count) {
            let renderer = MTMathImage(
                latex: SwiftMathDialect.source(from: trimmed, display: display),
                fontSize: key.pointSize,
                textColor: color,
                labelMode: display ? .display : .text,
                textAlignment: display ? .center : .left)
            let (error, image) = renderer.asImage()
            guard error == nil, let image, image.size.width > 0, image.size.height > 0 else {
                return nil
            }
            guard padding > 0 else { return image }
            let size = NSSize(
                width: image.size.width + padding * 2,
                height: image.size.height + padding * 2)
            let padded = NSImage(size: size)
            padded.lockFocus()
            image.draw(in: NSRect(x: padding, y: padding, width: image.size.width,
                                  height: image.size.height))
            padded.unlockFocus()
            return padded
        }
    }

    private static func colorToken(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        return String(format: "%.3f,%.3f,%.3f,%.3f",
                      rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
    }
}
