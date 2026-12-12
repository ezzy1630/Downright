import AppKit
import MarkdownCore

@MainActor
extension DocumentWindowController: @preconcurrency NSSharingServicePickerDelegate,
    NSSharingServiceDelegate {

    func shareDocument() {
        let source = DocumentShareSource.choose(
            url: markdownDocument.url,
            hasUnsavedChanges: markdownDocument.isDirty,
            displayName: markdownDocument.displayName
        )
        let url: URL
        do {
            url = try DocumentShareStaging.fileURL(
                for: source,
                text: markdownDocument.text,
                fidelity: markdownDocument.fidelity
            )
        } catch {
            presentOperationError(L10n.tr("Couldn’t prepare this document for sharing"), error: error)
            return
        }
        presentSharingPicker(items: [url])
    }

    func shareDocumentAsPDF() {
        let exporter = exporter(forPrint: true)
        beginActivity()
        defer { endActivity() }
        let url: URL
        do {
            url = try DocumentShareStaging.pdfURL(displayName: markdownDocument.displayName)
        } catch {
            presentOperationError(L10n.tr("Couldn’t prepare this document for sharing"), error: error)
            return
        }
        guard PrintRenderer.writePDF(html: exporter.html(), to: url) else {
            presentOperationError(
                L10n.tr("Couldn’t prepare this document for sharing"),
                error: NSError(
                    domain: "Downright.Export", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: L10n.tr("The PDF renderer could not produce a file to share.")]
                )
            )
            return
        }
        presentSharingPicker(items: [url])
    }

    private func presentSharingPicker(items: [Any]) {
        guard let (anchor, rect) = sharingAnchor() else { return }
        sharingPicker?.close()
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = self
        sharingPicker = picker
        picker.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
    }

    private func sharingAnchor() -> (NSView, NSRect)? {
        if let button = toolbarOverflowButton, button.window != nil, !button.isHiddenOrHasHiddenAncestor {
            return (button, button.bounds)
        }
        guard let content = window?.contentView else { return nil }
        let rect = NSRect(x: content.bounds.midX, y: content.bounds.maxY - 1, width: 1, height: 1)
        return (content, rect)
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        self
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        // Called with a nil service when the picker was dismissed, so this is
        // the one place that reliably fires either way.
        if sharingPicker === sharingServicePicker { sharingPicker = nil }
    }

    func sharingService(
        _ sharingService: NSSharingService,
        sourceWindowForShareItems items: [Any],
        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
    ) -> NSWindow? {
        sharingContentScope.pointee = .full
        return window
    }
}
