import AppKit
import MarkdownCore

/// The machinery is the Services one.  AppKit inserts the two menu items into
/// `MainMenu`'s Insert submenu (the placeholder carrying
/// `NSMenuItem.importFromDeviceIdentifier`) only when something in the
/// responder chain says it can accept an image, and delivers the capture by
/// calling `readSelection(from:)` on whatever said so.
///
/// The window controller is the responder that says so, not the text view: the
/// text view has `importsGraphics` off — it holds Markdown source, not an
/// attributed string with attachments — so it correctly declines image return
/// types and passes the question up the chain to here, which is the object that
/// knows where the document lives on disk.
@MainActor
extension DocumentWindowController: @preconcurrency NSServicesMenuRequestor {

    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?,
        returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        let wantsNothingFromUs = sendType == nil || sendType?.rawValue.isEmpty == true
        if let returnType, wantsNothingFromUs,
           markdownDocument.url != nil,
           CapturedImage.acceptsReturnType(returnType) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func readSelection(from pasteboard: NSPasteboard) -> Bool {
        guard let documentURL = markdownDocument.url else { return false }
        guard let payload = CapturedImage.payload(from: pasteboard) else { return false }

        let directory = documentURL.deletingLastPathComponent()
        let fileName = CapturedImage.uniqueFileName(
            in: directory,
            documentBaseName: documentURL.deletingPathExtension().lastPathComponent,
            fileExtension: payload.fileExtension
        )
        do {
            try payload.data.write(to: directory.appendingPathComponent(fileName), options: .withoutOverwriting)
        } catch {
            presentOperationError(L10n.tr("Couldn’t save the captured image"), error: error)
            return false
        }

        insertCapturedImageReference(fileName: fileName)
        return true
    }

    private func insertCapturedImageReference(fileName: String) {
        insertAssetMarkdown(
            CapturedImage.insertion(
                destination: fileName,
                altText: CapturedImage.altText(forFileNamed: fileName),
                in: markdownDocument.text,
                at: containerTextView.sourceSelectedRange.location
            ),
            actionName: "Insert Photo"
        )
    }
}
