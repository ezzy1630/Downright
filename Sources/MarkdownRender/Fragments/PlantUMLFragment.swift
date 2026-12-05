import AppKit

/// The Mac host supplies the local worker. Finder extensions leave this nil
/// and retain readable code; the shared renderer never starts a process.
public protocol PlantUMLRendering: AnyObject {
    func cachedImage(source: String, dark: Bool) -> NSImage?
    func hasFailed(source: String, dark: Bool) -> Bool
    func render(source: String, dark: Bool, completion: @escaping @MainActor () -> Void)
}

public enum PlantUMLFence {
    public static func accepts(_ language: String?) -> Bool {
        guard let name = language?.lowercased().split(whereSeparator: \.isWhitespace).first else { return false }
        return name == "plantuml" || name == "puml"
    }
}

final class PlantUMLFragment: ImagePlaceholderFragment {
    private var requested = false

    override var failureHeightPadding: CGFloat { 1 }
    override var snapsFailureHeight: Bool { false }

    override var failurePlaceholder: FailedObject {
        guard let loader = context?.plantUMLRenderer, let style = styleSheet else {
            return FailedObject(label: "PlantUML preview unavailable", source: payload.detail)
        }
        let dark = StyleSheet.relativeLuminance(style.background) < 0.5
        let label = loader.hasFailed(source: payload.detail, dark: dark)
            ? "PlantUML could not be rendered" : "Rendering PlantUML\u{2026}"
        return FailedObject(label: label, source: payload.detail)
    }

    override func fittedSize(_ image: NSImage) -> CGSize {
        let ratio = min(1, contentWidth / max(1, image.size.width))
        return CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
    }

    override func renderedImage() -> NSImage? { image }

    private var image: NSImage? {
        guard let loader = context?.plantUMLRenderer, let style = styleSheet else { return nil }
        let dark = StyleSheet.relativeLuminance(style.background) < 0.5
        if let image = loader.cachedImage(source: payload.detail, dark: dark) { return image }
        guard !loader.hasFailed(source: payload.detail, dark: dark) else { return nil }
        guard !requested else { return nil }
        requested = true
        let payload = payload
        let generation = context?.textView?.updateGeneration
        loader.render(source: payload.detail, dark: dark) { [weak self, weak view = context?.textView] in
            // A retained fragment may outlive its cached image. Permit a new
            // request after eviction, but never repair another source revision.
            self?.requested = false
            guard let generation else { return }
            view?.plantUMLDidRender(in: payload.sourceRange, source: payload.detail, dark: dark,
                                   blockHash: payload.parsedBlockHash, generation: generation)
        }
        return nil
    }
}
