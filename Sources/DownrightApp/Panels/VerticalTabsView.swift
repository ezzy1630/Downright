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
}

/// The vertical list of this window's tabs. Collapsed, it is the same list
/// clipped to its icons: nothing in a row moves between the two widths.
@MainActor
final class VerticalTabsView: NSView {
    enum Metrics {
        static let expandedWidth: CGFloat = 232
        static let railWidth: CGFloat = 56
        static let rowHeight: CGFloat = 38
        static let listInset: CGFloat = 8
        static let pageSize = NSSize(width: 20, height: 24)
        static let pageX = (railWidth - pageSize.width) / 2
        static let textX = pageX + pageSize.width + 10
        static let closeSide: CGFloat = 22
        static let closeX = expandedWidth - listInset - closeSide - 5
        static let dotSide: CGFloat = 7
    }

    weak var delegate: VerticalTabsViewDelegate?

    var styleSheet: StyleSheet {
        didSet { applyStyle() }
    }

    /// The edge the page is on, which gets the separating hairline.
    var side: VerticalTabsSettings.Side = .left {
        didSet { needsDisplay = true }
    }

    private(set) var tabs: [DocumentTab] = []
    private(set) var activeID: DocumentTab.ID?
    private(set) var isCollapsed = false

    let table = VerticalTabsTableView()
    private lazy var scroll = PanelList.makeScrollView(documentView: table)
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
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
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

    func setCollapsed(_ collapsed: Bool, animated: Bool) {
        guard collapsed != isCollapsed else { return }
        isCollapsed = collapsed
        // Collapsing clips the names at once; expanding fades them in.
        let animated = animated && !collapsed
        Motion.run(reduceMotion: !animated, duration: Motion.standard) { _ in
            refreshAllRows(animated: animated)
        }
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

    private func refreshAllRows(animated: Bool = false) {
        for row in 0..<table.numberOfRows { refreshRow(row, animated: animated) }
    }

    private func refreshRow(_ row: Int, animated: Bool = false) {
        guard let tab = tabs.element(at: row), row < table.numberOfRows else { return }
        let isActive = tab.id == activeID
        if let rowView = table.rowView(atRow: row, makeIfNecessary: false) as? VerticalTabRowView {
            configure(rowView, row: row, isActive: isActive)
        }
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? VerticalTabCell {
            configure(cell, tab: tab, row: row, isActive: isActive, animated: animated)
        }
    }

    private func configure(_ rowView: VerticalTabRowView, row: Int, isActive: Bool) {
        rowView.styleSheet = styleSheet
        rowView.isHovered = row == hoveredRow
        rowView.showsFocus = isActive && table.window?.firstResponder === table
    }

    private func configure(_ cell: VerticalTabCell, tab: DocumentTab, row: Int, isActive: Bool, animated: Bool) {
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
            isHovered: row == hoveredRow, isCollapsed: isCollapsed, animated: animated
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
        configure(cell, tab: tab, row: row, isActive: tab.id == activeID, animated: false)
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

    private var surface: NSBezierPath {
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: VerticalTabsView.Metrics.listInset, dy: 1),
            xRadius: PanelMetrics.rowSurfaceRadius, yRadius: PanelMetrics.rowSurfaceRadius
        )
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected else { return }
        styleSheet.text.withAlphaComponent(styleSheet.increaseContrast ? 0.12 : 0.055).setFill()
        surface.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        styleSheet.selection.setFill()
        surface.fill()
        guard showsFocus || styleSheet.increaseContrast else { return }
        styleSheet.accent.setStroke()
        let outline = NSBezierPath(
            roundedRect: bounds.insetBy(dx: VerticalTabsView.Metrics.listInset + 1, dy: 2),
            xRadius: PanelMetrics.rowSurfaceRadius - 1, yRadius: PanelMetrics.rowSurfaceRadius - 1
        )
        outline.lineWidth = 2
        outline.stroke()
    }
}

// MARK: - Cell

final class VerticalTabCell: NSTableCellView {
    private typealias Metrics = VerticalTabsView.Metrics

    var onPress: (() -> Void)?
    var onClose: (() -> Void)?

    private let page = DocumentPageIcon()
    private let nameLabel = NSTextField(labelWithString: "")
    private let folderLabel = NSTextField(labelWithString: "")
    private let dot = EditedDot()
    private lazy var closeAction = ButtonAction { [weak self] in self?.onClose?() }
    private lazy var closeButton = PanelButton.symbol(
        "xmark", label: L10n.tr("Close Tab"), action: closeAction, pointSize: 9, weight: .semibold
    )

    init() {
        super.init(frame: .zero)
        nameLabel.font = .systemFont(ofSize: 12.5)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.font = .systemFont(ofSize: 10.5)
        folderLabel.lineBreakMode = .byTruncatingHead
        closeButton.translatesAutoresizingMaskIntoConstraints = true
        for view in [page, nameLabel, folderLabel, dot, closeButton] as [NSView] {
            addSubview(view)
            view.setAccessibilityElement(false)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func configure(
        _ tab: DocumentTab, styleSheet: StyleSheet, isActive: Bool,
        isHovered: Bool, isCollapsed: Bool, animated: Bool
    ) {
        page.configure(
            monogram: tab.monogram, styleSheet: styleSheet,
            isActive: isActive, isEdited: tab.isEdited && isCollapsed
        )
        nameLabel.stringValue = tab.name
        nameLabel.textColor = isActive || isHovered || styleSheet.increaseContrast
            ? styleSheet.text : styleSheet.textSecondary
        folderLabel.stringValue = tab.folder ?? ""
        folderLabel.isHidden = tab.folder == nil
        folderLabel.textColor = styleSheet.increaseContrast ? styleSheet.text : styleSheet.textSecondary
        closeButton.isHidden = isCollapsed || !isHovered
        closeButton.contentTintColor = styleSheet.text
        dot.isHidden = isCollapsed || isHovered || !tab.isEdited
        dot.color = styleSheet.accent

        for label in [nameLabel, folderLabel] {
            let alpha: CGFloat = isCollapsed ? 0 : 1
            if animated { label.animator().alphaValue = alpha } else { label.alphaValue = alpha }
        }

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
        let badge = DocumentPageIcon.badgeOverhang
        page.frame = NSRect(
            x: Metrics.pageX - badge, y: middle - Metrics.pageSize.height / 2 - badge,
            width: Metrics.pageSize.width + 2 * badge, height: Metrics.pageSize.height + 2 * badge
        )
        closeButton.frame = NSRect(
            x: Metrics.closeX, y: middle - Metrics.closeSide / 2,
            width: Metrics.closeSide, height: Metrics.closeSide
        )
        dot.frame = NSRect(
            x: closeButton.frame.midX - Metrics.dotSide / 2, y: middle - Metrics.dotSide / 2,
            width: Metrics.dotSide, height: Metrics.dotSide
        )
        // The close button's room is always kept, so hovering a long name
        // doesn't re-truncate it.
        let width = Metrics.closeX - 4 - Metrics.textX
        let nameHeight = ceil(nameLabel.intrinsicContentSize.height)
        let folderHeight = folderLabel.isHidden ? 0 : ceil(folderLabel.intrinsicContentSize.height)
        nameLabel.frame = NSRect(
            x: Metrics.textX, y: middle - (nameHeight + folderHeight) / 2, width: width, height: nameHeight
        )
        folderLabel.frame = NSRect(x: Metrics.textX, y: nameLabel.frame.maxY, width: width, height: folderHeight)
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

/// "This document has unsaved changes", in the place its close button appears.
private final class EditedDot: NSView {
    var color = NSColor.controlAccentColor { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// A small page carrying the document's initials.
private final class DocumentPageIcon: NSView {
    /// Room around the page for the unsaved badge on its corner.
    static let badgeOverhang: CGFloat = 4

    private var monogram = ""
    private var styleSheet = StyleSheet.current
    private var isActive = false
    private var isEdited = false

    func configure(monogram: String, styleSheet: StyleSheet, isActive: Bool, isEdited: Bool) {
        self.monogram = monogram
        self.styleSheet = styleSheet
        self.isActive = isActive
        self.isEdited = isEdited
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let overhang = Self.badgeOverhang
        let page = bounds.insetBy(dx: overhang + 0.5, dy: overhang + 0.5)
        let radius: CGFloat = 3.5
        let fold: CGFloat = 5.5
        let outline = NSBezierPath()
        outline.move(to: NSPoint(x: page.minX + radius, y: page.minY))
        outline.line(to: NSPoint(x: page.maxX - fold, y: page.minY))
        outline.line(to: NSPoint(x: page.maxX, y: page.minY + fold))
        outline.appendArc(from: NSPoint(x: page.maxX, y: page.maxY), to: NSPoint(x: page.minX, y: page.maxY), radius: radius)
        outline.appendArc(from: NSPoint(x: page.minX, y: page.maxY), to: NSPoint(x: page.minX, y: page.minY), radius: radius)
        outline.appendArc(from: NSPoint(x: page.minX, y: page.minY), to: NSPoint(x: page.maxX, y: page.minY), radius: radius)
        outline.close()

        (isActive ? styleSheet.accent : styleSheet.surface).setFill()
        outline.fill()
        let edge = isActive ? styleSheet.accent
            : styleSheet.increaseContrast ? styleSheet.textSecondary
            : styleSheet.textFaint.withAlphaComponent(0.55)
        edge.setStroke()
        outline.stroke()

        let corner = NSBezierPath()
        corner.move(to: NSPoint(x: page.maxX - fold, y: page.minY))
        corner.line(to: NSPoint(x: page.maxX - fold, y: page.minY + fold))
        corner.line(to: NSPoint(x: page.maxX, y: page.minY + fold))
        corner.lineJoinStyle = .round
        (isActive ? styleSheet.onAccent.withAlphaComponent(0.6) : edge).setStroke()
        corner.stroke()

        let size: CGFloat = monogram.count > 1 ? 8.5 : 10.5
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
        let text = NSAttributedString(string: monogram, attributes: [
            .font: font,
            .foregroundColor: isActive ? styleSheet.onAccent : styleSheet.textSecondary,
        ])
        let extent = text.size()
        text.draw(at: NSPoint(x: page.midX - extent.width / 2, y: page.midY + 2 - extent.height / 2))

        guard isEdited else { return }
        let badge = NSRect(x: page.maxX - 4, y: page.minY - 3.5, width: 8, height: 8)
        (isActive ? styleSheet.selection : VerticalTabsView.fill(styleSheet)).setFill()
        NSBezierPath(ovalIn: badge.insetBy(dx: -1.5, dy: -1.5)).fill()
        styleSheet.accent.setFill()
        NSBezierPath(ovalIn: badge).fill()
    }
}
