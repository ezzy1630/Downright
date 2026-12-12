import AppKit
import MarkdownRender

enum InspectorSection: Int, CaseIterable {
    case tasks, history, readerProfiles, context, search

    var title: String {
        switch self {
        case .search: L10n.tr("Search")
        case .tasks: L10n.tr("Tasks")
        case .history: L10n.tr("History")
        case .readerProfiles: Command.readerProfiles.panelTitle
        case .context: L10n.tr("Document", context: "renderMode")
        }
    }

    var tabTitle: String {
        self == .readerProfiles ? L10n.tr("Profiles") : title
    }
}

/// Owns the one trailing inspector surface. The toolbar chooses the section;
/// this view owns only its header, close affordance, and content lifecycle.
@MainActor
final class InspectorHostView: NSView {
    private static let switcherSections: [InspectorSection] = [.tasks, .history, .readerProfiles, .context]
    var onClose: (() -> Void)?
    var onSelectionChange: ((InspectorSection?) -> Void)?
    var contentProvider: ((InspectorSection) -> NSView?)?

    /// The header is chrome like any other panel's, so it follows the theme
    /// rather than the system label colours (§11.3).  A host may assign this;
    /// left alone it tracks the current theme and appearance on its own.
    var styleSheet: StyleSheet = .current {
        didSet {
            sectionControl.styleSheet = styleSheet
            applyStyle()
        }
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton: NSButton
    private let sectionControl: PanelSegmentedControl
    private let content = NSView()
    /// One rule between the host's chrome and whatever panel is inside it, so
    /// the header reads as the panel's own cap rather than as part of the list
    /// that happens to start below it.
    private let rule = NSView()
    private var titleHeight: NSLayoutConstraint!
    private var switcherHeight: NSLayoutConstraint!
    /// The close button rides whichever row is on screen.
    private var closeOnTitleRow: NSLayoutConstraint!
    private var closeOnSwitcherRow: NSLayoutConstraint!
    private var ruleBelowTitle: NSLayoutConstraint!
    private var ruleBelowSwitcher: NSLayoutConstraint!
    private var closeAction: ButtonAction?
    private var views: [InspectorSection: NSView] = [:]
    /// Overrides for the header text, so the surface a command opened is named
    /// after that command rather than after its slot.
    private var sectionTitles: [InspectorSection: String] = [:]

    private(set) var selectedSection: InspectorSection?
    var closeButtonForTesting: NSButton { closeButton }

    override init(frame frameRect: NSRect) {
        closeButton = PanelButton.symbol(
            "xmark",
            label: L10n.tr("Close inspector"),
            action: ButtonAction({}),
            firesOnMouseDown: true
        )
        sectionControl = PanelSegmentedControl(
            items: Self.switcherSections.map(\.tabTitle),
            styleSheet: .current
        )
        super.init(frame: frameRect)

        // The slim title row is the surface's name, not a caption — it takes
        // the panel-title font and full text colour so it can carry the pane
        // on its own (the switcher carries it for multi-surface panes).
        titleLabel.font = PanelFont.floatingTitle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let action = ButtonAction { [weak self] in self?.onClose?() }
        closeAction = action
        closeButton.target = action
        closeButton.action = #selector(ButtonAction.fire(_:))
        PanelButton.setImmediatePressHandler(on: closeButton) { [weak self] in
            self?.onClose?()
        }
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        // Closing is a primary panel action, not hover-only decoration. Keep
        // the full 28pt target visible and live from the first frame.
        closeButton.alphaValue = 1

        rule.wantsLayer = true
        rule.translatesAutoresizingMaskIntoConstraints = false

        sectionControl.onChange = { [weak self] index in
            guard let section = Self.switcherSections.element(at: index) else { return }
            self?.select(section)
        }
        sectionControl.setAccessibilityLabel(L10n.tr("Inspector sections"))
        sectionControl.setAccessibilityHelp(L10n.tr("Choose which inspector panel is shown"))
        sectionControl.translatesAutoresizingMaskIntoConstraints = false

        // The floating surface owns the material. A second visual-effect view
        // here becomes a detached compositor sibling on macOS 26 and can
        // erase the document beneath the panel.
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        addSubview(titleLabel)
        addSubview(sectionControl)
        addSubview(closeButton)
        addSubview(rule)
        // The close button rides whichever header row is on screen, and the
        // rule sits under whichever is lower — both pairs swap in
        // `updateHeaderChrome()` as sections come and go.
        titleHeight = titleLabel.heightAnchor.constraint(equalToConstant: 0)
        switcherHeight = sectionControl.heightAnchor.constraint(
            equalToConstant: PanelSegmentedControl.controlHeight
        )
        closeOnTitleRow = closeButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor)
        closeOnSwitcherRow = closeButton.centerYAnchor.constraint(equalTo: sectionControl.centerYAnchor)
        ruleBelowTitle = rule.topAnchor.constraint(
            equalTo: titleLabel.bottomAnchor, constant: Metrics.titleBottomGap
        )
        ruleBelowSwitcher = rule.topAnchor.constraint(
            equalTo: sectionControl.bottomAnchor, constant: Metrics.topPadding
        )
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.horizontalInset),
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: closeButton.leadingAnchor, constant: -6
            ),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.titleTopPadding),
            titleHeight,

            sectionControl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.horizontalInset),
            sectionControl.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -18),
            sectionControl.topAnchor.constraint(equalTo: titleLabel.bottomAnchor),
            switcherHeight,

            closeButton.trailingAnchor.constraint(
                equalTo: trailingAnchor, constant: -Metrics.closeTrailingInset
            ),
            closeButton.widthAnchor.constraint(equalToConstant: 28),
            closeButton.heightAnchor.constraint(equalToConstant: 28),

            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.heightAnchor.constraint(equalToConstant: PanelMetrics.hairline),

            content.topAnchor.constraint(equalTo: rule.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Inspector"))
        applyStyle()
    }

    required init?(coder: NSCoder) { nil }

    func syncCloseVisibilityWithPointer() {
        closeButton.alphaValue = 1
    }

    private enum Metrics {
        static let horizontalInset: CGFloat = 18
        static let closeTrailingInset: CGFloat = 14
        /// Air above the switcher and between it and the rule.
        static let topPadding: CGFloat = 10
        /// Air above the slim title row — two points more than the switcher's,
        /// so the header's first line never feels nailed to the toolbar rule.
        static let titleTopPadding: CGFloat = 14
        /// Air between the slim title row and the rule under it.
        static let titleBottomGap: CGFloat = 10
        /// Title row: one line of `PanelFont.header` plus the gap under it.
        static let titleRowHeight: CGFloat = 22
    }

    private func applyStyle() {
        titleLabel.textColor = styleSheet.textSecondary
        closeButton.contentTintColor = styleSheet.textSecondary
        rule.layer?.backgroundColor = styleSheet.rule
            .panelAlpha(styleSheet.increaseContrast ? 0.9 : 0.30, increaseContrast: false).cgColor
    }

    /// Esc closes the inspector, whatever is inside it.  Doing it here rather
    /// than in each panel is what makes the key work for all of them — a panel
    /// that forgot to implement it used to swallow the key silently (§11.4).
    override func cancelOperation(_ sender: Any?) { onClose?() }

    /// The same close a panel's own Done button should perform.
    func requestClose() { onClose?() }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    /// The selected panel is the first key-loop stop when the shared floating
    /// body opens. Tasks forwards this to its table; other panels land on the
    /// host so Esc and the section switcher remain reachable.
    func focusForPresentation() {
        switch selectedSection {
        case .tasks:
            (views[.tasks] as? TaskPanelView)?.focusForPresentation()
        case .context:
            if let editor = views[.context] as? FrontMatterEditorView {
                editor.focusField()
            } else if let review = views[.context] as? PassageReviewView {
                window?.makeFirstResponder(review)
            } else if let workspace = views[.context] as? WorkspaceSidebarView {
                workspace.focusForPresentation()
            } else {
                window?.makeFirstResponder(self)
            }
        case .history, .readerProfiles, .search, nil:
            window?.makeFirstResponder(self)
        }
    }

    var hasContent: Bool { !views.isEmpty }

    var selectedContentPrefersFullHeight: Bool {
        guard let selectedSection else { return false }
        return (views[selectedSection] as? FloatingContentMeasuring)?.prefersFullFloatingHeight ?? false
    }

    /// `title` names the surface before the header is laid out, so a floating
    /// body measured right after this already counts a command-named row.
    func setContent(_ view: NSView, section: InspectorSection, title: String? = nil) {
        install(view, section: section, title: title)
        select(section)
    }

    private func install(_ view: NSView, section: InspectorSection, title: String? = nil) {
        if views[section] !== view {
            views[section]?.removeFromSuperview()
            sectionTitles[section] = nil
        }
        views[section] = view
        if let title { sectionTitles[section] = title }
        installIfNeeded(view)
    }

    func select(_ section: InspectorSection) {
        if views[section] == nil, Self.switcherSections.contains(section),
           let view = contentProvider?(section) {
            install(view, section: section)
        }
        guard views[section] != nil else { return }
        let selectionChanged = selectedSection != section
        let focusWasInPreviousPanel = selectedSection.flatMap { views[$0] }.map { previous in
            (window?.firstResponder as? NSView)?.isDescendant(of: previous) == true
        } ?? false
        selectedSection = section
        updateHeaderChrome()
        if let index = Self.switcherSections.firstIndex(of: section) {
            sectionControl.setSelectedIndex(index)
        }
        for (candidate, view) in views { view.isHidden = candidate != section }
        setAccessibilityValue(L10n.tr("%@ section", section.title))
        if selectionChanged {
            onSelectionChange?(section)
            if focusWasInPreviousPanel { focusForPresentation() }
        }
    }

    /// How many surfaces the host is holding — a caller closing one needs to
    /// know whether the pane goes with it or another panel takes over.
    var contentCount: Int { views.count }

    /// One measurement contract for every floating inspector. The header is
    /// part of the host, not the selected panel, so measuring the child alone
    /// clips the last task row and the add affordance as soon as Tasks is
    /// routed through this shared host.
    var floatingFittingHeight: CGFloat {
        layoutSubtreeIfNeeded()
        content.layoutSubtreeIfNeeded()
        let contentHeight: CGFloat
        if let section = selectedSection, let measured = views[section] as? FloatingContentMeasuring {
            contentHeight = measured.fittedContentHeight
        } else if let section = selectedSection, let view = views[section] {
            let fitted = view.fittingSize.height
            contentHeight = fitted.isFinite && fitted > 0 ? fitted : view.frame.height
        } else {
            contentHeight = 0
        }
        return max(0, headerFittingHeight + contentHeight)
    }

    /// The header plus the selected panel's declared minimum, or zero when
    /// the panel declares none.
    var floatingMinimumHeight: CGFloat {
        guard let section = selectedSection,
              let measured = views[section] as? FloatingContentMeasuring,
              measured.minimumFloatingContentHeight > 0
        else { return 0 }
        return headerFittingHeight + measured.minimumFloatingContentHeight
    }

    private var headerFittingHeight: CGFloat {
        guard let section = selectedSection else { return 0 }
        let switcherVisible = showsSectionSwitcher
        let title = sectionTitles[section] ?? section.title
        let titleVisible = showsTitle(title, for: section)
        let titleHeight = titleVisible ? Metrics.titleRowHeight : 0
        let rowHeight = switcherVisible
            ? PanelSegmentedControl.controlHeight + Metrics.topPadding
            : Metrics.titleBottomGap
        return Metrics.titleTopPadding + titleHeight + rowHeight + PanelMetrics.hairline
    }

    /// The surface installed for a section, if any — so a caller that has to
    /// animate a panel out can name the view it is carrying.
    func content(for section: InspectorSection) -> NSView? { views[section] }

    /// A panel may name itself — the header should say "Review", not the
    /// generic "Inspector", when the Review command opened it (§7.2).
    func setTitle(_ title: String, for section: InspectorSection) {
        sectionTitles[section] = title
        guard selectedSection == section else { return }
        updateHeaderChrome()
    }

    private var showsSectionSwitcher: Bool {
        selectedSection.map { Self.switcherSections.contains($0) } ?? false
    }

    private func showsTitle(_ title: String, for section: InspectorSection) -> Bool {
        !showsSectionSwitcher || (title != section.title && title != section.tabTitle)
    }

    private func updateHeaderChrome() {
        guard let section = selectedSection else {
            titleLabel.stringValue = ""
            titleLabel.isHidden = true
            titleHeight.constant = 0
            sectionControl.isHidden = true
            switcherHeight.constant = 0
            closeButton.isHidden = true
            closeOnTitleRow.isActive = false
            closeOnSwitcherRow.isActive = false
            ruleBelowTitle.isActive = false
            ruleBelowSwitcher.isActive = false
            return
        }
        let switcherVisible = showsSectionSwitcher
        let title = sectionTitles[section] ?? section.title
        let titleVisible = showsTitle(title, for: section)

        titleLabel.stringValue = title
        titleLabel.setAccessibilityLabel(L10n.tr("%@ inspector", title))
        titleLabel.isHidden = !titleVisible
        titleHeight.constant = titleVisible ? Metrics.titleRowHeight : 0
        sectionControl.isHidden = !switcherVisible
        switcherHeight.constant = switcherVisible ? PanelSegmentedControl.controlHeight : 0
        for (index, section) in Self.switcherSections.enumerated() {
            sectionControl.setEnabled(contentProvider != nil || views[section] != nil, forSegment: index)
        }
        closeButton.isHidden = false

        // Close rides the switcher row when it is on screen, the title row
        // otherwise; the rule sits under whichever row is lower.  A dead
        // anchor would centre the button on a collapsed row.
        closeOnSwitcherRow.isActive = switcherVisible
        closeOnTitleRow.isActive = titleVisible && !switcherVisible
        ruleBelowSwitcher.isActive = switcherVisible
        ruleBelowTitle.isActive = titleVisible && !switcherVisible
    }

    func removeContent(section: InspectorSection) {
        views.removeValue(forKey: section)?.removeFromSuperview()
        sectionTitles.removeValue(forKey: section)
        guard selectedSection == section else { updateHeaderChrome(); return }
        if let fallback = views.keys.sorted(by: { $0.rawValue < $1.rawValue }).first {
            select(fallback)
        }
        else {
            selectedSection = nil
            updateHeaderChrome()
            setAccessibilityValue(L10n.tr("No inspector section"))
            onSelectionChange?(nil)
        }
    }

    func removeContent(_ view: NSView, section: InspectorSection) {
        guard views[section] === view else { return }
        removeContent(section: section)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styleSheet = .current
    }

    private func installIfNeeded(_ view: NSView) {
        guard view.superview == nil else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.topAnchor.constraint(equalTo: content.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }
}
