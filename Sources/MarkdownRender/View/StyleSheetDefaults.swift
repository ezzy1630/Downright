import AppKit

extension StyleSheet {
    public static var current: StyleSheet {
        StyleSheet(
            theme: ThemeStore.shared.current,
            appearance: NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        )
    }
}

enum GutterChrome {
    static let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    static let bodyFont = NSFont.systemFont(ofSize: 11)

    static func animate(
        reduceMotion: Bool,
        duration: TimeInterval,
        _ body: @escaping (NSAnimationContext) -> Void,
        completion: (() -> Void)? = nil
    ) {
        Motion.run(reduceMotion: reduceMotion, duration: duration, changes: body, completion: completion)
    }
}

extension NSColor {
    public func panelAlpha(_ alpha: CGFloat, increaseContrast: Bool) -> NSColor {
        withAlphaComponent(increaseContrast ? min(1, alpha * 1.8) : alpha)
    }
}
