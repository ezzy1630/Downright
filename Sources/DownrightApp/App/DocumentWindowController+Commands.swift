import AppKit
import MarkdownCore
import MarkdownRender

extension DocumentWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let command = MainMenu.command(for: menuItem) {
            menuItem.state = commandState(command) ? .on : .off
        }
        return MainMenu.validate(menuItem, in: commandContext)
    }
}

extension DocumentWindowController: CommandResponder {
    @objc func performDownrightCommand(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let command = MainMenu.command(for: item) else { return }
        perform(command)
    }

    var commandContext: CommandContext {
        CommandContext(
            hasDocument: true,
            documentHasFile: markdownDocument.url != nil,
            hasSelection: containerTextView.sourceSelectedRange.length > 0,
            canCheckForUpdates: UpdateCoordinator.shared.canCheckForUpdates,
            hasUnsavedChanges: markdownDocument.isDirty,
            hasFindQuery: !(visibleFindBar?.currentQuery ?? currentFindQuery).isEmpty,
            canGoBack: jumpHistory.canGoBack,
            canGoForward: jumpHistory.canGoForward,
            isSpeaking: isSpeakingDocument,
            caretIsInTable: caretIsInTable,
            hasChangeMarks: !markdownDocument.changes.decoratedMarks.isEmpty,
            hasQuickLookTarget: hasQuickLookTarget,
            canCollapseTabs: canCollapseVerticalTabs,
            hasOpenComments: markdownDocument.url.map {
                reviewStore.hasOpenReviews(for: $0, localOnly: reviewPanelLocalOnly)
            } ?? false
        )
    }

    /// Wires the text view's `keyDown` into the binding store.  The scope mirrors the surface's real state: an
    @MainActor
    func wireKeyEventHandler(_ textView: MarkdownTextView) {
        textView.keyEventHandler = { [weak self, weak textView] event in
            guard let self, let textView else { return false }
            return self.dispatchKeyEvent(event, in: textView)
        }
    }

    private func dispatchKeyEvent(_ event: NSEvent, in textView: MarkdownTextView) -> Bool {
        let scope: CommandScope
        if textView.sourceFocus != .none {
            scope = .source
        } else if !textView.isEditable {
            scope = .read
        } else {
            scope = .live
        }
        guard let command = KeybindingStore.shared.command(for: event, scope: scope) else { return false }

        if scope != .read,
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           KeyBinding.key(for: event) != "tab" {
            return false
        }

        switch command {
        case .scrollDown:
            textView.scrollLineDown(nil)
            return true
        case .scrollUp:
            textView.scrollLineUp(nil)
            return true
        case .pageDown:
            textView.scrollPageDown(nil)
            return true
        case .pageUp:
            textView.scrollPageUp(nil)
            return true
        default:
            return perform(command)
        }
    }

    @discardableResult
    func perform(_ command: Command) -> Bool {
        switch command {

        case .sourceMode:
            if containerTextView.sourceFocus == .none {
                containerTextView.focusEntireSource()
            } else {
                containerTextView.clearSourceFocus()
            }
        case .splitView:
            toggleSplitView()
        case .pinWindow:
            togglePin()
        case .focusMode:
            toggleFocusMode()
        case .typewriterScrolling:
            Preferences.shared.update { $0.typewriterScrolling.toggle() }
        case .statusBar:
            Preferences.shared.update { $0.showStatusBar.toggle() }
        case .verticalTabs:
            Preferences.shared.update { $0.verticalTabs.isOn.toggle() }
        case .collapseVerticalTabs:
            guard canCollapseVerticalTabs else { return false }
            Preferences.shared.update { $0.verticalTabs.isCollapsed.toggle() }

        case .taskPanel: toggleTaskPanel()
        case .versionTimeline: showVersionTimeline()
        case .frontMatterEditor: showFrontMatterEditor()
        case .tableEditor: presentTableEditor()
        case .assetDoctor: toggleAssetDoctorPanel()
        case .commandPalette: showCommandPalette()
        case .documentLens: toggleDocumentLensPanel()
        case .readerProfiles: showReaderProfiles()
        case .loadRemoteImages:
            let loader: RemoteImageLoading? = containerTextView.remoteImageLoader == nil ? RemoteImageLoader() : nil
            for pane in documentPanes { pane.textView.remoteImageLoader = loader }
        case .documentHealth: toggleDocumentHealthPanel()
        case .renderTargets: toggleRenderTargetsPanel()
        case .visualDebugger: toggleVisualDebuggerPanel()
        case .reviewPanel: showReviewPanel()
        case .workspace: toggleWorkspaceSidebar()
        case .localAI: showLocalAIPanel()

        case .nextHeading: jumpHeading(forward: true)
        case .previousHeading: jumpHeading(forward: false)
        case .nextChange: jumpChange(forward: true)
        case .previousChange: jumpChange(forward: false)
        case .reviewChanges: reviewChanges()
        case .markChangesReviewed: markChangesReviewed()
        case .followLinkAtCaret: return textView.activateLinkAtCaret()
        case .nextLink: return textView.moveToLink(forward: true)
        case .previousLink: return textView.moveToLink(forward: false)
        case .documentStart: jump(to: 0, label: "Top")
        case .documentEnd: jump(to: markdownDocument.currentParse().length, label: "End")
        case .goBack: goBack()
        case .goForward: goForward()
        case .goToLine: goToLine()
        case .scrollDown: textView.scrollLineDown(nil)
        case .scrollUp: textView.scrollLineUp(nil)
        case .pageDown: textView.scrollPageDown(nil)
        case .pageUp: textView.scrollPageUp(nil)

        case .zoomLevel1: setZoom(.h1)
        case .zoomLevel2: setZoom(.h2)
        case .zoomLevel3: setZoom(.headings)
        case .zoomLevel4: setZoom(.skeleton)
        case .zoomLevel5: setZoom(.everything)
        case .zoomIn: setZoom(ZoomLevel(rawValue: min(5, textView.zoomLevel.rawValue + 1)) ?? .everything)
        case .zoomOut: setZoom(ZoomLevel(rawValue: max(1, textView.zoomLevel.rawValue - 1)) ?? .h1)

        case .find: showFindBar(replace: false)
        case .findReplace: showFindBar(replace: true)
        case .findNext: advanceFind(forward: true)
        case .findPrevious: advanceFind(forward: false)
        case .findInSiblings: showSiblingSearch()
        case .useSelectionForFind: useSelectionForFind()

        case .promoteHeading: restructureHeading(promote: true)
        case .demoteHeading: restructureHeading(promote: false)
        case .headingLevel1: setHeadingLevel(1)
        case .headingLevel2: setHeadingLevel(2)
        case .headingLevel3: setHeadingLevel(3)
        case .headingLevel4: setHeadingLevel(4)
        case .headingLevel5: setHeadingLevel(5)
        case .headingLevel6: setHeadingLevel(6)
        case .headingToBody: convertHeadingToBody()
        case .moveBlockUp: moveBlock(.up)
        case .moveBlockDown: moveBlock(.down)
        case .foldSection: foldCurrentSection(fold: true)
        case .unfoldSection: foldCurrentSection(fold: false)
        case .foldAll: setAllFolds(folded: true)
        case .unfoldAll: setAllFolds(folded: false)
        case .convertToParagraph: convertSelection(to: .paragraph)
        case .convertToBulletList: convertSelection(to: .bulletList)
        case .convertToNumberedList: convertSelection(to: .numberedList)
        case .convertToTaskList: convertSelection(to: .taskList)
        case .convertToBlockquote: convertSelection(to: .blockquote)
        case .sortListAlphabetically: sortList(order: .alphabetical)
        case .sortListByState: sortList(order: .uncheckedFirst)
        case .insertTableOfContents: insertTableOfContents()
        case .tidyDocument: showTidySheet()

        case .toggleBold: wrapSelection(with: "**", name: "Bold")
        case .toggleItalic: wrapSelection(with: "_", name: "Italic")
        case .toggleStrikethrough: wrapSelection(with: "~~", name: "Strikethrough")
        case .toggleInlineCode: wrapSelection(with: "`", name: "Inline Code")
        case .insertLink: insertLink()
        case .indentList: return indentSelection(outdent: false)
        case .outdentList: return indentSelection(outdent: true)
        case .toggleTaskAtCaret: toggleTaskAtCaret()

        case .save: _ = saveDocument()
        case .saveAs: saveAs()
        case .close: window?.performClose(nil)
        case .copyPath: return copyDocumentLocation(\.path, status: L10n.tr("Copied file path"))
        case .copyDocumentLink: return copyDocumentLink()
        case .revealInFinder:
            guard let url = markdownDocument.url else { return true }
            authorizeLocalEffect(.launchPathOrEditor, target: url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .quickLook: return quickLookAtSelection()
        case .openInEditor:
            guard let url = markdownDocument.url else { return true }
            authorizeLocalEffect(.launchPathOrEditor, target: url) {
                Preferences.shared.values.externalEditor.open(url, line: nil)
            }

        case .copyAsMarkdown: copy(flavour: .markdown)
        case .copyAsRichText: copy(flavour: .richText)
        case .copyAsPlainText: copy(flavour: .plain)
        case .copySection: copyCurrentSection()
        case .copySectionLink: copySectionLink()
        case .copyComments: return copyComments()
        case .printDocument: printDocument()
        case .exportHTML: exportHTML()
        case .exportPDF: exportPDF()
        case .exportSelectionAsImage: exportSelectionAsImage()
        case .share: shareDocument()
        case .shareAsPDF: shareDocumentAsPDF()
        case .increaseTextSize: adjustTextSize(by: 1)
        case .decreaseTextSize: adjustTextSize(by: -1)
        case .resetTextSize: Preferences.shared.update { $0.textSizeAdjustment = 0 }
        case .speakDocument: speakSelectionOrDocument()
        case .stopSpeaking: stopSpeaking()

        case .newDocument, .open, .preferences, .showKeybindings, .reloadTheme,
             .compareFiles, .checkForUpdates, .toggleLightDark, .whatsNew:
            return (NSApp.delegate as? AppDelegate)?.handleApplicationCommand(command) ?? false
        }
        return true
    }

    private var textView: MarkdownTextView { containerTextView }

    private func setZoom(_ level: ZoomLevel) {
        setSharedZoom(level)
    }

    private func jumpHeading(forward: Bool) {
        let offset = textView.topVisibleOffset
        let headings = markdownDocument.currentParse().headings
        let target = forward
            ? headings.first { $0.range.location > offset + 1 }
            : headings.last { $0.range.location < offset - 1 }
        guard let target else { return }
        jump(to: target.range.location, label: target.title)
    }

    private func jumpChange(forward: Bool) {
        if let panel = passagePanel, panel.preview != nil {
            panel.move(forward ? 1 : -1)
            return
        }
        let offset = textView.topVisibleOffset
        let mark = forward
            ? markdownDocument.changes.next(after: offset)
            : markdownDocument.changes.previous(before: offset)
        guard let mark else { return }
        jump(to: mark.range.location, label: "Change")
    }

    private func showVersionTimeline() {
        guard markdownDocument.url != nil else { return }
        let controller = VersionTimelineWindowController(document: markdownDocument, styleSheet: currentStyleSheet)
        controller.showWindow(nil)
        retainTimeline(controller)
    }

    private func restructureHeading(promote: Bool) {
        guard let index = currentHeadingIndex() else { return }
        let edits = promote
            ? Restructure.promoteHeading(markdownDocument.currentParse(), headingIndex: index)
            : Restructure.demoteHeading(markdownDocument.currentParse(), headingIndex: index)
        guard !edits.isEmpty else { return }
        applyInPlaceDocumentEdits(
            edits, actionName: promote ? "Promote Heading" : "Demote Heading"
        )
    }

    private func setHeadingLevel(_ level: Int) {
        guard let index = currentHeadingIndex() else { return }
        let edits = Restructure.setHeadingLevel(markdownDocument.currentParse(), headingIndex: index, level: level)
        guard !edits.isEmpty else { return }
        applyInPlaceDocumentEdits(
            edits,
            actionName: "Set Heading \(level)",
            anchorOffset: markdownDocument.currentParse().headings[index].range.location
        )
    }

    private func convertHeadingToBody() {
        guard let index = currentHeadingIndex() else { return }
        let edits = Restructure.headingToBodyText(markdownDocument.currentParse(), headingIndex: index)
        guard !edits.isEmpty else { return }
        applyInPlaceDocumentEdits(edits, actionName: "Body Text")
    }

    func applyInPlaceDocumentEdits(
        _ edits: [TextEdit], actionName: String, anchorOffset: Int? = nil
    ) {
        guard !edits.isEmpty else { return }
        let viewportRepairs = documentPanes.map { pane in
            anchorOffset.map { pane.textView.makeViewportRepair(at: $0) }
                ?? pane.textView.makeViewportRepair()
        }
        documentPanes.forEach { $0.textView.preserveViewportOnNextDocumentUpdate() }
        markdownDocument.apply(edits, actionName: actionName)
        viewportRepairs.forEach { $0() }
    }

    private func moveBlock(_ direction: MoveDirection) {
        let offset = caretOffset()
        let edits = Restructure.moveBlock(markdownDocument.currentParse(), containing: offset, direction)
        markdownDocument.apply(edits, actionName: direction == .up ? "Move Block Up" : "Move Block Down")
    }

    private func convertSelection(to conversion: ListConversion) {
        let edits = Restructure.convert(markdownDocument.currentParse(), range: selectionRange(), to: conversion)
        markdownDocument.apply(edits, actionName: "Convert to \(conversion.title)")
    }

    private func sortList(order: ListSortOrder) {
        let edits = Restructure.sortList(markdownDocument.currentParse(), containing: caretOffset(), order: order)
        markdownDocument.apply(edits, actionName: "Sort List")
    }

    private func insertTableOfContents() {
        let toc = Restructure.tableOfContents(markdownDocument.currentParse(), maxLevel: 3)
        guard !toc.isEmpty else { return }
        let insertion = markdownDocument.currentParse().frontMatter.map { $0.range.upperBound } ?? 0
        markdownDocument.apply(
            [TextEdit(range: NSRange(location: insertion, length: 0), replacement: toc, summary: "Table of contents")],
            actionName: "Insert Table of Contents"
        )
    }

    private func foldCurrentSection(fold: Bool) {
        guard let index = currentHeadingIndex() else { return }
        let slug = markdownDocument.currentParse().headings[index].slug
        var folds = textView.foldedHeadingSlugs
        if fold { folds.insert(slug) } else { folds.remove(slug) }
        setSharedFolds(folds, from: textView)
    }

    private func setAllFolds(folded: Bool) {
        setSharedFolds(folded ? Set(markdownDocument.currentParse().headings.map(\.slug)) : [], from: textView)
    }

    private func showTidySheet() {
        let edits = TidyDocument.plan(markdownDocument.currentParse())
        guard !edits.isEmpty else {
            let alert = NSAlert()
            alert.messageText = L10n.tr("Nothing to tidy")
            alert.informativeText = L10n.tr("This document already follows every rule Tidy checks.")
            alert.runModal()
            return
        }
        presentTidySheet(edits)
    }

    private func wrapSelection(with marker: String, name: String) {
        let range = selectionRange()
        let text = markdownDocument.text as NSString
        let selected = range.length > 0 ? text.substring(with: range) : ""
        let replacement: String
        if !selected.isEmpty,
           selected.hasPrefix(marker),
           selected.hasSuffix(marker),
           selected.count > marker.count * 2 {
            replacement = String(selected.dropFirst(marker.count).dropLast(marker.count))
        } else if selected.isEmpty {
            replacement = "\(marker)\(marker)"
        } else {
            replacement = marker + selected + marker
        }
        applyInPlaceDocumentEdits(
            [TextEdit(range: range, replacement: replacement, summary: name)],
            actionName: name
        )
        if selected.isEmpty {
            textView.setSourceSelectedRanges([
                NSRange(location: range.location + marker.utf16.count, length: 0)
            ])
        }
    }

    private func insertLink() {
        let range = containerTextView.sourceSelectedRange
        let selected = range.length > 0
            ? (markdownDocument.text as NSString).substring(with: range)
            : ""
        let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
        let destination = clipboard.hasPrefix("http") ? clipboard : ""
        let replacement = "[\(selected)](\(destination))"
        applyInPlaceDocumentEdits(
            [TextEdit(range: range, replacement: replacement, summary: "Insert Link")],
            actionName: "Insert Link"
        )
        let end = range.location + replacement.utf16.count
        let caret: Int
        if selected.isEmpty {
            caret = range.location + 1              // inside the empty [ ]
        } else if destination.isEmpty {
            caret = end - 1                         // inside the empty ( )
        } else {
            caret = end                             // both filled: carry on typing
        }
        textView.setSourceSelectedRanges([NSRange(location: caret, length: 0)])
    }

    @discardableResult
    private func indentSelection(outdent: Bool) -> Bool {
        let line = (markdownDocument.text as NSString).lineRange(for: selectionRange())
        let edits = ListEditing.indent(markdownDocument.currentParse(), lineRange: line, outdent: outdent)
        guard !edits.isEmpty else { return false }
        markdownDocument.apply(
            edits,
            actionName: outdent ? "Outdent" : "Indent",
            tidyRules: [.orderedListNumbers]
        )
        return true
    }

    private func toggleTaskAtCaret() {
        let offset = caretOffset()
        guard let task = markdownDocument.currentParse().tasks.first(where: {
            $0.contentRange.touches(offset: offset) || $0.markRange.touches(offset: offset)
        }) else { return }
        markdownDocument.toggleTask(atMarkOffset: task.markRange.location)
    }

    private func goToLine() {
        let totalLines = markdownDocument.currentParse().lineStarts.count
        let alert = NSAlert()
        alert.messageText = L10n.tr("Go to Line")
        alert.informativeText = L10n.tr("Enter a line number (1–%lld):", totalLines)
        alert.alertStyle = .informational
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        input.placeholderString = L10n.tr("Line number")
        input.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        alert.accessoryView = input
        alert.addButton(withTitle: L10n.tr("Go"))
        alert.addButton(withTitle: L10n.tr("Cancel"))
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let lineNumber = Int(input.stringValue.trimmingCharacters(in: .whitespaces)),
              lineNumber > 0 else { return }
        jumpToLine(lineNumber)
    }

    func jumpToLine(_ lineNumber: Int, animated: Bool = true) {
        let starts = markdownDocument.currentParse().lineStarts
        let line = min(max(1, lineNumber), starts.count)
        jump(to: starts[line - 1], label: "Line \(line)", animated: animated)
    }

    private func useSelectionForFind() {
        let range = containerTextView.sourceSelectedRange
        guard range.length > 0 else { return }
        var query = FindQuery()
        query.text = (markdownDocument.text as NSString).substring(with: range)
        showFindBar(replace: false, queryAfterFocus: query)
    }

    func adjustTextSize(by delta: CGFloat) {
        Preferences.shared.update {
            $0.textSizeAdjustment = max(-4, min(10, $0.textSizeAdjustment + delta))
        }
    }
}
