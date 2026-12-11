import AppKit
import Testing
@testable import DownrightApp

/// The suite runs on a Mac someone is working on, so nothing it opens may
/// appear there. These read WindowServer's own record, not AppKit's.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DOWNRIGHT_SHOW_ON_SCREEN"] != "1"))
@MainActor
struct OffScreenTests {
    /// The opacity on screen, once WindowServer has actually placed the window.
    private func serverAlpha(of window: NSWindow) async throws -> Double {
        func placed() -> Double? {
            let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            return all?.first { $0[kCGWindowNumber as String] as? Int == window.windowNumber }?[
                kCGWindowAlpha as String] as? Double
        }
        try #require(await waitForAppKitState("WindowServer to place the window") { placed() != nil })
        return try #require(placed())
    }

    @Test("a window shown the ordinary way stays invisible")
    func shownWindowsStayInvisible() async throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let window = try #require(controller.window)
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        #expect(window.isVisible)
        #expect(try await serverAlpha(of: window) == 0)

        window.alphaValue = 1
        #expect(try await serverAlpha(of: window) == 0)
    }

    @Test("panels stay invisible and the test process never becomes active")
    func panelsStayInvisible() async throws {
        let panel = NSPanel(contentRect: NSRect(x: 40, y: 40, width: 80, height: 80),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.orderFrontRegardless()
        #expect(try await serverAlpha(of: panel) == 0)
        #expect(panel.ignoresMouseEvents)

        NSApp.activate(ignoringOtherApps: true)
        #expect(!NSApp.isActive)
    }

    @Test("only a launch by a tool needs permission to appear")
    func toolLaunchesNeedPermission() {
        let refusal = ScreenPermission.refusal
        let isolated = ["DOWNRIGHT_SUPPORT_DIRECTORY": "/tmp/fixture"]
        #expect(refusal([:], false) == nil, "an ordinary launch opens")
        #expect(refusal(isolated, false)?.contains("UIDriver") == true)
        #expect(refusal([:], true)?.contains("UIDriver") == true)
        #expect(refusal(isolated.merging(["DOWNRIGHT_SHOW_ON_SCREEN": "1"]) { $1 }, true) == nil)
    }
}
