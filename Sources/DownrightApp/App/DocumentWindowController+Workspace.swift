import AppKit
import MarkdownCore
import MarkdownRender
import ObjectiveC

private var workspaceIndexKey: UInt8 = 0
private var workspaceSidebarKey: UInt8 = 0
private var workspaceSearchKey: UInt8 = 0
private var workspaceGraphKey: UInt8 = 0

/// Optional folder workspace hooks.  The normal single-file path stays
/// unchanged until the user summons this panel.
@MainActor
extension DocumentWindowController: WorkspaceSidebarViewDelegate {
    private var workspaceIndex: WorkspaceIndex? {
        get { objc_getAssociatedObject(self, &workspaceIndexKey) as? WorkspaceIndex }
        set { objc_setAssociatedObject(self, &workspaceIndexKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private var workspaceSidebar: WorkspaceSidebarView? {
        get { objc_getAssociatedObject(self, &workspaceSidebarKey) as? WorkspaceSidebarView }
        set { objc_setAssociatedObject(self, &workspaceSidebarKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private var workspaceSearch: MultiFileSearchSession? {
        get { objc_getAssociatedObject(self, &workspaceSearchKey) as? MultiFileSearchSession }
        set { objc_setAssociatedObject(self, &workspaceSearchKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private var workspaceGraph: WorkspaceLinkGraph {
        get { (objc_getAssociatedObject(self, &workspaceGraphKey) as? WorkspaceLinkGraph) ?? .empty }
        set { objc_setAssociatedObject(self, &workspaceGraphKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    func toggleWorkspaceSidebar() {
        if let panel = workspaceSidebar {
            dismissTrailing(panel)
            workspaceSidebar = nil
            workspaceIndex?.cancel()
            workspaceSearch?.cancel()
            workspaceIndex = nil
            workspaceSearch = nil
            return
        }
        let panel = WorkspaceSidebarView(styleSheet: activeStyleSheet)
        panel.delegate = self
        workspaceSidebar = panel
        let index = WorkspaceIndex()
        workspaceIndex = index
        let search = MultiFileSearchSession()
        workspaceSearch = search
        index.onUpdate = { [weak self, weak panel] snapshot in
            guard let self, let panel else { return }
            panel.isScanning = false
            self.workspaceGraph = WorkspaceLinkGraphBuilder.build(snapshot: snapshot)
            panel.entries = snapshot.entries
            panel.searchResults = []
            let currentID = self.markdownDocument.url?.standardizedFileURL.path
            panel.selectedFileID = currentID
            panel.backlinks = currentID.map { self.workspaceGraph.linksTo(fileID: $0) } ?? []
            let symbols = snapshot.entries.flatMap { entry in
                entry.headings.map { heading in
                    QuickOpenResult(
                        id: "workspace-heading:\(entry.id):\(heading.range.location)",
                        kind: .symbol,
                        title: heading.title,
                        subtitle: entry.relativePath,
                        action: .openAt(entry.url, heading.range)
                    )
                }
            }
            self.setQuickOpenProviders([
                WorkspaceQuickOpenProvider(
                    files: snapshot.entries.map(\.url), symbols: symbols
                )
            ])
        }
        search.onUpdate = { [weak panel] results in
            panel?.searchResults = results
        }
        installTrailing(panel, title: Command.workspace.panelTitle)
        let root = markdownDocument.url?.deletingLastPathComponent() ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        guard FileManager.default.isReadableFile(atPath: root.path) else {
            panel.isScanning = false
            panel.errorMessage = L10n.tr("Downright cannot read this folder. Check its permissions and try again.")
            return
        }
        // The first scan can take a moment on a large folder; the panel says so
        // rather than showing an empty file list that reads as "no files".
        panel.isScanning = true
        index.start(rootURL: root)
    }

    func resetWorkspaceState(for documentURL: URL) {
        workspaceSearch?.cancel()
        workspaceGraph = .empty
        guard let index = workspaceIndex else { return }

        workspaceSidebar?.entries = []
        workspaceSidebar?.searchResults = []
        workspaceSidebar?.backlinks = []
        workspaceSidebar?.selectedFileID = documentURL.standardizedFileURL.path
        index.reroot(to: documentURL.deletingLastPathComponent())
    }

    func workspaceSidebar(_ view: WorkspaceSidebarView, didSearch query: WorkspaceSearchQuery) {
        guard let index = workspaceIndex else { return }
        view.selectedTab = .search
        workspaceSearch?.start(
            query: query,
            sources: index.snapshot.entries.map(WorkspaceSearch.source),
            limits: .workspace(),
            context: .line
        )
    }

    func workspaceSidebar(
        _ view: WorkspaceSidebarView,
        didSelect url: URL,
        range: NSRange?,
        inNewWindow: Bool
    ) {
        let destination = inNewWindow
            ? (NSApp.delegate as? AppDelegate)?.open(url)
            : openInPlace(url)
        guard let destination, let range,
              range.upperBound <= destination.markdownDocument.storage.length else { return }
        destination.prepareForExplicitNavigation()
        let editor = destination.containerTextView
        editor.setSourceSelectedRanges([range])
        editor.scroll(toOffset: range.location, position: .visible, animated: true)
        destination.window?.makeFirstResponder(editor)
    }
}
