import AppKit

extension NSView {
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
