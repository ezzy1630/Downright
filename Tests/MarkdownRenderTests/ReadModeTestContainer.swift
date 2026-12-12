import AppKit
import MarkdownCore
@testable import MarkdownRender

@MainActor
func makeReadModeContainer(_ text: String) -> MarkdownContainerView {
    let storage = NSTextStorage(string: text)
    let container = MarkdownContainerView(storage: storage)
    container.frame = NSRect(x: 0, y: 0, width: 1000, height: 900)
    container.layoutSubtreeIfNeeded()
    container.textView.mode = .read
    container.textView.update(document: MarkdownParser.parse(text), dirty: .wholesale)
    container.textView.resizeToFitContent()
    return container
}
