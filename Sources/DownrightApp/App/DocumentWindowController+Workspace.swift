import AppKit
import MarkdownCore
import MarkdownRender

/// Optional folder workspace hooks.  The normal single-file path stays
/// unchanged until the user summons this panel.
@MainActor
extension DocumentWindowController: WorkspaceSidebarViewDelegate {
    func toggleWorkspaceSidebar() {
        if floatingSurface?.isDismissing != true, let open = workspaceSidebar {
            if isInspectorShowing(.context) {
                removeWorkspaceSidebar()
                dismissTrailing(open)
            } else {
                // Another tab of the inspector is in front of it.
                installTrailing(open, title: Command.workspace.panelTitle)
            }
            return
        }
        let panel = WorkspaceSidebarView(styleSheet: activeStyleSheet)
        panel.delegate = self
        installTrailing(panel, title: Command.workspace.panelTitle)
        workspaceSidebar = panel
        let index = WorkspaceIndex()
        workspaceIndex = index
        let search = MultiFileSearchSession()
        workspaceSearch = search
        index.onUpdate = { [weak self, weak panel] snapshot in
            guard let self, let panel, self.workspaceSidebar === panel else { return }
            self.workspaceGraph = WorkspaceLinkGraphBuilder.build(snapshot: snapshot)
            panel.entries = snapshot.entries
            panel.isScanning = false
            panel.refreshSearch()
            self.refreshWorkspaceSelection(for: self.markdownDocument.url)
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
        search.onUpdate = { [weak panel] outcome in
            panel?.isSearchPartial = outcome.isPartial
            panel?.searchResults = outcome.hits
        }
        if let documentURL = markdownDocument.url {
            resetWorkspaceState(for: documentURL)
        }
    }

    @discardableResult
    func removeWorkspaceSidebar() -> WorkspaceSidebarView? {
        guard let panel = workspaceSidebar else { return nil }
        workspaceSidebar = nil
        workspaceIndex?.cancel()
        workspaceSearch?.cancel()
        workspaceIndex = nil
        workspaceSearch = nil
        workspaceGraph = .empty
        setQuickOpenProviders([])
        return panel
    }

    func resetWorkspaceState(for documentURL: URL) {
        guard let panel = workspaceSidebar else { return }
        // A folder that has since gone away falls back to the document's own.
        func ifReadable(_ root: WorkspaceRoot?) -> WorkspaceRoot? {
            root.flatMap { FileManager.default.isReadableFile(atPath: $0.url.path) ? $0 : nil }
        }
        let root = ifReadable(panel.root)?.following(documentURL)
            ?? ifReadable(chosenWorkspaceRoot)
            ?? WorkspaceRoot.forDocument(documentURL)
        if root != panel.root { setWorkspaceRoot(root, in: panel) }
        refreshWorkspaceSelection(for: documentURL)
    }

    private func refreshWorkspaceSelection(for documentURL: URL?) {
        let currentID = documentURL?.resolvingSymlinksInPath().standardizedFileURL.path
        workspaceSidebar?.selectedFileID = currentID
        workspaceSidebar?.backlinks = currentID.map { workspaceGraph.linksTo(fileID: $0) } ?? []
    }

    private func setWorkspaceRoot(_ root: WorkspaceRoot, in panel: WorkspaceSidebarView) {
        guard let index = workspaceIndex else { return }
        let shouldScan = root.url != panel.root?.url || panel.errorMessage != nil
        panel.root = root
        guard shouldScan else { return }

        workspaceSearch?.cancel()
        workspaceGraph = .empty
        setQuickOpenProviders([])
        index.reset(rootURL: root.url)
        panel.isSearchPartial = false
        panel.searchResults = []
        panel.backlinks = []
        guard FileManager.default.isReadableFile(atPath: root.url.path) else {
            panel.isScanning = false
            panel.errorMessage = L10n.tr("Downright cannot read this folder. Check its permissions and try again.")
            return
        }
        panel.errorMessage = nil
        panel.isScanning = true
        index.start(rootURL: root.url)
    }

    func workspaceSidebarDidRequestFolder(_ view: WorkspaceSidebarView) {
        guard workspaceSidebar === view, let window else { return }
        let picker = NSOpenPanel()
        picker.title = L10n.tr("Choose Workspace Folder…")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.directoryURL = view.root?.url
        picker.beginSheetModal(for: window) { [weak self, weak view] response in
            guard response == .OK, let url = picker.url, let self, let view,
                  self.workspaceSidebar === view, self.floatingSurface?.isDismissing != true else { return }
            self.chooseWorkspaceFolder(url, in: view)
        }
    }

    func chooseWorkspaceFolder(_ url: URL, in panel: WorkspaceSidebarView) {
        let root = WorkspaceRoot(url: url, isChosen: true)
        chosenWorkspaceRoot = root
        setWorkspaceRoot(root, in: panel)
    }

    func workspaceSidebar(_ view: WorkspaceSidebarView, didSearch query: FindQuery) {
        guard workspaceSidebar === view, let index = workspaceIndex else { return }
        guard !query.isEmpty else {
            workspaceSearch?.cancel()
            return
        }
        let entries = index.snapshot.entries
        workspaceSearch?.start(
            query: query,
            sources: entries.map(WorkspaceSearch.source),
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
