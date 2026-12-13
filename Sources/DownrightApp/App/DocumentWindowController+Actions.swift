import AppKit
import MarkdownCore
import MarkdownRender

extension DocumentWindowController {

    @discardableResult
    func openInPlace(
        _ url: URL, fragment: String? = nil, recordingHistory: Bool = true
    ) -> DocumentWindowController? {
        if let current = markdownDocument.url, FileIdentity.sameFile(current, url) {
            if let fragment { revealLinkedHeading(fragment) }
            return self
        }
        if let existing = focusOpenDocument?(url) {
            if let fragment { existing.revealLinkedHeading(fragment) }
            return existing
        }
        let previousPosition = readingHistoryEntry(label: "Reading position")
        guard confirmPendingChangesBeforeClose(markDiscardForWindowClose: false) else { return nil }
        if let existing = focusOpenDocument?(url) {
            if let fragment { existing.revealLinkedHeading(fragment) }
            return existing
        }
        let previousURL = markdownDocument.url
        resetTransientChrome()
        markdownDocument.close()
        do {
            try open(url, mode: mode)
            resetWorkspaceState(for: url)
            let targetOffset: Int
            var reachedTarget = fragment == nil
            if let fragment, let offset = linkedHeadingOffset(fragment) {
                reachedTarget = true
                prepareForExplicitNavigation()
                containerTextView.scroll(toOffset: offset, position: .top, animated: false)
                synchronizePanes(from: containerTextView, viewport: true)
                targetOffset = offset
            } else { targetOffset = markdownDocument.restoredOffset() }
            if recordingHistory {
                let offset = targetOffset
                jumpHistory.record(from: previousPosition, to: JumpHistory.Entry(
                    url: markdownDocument.url, offset: offset, label: url.lastPathComponent,
                    anchor: ScrollAnchoring.anchor(for: offset, in: markdownDocument.currentParse())
                ))
            }
            if reachedTarget { onDocumentOpen?() }
            return self
        } catch {
            if let previousURL {
                do {
                    try open(previousURL, mode: mode)
                    resetWorkspaceState(for: previousURL)
                    return nil
                } catch {
                }
            }
            NSSound.beep()
            return nil
        }
    }

    private func linkedHeadingOffset(_ fragment: String) -> Int? {
        guard let heading = markdownDocument.currentParse().headings.first(where: { $0.slug == fragment }) else {
            presentOperationError("Heading not found", error: NSError(
                domain: "Downright.Navigation", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "This document has no heading named “\(fragment)”."]
            ))
            return nil
        }
        return heading.range.location
    }

    func revealLinkedHeading(_ fragment: String) {
        guard let offset = linkedHeadingOffset(fragment) else { return }
        jump(to: offset, label: fragment, animated: false)
    }

    func updateBreadcrumbAndGutter() {
        refreshBreadcrumb()
        let current = visibleHeadingIndex(at: containerTextView.topVisibleOffset)
        let length = max(1, markdownDocument.lastParse.length)
        let top = CGFloat(containerTextView.topVisibleOffset) / CGFloat(length)
        let activeContainer = documentPanes.first { $0.textView === containerTextView } ?? primaryContainer!
        let visibleHeight = activeContainer.scrollView.contentView.bounds.height
        let documentHeight = max(1, activeContainer.scrollView.documentView?.bounds.height ?? 1)
        let span = min(1, visibleHeight / documentHeight)
        densityGutterView.visibleRange = top...min(1, top + span)
        densityGutterView.readProgress = max(densityGutterView.readProgress, min(1, top + span))
        let previousCurrent = densityGutterView.outlineEntries.firstIndex(where: \.isCurrent)
        if previousCurrent != current {
            densityGutterView.outlineEntries = densityGutterView.outlineEntries.enumerated().map { index, entry in
                var updated = entry
                updated.isCurrent = index == current
                return updated
            }
        }
    }

    func beginActivity() {
        activityIndicator.begin()
    }

    func endActivity() {
        activityIndicator.end()
    }

    func presentLightbox(source: String, caption: String?) {
        guard window != nil else { return }
        let localURL = LocalAssetPolicy.request(raw: source, documentURL: markdownDocument.url)?.url
        let remoteURL = URL(string: source).flatMap { url -> URL? in
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                return nil
            }
            return url
        }
        let url = localURL ?? remoteURL
        guard let url else { return }
        let present = { [weak self] in
            guard let self else { return }
            self.documentPanes.forEach { $0.textView.refreshLocalAssets() }
            let reduceMotion = self.activeStyleSheet.reduceMotion
            let reduceTransparency = self.activeStyleSheet.reduceTransparency
            Task.detached(priority: .userInitiated) {
                let image = NSImage(contentsOf: url)
                await MainActor.run { [weak self] in
                    guard let self, let image, let window = self.window else { return }
                    LightboxWindow(
                        image: image,
                        caption: caption,
                        reduceMotion: reduceMotion,
                        reduceTransparency: reduceTransparency
                    ).present(over: window)
                }
            }
        }
        if url.isFileURL {
            authorizeLocalEffect(.readLocalAsset, target: url, action: present)
        } else {
            authorizeRemoteAssetURL(url, action: present)
        }
    }

    func saveImageCopy(source: String) {
        guard let origin = LocalAssetPolicy.request(
            raw: source, documentURL: markdownDocument.url
        )?.url else { return }
        authorizeLocalEffect(.readLocalAsset, target: origin) {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = origin.lastPathComponent
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            do {
                try FileManager.default.copyItem(at: origin, to: destination)
            } catch {
                self.presentOperationError("Couldn’t save the image copy", error: error)
            }
        }
    }

    func codeBlockContents(for range: NSRange) -> String {
        let source = markdownDocument.text as NSString
        guard source.length > 0 else { return "" }
        if let block = markdownDocument.currentParse().root.block(at: range.location),
           case .codeBlock(_, _, let contentRange) = block.content,
           contentRange.location >= 0,
           contentRange.upperBound <= source.length {
            return source.substring(with: contentRange)
        }

        guard range.location >= 0, range.upperBound <= source.length else { return "" }
        var lines = source.substring(with: range).components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeFirst()
        }
        if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeLast()
        }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    func saveCodeBlock(range: NSRange) {
        let code = codeBlockContents(for: range)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "snippet.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(code.utf8).write(to: url)
        } catch {
            presentOperationError("Couldn’t save the code block", error: error)
        }
    }

    func openCodeBlockInEditor(range: NSRange) {
        let code = codeBlockContents(for: range)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Downright", isDirectory: true)

        var name = "snippet.txt"
        if let block = markdownDocument.currentParse().root.block(at: range.location),
           case .codeBlock(let language, _, _) = block.content,
           let language {
            name = "snippet.\(CodeFileExtensions.extension(for: language))"
        }
        let url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(code.utf8).write(to: url)
        } catch {
            presentOperationError("Couldn’t prepare the code block", error: error)
            return
        }
        authorizeLocalEffect(.launchPathOrEditor, target: url) {
            Preferences.shared.values.externalEditor.open(url, line: nil)
        }
    }

    func tableInsertRow(_ tableRange: NSRange, at hitOffset: Int? = nil) {
        let row = rowIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.insertRow(markdownDocument.currentParse(), tableRange: tableRange, afterRow: row),
            actionName: "Insert Row"
        )
    }

    func tableDeleteRow(_ tableRange: NSRange, at hitOffset: Int? = nil) {
        let row = rowIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.deleteRow(markdownDocument.currentParse(), tableRange: tableRange, row: row),
            actionName: "Delete Row"
        )
    }

    func tableSetAlignment(_ tableRange: NSRange, _ alignment: TableAlignment, at hitOffset: Int? = nil) {
        let column = columnIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.setColumnAlignment(
                markdownDocument.currentParse(), tableRange: tableRange, column: column, alignment: alignment
            ),
            actionName: "Set Column Alignment"
        )
    }

    private func rowIndex(in tableRange: NSRange, at hitOffset: Int? = nil) -> Int {
        guard let block = markdownDocument.currentParse().root.block(at: tableRange.location),
              case .table(let data) = block.content
        else { return 0 }
        let offset = hitOffset ?? caretOffset()
        return data.rows.firstIndex { $0.range.touches(offset: offset) } ?? 0
    }

    private func columnIndex(in tableRange: NSRange, at hitOffset: Int? = nil) -> Int {
        guard let block = markdownDocument.currentParse().root.block(at: tableRange.location),
              case .table(let data) = block.content
        else { return 0 }
        let offset = hitOffset ?? caretOffset()
        for row in data.rows {
            if let index = row.cells.firstIndex(where: { $0.range.touches(offset: offset) }) {
                return index
            }
        }
        return 0
    }
}

enum CodeFileExtensions {
    static func `extension`(for language: String) -> String {
        switch language.lowercased() {
        case "swift": return "swift"
        case "typescript", "ts": return "ts"
        case "tsx": return "tsx"
        case "javascript", "js": return "js"
        case "jsx": return "jsx"
        case "python", "py": return "py"
        case "rust", "rs": return "rs"
        case "go": return "go"
        case "ruby", "rb": return "rb"
        case "java": return "java"
        case "c": return "c"
        case "cpp", "c++": return "cpp"
        case "objc", "objective-c": return "m"
        case "bash", "sh", "shell", "zsh": return "sh"
        case "json": return "json"
        case "yaml", "yml": return "yaml"
        case "toml": return "toml"
        case "sql": return "sql"
        case "html": return "html"
        case "css": return "css"
        case "xml": return "xml"
        case "markdown", "md": return "md"
        default: return "txt"
        }
    }
}

// The cluster ships as a single toolbar item, not five: AppKit pads every
// custom-view item by its own margin — a tax even a hidden 1pt placeholder
// pays — which scattered the row with uneven 14pt/42pt gaps and stretched
// the button plates to 36pt beside the ring's 30pt one.  `ToolbarTrailingCluster`
// owns the spacing instead, so the row reads as one tight unit against the
// trailing edge and the hidden spinner and pill cost nothing.

extension DocumentWindowController: NSToolbarDelegate, NSMenuDelegate, NSToolbarItemValidation {
    private static let identityItem = NSToolbarItem.Identifier("document-identity")
    static let modeItem = NSToolbarItem.Identifier("presentation-mode")
    private static let clusterItem = NSToolbarItem.Identifier("trailing-cluster")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            Self.identityItem,
            .flexibleSpace,
            Self.modeItem,
            .flexibleSpace,
            Self.clusterItem,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case Self.identityItem:
            guard let window else { return nil }
            let item = NSToolbarItem(itemIdentifier: identifier)
            let identity = ToolbarDocumentIdentityView(window: window)
            // NSToolbarItem measures a custom view once, at insertion. The
            // identity follows its own text afterwards, and min/max size is
            // still the only way to tell the item about a later width.
            identity.onPreferredWidthChange = { [weak item, weak window] width in
                item?.minSize = NSSize(width: width, height: 36)
                item?.maxSize = NSSize(width: width, height: 36)
                window?.toolbar?.validateVisibleItems()
            }
            identity.documentState = markdownDocument.presentationState
            identity.leadingAccessory = verticalTabsButton
            item.view = identity
            toolbarDocumentIdentityView = identity
            item.isBordered = false
            item.label = L10n.tr("Document", context: "renderMode")
            item.visibilityPriority = .high
            return item

        case Self.modeItem:
            let control = ToolbarPresentationControl { [weak self] selectedSegment in
                self?.changePresentation(to: selectedSegment)
            }
            control.isHidden = false
            toolbarPresentationControl = control
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = control
            item.isBordered = false
            item.label = L10n.tr("Document / Source")
            item.toolTip = L10n.tr("Switch between rendered Document and Source Focus")
            item.visibilityPriority = .high
            wireToolbarAction(
                item,
                title: L10n.tr("Toggle Document / Source"),
                action: #selector(toolbarToggleSourceFocus(_:))
            )
            return item

        case Self.clusterItem:
            let findButton = ToolbarActionButton(
                symbol: "magnifyingglass", label: L10n.tr("Find", context: "menu"),
                help: L10n.tr("Find in this document"),
                target: self, action: #selector(toolbarShowFind(_:)),
                usesGlassSurface: true
            )
            findButton.styleSheet = activeStyleSheet
            toolbarFindButton = findButton
            let pill = updateStatusPill ?? UpdateStatusPill()
            updateStatusPill = pill
            let overflowButton = ToolbarMenuButton(menu: makeOverflowMenu())
            toolbarOverflowButton = overflowButton
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = ToolbarTrailingCluster(views: [
                activityIndicator,
                findButton,
                progressRing,
                pill,
                overflowButton,
            ])
            item.isBordered = false
            item.label = L10n.tr("Actions")
            item.visibilityPriority = .high
            progressRing.onActivate = { [weak self] in
                self?.toolbarShowTasks(nil)
            }
            progressRing.onVisibilityChange = { [weak self] _ in
                self?.window?.toolbar?.validateVisibleItems()
            }
            activityIndicator.onVisibilityChange = { [weak self] _ in
                self?.window?.toolbar?.validateVisibleItems()
            }
            let menuRep = NSMenuItem(title: L10n.tr("Actions"), action: nil, keyEquivalent: "")
            let repMenu = NSMenu(title: L10n.tr("Actions"))
            repMenu.addItem(menuItem(
                title: L10n.tr("Find", context: "menu"), symbol: "magnifyingglass",
                action: #selector(toolbarShowFind(_:))
            ))
            repMenu.addItem(menuItem(
                title: L10n.tr("Tasks"), symbol: "checkmark.circle",
                action: #selector(toolbarShowTasks(_:))
            ))
            repMenu.addItem(menuItem(
                title: L10n.tr("Check for Updates…"), symbol: "arrow.triangle.2.circlepath",
                action: #selector(toolbarCheckForUpdates(_:))
            ))
            menuRep.submenu = repMenu
            item.menuFormRepresentation = menuRep
            return item

        default:
            return nil
        }
    }

    private func wireToolbarAction(
        _ item: NSToolbarItem,
        title: String,
        action: Selector
    ) {
        item.target = self
        item.action = action
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        item.menuFormRepresentation = menuItem
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        true
    }

    var presentationSegment: Int {
        primaryContainer.textView.sourceFocus != .none
            || (splitContainer.map { $0.textView.sourceFocus != .none } ?? false) ? 1 : 0
    }

    func setPresentationSegment(_ segment: Int) {
        let editor = containerTextView
        for pane in documentPanes {
            if segment == 1 {
                pane.textView.focusEntireSource()
            } else {
                pane.textView.clearSourceFocus()
            }
        }
        refreshSourceFocusToolbar()
        if window?.firstResponder !== editor {
            window?.makeFirstResponder(editor)
        }
    }

    func changePresentation(to selectedSegment: Int) {
        presentationSwipe.changeSegment(to: selectedSegment)
    }

    func refreshSourceFocusToolbar() {
        let isActive = primaryContainer.textView.sourceFocus != .none
            || (splitContainer.map { $0.textView.sourceFocus != .none } ?? false)
        toolbarPresentationControl?.isHidden = false
        toolbarPresentationControl?.setSelectedSegment(isActive ? 1 : 0)
    }

    @objc private func toolbarShowTasks(_ sender: Any?) {
        toggleTaskPanel()
    }

    @objc private func toolbarToggleSourceFocus(_ sender: Any?) {
        changePresentation(to: primaryContainer.textView.sourceFocus == .none ? 1 : 0)
    }

    @objc private func toolbarShowHistory(_ sender: Any?) {
        showHistoryInspector()
    }

    @objc private func toolbarShowWorkspace(_ sender: Any?) {
        perform(.workspace)
    }

    @objc private func toolbarShowFind(_ sender: Any?) {
        if findBar != nil, searchInspector == nil {
            dismissFindBar()
        } else {
            perform(.find)
        }
    }

    @objc private func toolbarCheckForUpdates(_ sender: Any?) {
        perform(.checkForUpdates)
    }

    private func makeOverflowMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.tr("More"))
        menu.delegate = self

        menu.addItem(sectionHeader(L10n.tr("Panels")))
        let tasksItem = menuItem(title: L10n.tr("Tasks"), symbol: "checkmark.circle", action: #selector(toolbarShowTasks(_:)))
        tasksItem.identifier = NSUserInterfaceItemIdentifier("overflow.tasks")
        menu.addItem(tasksItem)
        let historyItem = menuItem(title: L10n.tr("History"), symbol: "clock.arrow.circlepath", action: #selector(toolbarShowHistory(_:)))
        historyItem.identifier = NSUserInterfaceItemIdentifier("overflow.history")
        menu.addItem(historyItem)
        let workspaceItem = menuItem(
            title: Command.workspace.title, symbol: "folder", action: #selector(toolbarShowWorkspace(_:))
        )
        workspaceItem.identifier = NSUserInterfaceItemIdentifier("overflow.workspace")
        menu.addItem(workspaceItem)

        menu.addItem(sectionHeader(L10n.tr("View", context: "menu")))
        addCommands([.sourceMode, .focusMode, .splitView, .pinWindow], to: menu)

        menu.addItem(sectionHeader(L10n.tr("Document", context: "menu")))
        let detailTitle = L10n.tr("Document Detail")
        let zoom = NSMenu(title: detailTitle)
        addCommands([.zoomLevel1, .zoomLevel2, .zoomLevel3, .zoomLevel4, .zoomLevel5], to: zoom)
        zoom.addItem(.separator())
        addCommands([.zoomIn, .zoomOut], to: zoom)
        let zoomItem = NSMenuItem(title: detailTitle, action: nil, keyEquivalent: "")
        zoomItem.image = NSImage(systemSymbolName: "text.magnifyingglass", accessibilityDescription: nil)
        zoomItem.submenu = zoom
        menu.addItem(zoomItem)
        addCommands([.tidyDocument, .readerProfiles], to: menu)

        menu.addItem(sectionHeader(L10n.tr("Share", context: "menuSection")))
        addCommands([.share, .shareAsPDF], to: menu)
        let exportTitle = L10n.tr("Export")
        let export = NSMenu(title: exportTitle)
        addCommands([.exportPDF, .exportHTML, .exportSelectionAsImage], to: export)
        let exportItem = NSMenuItem(title: exportTitle, action: nil, keyEquivalent: "")
        exportItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        exportItem.submenu = export
        menu.addItem(exportItem)
        return menu
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func addCommands(_ commands: [Command], to menu: NSMenu) {
        for command in commands {
            let item = MainMenu.commandItem(command)
            item.target = self
            menu.addItem(item)
        }
    }

    private func menuItem(title: String, symbol: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    func showHistoryInspector() {
        showInInspector(ensureHistoryInspector(), section: .history)
    }

    func ensureHistoryInspector() -> HistoryInspectorView {
        if let historyInspector { return historyInspector }
        let inspector = HistoryInspectorView(styleSheet: activeStyleSheet)
        inspector.delegate = self
        historyInspector = inspector
        return inspector
    }

    func refreshToolbarSelectionState() {
        refreshSourceFocusToolbar()
        refreshToolbarPanelButtons()
    }

    func refreshToolbarPanelButtons() {
        toolbarFindButton?.styleSheet = activeStyleSheet
        toolbarFindButton?.isOn = findBar != nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        MainMenu.refreshKeyEquivalents(in: menu)
        for item in menu.items {
            switch item.identifier?.rawValue {
            case "overflow.tasks": item.state = self.isTaskPanelFloating ? .on : .off
            case "overflow.history":
                item.state = self.isInspectorShowing(.history) ? .on : .off
            case "overflow.workspace":
                item.state = self.workspaceSidebar != nil && self.isInspectorShowing(.context) ? .on : .off
            default: break
            }
        }
        updateCommandStates(in: menu)
    }

    private func updateCommandStates(in menu: NSMenu) {
        for item in menu.items {
            if let command = MainMenu.command(for: item) {
                item.state = commandState(command) ? .on : .off
            }
            if let submenu = item.submenu { updateCommandStates(in: submenu) }
        }
    }

    func commandState(_ command: Command) -> Bool {
        switch command {
        case .loadRemoteImages: return containerTextView.remoteImageLoader != nil
        case .focusMode: return isFocusModeEnabled
        case .splitView: return splitViewContainer != nil
        case .pinWindow: return isWindowPinned
        case .typewriterScrolling: return Preferences.shared.values.typewriterScrolling
        case .statusBar: return Preferences.shared.values.showStatusBar
        case .verticalTabs: return Preferences.shared.values.verticalTabs.isOn
        case .collapseVerticalTabs: return Preferences.shared.values.verticalTabs.isCollapsed
        case .sourceMode:
            return primaryContainer.textView.sourceFocus != .none
                || (splitContainer.map { $0.textView.sourceFocus != .none } ?? false)
        case .zoomLevel1: return containerTextView.zoomLevel == .h1
        case .zoomLevel2: return containerTextView.zoomLevel == .h2
        case .zoomLevel3: return containerTextView.zoomLevel == .headings
        case .zoomLevel4: return containerTextView.zoomLevel == .skeleton
        case .zoomLevel5: return containerTextView.zoomLevel == .everything
        default: return false
        }
    }
}
