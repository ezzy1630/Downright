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

/// The dirty-buffer conflict bar (§8.1).
///
/// **Never clobber, never interrupt.**  An agent rewriting the file you are
/// editing is an ordinary event in this app, so the response is a bar you can
/// ignore for an hour — not a sheet that stops the world, and not a dialog that
/// makes you answer before you can keep reading.  Nothing here takes the
/// keyboard: no default button, no first responder, no modal session.
final class ConflictBarView: MessageBarView {
    /// What happened to the file, which decides what can be done about it.
    /// A file that is gone has no second version to review, keep or take.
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

    /// Hosts build panels before they have a theme in hand and assign
    /// `styleSheet` immediately afterwards.
    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        super.init(styleSheet: styleSheet, stripeColor: styleSheet.changeColor(.modified))

        message = L10n.tr("Changed on disk while you were editing")

        // Both resolutions throw one version away, and neither verb says which:
        // "Keep Mine" writes over the agent's file, "Take Theirs" drops your
        // unsaved edits.  A two-word button cannot carry that, so the help text
        // does — named consequences rather than named actions, because this is
        // the one moment in the app where guessing wrong costs work.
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

    /// Attaches a consequence to a button for both pointer and VoiceOver.  The
    /// help text is the same string in both places on purpose: an explanation
    /// that only a sighted hovering user gets is not an explanation.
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
