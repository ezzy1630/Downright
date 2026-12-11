import AppKit
import MarkdownRender

/// Vertical tabs: an opt-in list of this window's tab group, beside the page.
extension DocumentWindowController {
    /// What the page keeps before the list gives up its names: two split
    /// panes at their minimum width.
    private static let minimumDocumentWidth: CGFloat = 512
    private static let minimumWindowWidth: CGFloat = 520
    /// Dragged narrower than this, the list snaps shut to its icons.
    private static let collapseWidth: CGFloat = 120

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

    /// The most the list can be wide before the page is too narrow.
    private var roomForVerticalTabs: CGFloat { rootView.bounds.width - Self.minimumDocumentWidth }

    private var hasRoomForTabNames: Bool { roomForVerticalTabs >= VerticalTabsSettings.widths.lowerBound }

    var canCollapseVerticalTabs: Bool { verticalTabs != nil && hasRoomForTabNames }

    /// Brings the window in line with the settings, focus mode and its own
    /// width. Safe to call at any time; it does nothing when nothing changed.
    func refreshVerticalTabs(animated: Bool) {
        let settings = verticalTabsDrag ?? Preferences.shared.values.verticalTabs
        guard settings.isOn else {
            if verticalTabs != nil { removeVerticalTabs() }
            return
        }
        let list = verticalTabs ?? addVerticalTabs()
        if list.superview == nil || list.side != settings.side { place(list, on: settings.side) }

        let isCollapsed = settings.isCollapsed || !hasRoomForTabNames
        if hasRoomForTabNames { list.expandedWidth = min(settings.width, roomForVerticalTabs) }
        let width = focusModeApplied ? 0
            : isCollapsed ? VerticalTabsView.Metrics.railWidth : list.expandedWidth
        let curtain = animated && !activeStyleSheet.reduceMotion && !focusModeApplied
            && list.isCollapsed != isCollapsed
            ? VerticalTabsCurtain(over: list, isOpening: !isCollapsed, paper: activeStyleSheet.background) : nil
        list.isHidden = focusModeApplied
        list.canResize = hasRoomForTabNames
        list.setCollapsed(isCollapsed)
        setVerticalTabsWidth(width)
        refreshVerticalTabsButton()
        curtain?.run(in: rootView)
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
        verticalTabsButton?.styleSheet = activeStyleSheet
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
        // Following a moving edge, the page reflows the way it does for a
        // window's; once the edge has stopped it has to be right at once.
        if verticalTabsDrag == nil, window?.inLiveResize != true {
            documentPanes.forEach { $0.textView.flushResponsiveMeasure() }
        }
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
        button.isEnabled = hasRoomForTabNames
        // A live resize asks on every tick.
        let symbol = settings.side == .left ? "sidebar.left" : "sidebar.right"
        guard button.toolTip != title || button.identifier?.rawValue != symbol else { return }
        button.identifier = NSUserInterfaceItemIdentifier(symbol)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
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

    func verticalTabs(_ view: VerticalTabsView, resizeTo width: CGFloat, isFinal: Bool) {
        var settings = Preferences.shared.values.verticalTabs
        settings.isCollapsed = width < Self.collapseWidth
        if !settings.isCollapsed {
            settings.width = min(VerticalTabsSettings.clamped(width), max(0, roomForVerticalTabs)).rounded()
        }
        verticalTabsDrag = isFinal ? nil : settings
        if isFinal, settings != Preferences.shared.values.verticalTabs {
            Preferences.shared.update { $0.verticalTabs = settings }
        } else {
            refreshVerticalTabs(animated: false)
        }
        if isFinal { documentPanes.forEach { $0.textView.flushResponsiveMeasure() } }
    }

    func verticalTabsResetWidth(_ view: VerticalTabsView) {
        Preferences.shared.update {
            $0.verticalTabs.isCollapsed = false
            $0.verticalTabs.width = VerticalTabsSettings().width
        }
    }

    /// Every document here is a file, so a new tab starts by choosing one.
    func verticalTabsNewTabMenu(_ view: VerticalTabsView) -> NSMenu {
        let delegate = NSApp.delegate as? AppDelegate
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(Self.item(Command.open.title) { delegate?.showOpenPanel() })
        menu.addItem(Self.item(Command.newDocument.title) { delegate?.newDocument() })
        let open = Set(verticalTabs?.tabs.compactMap(\.path) ?? [])
        let recents = DocumentStateStore.shared.recents(limit: 15)
            .filter { !open.contains(($0.path as NSString).abbreviatingWithTildeInPath) }.prefix(8)
        guard !recents.isEmpty else { return menu }
        menu.addItem(.sectionHeader(title: L10n.tr("Open Recent")))
        for recent in recents {
            let item = Self.item(recent.displayName) { delegate?.open(URL(fileURLWithPath: recent.path)) }
            item.toolTip = recent.path
            menu.addItem(item)
        }
        return menu
    }

    private static func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = ButtonAction(run)
        let item = NSMenuItem(title: title, action: #selector(ButtonAction.fire(_:)), keyEquivalent: "")
        item.target = action
        // The item's target is weak.
        item.representedObject = action
        return item
    }

    func verticalTabs(_ view: VerticalTabsView, menuFor id: DocumentTab.ID) -> NSMenu? {
        guard let target = documentWindow(id), let controller = target.windowController as? DocumentWindowController
        else { return nil }
        let others = DocumentTabs.windows(inGroupOf: target).filter { $0 !== target }.map(ObjectIdentifier.init)
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, isEnabled: Bool = true, _ run: @escaping () -> Void) {
            let item = Self.item(title, run)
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

/// Draws the list's edge in or out over a page that has already reflowed, so
/// opening and closing move without the text moving more than once.
@MainActor
private final class VerticalTabsCurtain: NSView {
    private let isOpening: Bool
    private let side: VerticalTabsSettings.Side

    /// Made before the width changes, while the list can still be pictured.
    init(over list: VerticalTabsView, isOpening: Bool, paper: NSColor) {
        self.isOpening = isOpening
        side = list.side
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        let rail = VerticalTabsView.Metrics.railWidth
        let names = NSRect(
            x: side == .left ? rail : 0, y: 0,
            width: list.expandedWidth - rail, height: list.bounds.height - list.safeAreaInsets.top
        )
        if isOpening {
            layer?.backgroundColor = paper.cgColor
        } else if let picture = list.bitmapImageRepForCachingDisplay(in: names) {
            list.cacheDisplay(in: names, to: picture)
            layer?.contents = picture.cgImage
            layer?.contentsScale = list.window?.backingScaleFactor ?? 2
            // The names slide under the icons.
            layer?.contentsGravity = side == .left ? .right : .left
        }
        setFrameSize(names.size)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func run(in root: NSView) {
        root.subviews.filter { $0 is VerticalTabsCurtain }.forEach { $0.removeFromSuperview() }
        let rail = VerticalTabsView.Metrics.railWidth
        let full = frame.width
        let isLeft = side == .left
        let start = NSRect(
            x: isLeft ? rail : root.bounds.width - rail - full, y: root.isFlipped ? root.bounds.height - frame.height : 0,
            width: full, height: frame.height
        )
        var end = start
        end.size.width = 0
        // Opening uncovers the names outward from the icons.
        if isOpening == isLeft { end.origin.x += full }
        frame = start
        root.addSubview(self)
        Motion.run(reduceMotion: false, duration: Motion.standard, changes: { _ in
            animator().frame = end
        }, completion: { [weak self] in
            MainActor.assumeIsolated { self?.removeFromSuperview() }
        })
    }
}
