import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
final class PassageReviewView: NSView, PanelSurface, FloatingContentMeasuring {
    var preferredWidth: CGFloat { PanelMetrics.detailWidth }
    var fittedContentHeight: CGFloat { 366 }
    var minimumFloatingContentHeight: CGFloat { 200 }
    var onSelect: ((Int) -> Void)?
    var onDecide: ((MarkdownDocument.PassageDecision, MarkdownDocument.Passage) -> Void)?
    var onComment: ((MarkdownDocument.Passage) -> Void)?
    var onCopy: (() -> Void)?

    private(set) var preview: MarkdownDocument.Passage?
    private let chooser = NSPopUpButton()
    private let status = NSTextField(labelWithString: "")
    private let comparison = NSTextView.scrollableTextView()
    private var actions: [ButtonAction] = []
    private var passageButtons: [NSButton] = []
    private let backdrop: PanelBackdrop
    var styleSheet: StyleSheet {
        didSet {
            backdrop.styleSheet = styleSheet
            status.textColor = styleSheet.textSecondary
            render()
        }
    }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        backdrop = PanelBackdrop(styleSheet: styleSheet)
        super.init(frame: .zero)
        installBackdrop(backdrop)
        chooser.target = self
        chooser.action = #selector(selectPassage)
        chooser.setAccessibilityLabel(L10n.tr("Changes"))
        chooser.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = styleSheet.textSecondary
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        comparison.drawsBackground = false
        comparison.hasHorizontalScroller = false
        comparison.autohidesScrollers = true
        if let view = comparison.documentView as? NSTextView {
            view.drawsBackground = false
            view.isEditable = false
            view.textContainer?.widthTracksTextView = true
            view.textContainerInset = NSSize(width: 0, height: 6)
            view.setAccessibilityLabel(L10n.tr("Before and after"))
        }

        let previous = button(L10n.tr("Previous change")) { [weak self] in self?.move(-1) }
        let next = button(L10n.tr("Next change")) { [weak self] in self?.move(1) }
        for (button, symbol) in [(previous, "chevron.up"), (next, "chevron.down")] {
            button.setAccessibilityLabel(button.title)
            button.toolTip = button.title
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.title)
            button.imagePosition = .imageOnly
        }
        let keep = button(L10n.tr("Keep")) { [weak self] in self?.decide(.keep) }
        let restore = button(L10n.tr("Restore")) { [weak self] in self?.decide(.restore) }
        keep.toolTip = L10n.tr("Keep this passage and move to the next change")
        restore.toolTip = L10n.tr("Put the previous text back in the editor")
        let comment = button(L10n.tr("Comment")) { [weak self] in
            guard let self, let preview else { return }
            onComment?(preview)
        }
        let copy = button(Command.copyComments.title) { [weak self] in self?.onCopy?() }
        passageButtons = [keep, restore, comment]
        let navigation = NSStackView(views: [status, NSView(), previous, next])
        let decisions = NSStackView(views: [keep, restore, comment])
        let footer = NSStackView(views: [NSView(), copy])
        let stack = NSStackView(views: [navigation, chooser, comparison, decisions, footer])
        stack.orientation = .vertical
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
        ] + stack.arrangedSubviews.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func button(_ title: String, perform: @escaping () -> Void) -> NSButton {
        let action = ButtonAction(perform)
        actions.append(action)
        return PanelButton.text(title, action: action)
    }

    // The floating child panel can be key instead of the document window.
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if !navigate(with: event) { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        navigate(with: event) || super.performKeyEquivalent(with: event)
    }

    private func navigate(with event: NSEvent) -> Bool {
        guard preview != nil, !isHiddenOrHasHiddenAncestor, let key = KeyBinding.key(for: event) else { return false }
        let store = KeybindingStore.shared
        var command = store.command(for: event, scope: .live)
        // AppKit also marks the dedicated arrow keys as numeric-pad events.
        if command == nil, key == "up" || key == "down" {
            let binding = KeyBinding(key, event.modifierFlags.subtracting(.numericPad))
            command = [Command.nextChange, .previousChange].first { store.bindings(for: $0).contains(binding) }
        }
        switch command {
        case .previousChange: move(-1); return true
        case .nextChange: move(1); return true
        default: return false
        }
    }

    func report(_ message: String) {
        status.stringValue = message
        status.toolTip = message
    }

    @objc private func selectPassage() { onSelect?(chooser.indexOfSelectedItem) }

    func move(_ delta: Int) {
        guard let preview, chooser.numberOfItems > 0 else { return }
        let count = chooser.numberOfItems
        onSelect?((preview.index + count + delta) % count)
    }

    private func decide(_ decision: MarkdownDocument.PassageDecision) {
        guard let preview else { return }
        onDecide?(decision, preview)
    }

    func show(_ passage: MarkdownDocument.Passage?, titles: [String]?, message: String? = nil) {
        if let titles {
            chooser.removeAllItems()
            chooser.addItems(withTitles: titles)
        }
        status.toolTip = nil
        preview = passage
        chooser.isEnabled = passage != nil
        passageButtons.forEach { $0.isEnabled = passage != nil }
        if let passage {
            chooser.selectItem(at: passage.index)
            status.stringValue = L10n.tr("Change %lld of %lld", passage.index + 1, chooser.numberOfItems)
        } else {
            status.stringValue = message ?? L10n.tr("No changes")
        }
        render()
    }

    private func render() {
        guard let view = comparison.documentView as? NSTextView else { return }
        let result = NSMutableAttributedString()
        func section(_ title: String, _ body: String, _ kind: ChangeKind) {
            result.append(NSAttributedString(string: title + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: styleSheet.textSecondary
            ]))
            result.append(NSAttributedString(string: body, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: styleSheet.text,
                .backgroundColor: styleSheet.changeColor(kind).withAlphaComponent(0.13)
            ]))
        }
        if let preview {
            if !preview.before.isEmpty { section(L10n.tr("Before"), preview.before, .deleted) }
            if !preview.after.isEmpty {
                if result.length > 0 { result.append(NSAttributedString(string: "\n\n")) }
                section(L10n.tr("After"), preview.after, .inserted)
            }
        }
        view.textStorage?.setAttributedString(result)
        view.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
}
