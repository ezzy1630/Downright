import AppKit
import drdownright
import MarkdownCore
import MarkdownRender
import ObjectiveC
import UniformTypeIdentifiers

private var siblingSearchSessionKey: UInt8 = 0

/// Accessors, copy/export, and the sheets the command switch reaches for.
extension DocumentWindowController {

    // MARK: - Accessors

    var containerTextView: MarkdownTextView {
        guard let split = splitContainer?.textView,
              window?.firstResponder === split else { return primaryContainer.textView }
        return split
    }
    var currentStyleSheet: StyleSheet { activeStyleSheet }

    func caretOffset() -> Int {
        let selection = containerTextView.sourceSelectedRange
        return selection.length > 0 ? selection.location : max(0, selection.location)
    }

    func selectionRange() -> NSRange {
        // The empty-selection path below reads block ranges from the parse,
        // which lags storage while a reparse is in flight.  Acting on those
        // ranges against live text wraps or converts the wrong span — or
        // traps when a stale range runs past the new text — so converge the
        // parse first, the way the restructuring handlers already do.
        markdownDocument.ensureParsedCurrent()
        let selection = containerTextView.sourceSelectedRange
        guard selection.length == 0 else { return selection }
        // With no selection, commands act on the caret's block, which is what
        // makes ⌘B and the convert commands usable without selecting first.
        guard let block = markdownDocument.parsed.root.block(at: selection.location) else { return selection }
        return block.contentRange
    }

    func currentHeadingIndex() -> Int? {
        let offset = caretOffset()
        return markdownDocument.parsed.headings.lastIndex { $0.range.location <= offset }
    }

    // MARK: - Copy flavours (§9.5)

    enum CopyFlavour { case markdown, richText, plain }

    func copy(flavour: CopyFlavour) {
        // Copy-all takes its length from the parse and the plain flavour
        // renders from it; a parse still in flight would truncate the copy
        // at the old length (or read past the new text's end).  Converge
        // first, as `selectionRange()` does for wrap/convert commands.
        markdownDocument.ensureParsedCurrent()
        let range = containerTextView.sourceSelectedRange
        let effective = range.length > 0 ? range : NSRange(location: 0, length: markdownDocument.parsed.length)
        copy(range: effective, flavour: flavour)
    }

    func copy(range: NSRange, flavour: CopyFlavour, to pasteboard: NSPasteboard = .general) {
        let source = markdownDocument.text as NSString
        guard range.location >= 0, range.location <= source.length,
              range.length >= 0, range.length <= source.length - range.location else { return }

        let item = NSPasteboardItem()
        let text: String
        switch flavour {
        case .markdown:
            text = source.substring(with: range)
        case .richText:
            let attributed = containerTextView.exportableAttributedString(range: range)
            if let rtf = attributed.rtf(from: NSRange(location: 0, length: attributed.length), documentAttributes: [:]) {
                item.setData(rtf, forType: .rtf)
            }
            text = attributed.string
        case .plain:
            text = PlainTextRenderer.render(markdownDocument.parsed, range: range)
        }
        guard item.setString(text, forType: .string) else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    func copyCurrentSection(to pasteboard: NSPasteboard = .general) {
        markdownDocument.ensureParsedCurrent()
        guard let index = currentHeadingIndex() else { return }
        copy(range: markdownDocument.parsed.headings[index].sectionRange, flavour: .markdown, to: pasteboard)
    }

    /// Copies a link to a section.  `index` names the heading the user pointed
    /// at; without one the caret's section is the sensible default.
    ///
    /// Clicking the gutter's heading marker used to fall through to the caret's
    /// section, so it silently copied a link to a different heading than the one
    /// under the pointer — and, replacing the clipboard with no feedback, said
    /// nothing about it either way.
    func copySectionLink(index: Int? = nil) {
        guard let index = index ?? currentHeadingIndex(),
              markdownDocument.parsed.headings.indices.contains(index),
              let url = markdownDocument.url else { return }
        let heading = markdownDocument.parsed.headings[index]
        let link = "[\(heading.title)](\(url.lastPathComponent)#\(heading.slug))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        announceTransientStatus("Copied link to “\(heading.title)”")
    }

    /// A quiet, non-blocking confirmation for actions whose only other evidence
    /// is a changed clipboard.
    func announceTransientStatus(_ message: String) {
        guard let element = window else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    func copyDocumentLocation(_ component: KeyPath<URL, String>, status: String) -> Bool {
        guard let url = markdownDocument.url else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(url[keyPath: component], forType: .string) else { return false }
        announceTransientStatus(status)
        return true
    }

    func copyDocumentLink(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let url = markdownDocument.url else { return false }
        markdownDocument.ensureParsedCurrent()
        let line = markdownDocument.parsed.line(at: caretOffset())
        guard let file = LocalLinkFile.open(url.path, requiresMarkdown: true),
              let link = DocumentLink.url(path: file.url.path, line: line > 1 ? line : nil) else {
            announceTransientStatus(L10n.tr("Couldn’t copy document link"))
            return false
        }
        pasteboard.clearContents()
        guard pasteboard.setString(link.absoluteString, forType: .string) else { return false }
        announceTransientStatus(L10n.tr("Copied link to document"))
        return true
    }

    // MARK: - Saving

    @discardableResult
    func saveDocument() -> Bool {
        do {
            try markdownDocument.save()
            return true
        } catch {
            return false
        }
    }

    func presentSaveError(_ error: Error) {
        switch error {
        case SaveError.fileMissing, SaveError.fileUnreadable:
            presentSaveRecovery(error)
        default:
            presentOperationError(L10n.tr("Couldn’t save %@", markdownDocument.displayName), error: error)
        }
    }

    private func presentSaveRecovery(_ error: Error) {
        guard saveRecoveryAlert == nil else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("The original file can’t be saved safely")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr("Save a Copy…"))
        alert.addButton(withTitle: L10n.tr("Recreate File"))
        alert.addButton(withTitle: L10n.tr("Discard Changes"))
        alert.addButton(withTitle: L10n.tr("Cancel"))
        alert.buttons[0].toolTip = L10n.tr("Write your Markdown to a different path")
        alert.buttons[1].toolTip = L10n.tr("Explicitly create or replace the original path")
        alert.buttons[1].isEnabled = (error as? SaveError)?.recreationIntent != nil
        alert.buttons[2].toolTip = L10n.tr("Stop trying to save these local edits")
        alert.buttons[3].toolTip = L10n.tr("Keep editing without writing anything")
        saveRecoveryAlert = alert

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.saveRecoveryAlert = nil
            switch response {
            case .alertFirstButtonReturn:
                self.saveAs()
            case .alertSecondButtonReturn:
                _ = self.markdownDocument.recreateMissingFile(authorizedBy: error)
            case .alertThirdButtonReturn:
                self.markdownDocument.discardUnsavedChanges()
            default:
                break
            }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    func presentOperationError(_ title: String, error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr("OK"))
        if let window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    func saveAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = DocumentTypes.contentTypes
        panel.nameFieldStringValue = markdownDocument.url?.lastPathComponent ?? "Untitled.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // A "copy" must be byte-faithful to the source, not normalised to
            // .default: a CRLF / UTF-16 / BOM / no-final-newline document saved
            // as a copy should stay exactly that (§3.1).
            try DocumentIO.write(markdownDocument.text, to: url, fidelity: markdownDocument.fidelity)
        } catch {
            presentOperationError(L10n.tr("Couldn’t save a copy"), error: error)
            return
        }
        (NSApp.delegate as? AppDelegate)?.open(url, mode: mode)
    }

    // MARK: - Export (§9.5)

    func exporter(forPrint: Bool) -> HTMLExporter {
        // Export captures the current buffer even while its async parse is pending.
        markdownDocument.ensureParsedCurrent()
        return HTMLExporter(
            document: markdownDocument.parsed,
            theme: currentStyleSheet.theme,
            title: markdownDocument.displayName,
            baseDirectory: markdownDocument.url?.deletingLastPathComponent(),
            imageProvider: NativeFragmentImageProvider(styleSheet: currentStyleSheet),
            preserveSoftLineBreaks: Preferences.shared.values.preserveSoftLineBreaks,
            forPrint: forPrint
        )
    }

    func exportHTML() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = markdownDocument.displayName + ".html"
        panel.message = L10n.tr("Export a self-contained HTML file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginActivity()
        defer { endActivity() }
        do {
            try Data(exporter(forPrint: false).html().utf8).write(to: url)
        } catch {
            presentOperationError(L10n.tr("Couldn’t export HTML"), error: error)
        }
    }

    func exportPDF() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = markdownDocument.displayName + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginActivity()
        defer { endActivity() }
        guard PrintRenderer.writePDF(html: exporter(forPrint: true).html(), to: url) else {
            let error = NSError(
                domain: "Downright.Export", code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.tr("The PDF renderer could not write the selected file.")]
            )
            presentOperationError(L10n.tr("Couldn’t export PDF"), error: error)
            return
        }
    }

    func printDocument() {
        // A stylesheet designed for paper, not a screenshot of the screen
        // theme (§9.5).
        beginActivity()
        defer { endActivity() }
        PrintRenderer.print(html: exporter(forPrint: true).html(), jobTitle: markdownDocument.displayName)
    }

    func exportSelectionAsImage() {
        let range = containerTextView.sourceSelectedRange
        guard range.length > 0, let image = containerTextView.imageForSelection(range) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = markdownDocument.displayName + " selection.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        do {
            try png.write(to: url)
        } catch {
            presentOperationError(L10n.tr("Couldn’t export the selection"), error: error)
        }
    }

    // MARK: - Sheets and panels

    func presentTidySheet(_ edits: [TextEdit]) {
        guard let window, tidySheetWindow == nil else { return }
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        sheetWindow.title = L10n.tr("Tidy Document")
        sheetWindow.minSize = NSSize(width: 560, height: 400)

        let sheet = TidySheetView(
            document: markdownDocument.parsed,
            revision: markdownDocument.revision,
            edits: edits,
            styleSheet: currentStyleSheet
        )
        sheet.delegate = self
        sheetWindow.contentView = sheet
        tidySheetWindow = sheetWindow
        window.beginSheet(sheetWindow)
    }

    /// The shared multi-file session running sibling searches.  Stored by
    /// associated object (the +Workspace pattern) so the window controller's
    /// stored properties stay untouched; internal rather than private so
    /// tests can reach its search seam.
    var siblingSearchSession: MultiFileSearchSession {
        if let session = objc_getAssociatedObject(self, &siblingSearchSessionKey) as? MultiFileSearchSession {
            return session
        }
        let session = MultiFileSearchSession()
        objc_setAssociatedObject(self, &siblingSearchSessionKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return session
    }

    func showSiblingSearch() {
        guard scanner != nil else { return }
        showFindInspector(replace: false)
        // The header names the surface that opened (§7.2): with results
        // installed this is no longer a bare "Search" — it is the sibling
        // search, and the results panel drops its own title row accordingly.
        inspectorHost?.setTitle(Command.findInSiblings.panelTitle, for: .search)
        if searchResults == nil {
            let panel = SearchResultsPanelView()
            panel.delegate = self
            panel.styleSheet = currentStyleSheet
            searchResults = panel
        }
        // Ordinary Find replaces the SearchInspector but deliberately retains
        // the shared session. Reattach the retained results view whenever this
        // surface opens so background work never updates a detached panel.
        searchInspector?.setResults(searchResults)

        // The field is the authority for what the reader can see. A previous
        // find session may still retain its query after its UI closes; using
        // that hidden value here produced results for text absent from the
        // newly opened sibling-search field.
        let query = findBar?.currentQuery ?? FindQuery()
        runFind(query, scrollToMatch: false)
    }

    /// Immediately retires results for the old visible query. The filesystem
    /// pass itself stays behind the find-as-you-type debounce, but an older
    /// background pass must become stale on the keystroke, not sixty
    /// milliseconds later when the new pass starts.
    func stageSiblingSearch(for query: FindQuery) {
        guard siblingSearchActive else { return }
        // Thin adapter the shared session deliberately does not own: the
        // panel must retire the old query's results on the keystroke, before
        // the debounced pass starts.  Cancelling the session retires the
        // in-flight pass exactly as the old token/generation pair did.
        siblingSearchSession.cancel()
        searchResults?.query = query.text
        searchResults?.searchedFileCount = scanner?.siblings.count ?? 0
        searchResults?.isPartial = false
        searchResults?.hits = []
        searchResults?.isSearching = !query.isEmpty && FindEngine.isValid(query)
    }

    /// Runs the on-demand sibling scan for the query currently visible in the
    /// field. Each pass owns a generation so a slow result can never replace a
    /// newer one.
    func refreshSiblingSearch(for query: FindQuery) {
        guard siblingSearchActive,
              inspectorHost?.selectedSection == .search,
              let scanner
        else { return }
        stageSiblingSearch(for: query)
        guard !query.isEmpty, FindEngine.isValid(query) else { return }

        let urls = scanner.siblings.map(\.url)
        let scannerID = ObjectIdentifier(scanner)
        // A selection range belongs to the open document. Applying it to
        // every sibling would search arbitrary offsets in unrelated files.
        let crossFileQuery = query.withoutScope

        // The shared session owns generation and cancellation (the stage
        // above already cancelled the superseded pass, so its token stops it
        // at the next file boundary).  This adapter keeps only the publish
        // guards the session cannot know: the panel is still the sibling
        // surface, the scanner is still the one the pass started against,
        // and both find authorities still hold this pass's query.
        let session = siblingSearchSession
        session.onUpdate = { [weak self] outcome in
            guard let self,
                  self.siblingSearchActive,
                  self.scanner.map(ObjectIdentifier.init) == scannerID,
                  self.currentFindQuery.withoutScope == crossFileQuery,
                  self.findBar?.currentQuery.withoutScope == crossFileQuery
            else { return }
            self.searchResults?.isPartial = outcome.isPartial
            self.searchResults?.hits = outcome.hits
            self.searchResults?.isSearching = false
        }
        session.start(
            query: crossFileQuery,
            sources: urls.map(MultiFileSearch.siblingSource),
            limits: .sibling,
            context: .blockOrLine
        )
    }

    func cancelSiblingSearch() {
        siblingSearchSession.cancel()
        searchResults?.isSearching = false
    }

    /// A scanner replacement changes the directory scope. Retire work tied to
    /// the old instance and rerun the visible query against the new file list.
    func siblingSearchScannerDidChange() {
        guard scanner != nil else {
            siblingSearchSession.cancel()
            searchResults?.searchedFileCount = 0
            searchResults?.hits = []
            searchResults?.isSearching = false
            return
        }
        guard siblingSearchActive else { return }
        // A document hop clears the local FindSession while retaining the
        // visible field. Run the normal Find path so both authorities adopt
        // the field's query before the sibling result is allowed to publish.
        runFind(findBar?.currentQuery ?? FindQuery(), scrollToMatch: false)
    }
}

// MARK: - Plain-text rendering (§9.5 "copy with all markup stripped")

enum PlainTextRenderer {
    static func render(_ document: ParsedDocument, range: NSRange) -> String {
        var out = ""
        document.root.walk { block in
            guard NSIntersectionRange(block.range, range).length > 0 else { return }
            switch block.content {
            case .heading, .paragraph:
                let text = document.substring(NSIntersectionRange(block.contentRange, range))
                out += stripInlineMarkers(text) + "\n\n"
            case .codeBlock(_, _, let contentRange):
                out += document.substring(NSIntersectionRange(contentRange, range)) + "\n\n"
            case .listItem(let ordinal, let checkbox):
                let bullet = ordinal.map { "\($0). " } ?? "• "
                let box = checkbox.map { $0.isChecked ? "[x] " : "[ ] " } ?? ""
                out += bullet + box
            default:
                break
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips emphasis, code, and link syntax without a second parse — the
    /// clipboard does not need a perfect AST, it needs the words.
    private static func stripInlineMarkers(_ text: String) -> String {
        var out = text
        for marker in ["***", "**", "___", "__", "~~", "*", "_", "`"] {
            out = out.replacingOccurrences(of: marker, with: "")
        }
        // [label](target) -> label
        out = out.replacingOccurrences(
            of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1",
            options: .regularExpression
        )
        // [[target|label]] -> label, [[target]] -> target
        out = out.replacingOccurrences(
            of: #"\[\[([^\]|]*)\|([^\]]*)\]\]"#, with: "$2",
            options: .regularExpression
        )
        out = out.replacingOccurrences(
            of: #"\[\[([^\]]*)\]\]"#, with: "$1",
            options: .regularExpression
        )
        return out
    }
}

// MARK: - Print and PDF

/// Print and PDF go through an `NSAttributedString` built from the exported
/// HTML.  That keeps one stylesheet — the print one — describing paper output,
/// rather than a second layout pass that would drift from the export (§9.5).
enum PrintRenderer {
    private static func attributedString(from html: String) -> NSAttributedString? {
        guard let data = html.data(using: .utf8) else { return nil }
        return try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.html,
                      .characterEncoding: String.Encoding.utf8.rawValue],
            documentAttributes: nil
        )
    }

    static func print(html: String, jobTitle: String) {
        guard let attributed = attributedString(from: html) else { return }
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 648))
        textView.textStorage?.setAttributedString(attributed)

        let info = NSPrintInfo.shared
        info.topMargin = 56; info.bottomMargin = 56
        info.leftMargin = 56; info.rightMargin = 56
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic

        let operation = NSPrintOperation(view: textView, printInfo: info)
        operation.jobTitle = jobTitle
        operation.showsPrintPanel = true
        operation.run()
    }

    @discardableResult
    static func writePDF(html: String, to url: URL) -> Bool {
        guard let attributed = attributedString(from: html) else { return false }
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 648))
        textView.textStorage?.setAttributedString(attributed)

        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        info.topMargin = 56; info.bottomMargin = 56
        info.leftMargin = 56; info.rightMargin = 56

        let operation = NSPrintOperation(view: textView, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        return operation.run()
    }
}

/// Bridges the app's export path to the renderers so exported HTML carries the
/// same math and diagrams the app draws — no WebView, no KaTeX (§3.3).
struct NativeFragmentImageProvider: FragmentImageProvider {
    var styleSheet: StyleSheet

    func image(forMath latex: String, display: Bool, pointSize: CGFloat, color: NSColor) -> NSImage? {
        MathRenderer.image(latex: latex, display: display, pointSize: pointSize, color: color)
    }

    func image(forMermaid source: String, theme: Theme) -> NSImage? {
        MermaidRendererBridge.image(source: source, styleSheet: styleSheet)
    }
}
