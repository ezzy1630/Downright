import AppKit
import MarkdownRender

/// Vertical tabs: an opt-in list of this window's tab group, beside the page.
extension DocumentWindowController {
    /// What the page keeps before the list gives up its names: two split
    /// panes at their minimum width.
    private static let minimumDocumentWidth: CGFloat = 512
    private static let minimumWindowWidth: CGFloat = 520

    func installVerticalTabs() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(verticalTabsSettingsDidChange),
            name: Preferences.verticalTabsDidChange, object: nil
        )
        refreshVerticalTabs(animated: false)
    }

    @objc private func verticalTabsSettingsDidChange() {
        refreshVerticalTabs(animated: window?.occlusionState.contains(.visible) == true)
    }

    private var hasRoomForTabNames: Bool {
        rootView.bounds.width >= VerticalTabsView.Metrics.expandedWidth + Self.minimumDocumentWidth
    }

    var canCollapseVerticalTabs: Bool { verticalTabs != nil && hasRoomForTabNames }

    /// Brings the window in line with the settings, focus mode and its own
    /// width. Safe to call at any time; it does nothing when nothing changed.
    func refreshVerticalTabs(animated: Bool) {
        let settings = Preferences.shared.values.verticalTabs
        guard settings.isOn else {
            if verticalTabs != nil { removeVerticalTabs() }
            return
        }
        let list = verticalTabs ?? addVerticalTabs()
        if list.superview == nil || list.side != settings.side { place(list, on: settings.side) }

        let isCollapsed = settings.isCollapsed || !hasRoomForTabNames
        let width = focusModeApplied ? 0
            : isCollapsed ? VerticalTabsView.Metrics.railWidth : VerticalTabsView.Metrics.expandedWidth
        list.isHidden = focusModeApplied
        list.setCollapsed(isCollapsed, animated: animated && !activeStyleSheet.reduceMotion)
        setVerticalTabsWidth(width)
        refreshVerticalTabsButton()
    }

    private func addVerticalTabs() -> VerticalTabsView {
        let list = VerticalTabsView(styleSheet: activeStyleSheet)
        list.delegate = self
        verticalTabs = list
        if let window {
            // The list takes its width from the window, not from what the
            // document, its toolbar and Find could already count on.
            // Not `minSize`, whose height grows by the titlebar's on every
            // write, and while the height is settled: AppKit is about to
            // change it along with the tab bar.
            window.contentMinSize.width = Self.minimumWindowWidth + VerticalTabsView.Metrics.railWidth
            (window as? DocumentWindow)?.hidesNativeTabBar = true
            verticalTabsObserver = DocumentTabObserver(window: window) { [weak self] in
                self?.reloadVerticalTabs()
            }
        }
        reloadVerticalTabs()
        verticalTabsButton = makeVerticalTabsButton()
        toolbarDocumentIdentityView?.leadingAccessory = verticalTabsButton
        return list
    }

    private func removeVerticalTabs() {
        verticalTabsObserver = nil
        verticalTabs?.removeFromSuperview()
        verticalTabs = nil
        setVerticalTabsWidth(0)
        window?.contentMinSize.width = Self.minimumWindowWidth
        (window as? DocumentWindow)?.hidesNativeTabBar = false
        verticalTabsButton = nil
        toolbarDocumentIdentityView?.leadingAccessory = nil
    }

    private func place(_ list: VerticalTabsView, on side: VerticalTabsSettings.Side) {
        list.removeFromSuperview()
        list.side = side
        list.translatesAutoresizingMaskIntoConstraints = false
        // Below everything, and up under the titlebar band, so the band's
        // rounded corners and shadow fall on the list.
        rootView.addSubview(list, positioned: .below, relativeTo: nil)
        documentAreaLeading.constant = 0
        documentAreaTrailing.constant = 0
        let edges = side == .left
            ? [list.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
               list.trailingAnchor.constraint(equalTo: documentArea.leadingAnchor)]
            : [list.leadingAnchor.constraint(equalTo: documentArea.trailingAnchor),
               list.trailingAnchor.constraint(equalTo: rootView.trailingAnchor)]
        NSLayoutConstraint.activate(edges + [
            list.topAnchor.constraint(equalTo: rootView.topAnchor),
            list.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])
    }

    /// The page gives up or takes back this much width in one step, not
    /// frame by frame: text that rewraps as it moves loses the reader's line.
    private func setVerticalTabsWidth(_ width: CGFloat) {
        let isRight = verticalTabs?.side == .right
        let leading = isRight ? 0 : width
        let trailing = isRight ? -width : 0
        guard documentAreaLeading.constant != leading || documentAreaTrailing.constant != trailing else { return }
        presentationSwipe.cancelInFlight()
        historySwipe.cancelInFlight()
        documentAreaLeading.constant = leading
        documentAreaTrailing.constant = trailing
        rootView.layoutSubtreeIfNeeded()
        documentPanes.forEach { $0.textView.flushResponsiveMeasure() }
        updateFocusDimmingViews()
        refitFloatingSurfaceAfterContentChange()
    }

    private func reloadVerticalTabs() {
        guard let window, let verticalTabs else { return }
        (window as? DocumentWindow)?.syncNativeTabBar()
        verticalTabs.update(
            tabs: DocumentTabs.tabs(for: DocumentTabs.windows(inGroupOf: window)),
            activeID: ObjectIdentifier(window),
            animated: window.occlusionState.contains(.visible) && !activeStyleSheet.reduceMotion
        )
    }

    // MARK: - Collapse button

    private func makeVerticalTabsButton() -> ToolbarActionButton {
        let title = L10n.tr("Vertical Tabs")
        return ToolbarActionButton(
            symbol: "sidebar.left", label: title, help: title,
            target: self, action: #selector(toggleVerticalTabsCollapsed)
        )
    }

    private func refreshVerticalTabsButton() {
        guard let button = verticalTabsButton else { return }
        let settings = Preferences.shared.values.verticalTabs
        let title = !hasRoomForTabNames ? L10n.tr("Widen the window to show document names")
            : settings.isCollapsed ? L10n.tr("Expand Vertical Tabs") : L10n.tr("Collapse Vertical Tabs")
        button.styleSheet = activeStyleSheet
        button.isEnabled = hasRoomForTabNames
        button.image = NSImage(
            systemSymbolName: settings.side == .left ? "sidebar.left" : "sidebar.right",
            accessibilityDescription: title
        )?.withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(title)
    }

    @objc private func toggleVerticalTabsCollapsed() {
        perform(.collapseVerticalTabs)
    }
}

// MARK: - Acting on tabs

extension DocumentWindowController: VerticalTabsViewDelegate {
    private func documentWindow(_ id: DocumentTab.ID) -> NSWindow? {
        NSApp.windows.first { ObjectIdentifier($0) == id && $0.windowController is DocumentWindowController }
    }

    func verticalTabs(_ view: VerticalTabsView, select id: DocumentTab.ID, keepingListFocus: Bool) {
        guard let target = documentWindow(id), let controller = target.windowController as? DocumentWindowController
        else { return }
        if target !== window { DocumentTabs.select(target) }
        if keepingListFocus {
            target.makeFirstResponder(controller.verticalTabs?.table)
        } else if target.firstResponder === controller.verticalTabs?.table {
            target.makeFirstResponder(controller.containerTextView)
        }
    }

    func verticalTabs(_ view: VerticalTabsView, close id: DocumentTab.ID) {
        _ = closeTab(id)
    }

    /// Whether the document went away; its save prompt can be cancelled.
    private func closeTab(_ id: DocumentTab.ID) -> Bool {
        guard let target = documentWindow(id), target.attachedSheet == nil,
              let controller = target.windowController as? DocumentWindowController else { return false }
        // Ask "Save changes?" over the document it is about.
        if target !== window, target.isDocumentEdited { DocumentTabs.select(target) }
        guard controller.windowShouldClose(target) else { return false }
        target.close()
        return true
    }

    func verticalTabs(_ view: VerticalTabsView, move id: DocumentTab.ID, to index: Int) -> Bool {
        guard let target = documentWindow(id), let group = window?.tabGroup else { return false }
        let isArriving = !group.windows.contains(target)
        DocumentTabs.move(target, to: index, in: group)
        if isArriving { DocumentTabs.select(target) }
        return true
    }

    func verticalTabs(_ view: VerticalTabsView, tearOff id: DocumentTab.ID, at screenPoint: NSPoint) {
        guard let target = documentWindow(id), DocumentTabs.windows(inGroupOf: target).count > 1 else { return }
        target.moveTabToNewWindow(nil)
        guard !target.styleMask.contains(.fullScreen) else { return }
        // Under the pointer, held by the titlebar.
        target.setFrameTopLeftPoint(NSPoint(x: screenPoint.x - 120, y: screenPoint.y + 20))
    }

    func verticalTabs(_ view: VerticalTabsView, menuFor id: DocumentTab.ID) -> NSMenu? {
        guard let target = documentWindow(id), let controller = target.windowController as? DocumentWindowController
        else { return nil }
        let others = DocumentTabs.windows(inGroupOf: target).filter { $0 !== target }.map(ObjectIdentifier.init)
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, isEnabled: Bool = true, _ run: @escaping () -> Void) {
            let action = ButtonAction(run)
            let item = NSMenuItem(title: title, action: #selector(ButtonAction.fire(_:)), keyEquivalent: "")
            item.target = action
            item.representedObject = action
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        add(L10n.tr("Close Tab")) { [weak self] in _ = self?.closeTab(id) }
        add(L10n.tr("Close Other Tabs"), isEnabled: !others.isEmpty) { [weak self] in
            for other in others { guard self?.closeTab(other) == true else { return } }
        }
        menu.addItem(.separator())
        add(L10n.tr("Move Tab to New Window"), isEnabled: !others.isEmpty) { target.moveTabToNewWindow(nil) }
        menu.addItem(.separator())
        for command in [Command.copyPath, .revealInFinder] {
            let item = MainMenu.commandItem(command)
            item.target = controller
            item.isEnabled = command.isEnabled(in: controller.commandContext)
            menu.addItem(item)
        }
        return menu
    }
}
