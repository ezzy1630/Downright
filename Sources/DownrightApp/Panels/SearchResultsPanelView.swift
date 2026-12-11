import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol SearchResultsDelegate: AnyObject {
    func searchResults(_ view: SearchResultsPanelView, didSelect hit: SearchHit)
}

final class SearchResultsPanelView: NSView, PanelSurface {
    weak var delegate: SearchResultsDelegate?

    var styleSheet: StyleSheet {
        didSet { applyStyle() }
    }

    var hits: [SearchHit] = [] { didSet { reload() } }

    var query: String = "" { didSet { updateStatus() } }

    var searchedFileCount: Int = 0 { didSet { updateStatus() } }

    var isPartial: Bool = false { didSet { updateStatus() } }

    var isSearching: Bool = false {
        didSet {
            guard isSearching != oldValue else { return }
            updateStatus()
        }
    }

    var preferredWidth: CGFloat { PanelMetrics.detailWidth }

    // No backdrop of its own: this panel only ever lives inside the search
    // inspector, which already sits on the host's glass column.  A second
    // vibrancy view here muddied the column — and, worse, made the find bar
    // above it fail to render at all (an AppKit compositing conflict between
    // the two materials; the fix is the deletion, not a workaround).
    private let statusLabel = NSTextField(labelWithString: "")
    private let emptyState = PanelEmptyStateView()
    private let spinner = ActivityIndicatorView()
    private let table = PanelList.makeTableView(identifier: "searchResults")
    private lazy var scroll = PanelList.makeScrollView(documentView: table)

    private enum Row {
        case group(name: String, count: Int)
        case hit(Int)
    }

    private var rows: [Row] = []

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)

        statusLabel.font = PanelFont.secondary
        statusLabel.alignment = .right
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked(_:))
        table.onActivate = { [weak self] in self?.activateSelection() }
        table.setAccessibilityLabel(L10n.tr("Search results"))
        addSubview(scroll)
        emptyState.install(in: self, over: scroll, verticalBias: 0.9)

        NSLayoutConstraint.activate([
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            statusLabel.topAnchor.constraint(equalTo: topAnchor, constant: PanelMetrics.headerTopPadding),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: PanelMetrics.inset),
            spinner.trailingAnchor.constraint(equalTo: statusLabel.leadingAnchor, constant: -6),
            spinner.centerYAnchor.constraint(equalTo: statusLabel.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyStyle()
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Search results"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func reload() {
        rebuildRows()
        table.reloadData()
        updateStatus()
    }

    private func rebuildRows() {
        rows.removeAll(keepingCapacity: true)
        var index = 0
        while index < hits.count {
            let path = hits[index].url.path
            var end = index
            while end < hits.count, hits[end].url.path == path { end += 1 }
            rows.append(.group(name: hits[index].displayName, count: end - index))
            rows.append(contentsOf: (index..<end).map { Row.hit($0) })
            index = end
        }
    }

    private func updateStatus() {
        if isSearching {
            spinner.begin()
            statusLabel.stringValue = L10n.tr("Searching…")
        } else {
            spinner.end()
            let files = Set(hits.map(\.url.path)).count
            statusLabel.stringValue = isPartial
                ? L10n.tr("Search timed out")
                : hits.isEmpty
                ? L10n.tr("No matches")
                : (files == 1 ? L10n.tr("%lld in 1 file", hits.count) : L10n.tr("%lld in %lld files", hits.count, files))
        }
        statusLabel.setAccessibilityLabel(statusLabel.stringValue)
        let hasResults = !rows.isEmpty
        table.isHidden = !hasResults
        emptyState.isHidden = hasResults
        emptyState.configure(
            symbol: isSearching ? "magnifyingglass" : "doc.text.magnifyingglass",
            title: emptyStateTitle,
            subtitle: emptyStateSubtitle,
            styleSheet: styleSheet
        )
        setAccessibilityValue(statusLabel.stringValue)
    }

    private var emptyStateTitle: String {
        if isSearching { return L10n.tr("Searching") }
        guard !query.isEmpty else { return L10n.tr("Type to search") }
        if isPartial { return L10n.tr("Search timed out") }
        return L10n.tr("No matches for “%@”", Self.truncated(query))
    }

    private var emptyStateSubtitle: String {
        if isSearching {
            return searchedFileCount > 0
                ? (searchedFileCount == 1
                    ? L10n.tr("Searching 1 nearby file…")
                    : L10n.tr("Searching %lld nearby files…", searchedFileCount))
                : L10n.tr("Searching nearby Markdown files…")
        }
        guard !query.isEmpty else {
            return L10n.tr("Matches in this document’s sibling files appear here as you type.")
        }
        if isPartial { return L10n.tr("Try a simpler pattern.") }
        return searchedFileCount > 0
            ? (searchedFileCount == 1
                ? L10n.tr("Nothing in 1 nearby file contains it.")
                : L10n.tr("Nothing in %lld nearby files contains it.", searchedFileCount))
            : L10n.tr("No matching files or lines.")
    }

    private static func truncated(_ query: String, limit: Int = 48) -> String {
        guard query.count > limit else { return query }
        return String(query.prefix(limit)) + "…"
    }

    private func applyStyle() {
        statusLabel.textColor = styleSheet.textFaint
        table.reloadData()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    @objc private func rowClicked(_ sender: Any?) {
        guard table.clickedRow >= 0 else { return }
        activateSelection()
    }

    private func activateSelection() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < rows.count, case .hit(let index) = rows[row], index < hits.count else { return }
        delegate?.searchResults(self, didSelect: hits[index])
    }
}

extension SearchResultsPanelView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return PanelMetrics.detailRowHeight }
        if case .group = rows[row] { return PanelMetrics.groupRowHeight }
        return PanelMetrics.detailRowHeight
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard row < rows.count else { return false }
        if case .group = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard row < rows.count else { return false }
        if case .group = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }

        switch rows[row] {
        case .group(let name, let count):
            let identifier = NSUserInterfaceItemIdentifier("resultsGroup")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? PanelGroupRowView
                ?? PanelGroupRowView(identifier: identifier)
            cell.configure(text: "\(name)  ·  \(count)", color: styleSheet.textFaint)
            return cell

        case .hit(let index):
            guard index < hits.count else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("resultsRow")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? SearchHitRowView
                ?? SearchHitRowView(identifier: identifier)
            cell.configure(hit: hits[index], styleSheet: styleSheet)
            return cell
        }
    }
}

private final class SearchHitRowView: NSView {
    private let lineLabel = NSTextField(labelWithString: "")
    /// A wrapping label: `labelWithString` never sets `cell.wraps`, so the
    /// two-line allowance below used to truncate on line one.
    private let contextLabel = NSTextField(wrappingLabelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        lineLabel.font = PanelFont.secondary
        lineLabel.alignment = .right
        lineLabel.translatesAutoresizingMaskIntoConstraints = false
        lineLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(lineLabel)

        contextLabel.font = PanelFont.row
        contextLabel.maximumNumberOfLines = 2
        contextLabel.lineBreakMode = .byTruncatingTail
        contextLabel.cell?.truncatesLastVisibleLine = true
        contextLabel.cell?.usesSingleLineMode = false
        contextLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contextLabel)

        NSLayoutConstraint.activate([
            lineLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            lineLabel.widthAnchor.constraint(equalToConstant: 30),
            lineLabel.firstBaselineAnchor.constraint(equalTo: contextLabel.firstBaselineAnchor),
            contextLabel.leadingAnchor.constraint(equalTo: lineLabel.trailingAnchor, constant: 6),
            contextLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            contextLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            contextLabel.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4),
            contextLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(hit: SearchHit, styleSheet: StyleSheet) {
        lineLabel.stringValue = "\(hit.line)"
        lineLabel.textColor = styleSheet.textFaint

        let raw = hit.contextText.replacingOccurrences(of: "\n", with: " ")

        // No paragraphStyle here: a truncation mode in the attributed string
        // defeats the cell's wrap-then-truncate and the row collapses to a
        // single clipped line.  The label's own `lineBreakMode` +
        // `maximumNumberOfLines` own that policy.
        let attributed = NSMutableAttributedString(string: raw, attributes: [
            .font: PanelFont.row,
            .foregroundColor: styleSheet.textSecondary,
        ])

        let offset = hit.range.location - hit.contextRange.location
        let length = min(hit.range.length, max(0, attributed.length - offset))
        if offset >= 0, length > 0 {
            attributed.addAttributes([
                .foregroundColor: styleSheet.text,
                .backgroundColor: styleSheet.searchHit.withAlphaComponent(0.22),
                .font: PanelFont.rowEmphasised,
            ], range: NSRange(location: offset, length: length))
        }
        contextLabel.attributedStringValue = attributed

        var label = "Line \(hit.line): \(raw)"
        label = "\(hit.displayName), \(label)"
        if let heading = hit.heading { label += ", in \(heading)" }
        setAccessibilityRole(.row)
        setAccessibilityLabel(label)
        toolTip = hit.heading
    }
}
