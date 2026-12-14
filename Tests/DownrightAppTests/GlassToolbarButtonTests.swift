import AppKit
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct GlassToolbarButtonTests {
    /// A button lays out before its glass re-sizes the content view that
    /// holds the glyph, so the glyph must stay centred through every resize,
    /// not only the first layout.
    @Test(arguments: [[34, 44], [24, 60, 34], [44, 28, 34]] as [[CGFloat]])
    func theGlyphStaysCentredAsTheButtonResizes(sides: [CGFloat]) throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let button = ToolbarActionButton(
            symbol: "magnifyingglass",
            label: "Find",
            help: "Find",
            target: nil,
            action: #selector(NSResponder.cancelOperation(_:)),
            usesGlassSurface: true
        )
        window.contentView?.addSubview(button)

        for side in sides {
            button.frame = NSRect(x: 10, y: 10, width: side, height: side)
            window.contentView?.layoutSubtreeIfNeeded()

            let glyph = try #require(imageViews(in: button).first { $0.image != nil })
            let frame = glyph.convert(glyph.bounds, to: button)
            #expect(abs(frame.midX - side / 2) <= 0.5, "glyph centre x \(frame.midX) in a \(side) pt button after \(sides)")
            #expect(abs(frame.midY - side / 2) <= 0.5, "glyph centre y \(frame.midY) in a \(side) pt button after \(sides)")
            #expect(button.bounds.contains(frame), "glyph \(frame) leaves a \(side) pt button")
        }
    }

    private func imageViews(in view: NSView) -> [NSImageView] {
        view.subviews.flatMap { subview -> [NSImageView] in
            ((subview as? NSImageView).map { [$0] } ?? []) + imageViews(in: subview)
        }
    }
}
