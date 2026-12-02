import AppKit
import MarkdownCore
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct TableEditorTests {
    private let source = "| Name | Count |\n| :--- | ---: |\n| Ada | 3 |\n| Grace | 4 |\n"

    @Test
    func loadsRowsColumnsAndSourceRange() {
        let editor = TableEditorView(document: MarkdownParser.parse(source), sourceRevision: .zero)
        #expect(editor.rowCountForTesting == 3)
        #expect(editor.columnCountForTesting == 2)
        #expect(editor.sourceRangeForTesting.length > 0)
    }

    @Test
    func doneAppliesCellAndStructureChangesInOneUndoStep() throws {
        let controller = makeController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let prefix = "Earlier edit\n\n"
        let suffix = "\nKeep this text 😀.\n"
        document.adopt(text: source + suffix, displayURL: nil)
        #expect(document.replace(NSRange(location: 0, length: 0), with: prefix, actionName: "Earlier Edit"))

        let editor = try openTable(in: controller)
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada Lovelace"))
        editor.apply(operation: .insertColumn(index: 1, header: "Tag", cells: ["a", "b"]))
        editor.apply(operation: .setAlignment(column: 0, alignment: .center))
        #expect(editor.columnCountForTesting == 3)
        #expect(document.text == prefix + source + suffix)

        try sheetButton(L10n.tr("Done"), in: editor).performClick(nil)
        #expect(controller.tableEditorWindow == nil)
        let editedTable = "| Name | Tag | Count |\n| :-: |---| ---: |\n| Ada Lovelace | a | 3 |\n| Grace | b | 4 |\n"
        #expect(document.text == prefix + editedTable + suffix)
        document.undoManager.undo()
        #expect(document.text == prefix + source + suffix)
        document.undoManager.undo()
        #expect(document.text == source + suffix)
    }

    @Test
    func cancelPreservesEarlierUndoAfterRejectedNoOpAndRealEdits() throws {
        let controller = makeController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let prefix = "Earlier edit\n\n"
        #expect(document.replace(NSRange(location: 0, length: 0), with: prefix, actionName: "Earlier Edit"))

        let editor = try openTable(in: controller)
        editor.apply(operation: .deleteRow(index: 0))
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada"))
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada Lovelace"))
        try sheetButton(L10n.tr("Cancel"), in: editor).performClick(nil)

        #expect(controller.tableEditorWindow == nil)
        #expect(document.text == prefix + source)
        #expect(document.undoManager.undoActionName == "Earlier Edit")
        document.undoManager.undo()
        #expect(document.text == source)
    }

    @Test
    func doneAfterNoOpCreatesNoUndoEntry() throws {
        let controller = makeController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let editor = try openTable(in: controller)
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada"))
        try sheetButton(L10n.tr("Done"), in: editor).performClick(nil)

        #expect(controller.tableEditorWindow == nil)
        #expect(document.text == source)
        #expect(!document.undoManager.canUndo)
    }

    @Test
    func staleDraftCannotReplaceExternallyChangedTable() throws {
        let controller = makeController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let editor = try openTable(in: controller)
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada Lovelace"))

        let incoming = source.replacingOccurrences(of: "Ada", with: "Katherine")
        document.applyExternalText(incoming, hunks: TextDiff.hunks(old: source, new: incoming))
        try sheetButton(L10n.tr("Done"), in: editor).performClick(nil)
        #expect(document.text == incoming)
        #expect(controller.tableEditorWindow?.contentView === editor)
        try sheetButton(L10n.tr("Cancel"), in: editor).performClick(nil)

        #expect(document.text == incoming)
        document.undoManager.undo()
        #expect(document.text == source)
    }

    @Test
    func doneCommitsTheActiveFieldEditor() throws {
        let controller = makeController()
        defer { controller.close() }
        let editor = try openTable(in: controller)
        controller.tableEditorWindow?.layoutIfNeeded()
        let table = try #require(sheetSubviews(in: editor).compactMap { $0 as? NSTableView }.first)
        editor.select(row: 1, column: 0)
        let field = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTextField)
        field.selectText(nil)
        let fieldEditor = try #require(field.currentEditor() as? NSTextView)
        try #require(controller.tableEditorWindow?.firstResponder === fieldEditor)
        fieldEditor.insertText("Ada Lovelace", replacementRange: NSRange(location: 0, length: 3))

        try sheetButton(L10n.tr("Done"), in: editor).performClick(nil)
        #expect(controller.tableEditorWindow == nil)
        #expect(controller.markdownDocument.text == source.replacingOccurrences(of: "Ada", with: "Ada Lovelace"))
    }

    @Test
    func editSourceRevealsOriginalTableWithoutWriting() throws {
        let controller = makeController()
        defer { controller.close() }
        let editor = try openTable(in: controller)
        try sheetButton(L10n.tr("Edit Source"), in: editor).performClick(nil)

        #expect(controller.tableEditorWindow == nil)
        #expect(controller.markdownDocument.text == source)
        #expect(!controller.markdownDocument.undoManager.canUndo)
        #expect(controller.containerTextView.sourceSelectedRanges == [editor.sourceRangeForTesting])
    }

    @Test
    func editSourceConfirmsDiscardBeforeRevealingTheOriginalTable() async throws {
        let controller = makeController()
        defer { controller.close() }
        let editor = try openTable(in: controller)
        editor.apply(operation: .setCell(row: 1, column: 0, text: "Ada Lovelace"))
        try sheetButton(L10n.tr("Edit Source"), in: editor).performClick(nil)

        let tableWindow = try #require(controller.tableEditorWindow)
        let confirmation = try #require(tableWindow.attachedSheet)
        #expect(controller.markdownDocument.text == source)
        tableWindow.endSheet(confirmation, returnCode: .alertSecondButtonReturn)

        guard await waitForAppKitState("table editor dismissal", { controller.tableEditorWindow == nil }) else { return }
        #expect(controller.markdownDocument.text == source)
        #expect(!controller.markdownDocument.undoManager.canUndo)
        #expect(controller.containerTextView.sourceSelectedRanges == [editor.sourceRangeForTesting])
    }

    private func makeController() -> DocumentWindowController {
        let controller = DocumentWindowController()
        controller.markdownDocument.adopt(text: source, displayURL: nil)
        return controller
    }

    private func openTable(in controller: DocumentWindowController) throws -> TableEditorView {
        controller.perform(.tableEditor)
        return try #require(controller.tableEditorWindow?.contentView as? TableEditorView)
    }
}

@MainActor
private func sheetButton(_ title: String, in view: NSView) throws -> NSButton {
    try #require(sheetSubviews(in: view).compactMap { $0 as? NSButton }.first { $0.title == title })
}

@MainActor
private func sheetSubviews(in view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + sheetSubviews(in: $0) }
}

@Suite(.serialized)
@MainActor
struct TidySheetTests {
    @Test
    func staleApplyRefreshesPreviewBeforeChangingSource() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let source = "abc \n"
        document.adopt(text: source, displayURL: nil)
        controller.perform(.tidyDocument)
        let sheet = try #require(controller.tidySheetWindow?.contentView as? TidySheetView)
        let apply = try sheetButton(L10n.tr("Apply 1 Change"), in: sheet)
        let incoming = "prefix\n" + source
        document.applyExternalText(incoming, hunks: TextDiff.hunks(old: source, new: incoming))

        apply.performClick(nil)
        #expect(document.text == incoming)
        #expect(controller.tidySheetWindow?.contentView === sheet)

        apply.performClick(nil)
        #expect(document.text == "prefix\nabc\n")
        #expect(controller.tidySheetWindow == nil)
        document.undoManager.undo()
        #expect(document.text == incoming)
    }

    @Test
    func staleApplyWithNoRemainingChangesDisablesApply() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        let source = "abc \n"
        document.adopt(text: source, displayURL: nil)
        controller.perform(.tidyDocument)
        let sheet = try #require(controller.tidySheetWindow?.contentView as? TidySheetView)
        let apply = try sheetButton(L10n.tr("Apply 1 Change"), in: sheet)
        let incoming = "prefix\nabc\n"
        document.applyExternalText(incoming, hunks: TextDiff.hunks(old: source, new: incoming))

        apply.performClick(nil)
        #expect(document.text == incoming)
        #expect(!apply.isEnabled)
        #expect(controller.tidySheetWindow?.contentView === sheet)
        try sheetButton(L10n.tr("Cancel"), in: sheet).performClick(nil)
        #expect(controller.tidySheetWindow == nil)
    }
}
