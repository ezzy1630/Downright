import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
extension DocumentWindowController: DocumentLensViewDelegate {
    private var documentLensPanel: DocumentLensView? {
        inspectorHost?.content(for: .context) as? DocumentLensView
    }

    func toggleDocumentLensPanel() {
        if let panel = documentLensPanel, isInspectorShowing(.context) {
            dismissTrailing(panel)
            return
        }
        installTrailing(documentLensPanel ?? makeDocumentLensPanel(), title: Command.documentLens.panelTitle)
    }

    func makeDocumentLensPanel() -> DocumentLensView {
        let panel = DocumentLensView(styleSheet: activeStyleSheet)
        panel.delegate = self
        return panel
    }

    func configureDocumentLens(_ panel: DocumentLensView) {
        let parsed = markdownDocument.currentParse()
        let health = DocumentHealth.analyze(parsed)
        let context = AssetResolutionContext(
            documentURL: markdownDocument.url,
            workspaceRoot: markdownDocument.url?.deletingLastPathComponent()
        )
        let references = AssetDoctor.references(in: parsed, context: context)
        let assets = AssetDoctor.diagnose(parsed, context: context, probe: localAssetProbe())
        let report = MarkdownCompatibility.diagnose(parsed, for: panel.renderTargetProfile)
        let changes = markdownDocument.changes.visibleMarks.enumerated().map { index, mark in
            DocumentLensChange(id: "\(index):\(mark.range.location)", kind: mark.kind, range: mark.range, wordRanges: mark.wordRanges)
        }
        panel.sourceText = markdownDocument.text
        panel.model = DocumentLensModel(input: DocumentLensInput(
            document: parsed, health: health, assetReferences: references, assets: assets,
            renderTarget: report, changes: changes
        ))
    }

    func documentLens(_ view: DocumentLensView, didSelectRenderTarget profile: RenderTargetProfile) {
        view.renderTargetProfile = profile
        configureDocumentLens(view)
    }

    func documentLens(_ view: DocumentLensView, didSelect range: NSRange, item: DocumentLensItem) {
        guard range.location >= 0, range.upperBound <= markdownDocument.storage.length else { return }
        containerTextView.setSourceSelectedRanges([range])
        containerTextView.scroll(toOffset: range.location, position: .visible, animated: true)
        window?.makeFirstResponder(containerTextView)
    }

    func refreshDocumentLens() {
        guard let documentLensPanel else { return }
        configureDocumentLens(documentLensPanel)
    }

}
