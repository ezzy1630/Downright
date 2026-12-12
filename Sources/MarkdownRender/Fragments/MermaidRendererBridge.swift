import AppKit
import BeautifulMermaid

public enum MermaidRendererBridge {

    static let maximumPixelDimension = 2048

    static func rasterScale(width: CGFloat, height: CGFloat, requested: CGFloat) -> CGFloat? {
        guard width.isFinite, height.isFinite, requested.isFinite,
              width > 0, height > 0, requested > 0 else { return nil }
        return min(requested, CGFloat(maximumPixelDimension) / max(width, height))
    }

    public static func image(source: String, styleSheet: StyleSheet) -> NSImage? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let scale = scale()
        let key = MermaidCacheKey(
            source: trimmed,
            styleToken: StyleToken.of(styleSheet),
            scale: Int((scale * 2).rounded()))

        return MarkdownFragmentImageCaches.mermaid.image(
            for: key, keyCost: key.source.utf8.count, cachesNilResult: true) {
            // Render via `prepare(from:)` into our own bitmap context rather than
            // through `renderImage(from:scale:)`.  The latter's AppKit branch
            // (`_renderPrepared`) draws the diagram into a raw CGContext without
            // flipping it to y=0-at-top first, which mirrors the shapes while
            // `LabelRenderer` locally re-flips the text — the exact split that
            // renders node labels upside down (§11.3).  `MermaidLayer`'s AppKit
            // path flips the context before rendering; we replicate that here
            // so shapes and labels agree on one coordinate system.
            let renderer = MermaidImageRenderer(theme: theme(from: styleSheet), config: LayoutConfig())
            guard let prepared = try? renderer.prepare(from: trimmed) else { return nil }
            return render(prepared, scale: scale)
        }
    }

    /// The crop is the point of this function.  `prepared.bounds` is the
    /// layout's own idea of its extent, and for several diagram kinds — a
    /// sequence diagram above all — that is materially taller and wider than
    /// anything drawn: reserved lifeline runway, room for labels that turned
    /// out to be short.  Sizing the fragment from it left a band of dead space
    /// under every diagram that read as a layout bug, and no amount of tuning
    /// the fragment's own padding could fix it because the emptiness was
    /// *inside the image*.  Rendering with slack and then measuring the alpha
    /// channel makes the returned size mean "this is how big the drawing is",
    /// which is the only size the fragment can lay out honestly.
    static func render(_ prepared: PreparedDiagram, scale requestedScale: CGFloat) -> NSImage? {
        let bounds = prepared.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let slack: CGFloat = 32
        let padded = bounds.insetBy(dx: -slack, dy: -slack)
        guard padded.minX.isFinite, padded.minY.isFinite,
              padded.maxX.isFinite, padded.maxY.isFinite,
              let scale = rasterScale(width: padded.width, height: padded.height, requested: requestedScale)
        else { return nil }
        let pixelWidth = Int((padded.width * scale).rounded())
        let pixelHeight = Int((padded.height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              pixelWidth <= maximumPixelDimension, pixelHeight <= maximumPixelDimension,
              let ctx = CGContext(
                  data: nil, width: pixelWidth, height: pixelHeight,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -padded.minX, y: -padded.minY)
        prepared.render(ctx, bounds)
        guard let cgImage = ctx.makeImage() else { return nil }

        guard let ink = inkBounds(of: ctx), let cropped = cgImage.cropping(to: ink) else {
            return NSImage(cgImage: cgImage, size: padded.size)
        }
        return NSImage(cgImage: cropped,
                       size: CGSize(width: CGFloat(cropped.width) / scale,
                                    height: CGFloat(cropped.height) / scale))
    }

    private static func inkBounds(of ctx: CGContext) -> CGRect? {
        guard let base = ctx.data, ctx.bitsPerComponent == 8 else { return nil }
        let width = ctx.width
        let height = ctx.height
        let stride = ctx.bytesPerRow
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let alphaFloor: UInt8 = 8

        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = pixels + y * stride
            var rowMinX = -1
            var rowMaxX = -1
            for x in 0..<width where row[x * 4 + 3] > alphaFloor {
                if rowMinX < 0 { rowMinX = x }
                rowMaxX = x
            }
            guard rowMinX >= 0 else { continue }
            minX = min(minX, rowMinX)
            maxX = max(maxX, rowMaxX)
            minY = min(minY, y)
            maxY = max(maxY, y)
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    public static func theme(from styleSheet: StyleSheet) -> DiagramTheme {
        DiagramTheme(
            background: styleSheet.background,
            foreground: styleSheet.text,
            line: styleSheet.rule,
            accent: styleSheet.accent,
            muted: styleSheet.textSecondary,
            surface: styleSheet.codeBackground,
            border: styleSheet.codeRule,
            font: styleSheet.bodyFont(),
            lineWidth: styleSheet.increaseContrast ? 2.25 : 1.75,
            cornerRadius: 8,
            transparent: true)
    }

    private static func scale() -> CGFloat {
        NSScreen.main?.backingScaleFactor ?? 2
    }
}
