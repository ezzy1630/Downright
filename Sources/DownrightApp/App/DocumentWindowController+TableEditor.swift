import AppKit
import MarkdownCore

extension DocumentWindowController: TableEditorDelegate {
    /// Menu validation asks this, so it must not force a reparse.
    var caretIsInTable: Bool { tableIndex(in: markdownDocument.lastParse, at: caretOffset()) != nil }
    /// Opens the table at `offset`, or the one holding the caret.
    func presentTableEditor(at offset: Int? = nil) {
        guard let window, tableEditorWindow == nil else { return }
        let parsed = markdownDocument.currentParse()
        let index = tableIndex(in: parsed, at: offset ?? caretOffset()) ?? 0
        let editor = TableEditorView(
            document: parsed,
            sourceRevision: markdownDocument.revision,
            tableIndex: index,
            styleSheet: currentStyleSheet
        )
        editor.delegate = self

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sheetWindow.title = L10n.tr("Edit Table")
        sheetWindow.minSize = NSSize(width: 520, height: 320)
        sheetWindow.contentView = editor
        tableEditorWindow = sheetWindow
        window.beginSheet(sheetWindow) { [weak self, weak sheetWindow] _ in
            guard let self, self.tableEditorWindow === sheetWindow else { return }
            self.tableEditorWindow = nil
        }
    }

    func tableEditor(_ editor: TableEditorView, didRequestSource range: NSRange) {
        guard let sheetWindow = tableEditorWindow, tableEditorIsCurrent(editor) else { return }
        guard editor.draftEdit != nil else {
            revealTableSource(in: range)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.tr("Discard table changes and edit source?")
        alert.addButton(withTitle: L10n.tr("Cancel"))
        alert.addButton(withTitle: L10n.tr("Discard Changes"))
        alert.beginSheetModal(for: sheetWindow) { [weak self, weak editor] response in
            guard response == .alertSecondButtonReturn, let self, let editor,
                  self.tableEditorIsCurrent(editor) else { return }
            self.revealTableSource(in: range)
        }
    }

    private func revealTableSource(in range: NSRange) {
        markdownDocument.ensureParsedCurrent()
        closeTableEditor()
        let textView = containerTextView
        textView.focusSource(in: range)
        textView.setSourceSelectedRanges([range])
        window?.makeFirstResponder(textView)
    }

    func tableEditorDidFinish(_ editor: TableEditorView) {
        guard tableEditorWindow?.contentView === editor else { return }
        if let draft = editor.draftEdit {
            guard tableEditorIsCurrent(editor) else { return }
            let source = markdownDocument.text as NSString
            guard draft.range.upperBound <= source.length,
                  source.substring(with: draft.range).utf16.elementsEqual(draft.expected.utf16) else {
                editor.showSourceChanged()
                return
            }
            // Carry the proposal's expected text onto the edit so the
            // validating apply path re-checks it against live storage,
            // not only the guard above.
            var edit = draft.edit
            edit.expectedOriginal = draft.expected
            markdownDocument.apply([edit], actionName: draft.summary)
        }
        closeTableEditor()
    }

    func tableEditorDidCancel(_ editor: TableEditorView) {
        guard tableEditorWindow?.contentView === editor else { return }
        closeTableEditor()
    }

    private func tableEditorIsCurrent(_ editor: TableEditorView) -> Bool {
        guard tableEditorWindow?.contentView === editor else { return false }
        // The storage delegate can report a character edit on a later turn.
        guard editor.sourceRevision == markdownDocument.revision,
              markdownDocument.lastParse.text.utf16.elementsEqual(markdownDocument.text.utf16) else {
            editor.showSourceChanged()
            return false
        }
        return true
    }

    private func closeTableEditor() {
        guard let sheetWindow = tableEditorWindow else { return }
        tableEditorWindow = nil
        sheetWindow.sheetParent?.endSheet(sheetWindow)
    }

    private func tableIndex(in parsed: ParsedDocument, at offset: Int) -> Int? {
        var index = 0
        var result: Int?
        parsed.root.walk { block in
            guard case .table = block.content else { return }
            if result == nil, block.range.touches(offset: offset) { result = index }
            index += 1
        }
        return result
    }
}
