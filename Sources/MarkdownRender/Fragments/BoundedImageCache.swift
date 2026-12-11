import AppKit
import ImageIO

final class BoundedImageCache<Key: Hashable> {
    private struct Entry {
        var image: NSImage?
        var cost: Int
        var stamp: UInt64
    }

    private let countLimit: Int
    private let totalCostLimit: Int
    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var stamp: UInt64 = 0
    private let lock = NSLock()

    init(countLimit: Int, totalCostLimit: Int) {
        self.countLimit = max(1, countLimit)
        self.totalCostLimit = max(1, totalCostLimit)
    }

    func image(for key: Key, keyCost: Int = 0, cachesNilResult: Bool = false, create: () -> NSImage?) -> NSImage? {
        lock.lock()
        if var hit = entries[key] {
            stamp &+= 1
            hit.stamp = stamp
            entries[key] = hit
            let image = hit.image
            lock.unlock()
            return image
        }
        lock.unlock()

        let image = create()
        guard let image else {
            guard cachesNilResult else { return nil }
            let cost = Self.cost(of: nil) + max(1, keyCost)
            guard cost <= totalCostLimit else { return nil }
            lock.lock()
            stamp &+= 1
            if let replaced = entries.updateValue(
                Entry(image: nil, cost: cost, stamp: stamp), forKey: key) {
                totalCost -= replaced.cost
            }
            totalCost += cost
            trimLocked()
            lock.unlock()
            return nil
        }
        let cost = Self.cost(of: image) + max(1, keyCost)
        guard cost <= totalCostLimit else { return image }

        lock.lock()
        stamp &+= 1
        if let replaced = entries.updateValue(
            Entry(image: image, cost: cost, stamp: stamp), forKey: key) {
            totalCost -= replaced.cost
        }
        totalCost += cost
        trimLocked()
        lock.unlock()
        return image
    }

    func cached(_ key: Key) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        guard var hit = entries[key] else { return nil }
        stamp &+= 1
        hit.stamp = stamp
        entries[key] = hit
        return hit.image
    }

    func store(_ image: NSImage, for key: Key, keyCost: Int = 0) {
        let cost = Self.cost(of: image) + max(1, keyCost)
        guard cost <= totalCostLimit else { return }
        lock.lock()
        stamp &+= 1
        if let replaced = entries.updateValue(
            Entry(image: image, cost: cost, stamp: stamp), forKey: key) {
            totalCost -= replaced.cost
        }
        totalCost += cost
        trimLocked()
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        totalCost = 0
        lock.unlock()
    }

    var countForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func trimLocked() {
        while entries.count > countLimit || totalCost > totalCostLimit {
            guard let victim = entries.min(by: { $0.value.stamp < $1.value.stamp }) else { return }
            entries.removeValue(forKey: victim.key)
            totalCost -= victim.value.cost
        }
    }

    private static func cost(of image: NSImage?) -> Int {
        guard let image else { return 1 }
        let pixels = image.representations.reduce(0) {
            max($0, safeProduct($1.pixelsWide, $1.pixelsHigh))
        }
        return safeProduct(max(1, pixels), 4)
    }

    private static func safeProduct(_ lhs: Int, _ rhs: Int) -> Int {
        guard lhs > 0, rhs > 0 else { return 1 }
        guard lhs <= Int.max / rhs else { return Int.max }
        return lhs * rhs
    }
}

struct MathRendererCacheKey: Hashable {
    let source: String
    let display: Bool
    let pointSize: CGFloat
    let colorToken: String
    let padding: CGFloat
}

struct MermaidCacheKey: Hashable {
    let source: String
    let styleToken: Int
    let scale: Int
}

enum MarkdownFragmentImageCaches {
    static let images = ImageRenderCache()
    static let math = BoundedImageCache<MathRendererCacheKey>(
        countLimit: 128, totalCostLimit: 16 * 1024 * 1024)
    static let mermaid = BoundedImageCache<MermaidCacheKey>(
        countLimit: 48, totalCostLimit: 24 * 1024 * 1024)
}

final class ImageRenderCache {
    private struct Key: Hashable {
        let url: URL
        let maxPixelDimension: Int
    }

    private struct Freshness: Hashable {
        let fileSize: Int64?
        let modified: Date?
    }

    private let cache: BoundedImageCache<Key>
    private var freshness: [URL: Freshness] = [:]
    private var sourceSizes: [URL: CGSize] = [:]
    private var failedLoads: Set<Key> = []
    private var inFlight: [Key: [(@Sendable @MainActor (NSImage?) -> Void)]] = [:]
    private let lock = NSLock()

    init(countLimit: Int = 96, totalCostLimit: Int = 32 * 1024 * 1024) {
        cache = BoundedImageCache(countLimit: countLimit, totalCostLimit: totalCostLimit)
    }

    private func key(for url: URL, maxPixelDimension: Int) -> Key {
        Key(url: url.standardizedFileURL, maxPixelDimension: max(1, maxPixelDimension))
    }

    func cachedImage(for url: URL, maxPixelDimension: Int) -> NSImage? {
        cache.cached(key(for: url, maxPixelDimension: maxPixelDimension))
    }

    func cachedSize(for url: URL) -> CGSize? {
        lock.lock()
        defer { lock.unlock() }
        return sourceSizes[url.standardizedFileURL]
    }

    func hasFailed(for url: URL, maxPixelDimension: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failedLoads.contains(key(for: url, maxPixelDimension: maxPixelDimension))
    }

    func loadImageAsync(
        for url: URL,
        maxPixelDimension: Int,
        completion: @escaping @Sendable @MainActor (NSImage?) -> Void
    ) {
        let key = key(for: url, maxPixelDimension: maxPixelDimension)
        lock.lock()
        if var callbacks = inFlight[key] {
            callbacks.append(completion)
            inFlight[key] = callbacks
            lock.unlock()
            return
        }
        inFlight[key] = [completion]
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            let image = self.decodeIfNeeded(for: key)
            let callbacks: [(@Sendable @MainActor (NSImage?) -> Void)]
            self.lock.lock()
            callbacks = self.inFlight.removeValue(forKey: key) ?? []
            self.lock.unlock()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for callback in callbacks { callback(image) }
                }
            }
        }
    }

    private func decodeIfNeeded(for key: Key) -> NSImage? {
        let url = key.url
        let current = Self.freshness(of: url)
        let cached = cache.cached(key)
        lock.lock()
        let changed = freshness[url] != current
        if changed {
            freshness[url] = current
            failedLoads = failedLoads.filter { $0.url != url }
            sourceSizes.removeValue(forKey: url)
        }
        let isFailed = failedLoads.contains(key)
        lock.unlock()
        if isFailed, !changed { return nil }
        if let cached, !changed { return cached }
        guard let image = Self.downsampledImage(at: url, maxPixelDimension: key.maxPixelDimension) else {
            lock.lock()
            failedLoads.insert(key)
            lock.unlock()
            return nil
        }
        lock.lock()
        failedLoads.remove(key)
        sourceSizes[url] = image.size
        lock.unlock()
        cache.store(image, for: key, keyCost: url.path.utf8.count)
        return image
    }

    private static func freshness(of url: URL) -> Freshness {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return Freshness(fileSize: values?.fileSize.map(Int64.init), modified: values?.contentModificationDate)
    }

    private static func downsampledImage(at url: URL, maxPixelDimension: Int) -> NSImage? {
        if url.pathExtension.lowercased() == "svg" {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  // unreadable-ok: the image draws as missing.
                  size <= 20 * 1024 * 1024, let data = try? Data(contentsOf: url) else { return nil }
            return SVGImageDecoder.decode(data, maxPixelDimension: maxPixelDimension)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sourceWidth = properties?[kCGImagePropertyPixelWidth] as? CGFloat
        let sourceHeight = properties?[kCGImagePropertyPixelHeight] as? CGFloat
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
            kCGImageSourceShouldCache: false,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let naturalSize: CGSize
        if let sourceWidth, let sourceHeight,
           sourceWidth.isFinite, sourceHeight.isFinite, sourceWidth > 0, sourceHeight > 0 {
            let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
            naturalSize = (5...8).contains(orientation)
                ? CGSize(width: sourceHeight, height: sourceWidth)
                : CGSize(width: sourceWidth, height: sourceHeight)
        } else {
            naturalSize = CGSize(width: cgImage.width, height: cgImage.height)
        }
        // NSImage(cgImage:size:) reports the natural canvas as its snapshot
        // representation's pixel size. Keep an explicit bitmap representation
        // so the cache charges for the thumbnail while layout keeps the source size.
        let representation = NSBitmapImageRep(cgImage: cgImage)
        representation.size = naturalSize
        let image = NSImage(size: naturalSize)
        image.addRepresentation(representation)
        if let declared = properties?[kCGImagePropertyHasAlpha] as? Bool {
            image.representations.first?.hasAlpha = declared
        }
        image.animatedSource = AnimatedImageSource(url: url)
        return image
    }
}
