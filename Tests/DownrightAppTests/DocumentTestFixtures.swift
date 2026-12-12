import AppKit
import Testing
@testable import DownrightApp
@testable import MarkdownRender

@MainActor
func layoutFragment(at sourceOffset: Int, in textView: MarkdownTextView) throws -> NSTextLayoutFragment {
    let layout = try #require(textView.textLayoutManager)
    let storage = try #require(layout.textContentManager)
    let offset = textView.currentDisplayMap.textKitOffset(forSource: sourceOffset)
    let location = try #require(storage.location(storage.documentRange.location, offsetBy: offset))
    layout.ensureLayout(for: NSTextRange(location: location))
    return try #require(layout.textLayoutFragment(for: location))
}

@MainActor
func openDocumentController(text: String, at url: URL) throws -> DocumentWindowController {
    try text.write(to: url, atomically: true, encoding: .utf8)
    let controller = DocumentWindowController()
    try controller.open(url, mode: .live)
    return controller
}

@MainActor
func sizedSwipeController(reduceMotion: Bool) -> DocumentWindowController {
    let controller = DocumentWindowController()
    controller.window?.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
    controller.window?.layoutIfNeeded()
    controller.primaryContainer.layoutSubtreeIfNeeded()
    // Always overridden, in both directions: a runner that inherits the
    // machine's Reduce Motion setting would otherwise silently run the
    // wrong state machine.
    controller.activeStyleSheet = StyleSheet(
        theme: controller.activeStyleSheet.theme,
        appearance: controller.window?.effectiveAppearance ?? NSAppearance.currentDrawing(),
        reduceMotionOverride: reduceMotion
    )
    return controller
}
