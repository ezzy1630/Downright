// Authored by Claude Code as directed by Brad Nicholas <70774+bradn@users.noreply.github.com>
import AppKit

public protocol RemoteImageLoading: AnyObject {
    func cachedImage(for url: URL, maxPixelDimension: Int) -> NSImage?
    func hasFailed(_ url: URL) -> Bool
    func loadImage(for url: URL, maxPixelDimension: Int, completion: @escaping @MainActor (NSImage?) -> Void)
}
