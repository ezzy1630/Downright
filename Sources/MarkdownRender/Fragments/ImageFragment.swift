import AppKit
import MarkdownCore

private typealias ImageLoadHost = MarkdownTextView

private final class ImageLoadCompletionBox: @unchecked Sendable {
    weak var view: ImageLoadHost?
    let payload: FragmentPayload
    weak var fragment: ImageFragment?

    init(view: ImageLoadHost?, payload: FragmentPayload, fragment: ImageFragment) {
        self.view = view
        self.payload = payload
        self.fragment = fragment
    }
}

final class ImageFragment: DownrightFragment {
    private var loadPending = false

    private enum LoadResult {
        case loaded(NSImage)
        case loading
        case missing
        case blocked
    }

    override var suppressesText: Bool { true }

    override var overrideHeight: CGFloat? {
        guard isFirstParagraphOfBlock else { return 0 }
        guard let style = styleSheet else { return nil }
        let grid = max(1, style.baselineGrid)
        let picture = displaySize()
        var height = picture.height
        if !caption.isEmpty { height += RenderMetrics.imageCaptionGap + style.lineHeight }
        return RenderMetrics.snap(height + style.lineHeight * 0.5, grid: grid)
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        let rawPoint = point
                guard isFirstParagraphOfBlock, let style = styleSheet else { return }
        let picture = displaySize()
        let origin = CGPoint(x: point.x + max(0, (proseContentWidth - picture.width) / 2), y: point.y)
        let rect = CGRect(origin: origin, size: picture)

        // TextKit can paint an offscreen fragment into its own rendering
        // surface. That is not a request to fill the viewport's pixel cache.
        let shouldLoad: Bool
        if let view = context?.textView, view.enclosingScrollView != nil {
            let frame = super.layoutFragmentFrame
            let inView = rect.offsetBy(dx: frame.minX - rawPoint.x + view.textContainerOrigin.x,
                                       dy: frame.minY - rawPoint.y + view.textContainerOrigin.y)
            shouldLoad = inView.intersects(view.visibleRect)
        } else {
            shouldLoad = true
        }
        let result = loadResult(startLoad: shouldLoad)
        if case let .loaded(image) = result {
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 2),
                         blur: RenderMetrics.imageShadowRadius,
                         color: NSColor.black.withAlphaComponent(style.increaseContrast ? 0 : 0.18).cgColor)
            cg.fillRect(rect, color: matte(for: image, style: style),
                        radius: RenderMetrics.imageCornerRadius)
            cg.restoreGState()
            draw(image: image, in: rect, in: cg, cornerRadius: RenderMetrics.imageCornerRadius)
            if let animation = image.animatedSource, let view = context?.textView {
                let frame = super.layoutFragmentFrame
                let inContainer = rect.offsetBy(dx: frame.minX - rawPoint.x, dy: frame.minY - rawPoint.y)
                let anchor = ImagePlaybackAnchor(range: payload.imageSyntaxRange ?? payload.sourceRange, source: payload.detail)
                view.showAnimation(image, animation: animation, anchor: anchor, containerRect: inContainer,
                                   background: matte(for: image, style: style), cornerRadius: RenderMetrics.imageCornerRadius)
            }
            if style.theme.appearance == .dark {
                cg.setStrokeColor(style.text.withAlphaComponent(0.08).cgColor)
                cg.setLineWidth(1)
                cg.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
            }
        } else if case .loading = result {
            cg.saveGState()
            cg.setFillColor(style.codeBackground.withAlphaComponent(0.55).cgColor)
            cg.addPath(CGPath(
                roundedRect: rect,
                cornerWidth: RenderMetrics.imageCornerRadius,
                cornerHeight: RenderMetrics.imageCornerRadius,
                transform: nil))
            cg.fillPath()
            cg.restoreGState()
        } else {
            let failure: FailedObject = switch result {
            case .blocked: blocked
            case .missing, .loaded, .loading: missing
            }
            drawFailedObject(failure, in: rect, style: style, in: cg)
        }

        guard !caption.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSAttributedString(string: caption, attributes: [
            .font: style.bodyFont().withSize(style.bodyFont().pointSize * 0.86),
            .foregroundColor: style.textSecondary,
            .paragraphStyle: paragraph,
        ])
        cg.drawText(text, in: CGRect(x: point.x, y: rect.maxY + RenderMetrics.imageCaptionGap,
                                     width: proseContentWidth, height: style.lineHeight), flipped: true)
    }

    private var caption: String {
        guard let storage = context?.storage, payload.sourceRange.location < storage.length else { return "" }
        return storage.attribute(.drReference, at: payload.sourceRange.location, effectiveRange: nil) as? String ?? ""
    }

    private var missing: FailedObject {
        FailedObject(label: compactFailureLabel("Missing image"), source: "")
    }

    private var blocked: FailedObject {
        FailedObject(label: compactFailureLabel("Blocked image"), source: "")
    }

    private func compactFailureLabel(_ label: String) -> String {
        payload.detail.isEmpty ? label : "\(label)  ·  \(payload.detail)"
    }

    private func matte(for image: NSImage, style: StyleSheet) -> NSColor {
        guard (image.representations.first?.hasAlpha == true) else { return style.background }
        let page = style.background
        let ink = style.text
        guard Self.brightness(of: ink) > Self.brightness(of: page) else { return page }
        return ink.mixed(with: page, amount: 0.06)
    }

    private static func brightness(of color: NSColor) -> CGFloat {
        (color.usingColorSpace(.sRGB) ?? color).brightnessComponent
    }

    private func displaySize() -> CGSize {
        let natural: CGSize?
        if case let .loaded(image) = loadResult(startLoad: false) {
            natural = image.size
        } else if remoteRequest() == nil, let request = resolvedRequest(),
                  LocalAssetPolicy.allows(request, authorizer: context?.localAssetAuthorizer) {
            natural = MarkdownFragmentImageCaches.images.cachedSize(for: request.url)
        } else {
            natural = nil
        }
        guard let natural, natural.width > 0, natural.height > 0 else {
            guard let style = styleSheet else { return CGSize(width: proseContentWidth, height: 64) }
            return CGSize(width: proseContentWidth,
                          height: failedObjectHeight(missing, style: style))
        }
        return fittedSize(natural)
    }

    private func fittedSize(_ natural: CGSize) -> CGSize {
        let viewportCap = viewportHeightCap
        let widthScale = min(1, proseContentWidth / natural.width)
        let heightScale = min(1, viewportCap / natural.height)
        let scale = min(widthScale, heightScale)
        return CGSize(width: (natural.width * scale).rounded(), height: (natural.height * scale).rounded())
    }

    private func loadResult(startLoad: Bool) -> LoadResult {
        if let (url, loader) = remoteRequest() { return remoteResult(url, loader: loader, startLoad: startLoad) }
        guard let request = resolvedRequest() else { return .blocked }
        guard LocalAssetPolicy.allows(
            request, authorizer: context?.localAssetAuthorizer
        ) else { return .blocked }
        let dimension = targetPixelDimension
        guard let image = MarkdownFragmentImageCaches.images.cachedImage(
            for: request.url, maxPixelDimension: dimension
        ) else {
            if startLoad { scheduleAsyncLoad(request.url, dimension: dimension) }
            return MarkdownFragmentImageCaches.images.hasFailed(for: request.url, maxPixelDimension: dimension)
                ? .missing : .loading
        }
        return .loaded(image)
    }

    private func scheduleAsyncLoad(_ url: URL, dimension: Int) {
        guard !loadPending else { return }
        loadPending = true
        let wasFailed = MarkdownFragmentImageCaches.images.hasFailed(for: url, maxPixelDimension: dimension)
        let box = ImageLoadCompletionBox(view: context?.textView, payload: payload, fragment: self)
        MarkdownFragmentImageCaches.images.loadImageAsync(
            for: url, maxPixelDimension: dimension
        ) { image in
            box.fragment?.loadPending = false
            guard image != nil || !wasFailed else { return }
            box.view?.imageLoadDidFinish(box.payload)
        }
    }

    private var viewportHeightCap: CGFloat {
        max(120, (context?.textView?.enclosingScrollView?.contentSize.height ?? 800) * 0.70)
    }

    private var targetPixelDimension: Int {
        let scale = context?.textView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        let points: CGFloat
        if let request = resolvedRequest(),
           LocalAssetPolicy.allows(request, authorizer: context?.localAssetAuthorizer),
           let natural = MarkdownFragmentImageCaches.images.cachedSize(for: request.url) {
            let fitted = fittedSize(natural)
            points = max(fitted.width, fitted.height)
        } else {
            points = max(contentWidth, viewportHeightCap)
        }
        return min(2048, max(1, Int(ceil(points * scale))))
    }

    private func remoteRequest() -> (URL, RemoteImageLoading)? {
        guard let loader = context?.remoteImageLoader else { return nil }
        let raw = payload.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("https://"),
              let url = URL(string: raw), url.host?.isEmpty == false else { return nil }
        return (url, loader)
    }

    private func remoteResult(_ url: URL, loader: RemoteImageLoading, startLoad: Bool) -> LoadResult {
        let dimension = targetPixelDimension
        if let image = loader.cachedImage(for: url, maxPixelDimension: dimension) { return .loaded(image) }
        if loader.hasFailed(url) { return .missing }
        guard startLoad, !loadPending else { return .loading }
        loadPending = true
        let box = ImageLoadCompletionBox(view: context?.textView, payload: payload, fragment: self)
        loader.loadImage(for: url, maxPixelDimension: dimension) { _ in
            box.fragment?.loadPending = false
            box.view?.imageLoadDidFinish(box.payload)
        }
        return .loading
    }

    private func resolvedRequest() -> LocalAssetRequest? {
        LocalAssetPolicy.request(raw: payload.detail, documentURL: context?.documentURL)
    }
}
