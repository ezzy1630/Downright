import AppKit
import MarkdownCore
import MarkdownRender

/// Document Lens lives in an extension so the main controller file stays
/// focused on the document surface.  Its transient panel and theme
/// observation are stored properties declared on the controller.
@MainActor
extension DocumentWindowController {
    func toggleDocumentLensPanel() {
        if let panel = documentLensPanel {
            dismissTrailing(panel)
            documentLensPanel = nil
            documentLensThemeObservation = nil
            return
        }

        let panel = DocumentLensView(styleSheet: activeStyleSheet)
        panel.onSelectItem = { [weak self, weak panel] range, item in
            guard let self, let panel else { return }
            documentLens(panel, didSelect: range, item: item)
        }
        panel.onSelectRenderTarget = { [weak self, weak panel] profile in
            guard let self, let panel else { return }
            documentLens(panel, didSelectRenderTarget: profile)
        }
        documentLensPanel = panel
        configureDocumentLens(panel)
        installTrailing(panel, title: Command.documentLens.panelTitle)

        let observation = ThemeStore.shared.observe { [weak self, weak panel] theme in
            guard let self, let panel, let window = self.window else { return }
            panel.styleSheet = StyleSheet(theme: theme, appearance: window.effectiveAppearance)
        }
        documentLensThemeObservation = observation
    }

    func configureDocumentLens(_ panel: DocumentLensView) {
        let parsed = markdownDocument.parsed
        let health = DocumentHealth.analyze(parsed)
        let context = AssetResolutionContext(
            documentURL: markdownDocument.url,
            workspaceRoot: markdownDocument.url?.deletingLastPathComponent()
        )
        let references = AssetDoctor.references(in: parsed, context: context)
        let assets = AssetDoctor.diagnose(parsed, context: context, probe: localAssetProbe())
        // GitHub is the most common interchange target.  The panel remains
        // useful for local files because the target is injected and can later
        // be replaced by a user profile without changing the view.
        let report = MarkdownCompatibility.diagnose(parsed, for: panel.renderTargetProfile)
        let changes = markdownDocument.changes.visibleMarks.enumerated().map { index, mark in
            DocumentLensChange(id: "\(index):\(mark.range.location)", kind: mark.kind, range: mark.range, wordRanges: mark.wordRanges)
        }
        // The rows caption themselves by line number, which needs the source
        // before the model lands or they fall back to raw byte offsets.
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

    func refreshDocumentLensIfVisible() {
        guard let documentLensPanel else { return }
        configureDocumentLens(documentLensPanel)
    }

}
