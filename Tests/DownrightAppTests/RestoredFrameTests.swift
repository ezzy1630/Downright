import AppKit
import Foundation
import Testing

@testable import DownrightApp

/// A restored window has to be reachable and resizable: a frame wider than the
/// screen cannot be dragged back into shape.
@Suite("Restored window frame", .serialized)
@MainActor
struct RestoredFrameTests {
    private var screen: NSRect { (NSScreen.main ?? NSScreen.screens[0]).visibleFrame }

    @Test func aFrameWiderThanTheScreenComesBackWithinIt() throws {
        let height = min(728, screen.height - 200)
        let tooWide = NSRect(
            x: screen.minX + 66, y: screen.minY + 100, width: screen.width + 1600, height: height
        )

        let restored = try #require(AppDelegate.reachableFrame(tooWide))

        #expect(restored.width <= screen.width)
        #expect(restored.height <= screen.height)
        #expect(screen.contains(restored), "every edge is on the screen, so it can be resized by hand")
        #expect(restored.maxY == tooWide.maxY, "the title bar keeps its edge")
    }

    @Test func aFrameTallerThanTheScreenComesBackWithinIt() throws {
        let height = screen.height + 600
        let tooTall = NSRect(x: screen.minX + 40, y: screen.maxY - 30 - height, width: 600, height: height)

        let restored = try #require(AppDelegate.reachableFrame(tooTall))

        #expect(restored.height <= screen.height)
        #expect(screen.contains(restored))
    }

    @Test func aReachableFrameKeepsItsSizeAndPosition() throws {
        let frame = NSRect(x: screen.minX + 100, y: screen.minY + 120, width: 600, height: 400)

        #expect(AppDelegate.reachableFrame(frame) == frame)
    }

    @Test func aFrameThatFitsKeepsAPlacementPartlyOffScreen() throws {
        let frame = NSRect(x: screen.maxX - 300, y: screen.minY + 120, width: 600, height: 400)

        #expect(AppDelegate.reachableFrame(frame) == frame)
    }

    @Test func anOffscreenFrameIsCentredOnTheMainScreen() throws {
        let lost = NSRect(x: 40_000, y: 40_000, width: 600, height: 400)

        let restored = try #require(AppDelegate.reachableFrame(lost))

        #expect(abs(restored.midX - screen.midX) < 1)
        #expect(abs(restored.midY - screen.midY) < 1)
    }
}
