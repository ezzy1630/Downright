import AppKit
import MarkdownCore

extension DocumentWindowController {
    var caretIsInTable: Bool { tableIndex(at: caretOffset()) != nil }
    func presentTableEditor() {
        guard let window, tableEditorWindow == nil else { return }
        markdownDocument.ensureParsedCurrent()
        let index = tableIndex(at: caretOffset()) ?? 0
        let editor = TableEditorView(
            document: markdownDocument.parsed,
            sourceRevision: markdownDocument.revision,
            tableIndex: index,
            styleSheet: currentStyleSheet
        )
        editor.onRequestSource = { [weak self, weak editor] range in
            guard let self, let editor else { return }
            tableEditor(editor, didRequestSource: range)
        }
        editor.onFinishRequested = { [weak self, weak editor] in
            guard let self, let editor else { return }
            tableEditorDidFinish(editor)
        }
        editor.onCancelRequested = { [weak self, weak editor] in
            guard let self, let editor else { return }
            tableEditorDidCancel(editor)
        }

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
            markdownDocument.apply([draft.edit], actionName: draft.summary)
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
              markdownDocument.parsed.text.utf16.elementsEqual(markdownDocument.text.utf16) else {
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

    private func tableIndex(at offset: Int) -> Int? {
        var index = 0
        var result: Int?
        markdownDocument.parsed.root.walk { block in
            guard case .table = block.content else { return }
            if result == nil, block.range.touches(offset: offset) { result = index }
            index += 1
        }
        return result
    }
}
