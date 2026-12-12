import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol ConflictBarDelegate: AnyObject {
    func conflictBarDidRequestReview(_ bar: ConflictBarView)
    func conflictBarDidRequestKeepMine(_ bar: ConflictBarView)
    func conflictBarDidRequestTakeTheirs(_ bar: ConflictBarView)
    func conflictBarDidRequestSaveCopy(_ bar: ConflictBarView)
    func conflictBarDidRequestRecreateFile(_ bar: ConflictBarView)
    func conflictBarDidRequestDismiss(_ bar: ConflictBarView)
}

final class ConflictBarView: MessageBarView {
    enum Situation { case changed, missing }

    weak var delegate: ConflictBarDelegate?
    private weak var takeTheirsButton: NSButton?
    private var changedButtons: [NSButton] = []
    private var missingButtons: [NSButton] = []
    var situation: Situation = .changed {
        didSet { applySituation() }
    }
    var canTakeTheirs = true {
        didSet { takeTheirsButton?.isEnabled = canTakeTheirs }
    }

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        super.init(styleSheet: styleSheet, stripeColor: styleSheet.changeColor(.modified))

        message = L10n.tr("Changed on disk while you were editing")

        let review = addAction(L10n.tr("Review")) { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestReview(self)
        }
        describe(review, L10n.tr("Compare your version with the one on disk. Changes nothing."))

        let keepMine = addAction(L10n.tr("Keep Mine")) { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestKeepMine(self)
        }
        keepMine.hasDestructiveAction = true
        describe(keepMine, L10n.tr("Save your version over the file, discarding the change on disk."))

        let takeTheirs = addAction(L10n.tr("Take Theirs")) { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestTakeTheirs(self)
        }
        takeTheirsButton = takeTheirs
        takeTheirs.hasDestructiveAction = true
        describe(takeTheirs, L10n.tr("Load the version on disk, discarding your unsaved edits."))

        changedButtons = [review, keepMine, takeTheirs]

        let saveCopy = addAction(L10n.tr("Save a Copy…")) { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestSaveCopy(self)
        }
        describe(saveCopy, L10n.tr("Write your Markdown to a different path"))

        let recreate = addAction(L10n.tr("Recreate File")) { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestRecreateFile(self)
        }
        describe(recreate, L10n.tr("Save what you see here back to where the file was."))
        missingButtons = [saveCopy, recreate]

        onDismiss = { [weak self] in
            guard let self else { return }
            self.delegate?.conflictBarDidRequestDismiss(self)
        }

        applySituation()
        setAccessibilityLabel(
            L10n.tr("File changed on disk while you were editing. Review compares the two versions. Keep Mine saves yours over the file. Take Theirs loads the file and discards your unsaved edits.")
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func describe(_ button: NSButton, _ consequence: String) {
        button.toolTip = consequence
        button.setAccessibilityHelp(consequence)
    }

    private func applySituation() {
        changedButtons.forEach { $0.isHidden = situation != .changed }
        missingButtons.forEach { $0.isHidden = situation != .missing }
    }

    override func applyStyle() {
        stripeColor = styleSheet.changeColor(.modified)
        super.applyStyle()
    }
}
