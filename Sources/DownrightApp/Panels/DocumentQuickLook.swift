import AppKit
import MarkdownCore
import MarkdownRender
import ObjectiveC
import Quartz

private var quickLookSessionKey: UInt8 = 0

enum QuickLookRequest: Equatable {
    case lightbox(source: String)
    case panel(URL)

    static func resolve(
        _ target: ContextTarget,
        documentURL: URL?,
        pathResolution: (PathToken) -> PathResolver.Resolution?,
        fileExists: (URL) -> Bool
    ) -> QuickLookRequest? {
        switch target.kind {
        case .image(let source):
            return .lightbox(source: source)

        case .pathToken(let token):
            guard let resolution = pathResolution(token), resolution.exists,
                  let url = resolution.url else { return nil }
            return .panel(url.standardizedFileURL)

        case .link(let destination):
            switch MarkdownLinkDestination.classify(destination) {
            case .localFile(let url):
                let target = url.standardizedFileURL
                return fileExists(target) ? .panel(target) : nil
            case .relative(let relative):
                guard let base = documentURL?.deletingLastPathComponent() else { return nil }
                let target = base.appendingPathComponent(relative).standardizedFileURL
                return fileExists(target) ? .panel(target) : nil
            case .web, .anchor, .automation, .invalid:
                return nil
            }

        case .heading, .codeBlock, .table, .selection, .plain:
            return nil
        }
    }
}

private final class QuickLookSession {
    var url: URL?
    var sourceRange: NSRange?
}

@MainActor
extension DocumentWindowController: @preconcurrency QLPreviewPanelDataSource,
    @preconcurrency QLPreviewPanelDelegate {

    private var quickLookSession: QuickLookSession {
        if let existing = objc_getAssociatedObject(self, &quickLookSessionKey) as? QuickLookSession {
            return existing
        }
        let session = QuickLookSession()
        objc_setAssociatedObject(self, &quickLookSessionKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return session
    }

    func markdownTextView(_ view: MarkdownTextView, wantsQuickLookFor target: ContextTarget) -> Bool {
        presentQuickLook(target)
    }

    @discardableResult
    func quickLookAtSelection() -> Bool {
        guard let target = containerTextView.quickLookTargetAtSelection() else { return false }
        return presentQuickLook(target)
    }

    var hasQuickLookTarget: Bool {
        containerTextView.quickLookTargetAtSelection() != nil
    }

    @discardableResult
    func presentQuickLook(_ target: ContextTarget) -> Bool {
        guard let request = QuickLookRequest.resolve(
            target,
            documentURL: markdownDocument.url,
            pathResolution: { [weak self] token in self?.pathResolver?.resolve(token) },
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        ) else { return false }

        switch request {
        case .lightbox(let source):
            presentLightbox(source: source, caption: nil)
        case .panel(let url):
            authorizeLocalEffect(.readLocalAsset, target: url) { [weak self] in
                self?.showQuickLookPanel(url: url, sourceRange: target.sourceRange)
            }
        }
        return true
    }

    private func showQuickLookPanel(url: URL, sourceRange: NSRange) {
        let session = quickLookSession
        session.url = url
        session.sourceRange = sourceRange
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), panel.isVisible {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // The panel outlives this window controller, so leaving it pointing
        // here would keep a closed document's controller alive and, worse,
        // answer for the next document opened in its place.
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
        quickLookSession.url = nil
        quickLookSession.sourceRange = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        quickLookSession.url == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        quickLookSession.url as NSURL?
    }

    func previewPanel(
        _ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!
    ) -> NSRect {
        guard let range = quickLookSession.sourceRange,
              let rect = containerTextView.rect(forOffset: range.location),
              let window = containerTextView.window else { return .zero }
        let inWindow = containerTextView.convert(rect, to: nil)
        // Off-screen (the reader scrolled away, or the preview came from a
        // command rather than a click) means no anchor at all: `.zero` asks the
        // panel for its plain fade, which is better than an animation flying
        // out of a corner the target is not in.
        guard containerTextView.visibleRect.intersects(rect) else { return .zero }
        return window.convertToScreen(inWindow)
    }
}
