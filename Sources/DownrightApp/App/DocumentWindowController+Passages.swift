import AppKit
import MarkdownCore
import MarkdownRender

extension DocumentWindowController {
    var passagePanel: PassageReviewView? {
        guard isInspectorShowing(.context) else { return nil }
        return inspectorHost?.content(for: .context) as? PassageReviewView
    }

    func reviewChanges() {
        if let passagePanel {
            dismissTrailing(passagePanel)
            clearPassageHighlight()
            return
        }
        let panel = PassageReviewView(styleSheet: activeStyleSheet)
        panel.onSelect = { [weak self] in self?.selectPassage($0) }
        panel.onDecide = { [weak self] decision, preview in
            guard let self else { return }
            guard markdownDocument.decide(decision, for: preview) else {
                refreshPassageReview()
                if markdownDocument.validatedPassage(preview) == nil {
                    reportPassageStatus(L10n.tr("The file changed. Review the latest version first."))
                }
                return
            }
            dismissChangeSummary()
            toolbarDocumentIdentityView?.hasExternalChanges = !markdownDocument.changes.isEmpty
            refreshPassageReview(index: preview.index, navigate: true)
        }
        panel.onComment = { [weak self] in self?.presentAddReview(kind: .comment, passage: $0) }
        panel.onCopy = { [weak self] in
            guard let self else { return }
            if !copyComments() { reportPassageStatus(L10n.tr("No open comments")) }
        }
        dismissChangeSummary()
        installTrailing(panel, title: Command.reviewChanges.title)
        refreshPassageReview(index: 0, navigate: true)
    }

    func reportPassageStatus(_ message: String) {
        passagePanel?.report(message)
        announceTransientStatus(message)
    }

    func clearPassageHighlight() {
        primaryContainer.textView.changeMarks = []
        splitContainer?.textView.changeMarks = []
    }

    func refreshPassageReview(index: Int? = nil, navigate: Bool = false) {
        guard let panel = passagePanel else { return }
        let hunks = markdownDocument.reviewableHunks
        guard !hunks.isEmpty else {
            clearPassageHighlight()
            panel.show(nil, titles: [], message: markdownDocument.changes.isEmpty
                ? L10n.tr("No changes") : L10n.tr("Review unavailable for this edit"))
            return
        }

        let selected = min(index ?? panel.preview?.index ?? 0, hunks.count - 1)
        guard let preview = markdownDocument.passage(at: selected) else { return }
        if !navigate, panel.preview?.generation == preview.generation {
            if primaryContainer.textView.changeMarks.isEmpty { highlight(preview, navigate: false) }
            return
        }
        let document = markdownDocument.currentParse()
        var heading = 0
        let titles = hunks.enumerated().map { i, hunk in
            while heading < document.headings.count,
                  document.headings[heading].range.location <= hunk.newRange.location { heading += 1 }
            let section = heading == 0 ? L10n.tr("Line %lld", document.line(at: hunk.newRange.location))
                : document.headings[heading - 1].title
            let kind: String
            switch hunk.kind {
            case .inserted: kind = L10n.tr("added")
            case .deleted: kind = L10n.tr("removed")
            case .modified: kind = L10n.tr("rewritten")
            }
            return "\(i + 1). \(section) · \(kind)"
        }
        panel.show(preview, titles: titles)
        highlight(preview, navigate: navigate)
    }

    private func selectPassage(_ index: Int) {
        guard let panel = passagePanel, let preview = markdownDocument.passage(at: index),
              panel.preview?.generation == preview.generation else {
            refreshPassageReview()
            return
        }
        panel.show(preview, titles: nil)
        highlight(preview, navigate: true)
    }

    private func highlight(_ preview: MarkdownDocument.Passage, navigate: Bool) {
        let hunk = preview.hunk
        let mark = MarkdownTextView.ChangeMark(
            kind: hunk.kind,
            range: TextDiff.anchorRange(for: hunk, inNewTextOfLength: markdownDocument.storage.length),
            words: hunk.wordRanges,
            deletedText: hunk.kind == .deleted ? preview.before : ""
        )
        let marks = mark.range.length > 0 ? [mark] : []
        primaryContainer.textView.changeMarks = marks
        splitContainer?.textView.changeMarks = marks
        if navigate { jump(to: mark.range.location, label: Command.reviewChanges.title) }
    }
}
