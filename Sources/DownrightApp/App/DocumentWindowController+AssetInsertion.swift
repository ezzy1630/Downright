import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
extension DocumentWindowController {

    func markdownTextView(_ view: MarkdownTextView, canAcceptDrop drop: DocumentDrop) -> Bool {
        // Asking for image bytes here can force a full TIFF decode and PNG
        // conversion just by moving over a pane. Inspect the offered types;
        // materialize data only once the user actually releases the drag.
        guard view.isEditable, !view.hasMarkedText(),
              let types = drop.pasteboard.types else { return false }
        if types.contains(.fileURL) { return true }
        return markdownDocument.url != nil && types.contains { type in
            CapturedImage.acceptsReturnType(type) || CapturedImage.passthroughTypes.contains { $0.type == type }
        }
    }

    func markdownTextView(_ view: MarkdownTextView, didAcceptDrop drop: DocumentDrop) -> Bool {
        guard view.isEditable, !view.hasMarkedText(),
              documentPanes.contains(where: { $0.textView === view }),
              let payload = DroppedAsset.payload(from: drop.pasteboard) else { return false }
        let directory = markdownDocument.url?.deletingLastPathComponent()
        let insertions = DroppedAsset.plan(
            for: payload,
            documentDirectory: directory,
            documentBaseName: markdownDocument.url?.deletingPathExtension().lastPathComponent
                ?? markdownDocument.displayName,
            isTaken: { name in
                guard let directory else { return false }
                return FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent(name).path
                )
            }
        )
        guard !insertions.isEmpty else { return false }
        return commitDrop(insertions, into: directory, at: drop.sourceOffset, in: view)
    }

    private func commitDrop(
        _ insertions: [DroppedAsset.Insertion],
        into directory: URL?,
        at offset: Int,
        in view: MarkdownTextView
    ) -> Bool {
        let writes = insertions.compactMap(\.write)
        guard writes.isEmpty || directory != nil else { return false }

        var created: [URL] = []
        for write in writes {
            guard let directory else { break }
            let target = directory.appendingPathComponent(write.fileName)
            do {
                switch write.contents {
                case .data(let data):
                    try data.write(to: target, options: .withoutOverwriting)
                case .copyOf(let origin):
                    try FileManager.default.copyItem(at: origin, to: target)
                }
                created.append(target)
            } catch {
                created.forEach { try? FileManager.default.removeItem(at: $0) }
                presentOperationError(L10n.tr("Couldn’t add the dropped file"), error: error)
                return false
            }
        }

        guard let edit = DroppedAsset.edit(
            insertions: insertions, in: markdownDocument.text, at: offset
        ) else {
            created.forEach { try? FileManager.default.removeItem(at: $0) }
            return false
        }
        let actionName: String
        if insertions.count > 1 {
            actionName = "Insert Files"
        } else {
            actionName = insertions[0].isBlock ? "Insert Image" : "Insert Link"
        }
        insertAssetMarkdown(edit, actionName: actionName, into: view)
        window?.makeFirstResponder(view)
        view.scroll(toOffset: edit.caret, position: .visible, animated: false)
        return true
    }

    func insertAssetMarkdown(
        _ insertion: (replacement: String, origin: Int, caret: Int),
        actionName: String,
        into destination: MarkdownTextView? = nil
    ) {
        applyInPlaceDocumentEdits(
            [TextEdit(
                range: NSRange(location: insertion.origin, length: 0),
                replacement: insertion.replacement,
                summary: actionName
            )],
            actionName: actionName
        )
        let target = destination ?? containerTextView
        target.setSourceSelectedRanges([NSRange(location: insertion.caret, length: 0)])
        documentPanes.forEach { $0.textView.refreshLocalAssets() }
    }
}
