import AppKit
import MarkdownCore

@MainActor
extension DocumentWindowController: ReviewPanelViewDelegate {
    func showReviewPanel(localOnly: Bool = false) {
        if let reviewPanel {
            dismissTrailing(reviewPanel)
            self.reviewPanel = nil
            return
        }
        let panel = ReviewPanelView(styleSheet: activeStyleSheet)
        panel.delegate = self
        reviewPanel = panel
        reviewPanelLocalOnly = localOnly
        configureReviewPanel(panel)
        installTrailing(panel)
    }

    /// Command-line review requests are idempotent: reopening an already
    /// visible panel should leave it visible rather than toggling it closed.
    func ensureReviewPanelVisible(localOnly: Bool = false) {
        guard reviewPanel == nil else { return }
        showReviewPanel(localOnly: localOnly)
    }

    func configureReviewPanel(_ panel: ReviewPanelView) {
        panel.sourceText = markdownDocument.text
        guard let url = markdownDocument.url else {
            panel.reviews = []
            return
        }
        do {
            panel.reviews = try reviewStore.load(for: url, localOnly: reviewPanelLocalOnly).reviews
        } catch {
            panel.reviews = []
            if !reviewPanelLocalOnly { presentOperationError("Couldn’t read document reviews", error: error) }
        }
    }

    func refreshReviewPanelIfVisible() {
        guard let reviewPanel else { return }
        configureReviewPanel(reviewPanel)
    }

    /// Create a local review for the current source selection.  The caller
    /// supplies the text shown to the reviewer; no network account is needed.
    @discardableResult
    func addReview(kind: ReviewKind, body: String, replacement: String? = nil) -> ReviewItem? {
        guard let url = markdownDocument.url else { return nil }
        let review = ReviewSidecarEngine.makeReview(
            kind: kind,
            in: markdownDocument.text,
            range: containerTextView.sourceSelectedRange,
            body: body,
            replacement: replacement
        )
        guard let review else { return nil }
        return saveReview(review, for: url)
    }

    private func saveReview(_ review: ReviewItem, for url: URL) -> ReviewItem? {
        let loaded: ReviewSidecar
        do {
            loaded = try reviewStore.load(for: url)
        } catch {
            presentOperationError("Couldn’t read document reviews", error: error)
            return nil
        }
        var sidecar = loaded
        sidecar.reviews.append(review)
        do {
            try reviewStore.save(sidecar, for: url)
        } catch {
            presentOperationError("Couldn’t save document reviews", error: error)
            return nil
        }
        if let reviewPanel { configureReviewPanel(reviewPanel) }
        return review
    }

    func reviewPanel(_ panel: ReviewPanelView, didSelect review: ReviewItem) {
        let resolution = ReviewAnchorResolver.resolve(review.anchor, in: markdownDocument.text)
        guard let range = resolution.range,
              range.upperBound <= markdownDocument.storage.length else { return }
        containerTextView.setSourceSelectedRanges([range])
        containerTextView.scroll(toOffset: range.location, position: .visible, animated: true)
        window?.makeFirstResponder(containerTextView)
    }

    func reviewPanel(_ panel: ReviewPanelView, didApply review: ReviewItem) {
        switch ReviewSidecarEngine.applySuggestion(review, to: markdownDocument.text) {
        case .stale:
            configureReviewPanel(panel)
        case .applied(let edit):
            markdownDocument.apply([edit], actionName: "Apply Suggestion")
            markdownDocument.reparseNow()
            updateReview(review.id, state: .resolved)
            configureReviewPanel(panel)
        }
    }

    func reviewPanel(_ panel: ReviewPanelView, didResolve review: ReviewItem) {
        updateReview(review.id, state: .resolved)
        configureReviewPanel(panel)
    }

    func reviewPanel(_ panel: ReviewPanelView, didReject review: ReviewItem) {
        updateReview(review.id, state: .rejected)
        configureReviewPanel(panel)
    }

    func reviewPanelDidRequestCopy(_ panel: ReviewPanelView) {
        perform(.copyComments)
    }

    func copyComments(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let url = markdownDocument.url else { return false }
        let reviews: [ReviewItem]
        do {
            reviews = try reviewStore.load(for: url, localOnly: reviewPanelLocalOnly).reviews
        } catch {
            presentOperationError("Couldn’t read document reviews", error: error)
            return false
        }
        guard let text = ReviewExport.markdown(reviews, documentURL: url, document: markdownDocument.currentParse())
        else { return false }
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        let count = reviews.filter { $0.state == .open }.count
        let status = count == 1 ? L10n.tr("Copied 1 comment") : L10n.tr("Copied %lld comments", count)
        passagePanel?.report(status)
        reviewPanel?.report(status)
        announceTransientStatus(status)
        return true
    }

    func presentAddReview(kind: ReviewKind, passage: MarkdownDocument.Passage? = nil) {
        guard let window, passage != nil || containerTextView.sourceSelectedRange.length > 0 else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = kind == .comment ? L10n.tr("Add Comment") : L10n.tr("Suggest Replacement")
        alert.informativeText = L10n.tr("This review stays in a local sidecar file.")
        alert.addButton(withTitle: L10n.tr("Add"))
        alert.addButton(withTitle: L10n.tr("Cancel"))

        let body = NSTextField(string: "")
        body.placeholderString = kind == .comment ? L10n.tr("Comment") : L10n.tr("Reason")
        body.setAccessibilityLabel(body.placeholderString ?? L10n.tr("Review text"))
        let fields: [NSView]
        let replacement: NSTextField?
        if kind == .suggestion {
            let field = NSTextField(string: "")
            field.placeholderString = L10n.tr("Replacement text")
            field.setAccessibilityLabel(L10n.tr("Replacement text"))
            replacement = field
            fields = [body, field]
        } else {
            replacement = nil
            fields = [body]
        }
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: kind == .suggestion ? 60 : 28)
        alert.accessoryView = stack
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let reviewBody = body.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let passage, let self {
                guard let url = markdownDocument.url,
                      let current = markdownDocument.passage(at: passage.index),
                      current.generation == passage.generation else {
                    reportPassageStatus(L10n.tr("The file changed. Review the latest version first."))
                    return
                }
                // Quote removed text from its original location, never the
                // surviving character that happens to carry the deletion mark.
                let deleted = passage.hunk.newRange.length == 0
                if let item = ReviewSidecarEngine.makeReview(
                    kind: .comment,
                    in: deleted ? markdownDocument.reviewBaselineText : markdownDocument.text,
                    range: deleted ? passage.hunk.oldRange : passage.hunk.newRange, body: reviewBody
                ), saveReview(item, for: url) != nil {
                    reportPassageStatus(L10n.tr("Comment added"))
                }
                return
            }
            _ = self?.addReview(
                kind: kind,
                body: reviewBody.isEmpty && kind == .suggestion ? "Suggested replacement" : reviewBody,
                replacement: replacement?.stringValue
            )
        }
    }

    private func updateReview(_ id: UUID, state: ReviewState) {
        guard let url = markdownDocument.url else { return }
        let loaded: ReviewSidecar
        do {
            loaded = try reviewStore.load(for: url)
        } catch {
            presentOperationError("Couldn’t read document reviews", error: error)
            return
        }
        var sidecar = loaded
        guard let index = sidecar.reviews.firstIndex(where: { $0.id == id }) else { return }
        sidecar.reviews[index].state = state
        do {
            try reviewStore.save(sidecar, for: url)
        } catch {
            presentOperationError("Couldn’t save document reviews", error: error)
        }
    }
}
