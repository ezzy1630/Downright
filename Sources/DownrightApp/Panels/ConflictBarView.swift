import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol ConflictBarDelegate: AnyObject {
    func conflictBarDidRequestReview(_ bar: ConflictBarView)
    func conflictBarDidRequestKeepMine(_ bar: ConflictBarView)
    func conflictBarDidRequestTakeTheirs(_ bar: ConflictBarView)
    func conflictBarDidRequestDismiss(_ bar: ConflictBarView)
}

final class ConflictBarView: MessageBarView {
    weak var delegate: ConflictBarDelegate?

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        super.init(styleSheet: styleSheet, stripeColor: styleSheet.changeColor(.modified))

        message = "Changed on disk while you were editing"

        let review = addAction("Review") { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestReview(self)
        }
        describe(review, "Compare your version with the one on disk. Changes nothing.")

        let keepMine = addAction("Keep Mine") { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestKeepMine(self)
        }
        keepMine.hasDestructiveAction = true
        describe(keepMine, "Save your version over the file, discarding the change on disk.")

        let takeTheirs = addAction("Take Theirs") { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestTakeTheirs(self)
        }
        takeTheirs.hasDestructiveAction = true
        describe(takeTheirs, "Load the version on disk, discarding your unsaved edits.")

        onDismiss = { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestDismiss(self)
        }

        setAccessibilityLabel(
            "File changed on disk while you were editing. "
                + "Review compares the two versions. Keep Mine saves yours over the file. "
                + "Take Theirs loads the file and discards your unsaved edits."
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func describe(_ button: NSButton, _ consequence: String) {
        button.toolTip = consequence
        button.setAccessibilityHelp(consequence)
    }

    override func applyStyle() {
        stripeColor = styleSheet.changeColor(.modified)
        super.applyStyle()
    }
}
