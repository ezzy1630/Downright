import AppKit
import SwiftMath

public enum MathRenderer {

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
            // SwiftMath crops its bitmap tightly to the glyph bounds, so a
            // formula can sit flush against (or past) its own frame.  The
            // block fragment asks for 8pt of air on every edge; without it a
            // tall integral or fraction clips through the top of the line box.
            let size = NSSize(
                width: image.size.width + padding * 2,
                height: image.size.height + padding * 2)
            // A drawing handler, like SwiftMath's own image, so the padded
            // formula rasterizes at each destination's scale. `lockFocus`
            // baked one bitmap at creation, and the cache served it blurred
            // to a Retina line.
            let formula = NSRect(x: padding, y: padding, width: image.size.width,
                                 height: image.size.height)
            return NSImage(size: size, flipped: false) { _ in
                image.draw(in: formula)
                return true
            }
        }
    }

    private static func colorToken(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        return String(format: "%.3f,%.3f,%.3f,%.3f",
                      rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
    }
}
