import AppKit
import MarkdownCore
import MarkdownRender

private final class PresentationSnapshotLayer: CALayer {}

/// Small actions the context menus and delegates reach for.
extension DocumentWindowController {

    /// Follows a link in this window or focuses the window already editing the
    /// destination. Callers apply any follow-up selection to the returned window.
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
        // The prompt can dispatch another open while it is up. A Discard
        // decision has already reset the origin if this hop reuses a tab.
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
                    anchor: ScrollAnchoring.anchor(for: offset, in: markdownDocument.parsed)
                ))
            }
            if reachedTarget { onDocumentOpen?() }
            return self
        } catch {
            // The hop died mid-flight (the target vanished between the click
            // and the read).  The document is closed and watcherless now; put
            // the file the reader was actually looking at back instead of
            // leaving a dead surface that no longer tracks external writes.
            if let previousURL {
                do {
                    try open(previousURL, mode: mode)
                    resetWorkspaceState(for: previousURL)
                    return nil
                } catch {
                    // The previous file is gone too; fall through to the beep.
                }
            }
            NSSound.beep()
            return nil
        }
    }

    private func linkedHeadingOffset(_ fragment: String) -> Int? {
        markdownDocument.ensureParsedCurrent()
        guard let heading = markdownDocument.parsed.headings.first(where: { $0.slug == fragment }) else {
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
        let length = max(1, markdownDocument.parsed.length)
        let top = CGFloat(containerTextView.topVisibleOffset) / CGFloat(length)
        let activeContainer = documentPanes.first { $0.textView === containerTextView } ?? primaryContainer!
        let visibleHeight = activeContainer.scrollView.contentView.bounds.height
        let documentHeight = max(1, activeContainer.scrollView.documentView?.bounds.height ?? 1)
        let span = min(1, visibleHeight / documentHeight)
        densityGutterView.visibleRange = top...min(1, top + span)
        densityGutterView.readProgress = max(densityGutterView.readProgress, min(1, top + span))
        // Only update outline entries / panel indices when the current heading
        // actually changes, to avoid creating a new array on every scroll frame.
        let previousCurrent = densityGutterView.outlineEntries.firstIndex(where: \.isCurrent)
        if previousCurrent != current {
            densityGutterView.outlineEntries = densityGutterView.outlineEntries.enumerated().map { index, entry in
                var updated = entry
                updated.isCurrent = index == current
                return updated
            }
        }
    }

    // MARK: - Activity cue (§12)

    func beginActivity() {
        activityIndicator.begin()
    }

    func endActivity() {
        activityIndicator.end()
    }

    // MARK: - Images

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
            // Decoding — and for a remote image, downloading — must never
            // block the main thread: a slow or hanging server would freeze
            // the whole app inside the click handler. Read off-main, then
            // present on the main actor against the window that is current
            // when the image actually arrives.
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

    // MARK: - Code blocks

    private func codeBlockContents(for range: NSRange) -> String {
        let source = markdownDocument.text as NSString
        guard source.length > 0 else { return "" }
        if let block = markdownDocument.parsed.root.block(at: range.location),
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

    /// Fenced code has no file of its own, so "open in editor" writes it to a
    /// temp file first — the point is to get it into the user's editor, not to
    /// pretend it came from somewhere.
    func openCodeBlockInEditor(range: NSRange) {
        let code = codeBlockContents(for: range)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Downright", isDirectory: true)

        var name = "snippet.txt"
        if let block = markdownDocument.parsed.root.block(at: range.location),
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

    // MARK: - Tables (§6.3)

    func tableInsertRow(_ tableRange: NSRange, at hitOffset: Int? = nil) {
        markdownDocument.ensureParsedCurrent()
        let row = rowIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.insertRow(markdownDocument.parsed, tableRange: tableRange, afterRow: row),
            actionName: "Insert Row"
        )
    }

    func tableDeleteRow(_ tableRange: NSRange, at hitOffset: Int? = nil) {
        markdownDocument.ensureParsedCurrent()
        let row = rowIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.deleteRow(markdownDocument.parsed, tableRange: tableRange, row: row),
            actionName: "Delete Row"
        )
    }

    func tableSetAlignment(_ tableRange: NSRange, _ alignment: TableAlignment, at hitOffset: Int? = nil) {
        markdownDocument.ensureParsedCurrent()
        let column = columnIndex(in: tableRange, at: hitOffset)
        markdownDocument.apply(
            Restructure.setColumnAlignment(
                markdownDocument.parsed, tableRange: tableRange, column: column, alignment: alignment
            ),
            actionName: "Set Column Alignment"
        )
    }

    private func rowIndex(in tableRange: NSRange, at hitOffset: Int? = nil) -> Int {
        guard let block = markdownDocument.parsed.root.block(at: tableRange.location),
              case .table(let data) = block.content
        else { return 0 }
        let offset = hitOffset ?? caretOffset()
        return data.rows.firstIndex { $0.range.touches(offset: offset) } ?? 0
    }

    private func columnIndex(in tableRange: NSRange, at hitOffset: Int? = nil) -> Int {
        guard let block = markdownDocument.parsed.root.block(at: tableRange.location),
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

/// File extension for a fence language, used when handing a snippet to an
/// external editor so its own syntax highlighting kicks in.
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

// MARK: - Toolbar
//
// The toolbar has three stable zones: document identity at the leading edge,
// Document/Source at the optical centre, and a compact trailing cluster —
// activity, the panels a reader reaches for, task progress, overflow — that
// never nudges the centre rail.
//
// Find is in that cluster rather than inside `···` on purpose.
// The overflow was the only interactive control on the trailing edge, which
// put a frequent document action one unlabelled glyph and one menu away in a
// window with room for another button.  `···` keeps what a reader reaches for
// occasionally; Find stays visible because it is used constantly.
//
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
            // Held weakly because History and Context fly out of it: a morph
            // needs the seat of the control the reader actually clicked, and
            // for everything behind `···` that control is this button.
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
            // The ring is a permanent control — it shows an empty track rather
            // than hiding on a document with no tasks — so the cluster must
            // not be the first item the toolbar drops, and each view's own
            // tooltip is richer than a static one here.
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
            // When the window narrows enough to drop the cluster, the
            // toolbar's overflow chevron shows this in its place; the submenu
            // keeps the panels one reach away.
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
        // Every toolbar control is always reachable: the mode switch, and the
        // cluster's panels, ring, pill, and menu.  The pill decides for
        // itself what a click opens, based on the update coordinator's state.
        true
    }

    /// The presentation the document is actually in: `0` Document, `1` Source.
    /// Read from the text surface rather than the rail, which a swipe in
    /// flight has scrubbed somewhere between the two.
    var presentationSegment: Int {
        primaryContainer.textView.sourceFocus != .none
            || (splitContainer.map { $0.textView.sourceFocus != .none } ?? false) ? 1 : 0
    }

    /// Switch presentation.  Shared by the rail and the two-finger swipe, so
    /// both land on exactly one transition and one cost — the swipe adds no
    /// rendering of its own precisely because this is not cheap.
    /// How many lines the open document has.  The swipe asks, because whether
    /// it can afford to drag the next presentation in under the fingers is a
    /// question about this document's length.
    var documentLineCount: Int {
        markdownDocument.parsed.lineStarts.count
    }

    /// Switch presentation with no transition of its own.
    ///
    /// The live drag takes this rather than `changePresentation(to:)`: it is
    /// already drawing the transition itself, it drives the rail itself, and it
    /// performs the switch *behind* a still of the outgoing page — so a second
    /// animation would flicker and a rail refresh would snap the indicator out
    /// from under the fingers.  It also has to be able to put the mode back
    /// when a drag is abandoned, which an animated switch cannot do quietly.
    func setPresentationSegment(_ segment: Int) {
        let showSource = segment == 1
        let started = DispatchTime.now().uptimeNanoseconds
        for pane in documentPanes {
            if showSource {
                pane.textView.focusEntireSource()
            } else {
                pane.textView.clearSourceFocus()
            }
        }
        recordPresentationSwitchCost(since: started)
    }

    /// Feed what the switch actually cost back into the swipe's budget, so the
    /// estimate is calibrated on this machine and this document rather than on
    /// the one the constant was measured on.
    private func recordPresentationSwitchCost(since started: UInt64) {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        PresentationSwitchBudget.record(cost: elapsed, lines: documentLineCount)
    }

    func changePresentation(to selectedSegment: Int) {
        let showSource = selectedSegment == 1
        let started = DispatchTime.now().uptimeNanoseconds
        for pane in documentPanes {
            let outgoing = activeStyleSheet.reduceMotion ? nil : snapshot(of: pane)
            if showSource {
                pane.textView.focusEntireSource()
            } else {
                pane.textView.clearSourceFocus()
            }
            animatePresentationChange(in: pane, outgoing: outgoing, showSource: showSource)
        }
        recordPresentationSwitchCost(since: started)
        refreshSourceFocusToolbar()
        // The mode control should change presentation, then return the user to
        // the editor. Leaving first responder on the toolbar makes an editable
        // Document mode feel inert until a second click.
        window?.makeFirstResponder(primaryContainer.textView)
    }

    private func snapshot(of view: NSView) -> CALayer? {
        autoreleasepool {
            view.wantsLayer = true
            guard let parent = view.layer else { return nil }
            for case let previous as PresentationSnapshotLayer in parent.sublayers ?? [] {
                previous.removeAllAnimations()
                previous.contents = nil
                previous.removeFromSuperlayer()
            }
            guard !view.bounds.isEmpty,
                  let image = PresentationStill.capture(of: view, scale: 0.5)
            else { return nil }
            // A layer-backed NSView can allocate a second Retina bitmap when
            // AppKit redisplays it. This still owns only the captured image.
            let snapshot = PresentationSnapshotLayer()
            snapshot.frame = view.bounds
            snapshot.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            snapshot.masksToBounds = true
            snapshot.contents = image
            snapshot.contentsGravity = .resize
            snapshot.contentsScale = 0.5
            parent.addSublayer(snapshot)
            return snapshot
        }
    }

    /// Keep the viewport fixed while the two presentations pass each other.
    /// The direction communicates the state change; the short overlap hides
    /// TextKit's synchronous fragment rebuild without turning it into a flash.
    private func animatePresentationChange(
        in pane: MarkdownContainerView,
        outgoing: CALayer?,
        showSource: Bool
    ) {
        guard !activeStyleSheet.reduceMotion, let outgoing,
              let incomingLayer = pane.textView.layer
        else {
            outgoing?.contents = nil
            outgoing?.removeFromSuperlayer()
            return
        }
        let direction: CGFloat = showSource ? 1 : -1
        pane.textView.wantsLayer = true
        let incomingTransform = CABasicAnimation(keyPath: "transform")
        incomingTransform.fromValue = CATransform3DMakeTranslation(12 * direction, 0, 0)
        incomingTransform.toValue = CATransform3DIdentity
        let incomingOpacity = CABasicAnimation(keyPath: "opacity")
        incomingOpacity.fromValue = 0
        incomingOpacity.toValue = 1
        let incoming = CAAnimationGroup()
        incoming.animations = [incomingTransform, incomingOpacity]
        incoming.duration = Motion.liquidSettle
        incoming.timingFunction = Motion.timing(.decelerate)
        incomingLayer.opacity = 1
        incomingLayer.transform = CATransform3DIdentity
        incomingLayer.add(incoming, forKey: "presentation-in")

        let outgoingTransform = CABasicAnimation(keyPath: "transform")
        outgoingTransform.fromValue = CATransform3DIdentity
        outgoingTransform.toValue = CATransform3DMakeTranslation(-9 * direction, 0, 0)
        let outgoingOpacity = CABasicAnimation(keyPath: "opacity")
        outgoingOpacity.fromValue = 1
        outgoingOpacity.toValue = 0
        let leaving = CAAnimationGroup()
        leaving.animations = [outgoingTransform, outgoingOpacity]
        leaving.duration = Motion.deliberate
        leaving.timingFunction = Motion.timing(.structural)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak outgoing] in
            outgoing?.contents = nil
            outgoing?.removeFromSuperlayer()
        }
        outgoing.opacity = 0
        outgoing.add(leaving, forKey: "presentation-out")
        CATransaction.commit()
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
        // The section header has always said Share; until now everything under
        // it wrote a file the reader then had to go and find.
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

    /// Keeps the promoted panel buttons lit in step with the panels they open,
    /// the same way the task ring lights when its own panel is showing — a
    /// control that opens a panel and then says nothing about it is how a
    /// toolbar stops being trustworthy.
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
