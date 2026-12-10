import AppKit
import Foundation
import MarkdownCore
import Testing

@testable import MarkdownRender

/// The "Keep tables rendered" preference: a table stays an object when the
/// caret enters it, while Source and Edit Table… remain available.
@Suite("Keep tables rendered", .serialized)
@MainActor
struct KeepTablesRenderedTests {
    private static let table = """
    Paragraph before.

    | Metric | Value |
    |---|---:|
    | Latency P50 | 1.61 ms |

    Paragraph after.
    """

    private func makeView(_ source: String, keepTablesRendered: Bool) -> MarkdownTextView {
        let storage = NSTextStorage(string: source)
        let view = MarkdownTextView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 400),
            storage: storage
        )
        view.configuration = MarkdownRenderConfiguration(
            keepTablesRendered: keepTablesRendered
        )
        view.update(document: MarkdownParser.parse(source), dirty: .wholesale)
        return view
    }

    /// Strictly inside the block: its first character is the edge, and landing
    /// on the edge is not being in it.
    private func caretInsideTable(_ view: MarkdownTextView, in source: String) {
        let tableStart = (source as NSString).range(of: "| Metric").location
        view.setSourceSelectedRanges([NSRange(location: tableStart + 4, length: 0)])
        view.handleSelectionChanged(allowTypewriterScrolling: false)
    }

    @Test func clickingInsideATableKeepsItRendered() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)

        caretInsideTable(view, in: source)

        #expect(view.fragmentContext.caretRevealedObject == nil)
    }

    @Test func theDefaultStillRevealsTheTableForEditing() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: false)

        caretInsideTable(view, in: source)

        #expect(view.fragmentContext.caretRevealedObject != nil, "the editable default still shows the source")
    }

    @Test func turningTheSettingOnSnapsARevealedTableBack() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: false)
        caretInsideTable(view, in: source)
        #expect(view.fragmentContext.caretRevealedObject != nil)

        var configuration = view.configuration
        configuration.keepTablesRendered = true
        view.configuration = configuration

        #expect(view.fragmentContext.caretRevealedObject == nil, "the caret did not move; the setting did")
    }

    @Test func turningTheSettingOffRestoresTheReveal() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        caretInsideTable(view, in: source)
        #expect(view.fragmentContext.caretRevealedObject == nil)

        var configuration = view.configuration
        configuration.keepTablesRendered = false
        view.configuration = configuration

        #expect(view.fragmentContext.caretRevealedObject != nil)
    }

    @Test func selectingTextInsideATableKeepsItRenderedAndSelectable() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        let cell = (source as NSString).range(of: "1.61 ms")

        view.setSourceSelectedRanges([cell])
        view.handleSelectionChanged(allowTypewriterScrolling: false)

        #expect(view.fragmentContext.caretRevealedObject == nil)
        #expect(view.sourceSelectedRange == cell, "selection still selects")
        #expect((view.textStorage?.string ?? "") == source, "selection never changes a byte")
    }

    @Test func typingInsideATableRevealsItsSource() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        caretInsideTable(view, in: source)
        #expect(view.fragmentContext.caretRevealedObject == nil)
        let tableStart = (source as NSString).range(of: "| Metric").location

        #expect(view.performSourceEdit(
            range: NSRange(location: tableStart + 4, length: 0),
            replacement: " "
        ))
        // The app reparses and updates the surface from its delegate; do the
        // same here so the table payload describes the edited buffer.
        let edited = view.textStorage?.string ?? ""
        view.update(document: MarkdownParser.parse(edited), dirty: .wholesale)
        view.handleSelectionChanged(allowTypewriterScrolling: false)

        #expect(view.fragmentContext.caretRevealedObject != nil, "an edit proves intent to change the table")
        #expect(edited.count == source.count + 1)
    }

    private func edit(_ view: MarkdownTextView, _ range: NSRange, _ replacement: String) {
        #expect(view.performSourceEdit(range: range, replacement: replacement))
        view.update(document: MarkdownParser.parse(view.textStorage?.string ?? ""), dirty: .wholesale)
        view.handleSelectionChanged(allowTypewriterScrolling: false)
    }

    @Test func deletingInsideATableRevealsItsSource() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        caretInsideTable(view, in: source)

        edit(view, NSRange(location: view.sourceSelectedRange.location - 1, length: 1), "")

        #expect(view.fragmentContext.caretRevealedObject != nil)
    }

    @Test func aTableStaysRevealedWhileTypingPastItsOriginalEnd() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        let end = (source as NSString).range(of: "1.61 ms").upperBound
        view.setSourceSelectedRanges([NSRange(location: end, length: 0)])
        for index in 0..<8 {
            edit(view, NSRange(location: end + index, length: 0), "9")
            #expect(view.fragmentContext.caretRevealedObject != nil)
        }
    }

    @Test func leavingAnEditedTableRendersItAgain() {
        let source = Self.table
        let view = makeView(source, keepTablesRendered: true)
        caretInsideTable(view, in: source)
        edit(view, view.sourceSelectedRange, "x")
        #expect(view.fragmentContext.caretRevealedObject != nil)

        view.setSourceSelectedRanges([NSRange(location: 3, length: 0)])
        view.handleSelectionChanged(allowTypewriterScrolling: false)
        #expect(view.fragmentContext.caretRevealedObject == nil)
        caretInsideTable(view, in: source)
        #expect(view.fragmentContext.caretRevealedObject == nil, "a later click is still only a click")
    }

    @Test func sourceFocusStillWorksWhileTablesStayRendered() {
        let view = makeView(Self.table, keepTablesRendered: true)

        view.focusEntireSource()
        #expect(view.mode == .source)
        #expect(view.isEditable)

        view.clearSourceFocus()
        #expect(view.mode == .live)
    }
}
