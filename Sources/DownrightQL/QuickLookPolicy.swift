import Foundation

@available(macOS 14.0, *)
public enum QuickLookPolicy {
    public static let memoryCeilingBytes = 60 * 1024 * 1024
    public static let largeFileThresholdBytes = 2 * 1024 * 1024
    public static let fullReadLimitBytes = largeFileThresholdBytes
    public static let prefixBlockCount = 60
    public static let prefixReadLimitBytes = fullReadLimitBytes
    public static let prefixRenderLimitBytes = 512 * 1024
    public static let prefixRenderLimitUTF16 = 512 * 1024
    public static let minimumDensityGutterWidth: CGFloat = 520

    public enum Presentation: Equatable, Sendable {
        case full
        case prefix(blockCount: Int)
    }

    public static func presentation(forByteCount byteCount: Int) -> Presentation {
        byteCount > largeFileThresholdBytes ? .prefix(blockCount: prefixBlockCount) : .full
    }
}
