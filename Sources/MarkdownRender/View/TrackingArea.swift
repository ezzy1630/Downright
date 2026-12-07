import AppKit

extension NSView {
    /// Swaps `area` for a fresh one covering the current bounds.  `bounds` moves
    /// on every resize and a stale area keeps reporting the old rect, so every
    /// hovering view rebuilds one the same way — once, here.
    ///
    /// Shared with the app target, which has hovering views of its own; one
    /// implementation so the two targets cannot drift apart.
    public func refreshTrackingArea(
        _ area: inout NSTrackingArea?,
        options: NSTrackingArea.Options
    ) {
        if let area { removeTrackingArea(area) }
        let replacement = NSTrackingArea(rect: bounds, options: options, owner: self)
        addTrackingArea(replacement)
        area = replacement
    }
}
