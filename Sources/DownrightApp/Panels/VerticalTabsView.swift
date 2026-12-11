import AppKit
import MarkdownRender

@MainActor
protocol VerticalTabsViewDelegate: AnyObject {
    /// `keepingListFocus` is set when the arrow keys chose the tab, so the
    /// list in the window that comes forward can take the next arrow.
    func verticalTabs(_ view: VerticalTabsView, select id: DocumentTab.ID, keepingListFocus: Bool)
    func verticalTabs(_ view: VerticalTabsView, close id: DocumentTab.ID)
    func verticalTabs(_ view: VerticalTabsView, move id: DocumentTab.ID, to index: Int) -> Bool
    func verticalTabs(_ view: VerticalTabsView, tearOff id: DocumentTab.ID, at screenPoint: NSPoint)
    func verticalTabs(_ view: VerticalTabsView, menuFor id: DocumentTab.ID) -> NSMenu?
    /// The edge is being dragged; `isFinal` when it is let go.
    func verticalTabs(_ view: VerticalTabsView, resizeTo width: CGFloat, isFinal: Bool)
    func verticalTabsResetWidth(_ view: VerticalTabsView)
    func verticalTabsNewTabMenu(_ view: VerticalTabsView) -> NSMenu
}

/// The vertical list of this window's tabs. Collapsed, it is the same list
/// clipped to its icons: nothing in a row moves between the two widths.
@MainActor
final class VerticalTabsView: NSView {
    enum Metrics {
        static let expandedWidth = VerticalTabsSettings().width
        static let railWidth: CGFloat = 56
        static let rowHeight: CGFloat = 40
        static let listInset: CGFloat = 8
        static let pageX = (railWidth - DocumentTabIcon.pageSize.width) / 2
        static let textX = pageX + DocumentTabIcon.pageSize.width + 10
        static let closeSide: CGFloat = 22
        static let closeInset = listInset + 5
        static let resizeEdge: CGFloat = 6
    }

    weak var delegate: VerticalTabsViewDelegate?

    var styleSheet: StyleSheet {
        didSet { applyStyle() }
    }

    /// The edge the page is on, which gets the separating hairline.
    var side: VerticalTabsSettings.Side = .left {
        didSet {
            needsDisplay = true
            needsLayout = true
        }
    }

    /// How wide the list is with its names showing. Rows are laid out to this
    /// whatever the current width, so collapsing clips a name in place.
    var expandedWidth = Metrics.expandedWidth {
        didSet { if expandedWidth != oldValue { refreshAllRows() } }
    }

    var canResize = true {
        didSet { if canResize != oldValue { resizeEdge.isHidden = !canResize } }
    }

    private(set) var tabs: [DocumentTab] = []
    private(set) var activeID: DocumentTab.ID?
    private(set) var isCollapsed = false

    let table = VerticalTabsTableView()
    private lazy var scroll = PanelList.makeScrollView(documentView: table)
    private let newTabButton: NewTabButton
    private let resizeEdge = ResizeEdge()
    private var hoveredRow = -1 {
        didSet {
            guard hoveredRow != oldValue else { return }
            refreshRow(oldValue)
            refreshRow(hoveredRow)
        }
    }

    private static let dragType = NSPasteboard.PasteboardType("com.ezzy.downright.document-tab")
    private weak static var lastKeyList: VerticalTabsView?
    private var keyObserver: NSObjectProtocol?

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        newTabButton = NewTabButton(styleSheet: styleSheet)
        super.init(frame: .zero)
        clipsToBounds = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tab"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = .zero
        table.rowHeight = Metrics.rowHeight
        table.focusRingType = .none
        table.draggingDestinationFeedbackStyle = .gap
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.registerForDraggedTypes([Self.dragType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.onKey = { [weak self] in self?.handle(key: $0) ?? false }
        table.onMenu = { [weak self] row in
            guard let self, let tab = self.tabs.element(at: row) else { return nil }
            return self.delegate?.verticalTabs(self, menuFor: tab.id)
        }
        table.onHover = { [weak self] in self?.hoveredRow = $0 }
        table.onFocusChange = { [weak self] in self?.refreshAllRows() }
        table.setAccessibilityLabel(L10n.tr("Open documents"))

        // Overlay always: a legacy scroller would cover the collapsed icons.
        scroll.scrollerStyle = .overlay
        scroll.contentInsets = NSEdgeInsets(top: Metrics.listInset, left: 0, bottom: Metrics.listInset, right: 0)
        addSubview(scroll)
        newTabButton.menuProvider = { [weak self] in
            guard let self else { return nil }
            return self.delegate?.verticalTabsNewTabMenu(self)
        }
        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(newTabButton)
        resizeEdge.onDrag = { [weak self] in self?.resize(to: $0, isFinal: $1) }
        resizeEdge.onReset = { [weak self] in
            guard let self else { return }
            self.delegate?.verticalTabsResetWidth(self)
        }
        addSubview(resizeEdge)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: newTabButton.topAnchor),
            newTabButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            newTabButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            newTabButton.heightAnchor.constraint(equalToConstant: Metrics.rowHeight),
            newTabButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.listInset),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Vertical tabs"))
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = window.map { window in
            NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowBecameKey() }
            }
        }
    }

    override func layout() {
        super.layout()
        table.sizeLastColumnToFit()
        resizeEdge.frame = NSRect(
            x: side == .left ? bounds.maxX - Metrics.resizeEdge : 0, y: 0,
            width: Metrics.resizeEdge, height: bounds.height - safeAreaInsets.top
        )
    }

    private func resize(to windowX: CGFloat, isFinal: Bool) {
        let x = convert(NSPoint(x: windowX, y: 0), from: nil).x
        delegate?.verticalTabs(self, resizeTo: side == .left ? x : bounds.width - x, isFinal: isFinal)
    }

    // MARK: - Contents

    func update(tabs newTabs: [DocumentTab], activeID newActive: DocumentTab.ID, animated: Bool) {
        guard newTabs != tabs || newActive != activeID else { return }
        let changes = newTabs.map(\.id).difference(from: tabs.map(\.id))
        // Row animations need a table that already counted its rows.
        let animated = animated && !tabs.isEmpty
        tabs = newTabs
        activeID = newActive
        if !changes.isEmpty { hoveredRow = -1 }
        if !changes.isEmpty, animated {
            Motion.run(reduceMotion: false, duration: Motion.standard) { _ in
                table.beginUpdates()
                for change in changes {
                    switch change {
                    case .remove(let offset, _, _): table.removeRows(at: [offset], withAnimation: [.effectFade, .slideUp])
                    case .insert(let offset, _, _): table.insertRows(at: [offset], withAnimation: [.effectFade, .slideUp])
                    }
                }
                table.endUpdates()
            }
        } else if !changes.isEmpty {
            table.reloadData()
        }
        table.selectRowIndexes(activeRow.map { [$0] } ?? [], byExtendingSelection: false)
        refreshAllRows()
        if !changes.isEmpty { revealActiveRow() }
    }

    func setCollapsed(_ collapsed: Bool) {
        guard collapsed != isCollapsed else { return }
        isCollapsed = collapsed
        newTabButton.isCollapsed = collapsed
        refreshAllRows()
    }

    private var activeRow: Int? { tabs.firstIndex { $0.id == activeID } }

    func revealActiveRow() {
        guard let activeRow, table.numberOfRows > activeRow else { return }
        layoutSubtreeIfNeeded()
        table.scrollRowToVisible(activeRow)
    }

    /// Every window in a tab group draws its own list. Taking the scroll
    /// position from the one the reader just left makes them look like one.
    private func windowBecameKey() {
        if let last = Self.lastKeyList, last !== self, let group = window?.tabGroup,
           last.window?.tabGroup === group {
            scroll.contentView.scroll(to: last.scroll.contentView.bounds.origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        Self.lastKeyList = self
        revealActiveRow()
        table.updateHover()
    }

    private func refreshAllRows() {
        for row in 0..<table.numberOfRows { refreshRow(row) }
    }

    private func refreshRow(_ row: Int) {
        guard let tab = tabs.element(at: row), row < table.numberOfRows else { return }
        let isActive = tab.id == activeID
        if let rowView = table.rowView(atRow: row, makeIfNecessary: false) as? VerticalTabRowView {
            configure(rowView, row: row, isActive: isActive)
        }
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalTabCell {
            configure(cell, tab: tab, row: row, isActive: isActive)
        }
    }

    private func configure(_ rowView: VerticalTabRowView, row: Int, isActive: Bool) {
        rowView.styleSheet = styleSheet
        rowView.isHovered = row == hoveredRow
        rowView.showsFocus = isActive && table.window?.firstResponder === table
    }

    private func configure(_ cell: VerticalTabCell, tab: DocumentTab, row: Int, isActive: Bool) {
        cell.onClose = { [weak self] in
            guard let self else { return }
            self.delegate?.verticalTabs(self, close: tab.id)
        }
        cell.onPress = { [weak self] in
            guard let self else { return }
            self.delegate?.verticalTabs(self, select: tab.id, keepingListFocus: false)
        }
        cell.configure(
            tab, styleSheet: styleSheet, isActive: isActive,
            isHovered: row == hoveredRow, isCollapsed: isCollapsed, expandedWidth: expandedWidth
        )
    }

    // MARK: - Input

    @objc private func rowClicked() {
        guard let tab = tabs.element(at: table.clickedRow) else { return }
        delegate?.verticalTabs(self, select: tab.id, keepingListFocus: false)
    }

    private func handle(key: String) -> Bool {
        guard let activeRow else { return false }
        switch key {
        case "up", "down":
            if let tab = tabs.element(at: activeRow + (key == "up" ? -1 : 1)) {
                delegate?.verticalTabs(self, select: tab.id, keepingListFocus: true)
            }
            return true
        case "return", "space", "escape":
            delegate?.verticalTabs(self, select: tabs[activeRow].id, keepingListFocus: false)
            return true
        default:
            return false
        }
    }

    // MARK: - Drawing

    static func fill(_ styleSheet: StyleSheet) -> NSColor {
        guard !styleSheet.increaseContrast else { return styleSheet.background }
        return styleSheet.background.blended(withFraction: 0.035, of: styleSheet.text) ?? styleSheet.background
    }

    private func applyStyle() {
        needsDisplay = true
        newTabButton.styleSheet = styleSheet
        refreshAllRows()
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.fill(styleSheet).setFill()
        bounds.fill()
        (styleSheet.increaseContrast ? styleSheet.textSecondary : styleSheet.rule).setFill()
        NSRect(
            x: side == .left ? bounds.maxX - PanelMetrics.hairline : bounds.minX, y: bounds.minY,
            // Short of the titlebar, whose glass would show it through.
            width: PanelMetrics.hairline, height: bounds.height - safeAreaInsets.top
        ).fill()
    }
}

// MARK: - Table

extension VerticalTabsView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { tabs.count }

    /// The selection is whichever document this window shows; picking another
    /// brings that window forward instead.
    func selectionShouldChange(in tableView: NSTableView) -> Bool { false }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("verticalTabRow")
        let view = tableView.makeView(withIdentifier: identifier, owner: self) as? VerticalTabRowView
            ?? VerticalTabRowView(styleSheet: styleSheet)
        view.identifier = identifier
        configure(view, row: row, isActive: tabs.element(at: row)?.id == activeID)
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tab = tabs.element(at: row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("verticalTabCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? VerticalTabCell ?? VerticalTabCell()
        cell.identifier = identifier
        configure(cell, tab: tab, row: row, isActive: tab.id == activeID)
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let tab = tabs.element(at: row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(UInt(bitPattern: tab.id)), forType: Self.dragType)
        return item
    }

    func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet
    ) {
        // Dropped outside, the tab becomes a window there. An image that flies
        // back to the list first would say the drop failed.
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo,
        proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard draggedID(info.draggingPasteboard) != nil else { return [] }
        if operation == .on { tableView.setDropRow(row, dropOperation: .above) }
        return .move
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
        row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let id = draggedID(info.draggingPasteboard) else { return false }
        return delegate?.verticalTabs(self, move: id, to: dropIndex(of: id, above: row)) ?? false
    }

    func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
        guard operation.isEmpty, NSApp.currentEvent?.type != .keyDown,
              let window, !window.frame.contains(screenPoint),
              let id = draggedID(session.draggingPasteboard) else { return }
        delegate?.verticalTabs(self, tearOff: id, at: screenPoint)
    }

    /// Where a tab lands when it is dropped above `row`. Its own row leaves
    /// the list first, so everything below that moves up one.
    func dropIndex(of id: DocumentTab.ID, above row: Int) -> Int {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return row }
        return row > from ? row - 1 : row
    }

    /// Compared, never dereferenced: the pasteboard is another process's word.
    private func draggedID(_ pasteboard: NSPasteboard) -> DocumentTab.ID? {
        guard let text = pasteboard.string(forType: Self.dragType) else { return nil }
        return NSApp.windows.map(ObjectIdentifier.init).first { String(UInt(bitPattern: $0)) == text }
    }
}

/// Keeps the pointer from taking focus out of the document, and the arrow
/// keys from moving the selection before the window has changed.
final class VerticalTabsTableView: NSTableView {
    var onKey: ((String) -> Bool)?
    var onMenu: ((Int) -> NSMenu?)?
    var onHover: ((Int) -> Void)?
    var onFocusChange: (() -> Void)?
    private var hoverTracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { NSApp.currentEvent?.type != .leftMouseDown }

    override func becomeFirstResponder() -> Bool {
        defer { DispatchQueue.main.async { [weak self] in self?.onFocusChange?() } }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { DispatchQueue.main.async { [weak self] in self?.onFocusChange?() } }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        if let key = KeyBinding.key(for: event), onKey?(key) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(
            &hoverTracking,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect]
        )
        updateHover()
    }

    override func mouseEntered(with event: NSEvent) { updateHover() }
    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { onHover?(-1) }

    func updateHover() {
        guard let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        onHover?(visibleRect.contains(point) ? row(at: point) : -1)
    }
}

// MARK: - Row

final class VerticalTabRowView: NSTableRowView {
    var styleSheet: StyleSheet { didSet { needsDisplay = true } }
    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    var showsFocus = false { didSet { if showsFocus != oldValue { needsDisplay = true } } }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected else { return }
        Self.drawSurface(in: bounds, styleSheet.text.withAlphaComponent(styleSheet.increaseContrast ? 0.12 : 0.055))
    }

    /// Quiet, because the icon carries the accent: the page beside the list is
    /// the selection, and a blue slab would outshout it.
    override func drawSelection(in dirtyRect: NSRect) {
        Self.drawSurface(
            in: bounds,
            styleSheet.increaseContrast ? styleSheet.selection : styleSheet.text.withAlphaComponent(0.08)
        )
        guard showsFocus || styleSheet.increaseContrast else { return }
        styleSheet.accent.setStroke()
        let outline = NSBezierPath(
            roundedRect: bounds.insetBy(dx: VerticalTabsView.Metrics.listInset + 1, dy: 2),
            xRadius: PanelMetrics.rowSurfaceRadius - 1, yRadius: PanelMetrics.rowSurfaceRadius - 1
        )
        outline.lineWidth = 2
        outline.stroke()
    }

    static func drawSurface(in bounds: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: VerticalTabsView.Metrics.listInset, dy: 1),
            xRadius: PanelMetrics.rowSurfaceRadius, yRadius: PanelMetrics.rowSurfaceRadius
        ).fill()
    }
}

// MARK: - Cell

final class VerticalTabCell: NSTableCellView {
    private typealias Metrics = VerticalTabsView.Metrics

    var onPress: (() -> Void)?
    var onClose: (() -> Void)?

    private let icon = DocumentTabIcon()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let folderLabel = NSTextField(labelWithString: "")
    private var expandedWidth = Metrics.expandedWidth
    private var name = ""
    private lazy var closeAction = ButtonAction { [weak self] in self?.onClose?() }
    private lazy var closeButton = PanelButton.symbol(
        "xmark", label: L10n.tr("Close Tab"), action: closeAction, pointSize: 9, weight: .semibold
    )

    init() {
        super.init(frame: .zero)
        nameLabel.isSelectable = false
        nameLabel.cell?.truncatesLastVisibleLine = true
        folderLabel.font = .systemFont(ofSize: 10.5)
        folderLabel.lineBreakMode = .byTruncatingHead
        closeButton.translatesAutoresizingMaskIntoConstraints = true
        for view in [icon, nameLabel, folderLabel, closeButton] as [NSView] {
            addSubview(view)
            view.setAccessibilityElement(false)
        }
        // A button speaks through its cell. Closing is an action of the row.
        closeButton.cell?.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func configure(
        _ tab: DocumentTab, styleSheet: StyleSheet, isActive: Bool,
        isHovered: Bool, isCollapsed: Bool, expandedWidth: CGFloat
    ) {
        self.expandedWidth = expandedWidth
        icon.configure(tab, styleSheet: styleSheet, isActive: isActive)
        name = tab.displayName
        nameLabel.stringValue = name
        nameLabel.font = .systemFont(ofSize: 12.5, weight: isActive ? .semibold : .regular)
        // A long name takes the line a folder would have.
        nameLabel.maximumNumberOfLines = tab.folder == nil ? 2 : 1
        nameLabel.lineBreakMode = tab.folder == nil ? .byWordWrapping : .byTruncatingMiddle
        nameLabel.textColor = isActive || isHovered || styleSheet.increaseContrast
            ? styleSheet.text : styleSheet.text.withAlphaComponent(0.8)
        nameLabel.isHidden = isCollapsed
        folderLabel.stringValue = tab.folder ?? ""
        folderLabel.isHidden = isCollapsed || tab.folder == nil
        folderLabel.textColor = styleSheet.increaseContrast ? styleSheet.text : styleSheet.textSecondary
        closeButton.isHidden = isCollapsed || !isHovered
        closeButton.contentTintColor = styleSheet.text

        // The rail shows no names, so there the tip has to say one.
        toolTip = [isCollapsed || tab.path == nil ? tab.name : nil, tab.path]
            .compactMap { $0 }.joined(separator: "\n")
        setAccessibilityLabel([tab.name, tab.folder].compactMap { $0 }.joined(separator: ", "))
        setAccessibilityValue(tab.isEdited ? L10n.tr("Edited") : nil)
        setAccessibilitySelected(isActive)
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: L10n.tr("Close Tab")) { [weak self] in
                self?.onClose?()
                return true
            },
        ])
        needsLayout = true
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    /// Placed from the expanded width whatever the current one, so collapsing
    /// clips the row instead of squeezing and re-truncating it.
    override func layout() {
        super.layout()
        let middle = bounds.midY
        let page = DocumentTabIcon.pageSize
        icon.frame = NSRect(
            x: Metrics.pageX, y: middle - page.height / 2, width: page.width, height: page.height
        ).insetBy(dx: -DocumentTabIcon.overhang, dy: -DocumentTabIcon.overhang)
        closeButton.frame = NSRect(
            x: expandedWidth - Metrics.closeInset - Metrics.closeSide, y: middle - Metrics.closeSide / 2,
            width: Metrics.closeSide, height: Metrics.closeSide
        )
        // The close button's room is always kept, so hovering a long name
        // doesn't re-wrap it.
        let width = closeButton.frame.minX - 4 - Metrics.textX
        let fit = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        if nameLabel.maximumNumberOfLines > 1 { shortenName(toFit: fit) }
        let nameHeight = ceil(nameLabel.cell?.cellSize(forBounds: fit).height ?? 0)
        let folderHeight = folderLabel.stringValue.isEmpty ? 0 : ceil(folderLabel.intrinsicContentSize.height)
        nameLabel.frame = NSRect(
            x: Metrics.textX, y: middle - (nameHeight + folderHeight) / 2, width: width, height: nameHeight
        )
        folderLabel.frame = NSRect(x: Metrics.textX, y: nameLabel.frame.maxY, width: width, height: folderHeight)
    }

    /// Takes the middle out of a name too long for its lines. Names that start
    /// alike, as drafts and dated notes do, differ at the end.
    private func shortenName(toFit bounds: NSRect) {
        let lines = nameLabel.maximumNumberOfLines
        nameLabel.maximumNumberOfLines = 0
        defer { nameLabel.maximumNumberOfLines = lines }
        let tall = NSRect(x: 0, y: 0, width: bounds.width, height: .greatestFiniteMagnitude)
        func fits(_ text: String) -> Bool {
            nameLabel.stringValue = text
            return nameLabel.cell.map { $0.cellSize(forBounds: tall).height <= bounds.height } ?? true
        }
        guard !fits(name) else { return }
        var kept = name.count
        repeat { kept -= 1 } while kept > 2
            && !fits("\(name.prefix(kept - kept / 2))…\(name.suffix(kept / 2))")
    }

    override var draggingImageComponents: [NSDraggingImageComponent] {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return super.draggingImageComponents }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let component = NSDraggingImageComponent(key: .icon)
        component.contents = image
        component.frame = bounds
        return [component]
    }
}

// MARK: - New tab

/// The last row: not a document, so it stays out of the table and its drags.
private final class NewTabButton: NSButton {
    private typealias Metrics = VerticalTabsView.Metrics

    var menuProvider: (() -> NSMenu?)?
    var styleSheet: StyleSheet { didSet { needsDisplay = true } }
    var isCollapsed = false { didSet { needsDisplay = true } }
    private var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    private var hoverTracking: NSTrackingArea?

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)
        isBordered = false
        title = L10n.tr("New Tab")
        target = self
        action = #selector(showMenu)
        sendAction(on: .leftMouseDown)
        toolTip = title
        setAccessibilityLabel(title)
        // Not a plain button: every button in the list is a document.
        setAccessibilityRole(.menuButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func showMenu() {
        guard let menu = menuProvider?() else { return }
        isHovered = true
        menu.popUp(positioning: nil, at: NSPoint(x: Metrics.listInset, y: 0), in: self)
        isHovered = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(&hoverTracking, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func drawFocusRingMask() {
        VerticalTabRowView.drawSurface(in: bounds, .black)
    }

    override func draw(_ dirtyRect: NSRect) {
        let contrast = styleSheet.increaseContrast
        if isHovered {
            VerticalTabRowView.drawSurface(in: bounds, styleSheet.text.withAlphaComponent(contrast ? 0.12 : 0.055))
        }
        let color = isHovered || contrast ? styleSheet.text : styleSheet.textSecondary
        let plus = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?.withSymbolConfiguration(
            .init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [color]))
        )
        if let plus {
            plus.draw(in: NSRect(
                x: Metrics.railWidth / 2 - plus.size.width / 2, y: bounds.midY - plus.size.height / 2,
                width: plus.size.width, height: plus.size.height
            ))
        }
        guard !isCollapsed else { return }
        let text = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: color,
        ])
        // A label insets its text by this much.
        text.draw(at: NSPoint(x: Metrics.textX + 2, y: bounds.midY - text.size().height / 2))
    }
}

// MARK: - Resizing

/// The list's edge with the page.
private final class ResizeEdge: NSView {
    /// The pointer's place across the window, and whether it was let go.
    var onDrag: ((CGFloat, Bool) -> Void)?
    var onReset: (() -> Void)?
    private var didDrag = false

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        didDrag = false
        if event.clickCount == 2 { onReset?() }
    }

    override func mouseDragged(with event: NSEvent) {
        didDrag = true
        onDrag?(event.locationInWindow.x, false)
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag { onDrag?(event.locationInWindow.x, true) }
    }
}
