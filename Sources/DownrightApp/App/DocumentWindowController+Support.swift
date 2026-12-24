import AppKit
import drdownright
import MarkdownCore
import MarkdownRender
import ObjectiveC
import UniformTypeIdentifiers

private var siblingSearchSessionKey: UInt8 = 0

extension DocumentWindowController {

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
        markdownDocument.ensureParsedCurrent()
        let selection = containerTextView.sourceSelectedRange
        guard selection.length == 0 else { return selection }
        guard let block = markdownDocument.currentParse().root.block(at: selection.location) else { return selection }
        return block.contentRange
    }

    func currentHeadingIndex() -> Int? {
        let offset = caretOffset()
        return markdownDocument.currentParse().headings.lastIndex { $0.range.location <= offset }
    }

    enum CopyFlavour { case markdown, richText, plain }

    func copy(flavour: CopyFlavour) {
        markdownDocument.ensureParsedCurrent()
        let range = containerTextView.sourceSelectedRange
        let effective = range.length > 0 ? range : NSRange(location: 0, length: markdownDocument.currentParse().length)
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
            text = PlainTextRenderer.render(markdownDocument.currentParse(), range: range)
        }
        guard item.setString(text, forType: .string) else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    func copyCurrentSection(to pasteboard: NSPasteboard = .general) {
        guard let index = currentHeadingIndex() else { return }
        copy(range: markdownDocument.currentParse().headings[index].sectionRange, flavour: .markdown, to: pasteboard)
    }

    func copySectionLink(index: Int? = nil) {
        guard let index = index ?? currentHeadingIndex(),
              markdownDocument.currentParse().headings.indices.contains(index),
              let url = markdownDocument.url else { return }
        let heading = markdownDocument.currentParse().headings[index]
        let link = "[\(heading.title)](\(url.lastPathComponent)#\(heading.slug))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        announceTransientStatus("Copied link to “\(heading.title)”")
    }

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
        let line = markdownDocument.currentParse().line(at: caretOffset())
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
            try DocumentIO.write(markdownDocument.text, to: url, fidelity: markdownDocument.fidelity)
        } catch {
            presentOperationError(L10n.tr("Couldn’t save a copy"), error: error)
            return
        }
        (NSApp.delegate as? AppDelegate)?.open(url, mode: mode)
    }

    func exporter(forPrint: Bool) -> HTMLExporter {
        return HTMLExporter(
            document: markdownDocument.currentParse(),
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

    func presentTidySheet(_ edits: [TextEdit]) {
        guard let window, tidySheetWindow == nil else { return }
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        sheetWindow.title = L10n.tr("Tidy Document")
        sheetWindow.minSize = NSSize(width: 560, height: 400)

        let sheet = TidySheetView(
            document: markdownDocument.currentParse(),
            revision: markdownDocument.revision,
            edits: edits,
            styleSheet: currentStyleSheet
        )
        sheet.delegate = self
        sheetWindow.contentView = sheet
        tidySheetWindow = sheetWindow
        window.beginSheet(sheetWindow)
    }

    var siblingSearchSession: MultiFileSearchSession {
        if let session = objc_getAssociatedObject(self, &siblingSearchSessionKey) as? MultiFileSearchSession {
            return session
        }
        let session = MultiFileSearchSession()
        objc_setAssociatedObject(self, &siblingSearchSessionKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return session
    }

    func showSiblingSearch() {
        makeSiblingScannerIfNeeded()
        guard scanner != nil else { return }
        showFindInspector(replace: false)
        inspectorHost?.setTitle(Command.findInSiblings.panelTitle, for: .search)
        if searchResults == nil {
            let panel = SearchResultsPanelView()
            panel.delegate = self
            panel.styleSheet = currentStyleSheet
            searchResults = panel
        }
        searchInspector?.setResults(searchResults)
        refitFloatingSurfaceAfterContentChange()

        let query = findBar?.currentQuery ?? FindQuery()
        runFind(query, scrollToMatch: false)
    }

    func stageSiblingSearch(for query: FindQuery) {
        guard siblingSearchActive else { return }
        siblingSearchSession.cancel()
        searchResults?.query = query.text
        searchResults?.searchedFileCount = scanner?.siblings.count ?? 0
        searchResults?.isPartial = false
        searchResults?.hits = []
        searchResults?.isSearching = !query.isEmpty && FindEngine.isValid(query)
    }

    func refreshSiblingSearch(for query: FindQuery) {
        guard siblingSearchActive,
              inspectorHost?.selectedSection == .search,
              let scanner
        else { return }
        stageSiblingSearch(for: query)
        guard !query.isEmpty, FindEngine.isValid(query) else { return }

        let urls = scanner.siblings.map(\.url)
        let scannerID = ObjectIdentifier(scanner)
        let crossFileQuery = query.withoutScope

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

    func siblingSearchScannerDidChange() {
        guard scanner != nil else {
            siblingSearchSession.cancel()
            searchResults?.searchedFileCount = 0
            searchResults?.hits = []
            searchResults?.isSearching = false
            return
        }
        guard siblingSearchActive else { return }
        runFind(findBar?.currentQuery ?? FindQuery(), scrollToMatch: false)
    }
}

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

    private static func stripInlineMarkers(_ text: String) -> String {
        var out = text
        for marker in ["***", "**", "___", "__", "~~", "*", "_", "`"] {
            out = out.replacingOccurrences(of: marker, with: "")
        }
        out = out.replacingOccurrences(
            of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1",
            options: .regularExpression
        )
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

struct NativeFragmentImageProvider {
    var styleSheet: StyleSheet

    func image(forMath latex: String, display: Bool, pointSize: CGFloat, color: NSColor) -> NSImage? {
        MathRenderer.image(latex: latex, display: display, pointSize: pointSize, color: color)
    }

    func image(forMermaid source: String) -> NSImage? {
        MermaidRendererBridge.image(source: source, styleSheet: styleSheet)
    }
}
