import AppKit
import MarkdownCore
import MarkdownRender

/// Window hooks for the two source-first diagnostics surfaces.  The panels
/// never mutate the document.  This extension owns validation, one-step undo,
/// and source selection.
@MainActor
extension DocumentWindowController: DocumentHealthViewDelegate, RenderTargetsViewDelegate {
    func toggleDocumentHealthPanel() {
        if let panel = healthPanel {
            dismissTrailing(panel)
            healthPanel = nil
            return
        }
        let panel = DocumentHealthView(styleSheet: activeStyleSheet)
        healthPanel = panel
        configureDocumentHealth(panel)
        installTrailing(panel)
    }

    func configureDocumentHealth(_ panel: DocumentHealthView) {
        let parsed = markdownDocument.lastParse
        panel.delegate = self
        panel.styleSheet = activeStyleSheet
        panel.sourceText = parsed.text
        panel.diagnostics = DocumentHealth.analyze(parsed)
    }

    func toggleRenderTargetsPanel() {
        if let panel = renderTargetsPanel {
            dismissTrailing(panel)
            renderTargetsPanel = nil
            return
        }
        let panel = RenderTargetsView(styleSheet: activeStyleSheet)
        renderTargetsPanel = panel
        configureRenderTargets(panel)
        installTrailing(panel)
    }

    func configureRenderTargets(_ panel: RenderTargetsView) {
        panel.delegate = self
        panel.styleSheet = activeStyleSheet
        panel.document = markdownDocument.lastParse
    }

    func documentHealthView(_ view: DocumentHealthView, didSelect diagnostic: DocumentHealthDiagnostic) {
        selectDiagnosticRange(diagnostic.range)
    }

    func documentHealthView(_ view: DocumentHealthView, didApply fixes: [TextEdit]) -> Int {
        let applied = applyDiagnosticEdits(fixes, from: view.sourceText, actionName: "Apply health fixes")
        configureDocumentHealth(view)
        return applied
    }

    func documentHealthViewWantsSourceMode(_ view: DocumentHealthView) {
        openSourceMode()
    }

    func renderTargetsView(_ view: RenderTargetsView, didSelect profile: RenderTargetProfile) {
        view.document = markdownDocument.lastParse
    }

    func renderTargetsView(_ view: RenderTargetsView, didSelect diagnostic: CompatibilityDiagnostic) {
        selectDiagnosticRange(diagnostic.range)
    }

    func renderTargetsView(_ view: RenderTargetsView, didApply fixes: [TextEdit]) -> Int {
        let applied = applyDiagnosticEdits(fixes, from: view.document.text, actionName: "Apply render target fixes")
        configureRenderTargets(view)
        return applied
    }

    func renderTargetsViewWantsSourceMode(_ view: RenderTargetsView) {
        openSourceMode()
    }

    /// Call after a parse when a diagnostics panel is visible.
    func refreshDiagnosticsPanels() {
        if let healthPanel { configureDocumentHealth(healthPanel) }
        if let renderTargetsPanel { configureRenderTargets(renderTargetsPanel) }
    }

    private func selectDiagnosticRange(_ range: NSRange) {
        guard range.location >= 0, range.upperBound <= markdownDocument.storage.length else { return }
        containerTextView.setSourceSelectedRanges([range])
        containerTextView.scroll(toOffset: range.location, position: .visible, animated: true)
        window?.makeFirstResponder(containerTextView)
    }

    private func openSourceMode() {
        applyMode(.source)
        window?.makeFirstResponder(containerTextView)
    }

    /// Returns how many edits were handed to the validating apply.  The
    /// filter below applies the same bounds, expected-text, and overlap rules
    /// `MarkdownDocument.apply` re-checks against the same text in this
    /// synchronous pass, so the count returned is the count that landed.
    private func applyDiagnosticEdits(_ edits: [TextEdit], from source: String, actionName: String) -> Int {
        let text = markdownDocument.text
        // Changes outside an edit's range can invalidate the finding. Compare
        // the report's entire source because storage can change before the
        // revision advances in the text storage delegate.
        guard source.utf16.elementsEqual(text.utf16) else {
            markdownDocument.ensureParsedCurrent()
            return 0
        }
        let liveText = text as NSString
        let safe = edits
            .filter { edit in
                guard edit.range.location >= 0, edit.range.upperBound <= liveText.length else { return false }
                guard let expectedOriginal = edit.expectedOriginal else { return true }
                return liveText.substring(with: edit.range).utf16.elementsEqual(expectedOriginal.utf16)
            }
            .sorted { $0.range.location > $1.range.location }
        guard !safe.isEmpty else { return 0 }

        var lastStart = Int.max
        let nonOverlapping = safe.filter {
            guard $0.range.upperBound <= lastStart else { return false }
            lastStart = $0.range.location
            return true
        }
        guard !nonOverlapping.isEmpty else { return 0 }
        markdownDocument.apply(nonOverlapping, actionName: actionName)
        markdownDocument.reparseNow()
        refreshDerivedUI()
        refreshDiagnosticsPanels()
        return nonOverlapping.count
    }
}
