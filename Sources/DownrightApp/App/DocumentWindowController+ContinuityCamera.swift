import AppKit
import MarkdownCore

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
            presentOperationError("Couldn’t save the captured image", error: error)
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
