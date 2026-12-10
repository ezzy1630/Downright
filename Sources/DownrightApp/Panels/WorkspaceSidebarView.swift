import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol WorkspaceSidebarViewDelegate: AnyObject {
    func workspaceSidebar(_ view: WorkspaceSidebarView, didSelect url: URL, range: NSRange?, inNewWindow: Bool)
    func workspaceSidebar(_ view: WorkspaceSidebarView, didSearch query: FindQuery)
    func workspaceSidebarDidRequestFolder(_ view: WorkspaceSidebarView)
}

@MainActor
final class WorkspaceSidebarView: NSView, PanelSurface {
    weak var delegate: WorkspaceSidebarViewDelegate?

    var styleSheet: StyleSheet {
        didSet { backdrop.styleSheet = styleSheet; applyStyle() }
    }

    var entries: [WorkspaceIndexEntry] = [] {
        didSet { reloadOutline(); reload() }
    }

    var root: WorkspaceRoot? {
        didSet {
            if root?.url != oldValue?.url {
                expandedFolders.removeAll()
                needsReveal = true
                entries = []
            }
            titleLabel.toolTip = root?.url.path
            folderButton.toolTip = [chooseFolderTitle, root?.url.path].compactMap { $0 }.joined(separator: "\n")
            folderButton.setAccessibilityHelp(root?.url.path)
        }
    }

    var searchResults: [SearchHit] = [] {
        // Results arriving is what ends a search.  Until they do the panel must
        // not claim there are none (§11.4).
        didSet { isSearching = false; reload() }
    }

    /// True when a slow file was skipped, so the results are not the whole
    /// answer. Set before `searchResults`, which triggers the reload.
    var isSearchPartial = false

    var backlinks: [WorkspaceBacklink] = [] { didSet { reload() } }
    var selectedFileID: String? {
        didSet {
            guard selectedFileID != oldValue else { return }
            needsReveal = true
            syncOutlineSelection()
        }
    }
    var selectedTab: WorkspaceSidebarTab = .files {
        didSet { guard selectedTab != oldValue else { return }; syncTab(); reload() }
    }

    var isScanning: Bool = false { didSet { reload() } }
    var errorMessage: String? { didSet { if errorMessage != oldValue { reload() } } }

    var preferredWidth: CGFloat { PanelMetrics.listWidth }

    private let backdrop: PanelBackdrop
    private let titleLabel = NSTextField(labelWithString: Command.workspace.panelTitle)
    private let countLabel = NSTextField(labelWithString: "")
    private let chooseFolderTitle = L10n.tr("Choose Workspace Folder…")
    private lazy var chooseFolderAction = ButtonAction { [weak self] in
        guard let self else { return }
        delegate?.workspaceSidebarDidRequestFolder(self)
    }
    private lazy var folderButton = PanelButton.symbol("folder", label: chooseFolderTitle, action: chooseFolderAction)
    private let tabControl: PanelSegmentedControl
    private let searchField = NSSearchField()
    private let spinner = ActivityIndicatorView()
    private let emptyState = PanelEmptyStateView()
    private let table = PanelList.makeTableView(identifier: "workspaceSidebar")
    let outline = PanelList.makeOutlineView(identifier: "workspaceFiles")
    private lazy var scroll = PanelList.makeScrollView(documentView: outline)
    private var tree = WorkspaceTree(entries: [])
    private var expandedFolders: Set<String> = []
    private var isRestoringExpansion = false
    private weak var collapsingFolder: WorkspaceTree.Item?
    private var needsReveal = false
    private var isSearching = false

    enum WorkspaceSidebarTab: String, CaseIterable, Sendable {
        case files = "Files"
        case search = "Search"
        case backlinks = "Backlinks"

        var title: String {
            switch self {
            case .files: return L10n.tr("Files")
            case .search: return L10n.tr("Search")
            case .backlinks: return L10n.tr("Backlinks")
            }
        }
    }

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        backdrop = PanelBackdrop(styleSheet: styleSheet)
        tabControl = PanelSegmentedControl(
            items: WorkspaceSidebarTab.allCases.map(\.title),
            styleSheet: styleSheet
        )
        super.init(frame: .zero)

        installBackdrop(backdrop)
        titleLabel.font = PanelFont.header
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(titleLabel)
        countLabel.font = PanelFont.secondary
        countLabel.alignment = .right
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countLabel)
        addSubview(folderButton)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        // Sized from its labels and free to compress, so the tab strip cannot
        // out-measure a narrow inspector the way three 76pt segments did.
        tabControl.onChange = { [weak self] index in
            guard let tab = WorkspaceSidebarTab.allCases.element(at: index) else { return }
            self?.selectedTab = tab
        }
        tabControl.setAccessibilityLabel(L10n.tr("Workspace sections"))
        tabControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tabControl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabControl)

        searchField.placeholderString = L10n.tr("Search workspace")
        searchField.font = PanelFont.row
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.setAccessibilityLabel(L10n.tr("Search workspace files"))
        searchField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(searchField)

        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked(_:))
        table.onActivate = { [weak self] in self?.activateSelection() }
        table.setAccessibilityLabel(L10n.tr("Workspace results"))
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(outlineClicked(_:))
        outline.onActivate = { [weak self] row in self?.activateOutlineRow(row) }
        outline.setAccessibilityLabel(L10n.tr("Files"))
        addSubview(scroll)
        emptyState.install(in: self, over: scroll)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: PanelMetrics.headerTopPadding),
            spinner.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
            folderButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            folderButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            countLabel.trailingAnchor.constraint(equalTo: folderButton.leadingAnchor, constant: -4),
            countLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: spinner.trailingAnchor, constant: 6),
            tabControl.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            tabControl.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -PanelMetrics.inset),
            tabControl.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            tabControl.heightAnchor.constraint(equalToConstant: PanelSegmentedControl.controlHeight),
            searchField.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            searchField.trailingAnchor.constraint(equalTo: folderButton.trailingAnchor),
            searchField.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 5),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Workspace"))
        syncTab()
        applyStyle()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setSearchTextForTesting(_ text: String) {
        searchField.stringValue = text
        searchChanged(searchField)
    }

    func focusForPresentation() {
        let emptyTarget: NSView = selectedTab == .search ? searchField : folderButton
        window?.makeFirstResponder(scroll.isHidden ? emptyTarget : scroll.documentView)
    }

    private func syncTab() {
        guard let index = WorkspaceSidebarTab.allCases.firstIndex(of: selectedTab) else { return }
        tabControl.setSelectedIndex(index)
        searchField.isHidden = selectedTab == .backlinks
        let list = selectedTab == .files ? outline as NSTableView : table
        if scroll.documentView !== list { scroll.documentView = list }
        if selectedTab == .files { syncOutlineSelection() }
    }

    /// True while the tab on screen is still waiting for its content.  Nothing
    /// may say "none" until this is false.
    private var isBusy: Bool {
        switch selectedTab {
        case .files: return isScanning
        case .search: return isSearching || (isScanning && !searchField.stringValue.isEmpty)
        case .backlinks: return false
        }
    }

    private func reload() {
        switch selectedTab {
        case .files:
            countLabel.stringValue = isBusy
                ? L10n.tr("Scanning…")
                : root == nil ? "" : (entries.count == 1 ? L10n.tr("1 file") : L10n.tr("%lld files", entries.count))
        case .search where searchField.stringValue.isEmpty:
            countLabel.stringValue = ""
        case .search:
            countLabel.stringValue = isBusy
                ? L10n.tr("Searching…")
                : isSearchPartial
                ? L10n.tr("Search timed out")
                : (searchResults.isEmpty
                    ? L10n.tr("No matches")
                    : (searchResults.count == 1 ? L10n.tr("1 match") : L10n.tr("%lld matches", searchResults.count)))
        case .backlinks:
            countLabel.stringValue = backlinks.isEmpty
                ? L10n.tr("No backlinks")
                : (backlinks.count == 1 ? L10n.tr("1 backlink") : L10n.tr("%lld backlinks", backlinks.count))
        }
        countLabel.setAccessibilityLabel(countLabel.stringValue)
        if isBusy { spinner.begin() } else { spinner.end() }
        if selectedTab != .files { table.reloadData() }
        updateEmptyState()
        setAccessibilityValue(countLabel.stringValue)
    }

    private func updateEmptyState() {
        let isEmpty = selectedTab == .files ? entries.isEmpty : numberOfRows(in: table) == 0
        guard isEmpty else {
            emptyState.isHidden = true
            scroll.isHidden = false
            return
        }
        let state: (symbol: String, title: String, subtitle: String)
        if let errorMessage {
            state = ("exclamationmark.triangle", L10n.tr("Workspace unavailable"), errorMessage)
        } else { switch (selectedTab, isBusy) {
        case (.files, true):
            state = ("folder", L10n.tr("Scanning the folder"), "")
        case (.files, false) where root == nil:
            state = ("folder", L10n.tr("Choose a workspace folder"), "")
        case (.files, false):
            state = ("folder", L10n.tr("No Markdown files"), "")
        case (.search, true):
            state = ("magnifyingglass", L10n.tr("Searching"), L10n.tr("Looking through the workspace\nfiles for that text."))
        case (.search, false) where searchField.stringValue.isEmpty:
            state = ("magnifyingglass", L10n.tr("Search the workspace"), L10n.tr("Type above to search every\nMarkdown file in this folder."))
        case (.search, false) where isSearchPartial:
            state = ("magnifyingglass", L10n.tr("Search timed out"), L10n.tr("Try a simpler pattern."))
        case (.search, false):
            state = ("magnifyingglass", L10n.tr("No matches"), L10n.tr("Nothing in this workspace\ncontains “%@”.", searchField.stringValue))
        case (.backlinks, _):
            state = ("arrow.triangle.branch", L10n.tr("No backlinks"), L10n.tr("No workspace file links to\nthis document yet."))
        } }
        emptyState.configure(symbol: state.symbol, title: state.title, subtitle: state.subtitle, styleSheet: styleSheet)
        emptyState.isHidden = false
        scroll.isHidden = true
    }

    @objc private func searchChanged(_ sender: Any?) {
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            return
        }
        let query = FindQuery(text: searchField.stringValue)
        if query.isEmpty {
            isSearchPartial = false
            searchResults = []
        } else {
            isSearching = true
            selectedTab = .search
            reload()
        }
        delegate?.workspaceSidebar(self, didSearch: query)
    }

    /// Runs the current query again after the files it covers change.
    func refreshSearch() {
        guard !searchField.stringValue.isEmpty else {
            isSearchPartial = false
            searchResults = []
            return
        }
        isSearching = true
        reload()
        delegate?.workspaceSidebar(self, didSearch: FindQuery(text: searchField.stringValue))
    }

    private func activateSelection() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < numberOfRows(in: table) else { return }
        let inNewWindow = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        switch selectedTab {
        case .search:
            let result = searchResults[row]
            delegate?.workspaceSidebar(self, didSelect: result.url, range: result.range, inNewWindow: inNewWindow)
        case .backlinks:
            let backlink = backlinks[row]
            let url = URL(fileURLWithPath: backlink.sourceFile)
            delegate?.workspaceSidebar(self, didSelect: url, range: backlink.sourceRange, inNewWindow: inNewWindow)
        case .files: return
        }
    }

    @objc private func outlineClicked(_ sender: Any?) {
        guard !outline.isClickingDisclosure else { return }
        activateOutlineRow(outline.clickedRow)
    }

    private func activateOutlineRow(_ row: Int) {
        guard row >= 0, let item = outline.item(atRow: row) as? WorkspaceTree.Item else { return }
        if let entry = item.entry {
            let inNewWindow = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
            delegate?.workspaceSidebar(self, didSelect: entry.url, range: nil, inNewWindow: inNewWindow)
        } else if outline.isItemExpanded(item) {
            outline.collapseItem(item)
        } else {
            outline.expandItem(item)
        }
    }

    private func reloadOutline() {
        isRestoringExpansion = true
        outline.collapseItem(nil, collapseChildren: true)
        tree = WorkspaceTree(entries: entries)
        outline.reloadData()
        restoreExpandedFolders(in: tree.roots)
        isRestoringExpansion = false
        syncOutlineSelection()
    }

    private func restoreExpandedFolders(in items: [WorkspaceTree.Item]) {
        for item in items where item.isFolder && expandedFolders.contains(item.relativePath) {
            outline.expandItem(item)
            restoreExpandedFolders(in: item.children)
        }
    }

    private func syncOutlineSelection() {
        guard let id = selectedFileID, let item = tree.filesByID[id] else {
            outline.deselectAll(nil)
            return
        }
        if needsReveal {
            for folder in tree.ancestors(of: item) { outline.expandItem(folder) }
        }
        let row = outline.row(forItem: item)
        guard row >= 0 else {
            outline.deselectAll(nil)
            return
        }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        if selectedTab == .files {
            outline.scrollRowToVisible(row)
            needsReveal = false
        }
    }

    private func applyStyle() {
        titleLabel.textColor = styleSheet.textSecondary
        countLabel.textColor = styleSheet.textFaint
        folderButton.contentTintColor = styleSheet.textSecondary
        tabControl.styleSheet = styleSheet
        if selectedTab == .files {
            let visibleRows = outline.rows(in: outline.visibleRect)
            if visibleRows.length > 0 {
                outline.reloadData(
                    forRowIndexes: IndexSet(integersIn: visibleRows.location..<NSMaxRange(visibleRows)),
                    columnIndexes: IndexSet(integer: 0)
                )
            }
        } else {
            table.reloadData()
        }
        updateEmptyState()
    }

    @objc private func rowClicked(_ sender: Any?) { activateSelection() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }
}

extension WorkspaceSidebarView: NSSearchFieldDelegate {}

extension WorkspaceSidebarView: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? WorkspaceTree.Item)?.children.count ?? tree.roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let children = (item as? WorkspaceTree.Item)?.children ?? tree.roots
        return children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? WorkspaceTree.Item)?.isFolder == true
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        (item as? WorkspaceTree.Item)?.isFolder == true ? PanelMetrics.listRowHeight : PanelMetrics.detailRowHeight
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let row = PanelList.selectionRow(in: outlineView, owner: self, styleSheet: styleSheet)
        row.setAccessibilityLabel((item as? WorkspaceTree.Item)?.name)
        return row
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? WorkspaceTree.Item else { return nil }
        return makeRow(
            in: outlineView, id: item.isFolder ? "workspaceFolder" : "workspaceFile",
            title: item.name, detail: item.entry.map(headingSummary), color: styleSheet.textSecondary
        )
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isRestoringExpansion, let folder = notification.userInfo?["NSObject"] as? WorkspaceTree.Item else { return }
        expandedFolders.insert(folder.relativePath)
        isRestoringExpansion = true
        restoreExpandedFolders(in: folder.children)
        isRestoringExpansion = false
    }

    func outlineViewItemWillCollapse(_ notification: Notification) {
        guard !isRestoringExpansion, collapsingFolder == nil else { return }
        collapsingFolder = notification.userInfo?["NSObject"] as? WorkspaceTree.Item
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let folder = notification.userInfo?["NSObject"] as? WorkspaceTree.Item, folder === collapsingFolder else { return }
        collapsingFolder = nil
        expandedFolders.remove(folder.relativePath)
    }
}

extension WorkspaceSidebarView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        switch selectedTab {
        case .files: return 0
        case .search: return searchResults.count
        case .backlinks: return backlinks.count
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        PanelMetrics.detailRowHeight
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        PanelList.selectionRow(in: tableView, owner: self, styleSheet: styleSheet)
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < numberOfRows(in: tableView) else { return nil }
        switch selectedTab {
        case .search:
            let result = searchResults[row]
            return makeRow(in: tableView, id: "workspaceSearch", title: result.relativePath, detail: L10n.tr("Line %lld · %@", result.line, result.contextText), color: styleSheet.textSecondary)
        case .backlinks:
            let backlink = backlinks[row]
            return makeRow(in: tableView, id: "workspaceBacklink", title: URL(fileURLWithPath: backlink.sourceFile).lastPathComponent, detail: backlink.destination, color: styleSheet.textSecondary)
        case .files: return nil
        }
    }

    private func headingSummary(_ entry: WorkspaceIndexEntry) -> String {
        if let heading = entry.headings.first { return heading.title }
        return L10n.tr("Markdown file")
    }

    /// Reuse rather than a fresh cell per `viewFor`: this table reloads on every
    /// keystroke in the search field.
    private func makeRow(
        in tableView: NSTableView, id: String, title: String, detail: String?, color: NSColor
    ) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier(id)
        let view = tableView.makeView(withIdentifier: identifier, owner: self) as? WorkspaceSidebarRowView
            ?? WorkspaceSidebarRowView(identifier: identifier)
        view.configure(title: title, detail: detail, color: color)
        return view
    }
}

private final class WorkspaceSidebarRowView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        titleLabel.font = PanelFont.row
        detailLabel.font = PanelFont.secondary
        for label in [titleLabel, detailLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(title: String, detail: String?, color: NSColor) {
        titleLabel.stringValue = title
        detailLabel.stringValue = detail ?? ""
        detailLabel.isHidden = detail == nil
        titleLabel.textColor = color
        detailLabel.textColor = color.withAlphaComponent(0.7)
        setAccessibilityRole(detail == nil ? .staticText : .button)
        setAccessibilityLabel(detail.map { "\(title). \($0)" } ?? title)
    }
}
