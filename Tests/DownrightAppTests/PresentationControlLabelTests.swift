import AppKit
import MarkdownRender
import Testing

@testable import DownrightApp

/// Reads the labels the real Document/Source control draws in a window that is
/// not key, and measures them against the control's pill. Kept independent of
/// the palette so it measures what reaches the screen, whatever produces it.
@Suite("Presentation control labels", .serialized)
@MainActor
struct PresentationControlLabelTests {
    @Test func anInactiveWindowsLabelsStayReadable() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let sheet = StyleSheet(theme: .fallback, appearance: appearance)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
                styleMask: [.titled], backing: .buffered, defer: true
            )
            window.appearance = appearance
            let control = ToolbarPresentationControl(onChange: { _ in })
            control.frame = NSRect(x: 20, y: 40, width: 184, height: 34)
            window.contentView?.addSubview(control)
            control.styleSheet = sheet
            control.setSelectedSegment(0)
            #expect(!window.isKeyWindow, "the test measures the inactive window")

            let buttons = buttons(in: control)
            try #require(buttons.count == 2)
            let pill = ChromeGlass.opaqueFallbackColor(sheet, tint: .control)
            for (index, button) in buttons.enumerated() {
                let title = button.attributedTitle
                let color = try #require(
                    title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                )
                let measured = contrast(color, over: pill, appearance: appearance)
                let floor: CGFloat = index == 0 ? 4.5 : 3.0
                #expect(
                    measured >= floor,
                    "\(name.rawValue) \(button.title): \(measured) is below \(floor):1"
                )
            }
        }
    }

    @Test func aThemeChangeRedrawsTheLabels() throws {
        let controller = sizedSwipeController(reduceMotion: true)
        defer { controller.close() }
        let rail = try #require(controller.toolbarPresentationControl)
        func titleColors() throws -> [NSColor] {
            try buttons(in: rail).map { button in
                try #require(button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            }
        }
        let light = try #require(ThemeStore.shared.themes.first { $0.name == "Solarized Light" })
        let dark = try #require(ThemeStore.shared.themes.first { $0.name == "Nord" })

        controller.rebuildStyleSheet(theme: light)
        let before = try titleColors()
        controller.rebuildStyleSheet(theme: dark)
        let after = try titleColors()

        try #require(before.count == 2 && after.count == 2)
        #expect(before != after, "the labels take the new theme's colours")
    }

    private func buttons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { subview -> [NSButton] in
            if let button = subview as? NSButton { return [button] }
            return buttons(in: subview)
        }
        .sorted { $0.tag < $1.tag }
    }

    private func contrast(_ foreground: NSColor, over background: NSColor, appearance: NSAppearance) -> CGFloat {
        var result: CGFloat = 0
        appearance.performAsCurrentDrawingAppearance {
            guard let f = foreground.usingColorSpace(.sRGB), let b = background.usingColorSpace(.sRGB) else { return }
            let alpha = f.alphaComponent
            func mix(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat { top * alpha + bottom * (1 - alpha) }
            let text = (mix(f.redComponent, b.redComponent), mix(f.greenComponent, b.greenComponent),
                        mix(f.blueComponent, b.blueComponent))
            let pill = (b.redComponent, b.greenComponent, b.blueComponent)
            let a = luminance(text), c = luminance(pill)
            result = (max(a, c) + 0.05) / (min(a, c) + 0.05)
        }
        return result
    }

    private func luminance(_ rgb: (CGFloat, CGFloat, CGFloat)) -> CGFloat {
        func channel(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb.0) + 0.7152 * channel(rgb.1) + 0.0722 * channel(rgb.2)
    }
}
