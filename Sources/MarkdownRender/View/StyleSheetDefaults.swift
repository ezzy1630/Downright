import AppKit

extension StyleSheet {
    /// The style a view is born with.
    ///
    /// Hosts summon views with no arguments and assign the real sheet on the
    /// next line, so this only has to be *valid* — reading the current theme
    /// means it is also correct for the frame before that assignment lands, and
    /// it keeps `styleSheet` non-optional so nothing ever has to draw a
    /// "no theme yet" state.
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
    /// Alpha that respects Increase Contrast (§11.4): a 12% tick that reads as
    /// a hint at normal contrast has to become visible, not stay decorative.
    public func panelAlpha(_ alpha: CGFloat, increaseContrast: Bool) -> NSColor {
        withAlphaComponent(increaseContrast ? min(1, alpha * 1.8) : alpha)
    }
}
