import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol ChangeSummaryBarDelegate: AnyObject {
    func changeSummaryBar(_ bar: ChangeSummaryBarView, didRequestJump forward: Bool)
    func changeSummaryBar(_ bar: ChangeSummaryBarView, didSelectChange id: UUID)
    func changeSummaryBar(_ bar: ChangeSummaryBarView, isHovered: Bool)
    func changeSummaryBarDidRequestMarkReviewed(_ bar: ChangeSummaryBarView)
    func changeSummaryBarDidRequestDismiss(_ bar: ChangeSummaryBarView)
}

final class ChangeSummaryBarView: MessageBarView {
    struct Summary: Equatable {
        var added = 0
        var rewritten = 0
        var removed = 0
        var positions: [Position] = []

        struct Position: Equatable {
            var fraction: Double
            var kind: ChangeKind
            var id: UUID
        }

        var total: Int { added + rewritten + removed }

        init(marks: [ChangeTracker.Mark], documentLength: Int) {
            for mark in marks {
                switch mark.kind {
                case .inserted: added += 1
                case .modified: rewritten += 1
                case .deleted: removed += 1
                }
            }
            guard documentLength > 0 else { return }
            positions = marks
                .map { mark in
                    let midpoint = Double(mark.range.location) + Double(mark.range.length) / 2
                    return Position(
                        fraction: min(1, max(0, midpoint / Double(documentLength))),
                        kind: mark.kind,
                        id: mark.id
                    )
                }
                .sorted { $0.fraction < $1.fraction }
        }

        init(changeCount: Int) {
            rewritten = max(0, changeCount)
        }

        var headline: String {
            let parts = [
                (added, L10n.tr("added")),
                (rewritten, L10n.tr("rewritten")),
                (removed, L10n.tr("removed")),
            ].filter { $0.0 > 0 }

            guard let first = parts.first else { return L10n.tr("Updated on disk") }
            guard parts.count > 1 else {
                return first.0 == 1
                    ? L10n.tr("1 passage %@", first.1)
                    : L10n.tr("%lld passages %@", first.0, first.1)
            }
            return parts.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
        }

        var accessibilityDescription: String {
            guard total > 0 else { return L10n.tr("Document updated on disk. No unread changes.") }
            var sentence = L10n.tr("Document updated on disk. %@.", headline)
            if let spread = distributionDescription { sentence += " \(spread)." }
            return sentence
        }

        var distributionDescription: String? {
            guard positions.count > 1 else { return nil }
            let fractions = positions.map(\.fraction)
            guard let low = fractions.first, let high = fractions.last else { return nil }
            guard high - low < 0.34 else { return L10n.tr("Spread through the document") }
            let middle = (low + high) / 2
            if middle < 0.34 { return L10n.tr("Clustered near the start") }
            if middle > 0.66 { return L10n.tr("Clustered near the end") }
            return L10n.tr("Clustered in the middle")
        }
    }

    weak var delegate: ChangeSummaryBarDelegate?
    private var summary = Summary(changeCount: 0)
    private var changeCount: Int { summary.total }
    private var currentPosition: Int?
    private weak var previousButton: NSButton?
    private weak var nextButton: NSButton?
    private weak var reviewedButton: NSButton?
    private var shownChanges = 0
    private(set) var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
            delegate?.changeSummaryBar(self, isHovered: isHovered)
        }
    }
    private let chevron = NSImageView()
    private var showsChangesOnClick: Bool { !summary.positions.isEmpty }

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        super.init(styleSheet: styleSheet, stripeColor: styleSheet.changeColor(.inserted))
        useReviewBarLayout()

        message = L10n.tr("Updated on disk")
        let previousButton = addSymbolAction("chevron.up", label: L10n.tr("Previous change")) { [weak self] in
            guard let self else { return }
            self.advancePosition(forward: false)
            self.delegate?.changeSummaryBar(self, didRequestJump: false)
        }
        let nextButton = addSymbolAction("chevron.down", label: L10n.tr("Next change")) { [weak self] in
            guard let self else { return }
            self.advancePosition(forward: true)
            self.delegate?.changeSummaryBar(self, didRequestJump: true)
        }
        for button in [previousButton, nextButton] {
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        self.previousButton = previousButton
        self.nextButton = nextButton
        setActionSpacing(0, after: previousButton)
        setActionSpacing(10, after: nextButton)
        updateNavigationState()

        let reviewedButton = addSymbolAction(
            "checkmark",
            label: L10n.tr("Mark changes as reviewed")
        ) { [weak self] in
            guard let self else { return }
            self.delegate?.changeSummaryBarDidRequestMarkReviewed(self)
        }
        reviewedButton.isBordered = false
        reviewedButton.toolTip = L10n.tr("Clear unread change marks")
        self.reviewedButton = reviewedButton
        onDismiss = { [weak self] in
            guard let self else { return }
            self.delegate?.changeSummaryBarDidRequestDismiss(self)
        }

        hideButtons(in: self)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.isHidden = true
        addSubview(chevron)
        NSLayoutConstraint.activate([
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
            owner: self, userInfo: nil
        ))
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = Self.cornerRadius

        setAccessibilityLabel(L10n.tr("Document updated on disk"))
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: min(Self.maximumWidth, max(Self.minimumWidth, fittedWidth)),
            height: Self.toastHeight
        )
    }

    private static let minimumWidth: CGFloat = 190
    private static let maximumWidth: CGFloat = 330
    static let toastHeight: CGFloat = 38
    private static let cornerRadius: CGFloat = 19

    private func hideButtons(in view: NSView) {
        for subview in view.subviews {
            if let button = subview as? NSButton { button.isHidden = true }
            hideButtons(in: subview)
        }
    }

    func configure(message: String? = nil, summary: Summary) {
        self.summary = summary
        updateClickTarget()
        self.message = message ?? summary.headline
        currentPosition = nil
        updatePositionStatus()
        updateNavigationState()
        invalidateIntrinsicContentSize()
        setAccessibilityLabel(
            message.map { "\($0). \(summary.accessibilityDescription)" }
                ?? summary.accessibilityDescription
        )
        needsDisplay = true
    }

    func configure(message: String, changeCount: Int) {
        summary = Summary(changeCount: changeCount)
        updateClickTarget()
        self.message = message
        currentPosition = nil
        updatePositionStatus()
        updateNavigationState()
        invalidateIntrinsicContentSize()
        setAccessibilityLabel(L10n.tr("%@. %lld unread changes", message, changeCount))
        needsDisplay = true
    }

    private func updateClickTarget() {
        shownChanges = 0
        chevron.isHidden = !showsChangesOnClick
        toolTip = showsChangesOnClick ? L10n.tr("Show what changed") : nil
        setAccessibilityRole(showsChangesOnClick ? .button : .group)
        window?.invalidateCursorRects(for: self)
    }

    private func showNextChange() {
        guard showsChangesOnClick else { return }
        let change = summary.positions[shownChanges % summary.positions.count]
        shownChanges += 1
        delegate?.changeSummaryBar(self, didSelectChange: change.id)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit != nil && showsChangesOnClick ? self : hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { showsChangesOnClick }

    override func mouseDown(with event: NSEvent) {
        if !showsChangesOnClick { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard showsChangesOnClick else { return super.mouseUp(with: event) }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { showNextChange() }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func resetCursorRects() {
        if showsChangesOnClick { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func accessibilityPerformPress() -> Bool {
        showNextChange()
        return showsChangesOnClick
    }

    private func updateNavigationState() {
        let canWalk = changeCount > 0
        previousButton?.isEnabled = canWalk
        nextButton?.isEnabled = canWalk
        let help = canWalk ? "" : L10n.tr(" (no unread changes)")
        previousButton?.toolTip = "\(L10n.tr("Previous change"))\(help)"
        nextButton?.toolTip = "\(L10n.tr("Next change"))\(help)"
    }

    var positionStatusForTesting: String {
        currentPosition.map { L10n.tr("%lld of %lld", $0, changeCount) } ?? ""
    }

    private func advancePosition(forward: Bool) {
        guard changeCount > 0 else { return }
        switch (currentPosition, forward) {
        case (nil, true): currentPosition = 1
        case (nil, false): currentPosition = changeCount
        case (.some(let current), true): currentPosition = current == changeCount ? 1 : current + 1
        case (.some(let current), false): currentPosition = current == 1 ? changeCount : current - 1
        }
        updatePositionStatus()
    }

    private func updatePositionStatus() {
        setStatus(positionStatusForTesting)
    }

    override func applyStyle() {
        stripeColor = styleSheet.changeColor(.inserted)
        super.applyStyle()
        previousButton?.contentTintColor = styleSheet.textSecondary
        nextButton?.contentTintColor = styleSheet.textSecondary
        reviewedButton?.contentTintColor = styleSheet.changeColor(.inserted)
        chevron.contentTintColor = styleSheet.textSecondary
        layer?.cornerRadius = Self.cornerRadius
    }


    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        styleSheet.background.setFill()
        shape.fill()
        let tint = (styleSheet.increaseContrast ? 0.10 : 0.055) + (isHovered && showsChangesOnClick ? 0.04 : 0)
        styleSheet.text.withAlphaComponent(tint).setFill()
        shape.fill()

        styleSheet.rule.withAlphaComponent(0.7).setStroke()
        shape.lineWidth = PanelMetrics.hairline
        shape.stroke()
    }
}
