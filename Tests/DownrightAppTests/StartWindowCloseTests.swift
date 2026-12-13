import AppKit
import Foundation
import NativeUITestSupport
import Testing

@testable import DownrightApp

/// The start window is a normal titled window: its close button has to work,
/// and closing it must not resurrect it.
@Suite("Start window close", .serialized)
@MainActor
struct StartWindowCloseTests {
    @Test func theCloseButtonIsEnabledAndClosesTheWindow() throws {
        let controller = StartWindowController(recents: [])
        let window = try #require(controller.window)
        window.orderBack(nil)
        window.layoutIfNeeded()
        let close = try #require(window.standardWindowButton(.closeButton))
        let point = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
        try WindowInput(window).click(at: point)

        #expect(!window.isVisible, "the close button must close the start window")
    }

    @Test func theTrafficLightsAreHitInTheTitlebarStrip() throws {
        let controller = StartWindowController(recents: [])
        let window = try #require(controller.window)
        window.orderBack(nil)
        window.layoutIfNeeded()
        let close = try #require(window.standardWindowButton(.closeButton))
        let point = close.convert(
            NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil
        )

        // The content view covers the window (fullSizeContentView); the strip
        // above contentLayoutRect must fall through to the window chrome.
        #expect(window.contentView?.hitTest(point) == nil)

        let minimised = try #require(window.standardWindowButton(.miniaturizeButton))
        let zoom = try #require(window.standardWindowButton(.zoomButton))
        for button in [minimised, zoom] {
            let buttonPoint = button.convert(
                NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil
            )
            #expect(window.contentView?.hitTest(buttonPoint) == nil)
        }
    }

    @Test func theUpdatePillIsHitWhereItReachesIntoTheStrip() throws {
        let controller = StartWindowController(recents: [])
        let window = try #require(controller.window)
        window.orderBack(nil)
        let pill = try #require(descendants(of: window.contentView).first { $0 is UpdateStatusPill })
        // Shown as it is when an update is ready or a check failed.
        pill.isHidden = false
        window.layoutIfNeeded()
        let topInset: CGFloat = 3
        let local = NSPoint(x: pill.bounds.midX, y: pill.isFlipped ? topInset : pill.bounds.maxY - topInset)
        let point = pill.convert(local, to: nil)
        try #require(point.y >= window.contentLayoutRect.maxY, "the pill reaches into the titlebar strip")

        let hit = window.contentView?.hitTest(point)
        #expect(hit.map { $0.isDescendant(of: pill) } == true, "the whole pill takes clicks")
    }

    private func descendants(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}
