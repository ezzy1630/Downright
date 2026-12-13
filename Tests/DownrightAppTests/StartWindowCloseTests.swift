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
}
