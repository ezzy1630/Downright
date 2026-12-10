import AppKit
import MarkdownCore
import MarkdownRender

enum MarkdownLinkDestination: Equatable {
    case anchor(String)
    case web(URL)
    case localFile(URL)
    case automation(URL)
    case relative(String)
    case invalid

    static func classify(_ destination: String) -> Self {
        if destination.hasPrefix("#") {
            return .anchor(String(destination.dropFirst()).removingPercentEncoding ?? String(destination.dropFirst()))
        }
        guard let url = URL(string: destination), let scheme = url.scheme?.lowercased() else {
            return destination.isEmpty ? .invalid : .relative(destination)
        }
        switch scheme {
        case "http", "https", "mailto": return .web(url)
        case "file": return .localFile(url)
        default: return .automation(url)
        }
    }
}

/// Resolve URL syntax before touching the filesystem. URL.path decodes once;
/// fragments identify headings and must never become part of a filename.
struct LocalDocumentLink {
    let url: URL
    let fragment: String?

    init?(_ destination: String, documentURL: URL?) {
        guard let resolved = URL(string: destination, relativeTo: documentURL)?.absoluteURL,
              resolved.isFileURL,
              var components = URLComponents(url: resolved, resolvingAgainstBaseURL: true)
        else { return nil }
        let fragment = components.fragment
        components.fragment = nil
        components.query = nil
        guard let url = components.url else { return nil }
        self.url = url.standardizedFileURL
        self.fragment = fragment.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Text surface

extension DocumentWindowController: MarkdownTextViewDelegate {
    func markdownTextView(_ view: MarkdownTextView, didRequestTextSizeSteps steps: Int) {
        guard steps != 0 else { return }
        adjustTextSize(by: CGFloat(steps))
    }

    func markdownTextViewDidRequestSmartTextZoom(_ view: MarkdownTextView) {
        Preferences.shared.update {
            $0.textSizeAdjustment = $0.textSizeAdjustment == 0 ? 3 : 0
        }
    }

    /// Four things can happen on this surface's wheel: ⌘ sizes the text, ⌥
    /// steps structural detail, ⇧ and two fingers sideways move through jump
    /// history, and two bare fingers sideways switch Document↔Source.  They
    /// are asked in that order and the first to claim wins; anything none of
    /// them has claimed goes straight back, so vertical scrolling — which is
    /// what almost every one of these events is — is untouched.
    func markdownTextView(
        _ view: MarkdownTextView, shouldClaimScrollGesture event: NSEvent
    ) -> Bool {
        documentScrollGestures.handle(event)
    }
    func markdownTextView(
        _ view: MarkdownTextView, didRequestHeadingLevel level: Int?, headingIndex: Int
    ) {
        markdownDocument.ensureParsedCurrent()
        guard markdownDocument.parsed.headings.indices.contains(headingIndex) else { return }
        if let level {
            let edits = Restructure.setHeadingLevel(
                markdownDocument.parsed, headingIndex: headingIndex, level: level
            )
            guard !edits.isEmpty else { return }
            // The heading chip is a rendered control, not an insertion gesture.
            // Preserve both cameras before mutating the shared storage so the
            // async decoration pass cannot make either pane follow the menu.
            applyInPlaceDocumentEdits(
                edits,
                actionName: "Set Heading \(level)",
                anchorOffset: markdownDocument.parsed.headings[headingIndex].range.location
            )
            return
        }
        let edits = Restructure.headingToBodyText(
            markdownDocument.parsed, headingIndex: headingIndex
        )
        guard !edits.isEmpty else { return }
        applyInPlaceDocumentEdits(
            edits,
            actionName: "Body Text",
            anchorOffset: markdownDocument.parsed.headings[headingIndex].range.location
        )
    }
    func markdownTextView(_ view: MarkdownTextView, didActivateImage source: String, at range: NSRange) {
        presentLightbox(source: source, caption: nil)
    }

    func markdownTextViewCanEditFrontMatter(_ view: MarkdownTextView) -> Bool { true }

    func markdownTextView(_ view: MarkdownTextView, didActivateFrontMatterAt range: NSRange) {
        showFrontMatterEditor(focus: nil)
    }

    func markdownTextView(
        _ view: MarkdownTextView, didActivateLink destination: String,
        at range: NSRange, modifiers: NSEvent.ModifierFlags
    ) {
        switch MarkdownLinkDestination.classify(destination) {
        case .anchor(let slug):
            revealLinkedHeading(slug)
            return

        case .web(let url):
            authorizeExternalURL(url) { NSWorkspace.shared.open(url) }
            return

        case .localFile(let url):
            guard let link = LocalDocumentLink(url.absoluteString, documentURL: markdownDocument.url) else { return }
            openLocalLink(link, modifiers: modifiers, authorizing: true)
            return

        case .automation(let url):
            authorizeAutomationURL(url) { NSWorkspace.shared.open(url) }
            return

        case .invalid:
            return

        case .relative(let relative):
            guard let link = LocalDocumentLink(relative, documentURL: markdownDocument.url) else { return }
            if DocumentTypes.isMarkdown(link.url.pathExtension) {
                openLocalLink(link, modifiers: modifiers)
            } else {
                openLocalLink(link, modifiers: modifiers, authorizing: true)
            }
        }
    }

    private func openLocalLink(_ link: LocalDocumentLink, modifiers: NSEvent.ModifierFlags, authorizing: Bool = false) {
        guard FileManager.default.fileExists(atPath: link.url.path) else {
            presentOperationError("Couldn’t open linked file", error: CocoaError(.fileReadNoSuchFile))
            return
        }
        if authorizing {
            authorizeLocalEffect(.launchPathOrEditor, target: link.url) {
                self.openLocalLink(link, modifiers: modifiers)
            }
            return
        }
        if DocumentTypes.isMarkdown(link.url.pathExtension) {
            if modifiers.contains(.command) {
                let controller = (NSApp.delegate as? AppDelegate)?.open(link.url)
                if let fragment = link.fragment { controller?.revealLinkedHeading(fragment) }
            } else {
                _ = openInPlace(link.url, fragment: link.fragment)
            }
        } else if DocumentTypes.executesWhenOpened(link.url) {
            NSWorkspace.shared.activateFileViewerSelecting([link.url])
        } else {
            NSWorkspace.shared.open(link.url)
        }
    }

    func markdownTextView(_ view: MarkdownTextView, didActivatePathToken token: PathToken, at range: NSRange) {
        guard let resolution = pathResolver?.resolve(token), resolution.exists, let url = resolution.url else { return }
        if resolution.isDirectory {
            authorizeLocalEffect(.launchPathOrEditor, target: url) {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
            }
        } else if DocumentTypes.isMarkdown(url.pathExtension) {
            (NSApp.delegate as? AppDelegate)?.open(url)
        } else {
            authorizeLocalEffect(.launchPathOrEditor, target: url) {
                Preferences.shared.values.externalEditor.open(url, line: token.line)
            }
        }
    }

    func markdownTextView(_ view: MarkdownTextView, didToggleCheckboxAtMarkOffset offset: Int) {
        // Writes the file immediately (§7.1, §8.5).
        primaryContainer.textView.preserveViewportOnNextDocumentUpdate()
        splitContainer?.textView.preserveViewportOnNextDocumentUpdate()
        markdownDocument.toggleTask(atMarkOffset: offset)
    }

    func markdownTextView(
        _ view: MarkdownTextView, didActivateHeadingAnchor headingIndex: Int,
        modifiers: NSEvent.ModifierFlags
    ) {
        guard headingIndex < markdownDocument.parsed.headings.count else { return }
        let heading = markdownDocument.parsed.headings[headingIndex]
        if modifiers.contains(.option) {
            // ⌥-click folds the section (§7.1).
            var folds = view.foldedHeadingSlugs
            if folds.contains(heading.slug) { folds.remove(heading.slug) }
            else { folds.insert(heading.slug) }
            setSharedFolds(folds, from: view)
        } else {
            copySectionLink(index: headingIndex)
        }
    }

    func markdownTextView(_ view: MarkdownTextView, didNavigateTo destination: Int) {
        // A footnote jump is a navigation like any other, so Back has to undo
        // it — landing at the bottom of a long document used to be a one-way
        // trip.
        recordJump(to: destination, label: "Footnote")
    }

    func markdownTextView(_ view: MarkdownTextView, pathExistsFor token: PathToken) -> Bool {
        guard Preferences.shared.values.resolvePathTokens else { return true }
        // Decoration is a main-thread operation. A cold cache is neutral until
        // the revision-aware background warm completes and refreshes the view.
        return pathResolver?.cachedResolution(for: token)?.exists ?? true
    }

    func markdownTextViewShouldHandleSelectionChange(_ view: MarkdownTextView) -> Bool {
        !isOpeningDocument
    }

    func markdownTextViewDidChangeSelection(_ view: MarkdownTextView) {
        guard !isOpeningDocument else { return }
        synchronizePanes(from: view)
        let selection = view.sourceSelectedRange
        markdownDocument.state.selectionLocation = selection.location
        markdownDocument.state.selectionLength = selection.length
        updateFocusDimmingViews()
        window?.toolbar?.validateVisibleItems()
        refreshVisualDebuggerIfVisible()
        // Push cursor position to the status bar.
        statusBarView.cursorPosition = view.sourcePosition(at: selection.location)
    }

    func markdownTextViewDidScroll(_ view: MarkdownTextView) {
        synchronizePanes(from: view)
        updateBreadcrumbAndGutter()
        noteVisibleChangeMarks()
        let visible = view.enclosingScrollView?.documentVisibleRect ?? view.visibleRect
        let current = visibleHeadingIndex(at: view.topVisibleOffset).map {
            markdownDocument.parsed.headings[$0]
        }
        if let current,
           let headingRect = view.rect(forOffset: current.range.location),
           headingRect.maxY < visible.minY + 1 {
            breadcrumbView.showCurrentSection()
        } else {
            breadcrumbView.hideCurrentSection()
        }
        updateFocusDimmingViews()
    }

    func markdownTextView(_ view: MarkdownTextView, didChangeSourceFocus focus: SourceFocus) {
        synchronizePanes(from: view)
        mode = view.mode.normalizedForEditing
        markdownDocument.state.mode = .live
        refreshSourceFocusToolbar()
        primaryContainer.needsLayout = true
        splitContainer?.needsLayout = true
    }

    func markdownTextView(_ view: MarkdownTextView, didEdit range: NSRange, delta: Int) {
        // The document owns reparsing; the storage delegate already scheduled
        // it.  Change marks shift here so they keep pointing at the same text.
        markdownDocument.changes.adjust(forEditIn: range, delta: delta)
        markdownDocument.noteSourceEdit(view.lastMutationProvenance)
    }

    // MARK: Context menus (§7.1)

    /// Opens a path token in the user's editor.  Returns false — and touches
    /// nothing — when the token does not resolve to an existing file, matching
    /// `didActivatePathToken` and the documented missing-path contract.
    @discardableResult
    func openPathTokenInEditor(_ token: PathToken) -> Bool {
        guard let resolution = pathResolver?.resolve(token),
              resolution.exists,
              let url = resolution.url else { return false }
        authorizeLocalEffect(.launchPathOrEditor, target: url) {
            Preferences.shared.values.externalEditor.open(url, line: token.line)
        }
        return true
    }

    /// Reveals a path token's file in Finder; same missing-path rule as
    /// `openPathTokenInEditor`.
    @discardableResult
    func revealPathTokenInFinder(_ token: PathToken) -> Bool {
        guard let resolution = pathResolver?.resolve(token),
              resolution.exists,
              let url = resolution.url else { return false }
        authorizeLocalEffect(.launchPathOrEditor, target: url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        return true
    }

    func markdownTextView(_ view: MarkdownTextView, wantsContextMenuFor target: ContextTarget) -> NSMenu? {
        let menu = NSMenu()
        addEditingItems(to: menu, view: view, target: target)
        switch target.kind {
        case .heading(let index):
            menu.addItem(editMarkdownItem(
                view: view,
                range: markdownDocument.parsed.headings[index].range
            ))
            menu.addItem(.separator())
            add(.copySection, to: menu)
            menu.addItem(richTextSectionItem(index: index))
            add(.copySectionLink, to: menu)
            menu.addItem(.separator())
            add(.promoteHeading, to: menu)
            add(.demoteHeading, to: menu)
            menu.addItem(.separator())
            add(.foldSection, to: menu)
            add(.foldAll, to: menu)
            add(.moveBlockUp, to: menu)
            add(.moveBlockDown, to: menu)

        case .codeBlock(let range):
            menu.addItem(editMarkdownItem(view: view, range: range))
            menu.addItem(.separator())
            menu.addItem(actionItem(L10n.tr("Copy Code")) { [weak self] in
                self?.copy(range: range, flavour: .plain)
            })
            menu.addItem(actionItem(L10n.tr("Save as File…")) { [weak self] in
                self?.saveCodeBlock(range: range)
            })
            menu.addItem(actionItem(L10n.tr("Open in Editor")) { [weak self] in
                self?.openCodeBlockInEditor(range: range)
            })

        case .pathToken(let token):
            menu.addItem(editMarkdownItem(view: view, range: target.sourceRange))
            menu.addItem(.separator())
            // Missing paths stay inert on every surface, including this one:
            // no editor launch and no Finder reveal may run for a target that
            // does not exist (§ Workspace and path resolution).
            menu.addItem(actionItem(L10n.tr("Open in Editor")) { [weak self] in
                _ = self?.openPathTokenInEditor(token)
            })
            menu.addItem(actionItem(L10n.tr("Reveal in Finder")) { [weak self] in
                _ = self?.revealPathTokenInFinder(token)
            })
            menu.addItem(actionItem(L10n.tr("Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(token.rawPath, forType: .string)
            })

        case .image(let source):
            menu.addItem(editMarkdownItem(view: view, range: target.sourceRange))
            menu.addItem(.separator())
            menu.addItem(actionItem(L10n.tr("Open in Lightbox")) { [weak self] in
                self?.presentLightbox(source: source, caption: nil)
            })
            menu.addItem(actionItem(L10n.tr("Save a Copy…")) { [weak self] in self?.saveImageCopy(source: source) })
            menu.addItem(actionItem(L10n.tr("Reveal in Finder")) { [weak self] in
                guard let self, let base = self.markdownDocument.url?.deletingLastPathComponent() else { return }
                let url = base.appendingPathComponent(source).standardizedFileURL
                self.authorizeLocalEffect(.launchPathOrEditor, target: url) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            })

        case .link(let destination):
            menu.addItem(editMarkdownItem(view: view, range: target.sourceRange))
            menu.addItem(.separator())
            menu.addItem(actionItem(L10n.tr("Open Link")) { [weak self] in
                guard let self else { return }
                self.markdownTextView(view, didActivateLink: destination, at: target.sourceRange, modifiers: [])
            })
            menu.addItem(actionItem(L10n.tr("Copy Target")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(destination, forType: .string)
            })

        case .table(let range):
            menu.addItem(editMarkdownItem(view: view, range: range))
            menu.addItem(actionItem(L10n.tr("Edit Table…")) { [weak self] in
                self?.presentTableEditor(at: range.location)
            })
            menu.addItem(.separator())
            menu.addItem(actionItem(L10n.tr("Insert Row")) { [weak self] in
                self?.tableInsertRow(range, at: target.hitOffset)
            })
            menu.addItem(actionItem(L10n.tr("Delete Row")) { [weak self] in
                self?.tableDeleteRow(range, at: target.hitOffset)
            })
            menu.addItem(.separator())
            for alignment in [TableAlignment.left, .center, .right] {
                let title: String
                switch alignment {
                case .left: title = L10n.tr("Align Column Left")
                case .center: title = L10n.tr("Align Column Center")
                case .right: title = L10n.tr("Align Column Right")
                case .none: title = L10n.tr("Align Column")
                }
                menu.addItem(actionItem(title) { [weak self] in
                    self?.tableSetAlignment(range, alignment, at: target.hitOffset)
                })
            }
            menu.addItem(actionItem(L10n.tr("Realign Source")) { [weak self] in
                guard let self else { return }
                self.markdownDocument.ensureParsedCurrent()
                self.markdownDocument.apply(
                    Restructure.realignTable(self.markdownDocument.parsed, tableRange: range),
                    actionName: "Realign Table"
                )
            })

        case .selection:
            menu.addItem(editMarkdownItem(view: view, range: target.sourceRange))
            menu.addItem(.separator())
            add(.copyAsMarkdown, to: menu)
            add(.copyAsRichText, to: menu)
            add(.copyAsPlainText, to: menu)
            menu.addItem(.separator())
            menu.addItem(actionItem(L10n.tr("Add Comment…")) { [weak self] in
                self?.presentAddReview(kind: .comment)
            })
            menu.addItem(actionItem(L10n.tr("Suggest Replacement…")) { [weak self] in
                self?.presentAddReview(kind: .suggestion)
            })
            add(.speakDocument, to: menu)
            menu.addItem(.separator())
            add(.convertToBulletList, to: menu)
            add(.convertToNumberedList, to: menu)
            add(.convertToTaskList, to: menu)
            add(.convertToBlockquote, to: menu)

        case .plain:
            let blockRange = markdownDocument.parsed.root.block(at: target.sourceRange.location)?.range
                ?? target.sourceRange
            menu.addItem(editMarkdownItem(view: view, range: blockRange))
            menu.addItem(.separator())
            add(.tidyDocument, to: menu)
        }
        if markdownDocument.url != nil {
            menu.addItem(.separator())
            addFileCopyItems(to: menu)
            switch target.kind {
            case .pathToken, .image:
                add(.revealInFinder, to: menu, title: L10n.tr("Reveal Document in Finder"))
            default:
                add(.revealInFinder, to: menu)
            }
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Cut, Copy and Paste, above whatever the clicked thing adds of its own.
    /// This menu replaces the text view's, so anything left out here is missing
    /// from the right-click menu altogether.
    private func addEditingItems(to menu: NSMenu, view: MarkdownTextView, target: ContextTarget) {
        var items: [NSMenuItem] = []
        let selection = view.sourceSelectedRange
        let clickedSelection: Bool
        if case .selection = target.kind {
            clickedSelection = true
        } else {
            clickedSelection = selection.length > 0
                && (target.hitOffset.map { selection.contains(offset: $0) } ?? false)
        }

        func standard(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            // The text view validates these, so they dim when they can't act.
            item.target = view
            return item
        }

        if clickedSelection {
            if view.isEditable { items.append(standard(L10n.tr("Cut"), #selector(NSText.cut(_:)))) }
            items.append(standard(L10n.tr("Copy"), #selector(NSText.copy(_:))))
            if view.isEditable { items.append(standard(L10n.tr("Paste"), #selector(NSText.paste(_:)))) }
        } else if view.isEditable, let offset = target.hitOffset {
            switch target.kind {
            case .table, .image:
                // Drawn objects have no insertion point to paste at.
                break
            default:
                items.append(actionItem(
                    L10n.tr("Paste"),
                    isEnabled: { [weak view] in view?.canPasteFromGeneralPasteboard ?? false },
                    handler: { [weak view] in
                        guard let view else { return }
                        view.window?.makeFirstResponder(view)
                        view.setSourceSelectedRanges([NSRange(location: offset, length: 0)])
                        view.paste(nil)
                    }
                ))
            }
        }
        guard !items.isEmpty else { return }
        items.forEach(menu.addItem)
        menu.addItem(.separator())
    }

    func addFileCopyItems(to menu: NSMenu) {
        add(.copyPath, to: menu)
        menu.addItem(actionItem(L10n.tr("Copy File Name")) { [weak self] in
            _ = self?.copyDocumentLocation(\.lastPathComponent, status: L10n.tr("Copied file name"))
        })
    }

    private func add(_ command: Command, to menu: NSMenu, title: String? = nil) {
        let item = MainMenu.commandItem(command)
        if let title { item.title = title }
        item.target = self
        menu.addItem(item)
    }

    private func editMarkdownItem(view: MarkdownTextView, range: NSRange) -> NSMenuItem {
        actionItem(L10n.tr("Edit Markdown")) { [weak view] in
            view?.focusSource(in: range)
            view?.window?.makeFirstResponder(view)
        }
    }

    private func richTextSectionItem(index: Int) -> NSMenuItem {
        actionItem(L10n.tr("Copy Section as Rich Text")) { [weak self] in
            guard let self, index < self.markdownDocument.parsed.headings.count else { return }
            self.copy(range: self.markdownDocument.parsed.headings[index].sectionRange, flavour: .richText)
        }
    }

    private func actionItem(
        _ title: String,
        isEnabled: @escaping () -> Bool = { true },
        handler: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(BlockActionTarget.run(_:)), keyEquivalent: "")
        let target = BlockActionTarget(isEnabled: isEnabled, handler: handler)
        item.target = target
        item.representedObject = target  // keeps the target alive with the item
        return item
    }
}

/// Menu items hold their target weakly, so a closure-backed item needs
/// something to own the closure for as long as the menu exists.
final class BlockActionTarget: NSObject, NSMenuItemValidation {
    private let isEnabled: () -> Bool
    private let handler: () -> Void
    init(isEnabled: @escaping () -> Bool = { true }, handler: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.handler = handler
    }
    @objc func run(_ sender: Any?) { handler() }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { isEnabled() }
}

// MARK: - Panels

extension DocumentWindowController: TaskPanelDelegate {
    func taskPanel(_ panel: TaskPanelView, didToggleTaskAt markOffset: Int) {
        markdownDocument.ensureParsedCurrent()
        primaryContainer.textView.preserveViewportOnNextDocumentUpdate()
        splitContainer?.textView.preserveViewportOnNextDocumentUpdate()
        markdownDocument.toggleTask(atMarkOffset: markOffset)
        refitFloatingSurfaceAfterContentChange()
    }

    func taskPanel(_ panel: TaskPanelView, didSelectTaskAt contentOffset: Int) {
        jump(to: contentOffset, label: "Task")
    }

    func taskPanel(_ panel: TaskPanelView, didRequestNewTask text: String, headingIndex: Int?) {
        markdownDocument.ensureParsedCurrent()
        let edits = Restructure.insertTask(markdownDocument.parsed, text: text, headingIndex: headingIndex)
        commitTaskEdits(edits, actionName: "Add Task")
    }

    func taskPanel(_ panel: TaskPanelView, didMoveTask taskIndex: Int, before targetIndex: Int?) {
        markdownDocument.ensureParsedCurrent()
        let edits = Restructure.moveTask(markdownDocument.parsed, taskIndex: taskIndex, before: targetIndex)
        commitTaskEdits(edits, actionName: "Move Task")
    }

    /// Task edits behave like checkbox toggles (§7.1): a standalone edit
    /// writes through immediately, the viewport does not jump, and the parse —
    /// which repopulates the panel — lands in the same turn.  An already-dirty
    /// buffer keeps its normal save policy, so a task edit never persists
    /// other unsaved (possibly discarded) text along with it.
    private func commitTaskEdits(_ edits: [TextEdit], actionName: String) {
        guard !edits.isEmpty else { return }
        let shouldSaveImmediately = markdownDocument.url != nil && !markdownDocument.isDirty
        primaryContainer.textView.preserveViewportOnNextDocumentUpdate()
        splitContainer?.textView.preserveViewportOnNextDocumentUpdate()
        markdownDocument.apply(edits, actionName: actionName)
        markdownDocument.reparseNow()
        if shouldSaveImmediately { _ = markdownDocument.saveIfNeeded() }
        refitFloatingSurfaceAfterContentChange()
    }
}

extension DocumentWindowController: DensityGutterDelegate {
    func densityGutter(_ gutter: DensityGutterView, didRequestScrollToFraction fraction: CGFloat) {
        let offset = Int(fraction * CGFloat(markdownDocument.parsed.length))
        containerTextView.scroll(
            toOffset: offset,
            position: .top,
            animated: !gutter.isScrubbing
        )
        updateBreadcrumbAndGutter()
    }

    func densityGutter(
        _ gutter: DensityGutterView, previewAtFraction fraction: CGFloat
    ) -> (title: String, snippet: String, context: String)? {
        let offset = Int(fraction * CGFloat(markdownDocument.parsed.length))
        guard let index = markdownDocument.parsed.headings.lastIndex(where: { $0.range.location <= offset }) else {
            return (L10n.tr("Document start"), "", densityGutterView.metricsSummary)
        }
        let heading = markdownDocument.parsed.headings[index]
        let sectionPosition = L10n.tr("Section %lld of %lld", index + 1, markdownDocument.parsed.headings.count)
        let context = heading.wordCount > 0
            ? L10n.tr("%@ · %lld words", sectionPosition, heading.wordCount)
            : sectionPosition
        if containerTextView.mode == .source || containerTextView.sourceFocus == .document {
            let snippetLength = min(160, max(0, markdownDocument.parsed.length - offset))
            return (
                heading.title,
                markdownDocument.parsed.substring(NSRange(location: offset, length: snippetLength)),
                context
            )
        }
        return (
            heading.title,
            StructuralZoom.sectionPreview(markdownDocument.parsed, headingIndex: index) ?? L10n.tr("Section overview"),
            context
        )
    }
}

extension DocumentWindowController: BreadcrumbDelegate {
    func breadcrumb(_ view: BreadcrumbView, didSelectHeadingAt index: Int) {
        guard index < markdownDocument.parsed.headings.count else { return }
        jump(to: markdownDocument.parsed.headings[index].range.location, label: markdownDocument.parsed.headings[index].title)
    }

}

extension DocumentWindowController: FindBarDelegate {
    func findBar(_ bar: FindBarView, didChange query: FindQuery) { scheduleFindQuery(query, from: bar) }

    func findBar(_ bar: FindBarView, didRequestAdvance forward: Bool) {
        guard visibleFindBar === bar else { return }
        advanceFind(forward: forward)
    }

    func findBar(_ bar: FindBarView, didRequestReplace replacement: String, all: Bool) {
        guard visibleFindBar === bar else { return }
        flushFindQueryIfNeeded(bar.currentQuery)
        if all {
            switch FindEngine.replaceAllOutcome(in: markdownDocument.text, query: currentFindQuery, template: replacement) {
            case .timedOut:
                // Apply nothing: the partial result is not exhaustive. The
                // refresh surfaces the timed-out status and the pill keeps
                // it, instead of reporting a misleading "Replaced 0".
                runFind(bar.currentQuery, scrollToMatch: false)
                replaceResults(L10n.tr("Search timed out"))
            case .edits(let edits):
                markdownDocument.apply(edits, actionName: "Replace All")
                runFind(bar.currentQuery, scrollToMatch: false)
                replaceResults(L10n.tr("Replaced %lld", edits.count))
            }
        } else if let edit = findSession.replacementEdit(
            in: markdownDocument.text, template: replacement,
            caret: containerTextView.sourceSelectedRange.location
        ) {
            markdownDocument.apply([edit], actionName: "Replace")
            runFind(bar.currentQuery)
            replaceResults(L10n.tr("Replaced 1"))
        } else {
            // Nothing to replace (empty bar). Surface that rather than silently
            // doing nothing when the pill is in replace mode.
            replaceResults(L10n.tr("Nothing to replace"))
        }
    }

    func findBarDidRequestClose(_ bar: FindBarView) {
        guard visibleFindBar === bar else { return }
        dismissFindBar()
    }

    /// A button or Return must act on the text the reader can see, even when
    /// it lands inside the find-as-you-type debounce window.
    private func flushFindQueryIfNeeded(_ query: FindQuery) {
        guard query != currentFindQuery else { return }
        runFind(query, scrollToMatch: false)
    }

    /// A short-lived row confirmation after a replace, so the reader sees the
    /// result instead of a stale "N of M" count.
    private func replaceResults(_ message: String) {
        findBar?.statusText = message
    }
}

extension DocumentWindowController: ConflictBarDelegate {
    func conflictBarDidRequestReview(_ bar: ConflictBarView) {
        guard let conflict = pendingConflict, let url = markdownDocument.url else { return }
        let controller = CompareWindowController(
            leftText: markdownDocument.text, leftTitle: L10n.tr("Yours"),
            rightText: conflict.incomingText, rightTitle: L10n.tr("On disk"),
            documentURL: url
        )
        controller.showWindow(nil)
        retainTimeline(controller)
    }

    func conflictBarDidRequestKeepMine(_ bar: ConflictBarView) {
        if case .success = markdownDocument.resolveConflictKeepingMine() {
            dismissConflictBar()
        }
    }

    func conflictBarDidRequestTakeTheirs(_ bar: ConflictBarView) {
        guard let conflict = pendingConflict, markdownDocument.resolveConflictTakingTheirs(conflict) else { return }
        dismissConflictBar()
    }

    func conflictBarDidRequestSaveCopy(_ bar: ConflictBarView) { saveAs() }

    func conflictBarDidRequestRecreateFile(_ bar: ConflictBarView) {
        guard let url = markdownDocument.url else { return }
        // A failure reports itself through the save recovery sheet, so the bar
        // stays up with both ways out still on it.
        if case .success = markdownDocument.recreateMissingFile(authorizedBy: SaveError.fileMissing(url)) {
            dismissConflictBar()
        }
    }

    func conflictBarDidRequestDismiss(_ bar: ConflictBarView) { dismissConflictBar() }
}

extension DocumentWindowController: ChangeSummaryBarDelegate {
    func changeSummaryBar(_ bar: ChangeSummaryBarView, didRequestJump forward: Bool) {
        perform(forward ? .nextChange : .previousChange)
    }

    func changeSummaryBar(_ bar: ChangeSummaryBarView, didSelectChange id: UUID) {
        guard let mark = markdownDocument.changes.decoratedMarks.first(where: { $0.id == id }) else { return }
        jump(to: mark.range.location, label: "Change")
    }

    func changeSummaryBar(_ bar: ChangeSummaryBarView, isHovered: Bool) {
        if isHovered { changeSummaryDismissWorkItem?.cancel() } else { scheduleChangeSummaryDismissal() }
    }

    func changeSummaryBarDidRequestMarkReviewed(_ bar: ChangeSummaryBarView) {
        markdownDocument.changes.clear()
        dismissChangeSummary()
    }

    func changeSummaryBarDidRequestDismiss(_ bar: ChangeSummaryBarView) { dismissChangeSummary() }
}

extension DocumentWindowController: TidySheetDelegate {
    func tidySheet(_ sheet: TidySheetView, didApply edits: [TextEdit]) {
        guard tidySheetWindow?.contentView === sheet else { return }
        markdownDocument.ensureParsedCurrent()
        guard sheet.sourceRevision == markdownDocument.revision else {
            let parsed = markdownDocument.parsed
            sheet.updatePreview(document: parsed, revision: markdownDocument.revision, edits: TidyDocument.plan(parsed))
            return
        }
        markdownDocument.apply(edits, actionName: "Tidy Document")
        closeTidySheet()
    }

    func tidySheetDidCancel(_ sheet: TidySheetView) {
        guard tidySheetWindow?.contentView === sheet else { return }
        closeTidySheet()
    }

    private func closeTidySheet() {
        guard let sheetWindow = tidySheetWindow else { return }
        sheetWindow.sheetParent?.endSheet(sheetWindow)
        tidySheetWindow = nil
    }
}

extension DocumentWindowController: SearchResultsDelegate {
    func searchResults(_ view: SearchResultsPanelView, didSelect hit: SearchHit) {
        if hit.url.path == markdownDocument.url?.path {
            jump(to: hit.range.location, label: "Search hit")
        } else if let controller = (NSApp.delegate as? AppDelegate)?.open(hit.url) {
            controller.jump(to: hit.range.location, label: "Search hit")
        }
    }
}

extension DocumentWindowController: HistoryInspectorViewDelegate {
    func historyInspectorDidRequestFullHistory(_ inspector: HistoryInspectorView) {
        perform(.versionTimeline)
    }

    func historyInspector(
        _ inspector: HistoryInspectorView,
        didRequestRestore record: SnapshotStore.VersionRecord
    ) {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Restore this version?")
        alert.informativeText = L10n.tr("The current text will be replaced with the selected version. This is an ordinary edit, so ⌘Z undoes it.")
        alert.addButton(withTitle: L10n.tr("Restore"))
        alert.addButton(withTitle: L10n.tr("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        markdownDocument.restore(version: record)
        inspector.versions = markdownDocument.versions()
    }
}
