import AppKit
import MarkdownCore

@MainActor
extension DocumentWindowController: FrontMatterEditorDelegate {
    func showFrontMatterEditor(focus: String? = nil) {
        let viewportRepairs = documentPanes.map { $0.textView.makeViewportRepair() }
        assetDoctorPanel = nil
        let editor: FrontMatterEditorView
        if let current = frontMatterEditor {
            editor = current
        } else {
            let created = FrontMatterEditorView(styleSheet: activeStyleSheet)
            created.delegate = self
            frontMatterEditor = created
            editor = created
        }
        editor.document = markdownDocument.lastParse
        installTrailing(editor)
        viewportRepairs.forEach { $0() }
        DispatchQueue.main.async { [weak editor] in
            viewportRepairs.forEach { $0() }
            editor?.prepareForPresentation(focus: focus)
        }
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let self, let editor, self.frontMatterEditor === editor else { return }
            self.window?.contentView?.layoutSubtreeIfNeeded()
            viewportRepairs.forEach { $0() }
            editor.focusField(named: focus)
        }
    }

    func frontMatterEditor(
        _ editor: FrontMatterEditorView,
        didRequest operation: FrontMatterEditOperation
    ) {
        let result = FrontMatterEditing.propose(markdownDocument.currentParse(), operation: operation)
        guard let proposal = result.proposal else {
            editor.document = markdownDocument.currentParse()
            NSSound.beep()
            return
        }

        markdownDocument.apply([proposal.edit], actionName: proposal.summary)
        markdownDocument.reparseNow()
        editor.document = markdownDocument.currentParse()
    }

    func frontMatterEditorWantsSourceMode(_ editor: FrontMatterEditorView) {
        if let front = markdownDocument.currentParse().frontMatter {
            primaryContainer.textView.focusSource(in: front.range)
            window?.makeFirstResponder(primaryContainer.textView)
        }
    }
}
