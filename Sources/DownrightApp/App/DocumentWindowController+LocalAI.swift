import AppKit
@MainActor
extension DocumentWindowController {
    private var localAIProvider: LocalAIProvider {
        if let localAIProviderStorage { return localAIProviderStorage }
        let provider = AppleOnDeviceAIProvider()
        localAIProviderStorage = provider
        return provider
    }

    private var localAICoordinator: LocalAILatestWinsController {
        if let localAICoordinatorStorage { return localAICoordinatorStorage }
        let coordinator = LocalAILatestWinsController(provider: localAIProvider)
        localAICoordinatorStorage = coordinator
        return coordinator
    }

    func showLocalAIPanel() {
        if let localAIPanel {
            dismissTrailing(localAIPanel)
            self.localAIPanel = nil
            localAICoordinator.cancel()
            return
        }
        let panel = LocalAIPanelView(styleSheet: activeStyleSheet)
        panel.onRequestTask = { [weak self, weak panel] task in
            guard let self, let panel else { return }
            localAIPanel(panel, didRequest: task)
        }
        panel.onApplyPreview = { [weak self, weak panel] preview in
            guard let self, let panel else { return }
            localAIPanel(panel, didApply: preview)
        }
        panel.onCancelRequested = { [weak self, weak panel] in
            guard let self, let panel else { return }
            localAIPanelDidCancel(panel)
        }
        panel.availability = localAIProvider.availability
        localAIPanel = panel
        installTrailing(panel)
    }

    func localAIPanel(_ panel: LocalAIPanelView, didRequest task: LocalAITask) {
        let selection = containerTextView.sourceSelectedRange
        let range = selection.length > 0 ? selection : nil
        let request = LocalAIRequest(task: task, source: markdownDocument.text, selection: range)
        panel.isRunning = true
        panel.result = nil
        localAICoordinator.submit(request) { [weak self, weak panel] result in
            guard let self, let panel, self.localAIPanel === panel else { return }
            panel.isRunning = false
            switch result {
            case .success(let value): panel.result = value
            case .failure(let error): panel.result = LocalAIResult(task: task, text: Self.message(for: error), preview: nil)
            }
        }
    }

    func localAIPanel(_ panel: LocalAIPanelView, didApply preview: LocalAIPreview) {
        guard let edit = LocalAIEditValidator.edit(for: preview, in: markdownDocument.text) else {
            panel.result = LocalAIResult(task: .improveClarity, text: L10n.tr("The source changed. Run the task again."), preview: nil)
            return
        }
        markdownDocument.apply([edit], actionName: edit.summary)
        markdownDocument.reparseNow()
        panel.result = nil
    }

    func localAIPanelDidCancel(_ panel: LocalAIPanelView) {
        localAICoordinator.cancel()
        dismissTrailing(panel)
        if localAIPanel === panel { localAIPanel = nil }
    }

    private static func message(for error: Error) -> String {
        if let error = error as? LocalAIError {
            switch error {
            case .emptyInput: return L10n.tr("Select or open text first.")
            case .cancelled: return L10n.tr("Cancelled.")
            case .unavailable: return L10n.tr("On-device AI is not available on this Mac.")
            }
        }
        return L10n.tr("Local AI could not complete this task.")
    }
}
