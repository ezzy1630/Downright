import AppKit
import MarkdownCore
import MarkdownRender

@MainActor
protocol TaskPanelDelegate: AnyObject {
    func taskPanel(_ panel: TaskPanelView, didToggleTaskAt markOffset: Int)
    func taskPanel(_ panel: TaskPanelView, didSelectTaskAt contentOffset: Int)
    func taskPanel(_ panel: TaskPanelView, didRequestNewTask text: String, headingIndex: Int?)
    func taskPanel(_ panel: TaskPanelView, didMoveTask taskIndex: Int, before targetIndex: Int?)
}
final class TaskPanelView: NSView, PanelSurface, FloatingContentMeasuring {
    weak var delegate: TaskPanelDelegate?
    var onClose: (() -> Void)?
    var onContentSizeChange: (() -> Void)?
    var onImmediateContentSizeChange: (() -> Void)?

    var styleSheet: StyleSheet {
        didSet {
            sectionBar.styleSheet = styleSheet
            undoPill.styleSheet = styleSheet
            applyStyle()
        }
    }

    private var storedTasks: [TaskItem] = []
    private var storedHeadings: [HeadingNode] = []
    var tasks: [TaskItem] {
        get { storedTasks }
        set { update(tasks: newValue, headings: headings) }
    }
    var headings: [HeadingNode] {
        get { storedHeadings }
        set { update(tasks: tasks, headings: newValue) }
    }

    func update(tasks: [TaskItem], headings: [HeadingNode]) {
        storedTasks = tasks
        storedHeadings = headings
        reload()
    }

    var progress: (done: Int, total: Int) { (worklist.doneCount, worklist.totalCount) }
    var preferredWidth: CGFloat { 300 }

    /// The height the current content wants at its current width. NSTableView's
    /// document view expands to its clip view when the rows are short, so its
    /// bounds are a viewport measurement, not a content measurement. Sum the
    /// row model's actual heights instead, then add the list insets and panel
    /// chrome. The floating host applies the ceiling after this honest read.
    var fittedContentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        let measuredRows = buildRows()
        if rows != measuredRows {
            rows = measuredRows
            table.reloadData()
        }
        let width = measurementWidth(tableWidth: table.bounds.width)
        let listHeight = rows.isEmpty
            ? TaskPanelView.emptyStateContentHeight(emptyState: emptyState)
            : rows.indices.reduce(CGFloat.zero) { total, row in
                total + rowHeight(row, width: width)
            }
        let insets = scroll.contentInsets
        let footerClearance = max(baseScrollBottomInset, insets.bottom) + 4
        let sectionMapHeight = showsSectionHeaders
            ? sectionBar.intrinsicContentSize.height
            : 0
        return sectionMapHeight
            + insets.top + listHeight + footerClearance
    }

    static func emptyStateContentHeight(emptyState: PanelEmptyStateView) -> CGFloat {
        emptyState.fittingSize.height
            + 10
            + 28
            + 20
    }

    var visibleTaskCountForTesting: Int {
        rows.reduce(into: 0) { count, row in
            if case .task = row { count += 1 }
        }
    }
    var pileRowCountForTesting: Int {
        rows.reduce(into: 0) { count, row in
            if case .pile = row { count += 1 }
        }
    }
    var statusLineForTesting: String { worklist.statusLine }
    var captionForTesting: String { worklist.countLine }
    var rowCountForTesting: Int { rows.count }
    var contentDocumentHeightForTesting: CGFloat { scroll.documentView?.bounds.height ?? 0 }
    var contentViewportHeightForTesting: CGFloat { scroll.contentView.bounds.height }
    var measuredListHeightForTesting: CGFloat {
        let width = measurementWidth(tableWidth: table.bounds.width)
        return rows.isEmpty
            ? TaskPanelView.emptyStateContentHeight(emptyState: emptyState)
            : rows.indices.reduce(CGFloat.zero) { $0 + rowHeight($1, width: width) }
    }

    private func measurementWidth(tableWidth: CGFloat) -> CGFloat {
        if tableWidth > 1 { return tableWidth }
        if bounds.width > 1 { return bounds.width }
        return preferredWidth
    }
    var emptyAddButtonForTesting: NSButton { emptyAddButton }
    var quickAddEditingForTesting: Bool { editingAddSection != nil }
    func performAddRowAccessibilityPressForTesting() -> Bool {
        guard let row = rows.firstIndex(where: {
            if case .add = $0 { return true }
            return false
        }) else { return false }
        return (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TaskAddRowView)?
            .accessibilityPerformPress() ?? false
    }
    func commitNewTaskForTesting(_ text: String) { commitNewTask(text) }
    var undoBottomInsetForTesting: CGFloat { scroll.contentInsets.bottom }
    var undoRequiredBottomInsetForTesting: CGFloat {
        baseScrollBottomInset + TaskUndoPillView.height + 12
    }
    var undoPillFrameForTesting: NSRect { undoPill.frame }
    var lastRowFrameForTesting: NSRect? {
        guard table.numberOfRows > 0 else { return nil }
        return table.convert(table.rect(ofRow: table.numberOfRows - 1), to: self)
    }
    func presentUndoForTesting(title: String = "Task") {
        undoPill.present(title: title)
        updateScrollInsetsForUndoPill()
    }
    func dismissUndoForTesting() {
        undoPill.dismiss(animated: false)
    }
    func setCompletedPileExpandedForTesting(_ expanded: Bool, section: Int) {
        let key = sectionKey(for: section)
        if expanded { expandedPiles.insert(key) } else { expandedPiles.remove(key) }
        reload()
    }

    private let sectionBar: TaskSectionBarView
    private let bottomFade = CAGradientLayer()
    private var scrollBelowSectionBar: NSLayoutConstraint!
    private var scrollAtTop: NSLayoutConstraint!
    private let table = PanelList.makeTableView(identifier: "tasks")
    private lazy var scroll = PanelList.makeScrollView(documentView: table)
    private let emptyState = PanelEmptyStateView()
    private let emptyAddButton = TaskImmediateActionButton(
        title: L10n.tr("Add Markdown Task"), target: nil, action: nil
    )
    private let undoPill = TaskUndoPillView()

    private enum Row: Equatable {
        case section(Int)
        case task(Int)
        case pile(Int)
        case add(Int)
    }

    private var worklist = TaskWorklist(tasks: [], headings: [])
    private var rows: [Row] = []
    private var lastSelectedRow: Int?
    private var measuredWidth: CGFloat = 0
    private var heightCache: [Int: CGFloat] = [:]
    private var collapsedSections: Set<Int> = []
    private var expandedPiles: Set<Int> = []
    private var editingAddSection: Int?
    private var pendingCompletionMark: Int?
    private var deferredRebuild: DispatchWorkItem?
    private var undoMarkOffset: Int?
    private let baseScrollBottomInset: CGFloat = 18
    /// Menu actions are target/action pairs; the menu holds no strong
    /// reference, so the panel does for the menu's lifetime.
    private var menuActions: [ButtonAction] = []

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        self.sectionBar = TaskSectionBarView(styleSheet: styleSheet)
        super.init(frame: .zero)

        buildHeader()
        buildTable()
        buildUndoPill()
        installChrome()
        applyStyle()
        reload()
        updateScrollInsetsForUndoPill()

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Tasks"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func buildHeader() {
        sectionBar.onSelectSegment = { [weak self] index in self?.revealSection(index) }
    }

    private func buildTable() {
        table.dataSource = self
        table.delegate = self
        table.selectionHighlightStyle = .none
        table.onActivate = { [weak self] in self?.jumpToSelection() }
        table.onKeyEvent = { [weak self] event in self?.handleQuickAddKey(event) ?? false }
        table.onRowMouseDown = { [weak self] row in
            guard let self, row >= 0, row < self.rows.count else { return false }
            guard case .add = self.rows[row] else { return false }
            self.beginNewTask()
            return true
        }
        table.onKeyDown = { [weak self] key in self?.handleListKey(key) ?? false }
        table.onMenu = { [weak self] row in self?.menu(forTableRow: row) }
        table.registerForDraggedTypes([.string])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        scroll.contentInsets = .init(
            top: 0, left: 0, bottom: baseScrollBottomInset, right: 0
        )
        scroll.contentView.wantsLayer = true
        bottomFade.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor,
        ]
        bottomFade.locations = [0, 0.86, 1]
        bottomFade.startPoint = CGPoint(x: 0.5, y: 0)
        bottomFade.endPoint = CGPoint(x: 0.5, y: 1)
        bottomFade.actions = ["bounds": NSNull(), "position": NSNull()]
    }

    private func buildUndoPill() {
        undoPill.onUndo = { [weak self] in self?.undoCompletion() }
        undoPill.onVisibilityChange = { [weak self] in self?.updateScrollInsetsForUndoPill() }
        undoPill.isHidden = true
    }

    private func updateScrollInsetsForUndoPill() {
        var insets = scroll.contentInsets
        let bottom = baseScrollBottomInset + (undoPill.isHidden
            ? 0
            : TaskUndoPillView.height + 12)
        guard insets.bottom != bottom else { return }
        insets.bottom = bottom
        scroll.contentInsets = insets
        onImmediateContentSizeChange?()
    }

    private func installChrome() {
        sectionBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sectionBar)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        undoPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(undoPill)

        let rail = TaskRowMetrics.contentInset
        scrollBelowSectionBar = scroll.topAnchor.constraint(equalTo: sectionBar.bottomAnchor)
        scrollAtTop = scroll.topAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            sectionBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: rail),
            sectionBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -rail),
            sectionBar.topAnchor.constraint(equalTo: topAnchor),

            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            undoPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            undoPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            undoPill.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            undoPill.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            undoPill.heightAnchor.constraint(equalToConstant: TaskUndoPillView.height),
        ])
        updateSectionChromeVisibility()

        emptyState.install(in: self, over: scroll, verticalBias: 0.88)

        emptyAddButton.bezelStyle = .rounded
        emptyAddButton.controlSize = .small
        emptyAddButton.font = PanelFont.system(12, weight: .semibold)
        emptyAddButton.image = NSImage(
            systemSymbolName: "plus",
            accessibilityDescription: L10n.tr("Add task")
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        emptyAddButton.imagePosition = .imageLeading
        emptyAddButton.target = self
        emptyAddButton.action = #selector(addTaskFromEmptyState(_:))
        emptyAddButton.setAccessibilityRole(.button)
        emptyAddButton.setAccessibilityLabel(L10n.tr("Add Markdown Task"))
        emptyAddButton.toolTip = L10n.tr("Insert a - [ ] checkbox into this document")
        emptyAddButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyAddButton)
        NSLayoutConstraint.activate([
            emptyAddButton.topAnchor.constraint(equalTo: emptyState.bottomAnchor, constant: 10),
            emptyAddButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyAddButton.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            emptyAddButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            emptyAddButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        emptyAddButton.isHidden = true
    }

    private func applyStyle() {
        if !emptyState.isHidden { configureEmptyState() }
        guard table.numberOfRows > 0 else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0 else { return }
        table.reloadData(
            forRowIndexes: IndexSet(
                integersIn: visible.location..<min(NSMaxRange(visible), table.numberOfRows)
            ),
            columnIndexes: IndexSet(integer: 0)
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styleSheet = .current
    }

    func reload() {
        worklist = TaskWorklist(tasks: tasks, headings: headings)
        heightCache.removeAll()
        updateSummary()
        updateSectionChromeVisibility()
        scheduleRowRebuild()
        updateAccessibility()
    }

    private func updateSectionChromeVisibility() {
        let visible = showsSectionHeaders
        sectionBar.isHidden = !visible
        scrollBelowSectionBar.isActive = visible
        scrollAtTop.isActive = !visible
    }

    override func layout() {
        super.layout()
        let clip = scroll.contentView
        let width = measurementWidth(tableWidth: table.bounds.width)
        let rowsHeight = rows.indices.reduce(CGFloat.zero) { total, row in
            total + rowHeight(row, width: width)
        }
        let overflows = rowsHeight > clip.bounds.height + 0.5
        if overflows {
            bottomFade.frame = clip.bounds
            clip.layer?.mask = bottomFade
        } else if clip.layer?.mask === bottomFade {
            clip.layer?.mask = nil
        }
    }

    private func updateSummary() {
        sectionBar.segments = worklist.segments
        updateEmptyState()
    }

    private func updateEmptyState() {
        let empty = worklist.totalCount == 0 && editingAddSection == nil
        if empty { configureEmptyState() }
        setEmptyChromeVisible(empty, animated: window != nil && !styleSheet.reduceMotion)
    }

    private var emptyChromeVisible = false

    private func setEmptyChromeVisible(_ visible: Bool, animated: Bool) {
        guard visible != emptyChromeVisible else { return }
        emptyChromeVisible = visible
        let chrome: [NSView] = [emptyState, emptyAddButton]
        if visible {
            for view in chrome {
                view.alphaValue = animated ? 0 : 1
                view.isHidden = false
            }
            guard animated else { return }
            Motion.run(reduceMotion: false, duration: Motion.standard, curve: .easeOut) { _ in
                for view in chrome { view.animator().alphaValue = 1 }
            }
        } else {
            guard animated else {
                for view in chrome {
                    view.isHidden = true
                    view.alphaValue = 1
                }
                return
            }
            Motion.run(reduceMotion: false, duration: Motion.standard, curve: .easeOut) { _ in
                for view in chrome { view.animator().alphaValue = 0 }
            } completion: { [weak self] in
                guard let self, !self.emptyChromeVisible else { return }
                for view in chrome {
                    view.isHidden = true
                    view.alphaValue = 1
                }
            }
        }
    }

    private func configureEmptyState() {
        emptyState.configure(
            symbol: "checklist",
            title: L10n.tr("No tasks yet"),
            subtitle: L10n.tr("Tasks are Markdown checkboxes. Add one here or type “- [ ]”."),
            styleSheet: styleSheet
        )
    }

    private func updateAccessibility() {
        if editingAddSection != nil {
            setAccessibilityValue(L10n.tr("New task title"))
        } else {
            setAccessibilityValue(worklist.statusLine.isEmpty ? L10n.tr("No tasks") : worklist.statusLine)
        }
    }

    private func sectionKey(for section: Int) -> Int {
        guard section >= 0, section < worklist.sections.count else { return -1 }
        return worklist.sections[section].headingIndex ?? -1
    }

    private var showsSectionHeaders: Bool { worklist.sections.count > 1 }

    private func buildRows() -> [Row] {
        var result: [Row] = []
        for (index, section) in worklist.sections.enumerated() {
            if showsSectionHeaders { result.append(.section(index)) }
            let collapsed = showsSectionHeaders && collapsedSections.contains(sectionKey(for: index))
            if !collapsed {
                for entry in section.openEntries { result.append(.task(entry.taskIndex)) }
                if !section.doneEntries.isEmpty {
                    let hasOpenWork = !section.openEntries.isEmpty
                    let expanded = expandedPiles.contains(sectionKey(for: index))
                    if hasOpenWork { result.append(.pile(index)) }
                    if !hasOpenWork || expanded {
                        for entry in section.doneEntries { result.append(.task(entry.taskIndex)) }
                    }
                }
            }
        }
        if !worklist.sections.isEmpty || editingAddSection != nil {
            result.append(.add(editingAddSection ?? preferredAddSection()))
        }
        return result
    }

    private func scheduleRowRebuild() {
        deferredRebuild?.cancel()
        deferredRebuild = nil
        guard let mark = pendingCompletionMark, window != nil, !styleSheet.reduceMotion else {
            pendingCompletionMark = nil
            rebuildRows(animated: window != nil)
            return
        }
        guard tasks.first(where: { $0.markRange.location == mark })?.isChecked == true else {
            pendingCompletionMark = nil
            rebuildRows(animated: window != nil)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingCompletionMark = nil
            self.deferredRebuild = nil
            self.rebuildRows(animated: true)
        }
        deferredRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
    }

    private func rebuildRows(animated: Bool) {
        let selectedTask = selectedTaskIndex()
        let newRows = buildRows()
        let old = rows
        rows = newRows

        let canAnimate = animated
            && window != nil
            && !styleSheet.reduceMotion
            && !old.isEmpty && !newRows.isEmpty
        guard canAnimate, newRows != old else {
            table.reloadData()
            restoreSelection(selectedTask)
            onContentSizeChange?()
            return
        }

        let diff = newRows.difference(from: old)
        var removals = IndexSet()
        var insertions = IndexSet()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removals.insert(offset)
            case .insert(let offset, _, _): insertions.insert(offset)
            }
        }
        table.beginUpdates()
        table.removeRows(at: removals, withAnimation: [.effectFade, .slideUp])
        table.insertRows(at: insertions, withAnimation: [.effectFade, .slideDown])
        table.endUpdates()
        let survivors = IndexSet(newRows.indices.filter { !insertions.contains($0) })
        if !survivors.isEmpty {
            table.reloadData(forRowIndexes: survivors, columnIndexes: IndexSet(integer: 0))
        }
        restoreSelection(selectedTask)
        onContentSizeChange?()
    }

    private func restoreSelection(_ taskIndex: Int?) {
        guard let taskIndex, let row = rows.firstIndex(of: .task(taskIndex)) else {
            lastSelectedRow = nil
            return
        }
        if table.selectedRow != row {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        lastSelectedRow = row
    }

    private func selectedTaskIndex() -> Int? {
        guard table.selectedRow >= 0, table.selectedRow < rows.count,
              case .task(let index) = rows[table.selectedRow]
        else { return nil }
        return index
    }

    private func toggleTask(_ task: TaskItem) {
        let completing = !task.isChecked
        if completing {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            pendingCompletionMark = task.markRange.location
            undoMarkOffset = task.markRange.location
            undoPill.present(title: task.text)
            updateScrollInsetsForUndoPill()
        } else {
            pendingCompletionMark = nil
        }
        delegate?.taskPanel(self, didToggleTaskAt: task.markRange.location)
    }

    private func undoCompletion() {
        guard let mark = undoMarkOffset,
              let task = tasks.first(where: { $0.markRange.location == mark }),
              task.isChecked
        else { return }
        pendingCompletionMark = nil
        delegate?.taskPanel(self, didToggleTaskAt: mark)
    }

    @discardableResult
    private func toggleUpNext() -> Bool {
        guard let up = worklist.upNext, up.entry.taskIndex < tasks.count else { return false }
        toggleTask(tasks[up.entry.taskIndex])
        return true
    }

    @discardableResult
    private func jumpToUpNext() -> Bool {
        guard let up = worklist.upNext else { return false }
        delegate?.taskPanel(self, didSelectTaskAt: up.entry.contentOffset)
        return true
    }

    private func jumpToSelection() {
        guard let index = selectedTaskIndex(), index < tasks.count else { return }
        delegate?.taskPanel(self, didSelectTaskAt: tasks[index].contentRange.location)
    }

    private func revealSection(_ section: Int) {
        guard section < worklist.sections.count else { return }
        if collapsedSections.remove(sectionKey(for: section)) != nil {
            rebuildRows(animated: true)
        }
        if let row = rows.firstIndex(of: .section(section)) {
            table.scrollRowToVisible(row)
        }
    }

    @objc private func addTaskFromEmptyState(_ sender: Any?) {
        setEmptyChromeVisible(false, animated: false)
        beginNewTask()
    }

    private func beginNewTask(section requested: Int? = nil) {
        guard editingAddSection == nil else { return }
        let section = requested ?? preferredAddSection()
        if section >= 0 { collapsedSections.remove(sectionKey(for: section)) }
        editingAddSection = section
        rebuildRows(animated: false)
        updateEmptyState()
        updateAccessibility()
        focusAddField(section: section)
    }

    func beginNewTaskForCommand() {
        beginNewTask()
    }

    private func preferredAddSection() -> Int {
        if let index = selectedTaskIndex(),
           let section = worklist.sections.firstIndex(where: {
               $0.headingIndex == tasks[index].headingIndex
           }) {
            return section
        }
        if let up = worklist.upNext { return up.sectionIndex }
        return worklist.sections.isEmpty ? -1 : worklist.sections.count - 1
    }

    private func focusAddField(section: Int) {
        guard let row = rows.firstIndex(of: .add(section)) else { return }
        table.scrollRowToVisible(row)
        // The field exists once the row view is on screen; first-responder has
        // to wait a turn for the table to lay the row out.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let view = self.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? TaskAddRowView
            if let view { self.window?.makeFirstResponder(view.textField) }
        }
    }

    private func commitNewTask(_ text: String) {
        let section = editingAddSection
        editingAddSection = nil
        defer { reload() }
        guard let section, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let heading = section >= 0 && section < worklist.sections.count
            ? worklist.sections[section].headingIndex
            : nil
        delegate?.taskPanel(self, didRequestNewTask: text, headingIndex: heading)
    }

    private func cancelNewTask() {
        editingAddSection = nil
        reload()
    }

    private func menu(forTableRow row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        menuActions = []
        func item(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
            let action = ButtonAction(handler)
            menuActions.append(action)
            let menuItem = NSMenuItem(
                title: title, action: #selector(ButtonAction.fire(_:)), keyEquivalent: ""
            )
            menuItem.target = action
            return menuItem
        }
        switch rows[row] {
        case .task(let index) where index < tasks.count:
            let task = tasks[index]
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            let menu = NSMenu()
            menu.addItem(item(L10n.tr("Jump to Source")) { [weak self] in
                guard let self else { return }
                self.delegate?.taskPanel(self, didSelectTaskAt: task.contentRange.location)
            })
            menu.addItem(item(task.isChecked ? L10n.tr("Mark Incomplete") : L10n.tr("Mark Complete")) { [weak self] in
                self?.toggleTask(task)
            })
            menu.addItem(.separator())
            menu.addItem(item(L10n.tr("Copy Task Text")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(task.text, forType: .string)
            })
            menu.addItem(item(L10n.tr("Copy Status Report")) { [weak self] in self?.copyStatusReport() })
            return menu
        case .section:
            let menu = NSMenu()
            menu.addItem(item(L10n.tr("Copy Status Report")) { [weak self] in self?.copyStatusReport() })
            return menu
        case .pile(let section):
            let key = sectionKey(for: section)
            let expanded = expandedPiles.contains(key)
            let menu = NSMenu()
            menu.addItem(item(expanded ? L10n.tr("Collapse Completed") : L10n.tr("Show Completed")) { [weak self] in
                guard let self else { return }
                if expanded {
                    self.expandedPiles.remove(key)
                } else {
                    self.expandedPiles.insert(key)
                }
                self.rebuildRows(animated: true)
            })
            menu.addItem(item(L10n.tr("Copy Status Report")) { [weak self] in self?.copyStatusReport() })
            return menu
        default:
            return nil
        }
    }

    private func copyStatusReport() {
        guard !worklist.statusReport.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(worklist.statusReport, forType: .string)
    }

    private func handleQuickAddKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Key codes identify physical keys, not the character produced by the
        // active layout. Use the translated command character so Dvorak and
        // other non-ANSI layouts cannot turn an unrelated key into Quick Add.
        let isCommandN = event.charactersIgnoringModifiers?.lowercased() == "n"
        guard flags.contains(.command),
              flags.isDisjoint(with: [.shift, .option, .control]),
              isCommandN,
              editingAddSection == nil else { return false }
        beginNewTask()
        return true
    }

    private func handleListKey(_ key: String) -> Bool {
        switch key {
        case "space":
            if let index = selectedTaskIndex(), index < tasks.count {
                toggleTask(tasks[index])
                return true
            }
            return toggleUpNext()
        case "return":
            if table.selectedRow < 0 { return jumpToUpNext() }
            return false
        case "left", "right":
            return adjustDisclosure(expanding: key == "right")
        default:
            return false
        }
    }

    private func adjustDisclosure(expanding: Bool) -> Bool {
        let row = table.selectedRow
        guard rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .section(let section):
            let key = sectionKey(for: section)
            if expanding { collapsedSections.remove(key) } else { collapsedSections.insert(key) }
            rebuildRows(animated: true)
            return true
        case .pile(let section):
            let key = sectionKey(for: section)
            if expanding { expandedPiles.insert(key) } else { expandedPiles.remove(key) }
            rebuildRows(animated: true)
            return true
        case .task(let index) where !expanding:
            guard let section = worklist.sections.firstIndex(where: {
                $0.headingIndex == tasks[index].headingIndex
            }), let header = rows.firstIndex(of: .section(section)) else { return false }
            table.selectRowIndexes(IndexSet(integer: header), byExtendingSelection: false)
            return true
        default:
            return false
        }
    }

    override func keyDown(with event: NSEvent) {
        if handleQuickAddKey(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleQuickAddKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        if editingAddSection != nil {
            cancelNewTask()
        } else {
            onClose?()
        }
    }

    func focusForPresentation() {
        window?.makeFirstResponder(table)
    }

    private func siblingKey(of index: Int) -> String {
        guard index < tasks.count else { return "" }
        return "\(tasks[index].headingIndex ?? -1)#\(tasks[index].indentLevel)#\(parentTaskIndex(of: index) ?? -1)"
    }

    private func parentTaskIndex(of index: Int) -> Int? {
        guard index < tasks.count else { return nil }
        var candidate = index - 1
        while candidate >= 0 {
            if tasks[candidate].headingIndex == tasks[index].headingIndex,
               tasks[candidate].indentLevel < tasks[index].indentLevel {
                return candidate
            }
            candidate -= 1
        }
        return nil
    }

    private enum DropTarget {
        case before(Int)
        case endOfGroup
    }

    private func dropBeforeTarget(gap: Int, source: Int) -> DropTarget? {
        let key = siblingKey(of: source)
        var above: Int?
        var row = gap - 1
        while row >= 0 {
            if case .task(let index) = rows[row] { above = index; break }
            if case .section = rows[row] { break }
            row -= 1
        }
        var below: Int?
        row = gap
        while row < rows.count {
            if case .task(let index) = rows[row] { below = index; break }
            if case .section = rows[row] { break }
            row += 1
        }
        if above == source || below == source { return nil }
        if let below, siblingKey(of: below) == key { return .before(below) }
        if let above, siblingKey(of: above) == key { return .endOfGroup }
        return nil
    }

    private func taskHeight(for taskIndex: Int, width: CGFloat) -> CGFloat {
        if measuredWidth != width {
            measuredWidth = width
            heightCache.removeAll()
        }
        if let cached = heightCache[taskIndex] { return cached }
        let height = autoreleasepool {
            TaskRowView.fittingHeight(for: tasks[taskIndex], width: width, styleSheet: styleSheet)
        }
        heightCache[taskIndex] = height
        return height
    }
}

extension TaskPanelView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .section(let section):
            let identifier = NSUserInterfaceItemIdentifier("taskSection")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? TaskSectionRowView
                ?? TaskSectionRowView(identifier: identifier)
            let model = worklist.sections[section]
            cell.onToggle = { [weak self] in
                guard let self else { return }
                let key = self.sectionKey(for: section)
                if self.collapsedSections.contains(key) {
                    self.collapsedSections.remove(key)
                } else {
                    self.collapsedSections.insert(key)
                }
                self.rebuildRows(animated: true)
            }
            cell.configure(
                title: model.title,
                openCount: model.openCount,
                collapsed: collapsedSections.contains(sectionKey(for: section)),
                styleSheet: styleSheet
            )
            return cell

        case .pile(let section):
            let identifier = NSUserInterfaceItemIdentifier("taskPile")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? TaskPileRowView
                ?? TaskPileRowView(identifier: identifier)
            let key = sectionKey(for: section)
            cell.onToggle = { [weak self] in
                guard let self else { return }
                if self.expandedPiles.contains(key) {
                    self.expandedPiles.remove(key)
                } else {
                    self.expandedPiles.insert(key)
                }
                self.rebuildRows(animated: true)
            }
            cell.configure(
                count: worklist.sections[section].doneCount,
                expanded: expandedPiles.contains(key),
                styleSheet: styleSheet
            )
            return cell
        case .add(let section):
            let identifier = NSUserInterfaceItemIdentifier("taskAdd")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? TaskAddRowView
                ?? TaskAddRowView(identifier: identifier)
            cell.onBeginEdit = { [weak self] in self?.beginNewTask(section: nil) }
            cell.onCommit = { [weak self] text in self?.commitNewTask(text) }
            cell.onCancel = { [weak self] in self?.cancelNewTask() }
            cell.configure(editing: editingAddSection == section, styleSheet: styleSheet)
            return cell

        case .task(let index):
            guard index < tasks.count else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("taskRow")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? TaskRowView
                ?? TaskRowView(identifier: identifier)
            cell.onToggle = { [weak self] task in
                guard let self else { return }
                self.toggleTask(task)
            }
            cell.configure(
                task: tasks[index],
                sectionTitle: worklist.sections.first {
                    $0.headingIndex == tasks[index].headingIndex
                }?.title ?? "Document",
                isSelected: table.selectedRow == row,
                styleSheet: styleSheet
            )
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return TaskRowMetrics.minimumHeight }
        return rowHeight(row, width: measurementWidth(tableWidth: tableView.bounds.width))
    }

    private func rowHeight(_ row: Int, width: CGFloat) -> CGFloat {
        guard rows.indices.contains(row) else { return TaskRowMetrics.minimumHeight }
        switch rows[row] {
        case .section: return TaskRowMetrics.groupHeight
        case .pile: return TaskRowMetrics.groupHeight
        case .add: return TaskRowMetrics.minimumHeight
        case .task(let index):
            guard index < tasks.count else { return TaskRowMetrics.minimumHeight }
            return taskHeight(for: index, width: width)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        if case .task = rows[row] { return true }
        return false
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        var affected = IndexSet()
        if let previous = lastSelectedRow, previous < table.numberOfRows { affected.insert(previous) }
        if table.selectedRow >= 0 { affected.insert(table.selectedRow) }
        lastSelectedRow = table.selectedRow >= 0 ? table.selectedRow : nil
        guard !affected.isEmpty else { return }
        table.reloadData(forRowIndexes: affected, columnIndexes: IndexSet(integer: 0))
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row), case .task(let index) = rows[row] else { return nil }
        let item = NSPasteboardItem()
        item.setString("\(index)", forType: .string)
        return item
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo,
        proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let source = Int(info.draggingPasteboard.string(forType: .string) ?? ""),
              source < tasks.count,
              dropBeforeTarget(gap: row, source: source) != nil
        else { return [] }
        tableView.setDropRow(row, dropOperation: .above)
        return .move
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
        row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let source = Int(info.draggingPasteboard.string(forType: .string) ?? ""),
              source < tasks.count,
              let target = dropBeforeTarget(gap: row, source: source)
        else { return false }
        switch target {
        case .before(let index):
            delegate?.taskPanel(self, didMoveTask: source, before: index)
        case .endOfGroup:
            delegate?.taskPanel(self, didMoveTask: source, before: nil)
        }
        return true
    }
}

enum TaskRowMetrics {
    static let contentInset: CGFloat = 18
    static let checkboxInset = contentInset
    static let boxSide: CGFloat = 17
    static let indentStep = boxSide
    static let maximumIndent = 4
    static let labelGap: CGFloat = 12
    static let glyphGap: CGFloat = 6
    static let glyphWidth: CGFloat = 8
    static let glyphInset: CGFloat = 10
    static let verticalPadding: CGFloat = 11
    static let minimumHeight: CGFloat = 38
    static let groupHeight: CGFloat = 26
    static let minimumLabelWidth: CGFloat = 90
    static let maximumLines = 3

    static func leading(indentLevel: Int) -> CGFloat {
        checkboxInset
            + CGFloat(min(indentLevel, maximumIndent)) * indentStep
            + boxSide
            + labelGap
    }

    static var trailingChrome: CGFloat { glyphGap + glyphWidth + glyphInset }

    static var firstLineBoxTop: CGFloat {
        let font = PanelFont.taskRow
        let opticalCentre = verticalPadding + font.ascender - font.xHeight / 2
        return (opticalCentre - boxSide / 2).rounded()
    }

    static func railX(forIndentLevel level: Int) -> CGFloat {
        checkboxInset + CGFloat(level - 1) * indentStep + boxSide / 2
    }
}

private class TaskRowSurfaceView: NSView {
    let surfaceLayer = CALayer()
    var isHovered = false { didSet { hoverDidChange() } }

    private var trackingArea: NSTrackingArea?

    init(identifier: NSUserInterfaceItemIdentifier, ownsBackgroundFade: Bool = false) {
        super.init(frame: .zero)
        self.identifier = identifier

        wantsLayer = true
        surfaceLayer.cornerRadius = PanelMetrics.rowSurfaceRadius
        surfaceLayer.actions = ownsBackgroundFade
            ? ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
            : ["position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(surfaceLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func hoverDidChange() {}

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.frame = PanelMetrics.rowSurface(in: bounds)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(&trackingArea, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

private final class TaskRowView: TaskRowSurfaceView {
    var onToggle: ((TaskItem) -> Void)?

    private let checkbox = PanelCheckbox(side: TaskRowMetrics.boxSide, cornerRatio: 0.5)
    private let label = NSTextField(labelWithString: "")
    private let jumpGlyph = NSImageView()
    private let strikeLayer = CALayer()
    private var checkboxLeading: NSLayoutConstraint!
    private var task = TaskItem(
        isChecked: false, markRange: NSRange(location: 0, length: 1),
        contentRange: NSRange(location: 0, length: 0), text: "",
        headingIndex: nil, indentLevel: 0
    )
    private var indentLevel = 0
    private var styleSheet: StyleSheet = .current
    private var isPressed = false { didSet { updateSurface(animated: true) } }
    private var isSelected = false

    override func hoverDidChange() { updateSurface(animated: true) }

    static func fittingHeight(for task: TaskItem, width: CGFloat, styleSheet: StyleSheet) -> CGFloat {
        let indent = min(task.indentLevel, TaskRowMetrics.maximumIndent)
        let textWidth = max(
            TaskRowMetrics.minimumLabelWidth,
            width - TaskRowMetrics.leading(indentLevel: indent) - TaskRowMetrics.trailingChrome
        )
        let rect = (task.text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: PanelFont.taskRow]
        )
        let font = PanelFont.taskRow
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let capped = min(ceil(rect.height), lineHeight * CGFloat(TaskRowMetrics.maximumLines))
        return max(TaskRowMetrics.minimumHeight, TaskRowMetrics.verticalPadding * 2 + capped)
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(identifier: identifier, ownsBackgroundFade: true)

        strikeLayer.zPosition = 10
        strikeLayer.opacity = 0
        strikeLayer.actions = ["position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(strikeLayer)

        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.onToggle = { [weak self] in
            guard let self else { return }
            if !self.task.isChecked { self.playCompletionMoment() }
            self.pulseRowGlow()
            self.onToggle?(self.task)
        }
        checkbox.onPressChange = { [weak self] pressed in
            self?.isPressed = pressed
        }
        addSubview(checkbox)

        label.font = PanelFont.taskRow
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = TaskRowMetrics.maximumLines
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        jumpGlyph.image = NSImage(
            systemSymbolName: "chevron.right",
            accessibilityDescription: L10n.tr("Jump to task")
        )
        jumpGlyph.contentTintColor = .clear
        jumpGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        jumpGlyph.translatesAutoresizingMaskIntoConstraints = false
        jumpGlyph.alphaValue = 0
        addSubview(jumpGlyph)

        checkboxLeading = checkbox.leadingAnchor.constraint(
            equalTo: leadingAnchor, constant: TaskRowMetrics.checkboxInset
        )
        NSLayoutConstraint.activate([
            checkboxLeading,
            checkbox.topAnchor.constraint(
                equalTo: topAnchor, constant: TaskRowMetrics.firstLineBoxTop
            ),
            checkbox.widthAnchor.constraint(equalToConstant: TaskRowMetrics.boxSide),
            checkbox.heightAnchor.constraint(equalToConstant: TaskRowMetrics.boxSide),
            label.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: TaskRowMetrics.labelGap),
            label.trailingAnchor.constraint(equalTo: jumpGlyph.leadingAnchor, constant: -TaskRowMetrics.glyphGap),
            label.topAnchor.constraint(equalTo: topAnchor, constant: TaskRowMetrics.verticalPadding),
            jumpGlyph.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -TaskRowMetrics.glyphInset),
            jumpGlyph.centerYAnchor.constraint(equalTo: checkbox.centerYAnchor),
            jumpGlyph.widthAnchor.constraint(equalToConstant: TaskRowMetrics.glyphWidth),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(task: TaskItem, sectionTitle: String, isSelected: Bool, styleSheet: StyleSheet) {
        self.task = task
        indentLevel = min(task.indentLevel, TaskRowMetrics.maximumIndent)
        self.styleSheet = styleSheet
        self.isSelected = isSelected
        checkboxLeading.constant = TaskRowMetrics.checkboxInset
            + CGFloat(indentLevel) * TaskRowMetrics.indentStep
        toolTip = task.text.trimmingCharacters(in: .whitespaces)

        checkbox.setStyleSheet(styleSheet)
        checkbox.setChecked(task.isChecked, animated: false)
        checkbox.setAccessibilityLabel(task.isChecked ? L10n.tr("Mark incomplete: %@", task.text) : L10n.tr("Mark complete: %@", task.text))
        checkbox.setAccessibilityValue(task.isChecked ? L10n.tr("Completed") : L10n.tr("Incomplete"))

        jumpGlyph.contentTintColor = styleSheet.textFaint

        let text = task.text.trimmingCharacters(in: .whitespaces)
        label.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: PanelFont.taskRow,
            .foregroundColor: styleSheet.text,
        ])
        setAccessibilityRole(.row)
        setAccessibilityLabel(task.isChecked ? L10n.tr("Completed task: %@, in %@", text, sectionTitle) : L10n.tr("Incomplete task: %@, in %@", text, sectionTitle))
        isPressed = false
        strikeLayer.removeAllAnimations()
        strikeLayer.opacity = 0
        layer?.transform = CATransform3DIdentity
        alphaValue = 1
        needsDisplay = true
        updateSurface(animated: false)
        updateGlyph(animated: false)
    }

    func playCompletionMoment() {
        guard !styleSheet.reduceMotion, window != nil else { return }
        layoutSubtreeIfNeeded()
        let font = PanelFont.taskRow
        let labelFrame = label.frame
        let strikeY = labelFrame.minY + font.ascender - font.xHeight / 2
        strikeLayer.removeAllAnimations()
        strikeLayer.backgroundColor = styleSheet.textFaint.cgColor
        strikeLayer.opacity = 1
        strikeLayer.frame = NSRect(x: labelFrame.minX, y: strikeY, width: 0, height: 1)
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.standard)
        CATransaction.setAnimationTimingFunction(Motion.timing(.decelerate))
        strikeLayer.frame = NSRect(x: labelFrame.minX, y: strikeY, width: labelFrame.width, height: 1)
        CATransaction.commit()
        label.textColor = styleSheet.textSecondary
    }

    override func draw(_ dirtyRect: NSRect) {
        guard indentLevel > 0 else { return }
        let contrast = styleSheet.increaseContrast
        styleSheet.text.panelAlpha(contrast ? 0.16 : 0.09, increaseContrast: contrast).setFill()
        for level in 1...indentLevel {
            let x = TaskRowMetrics.railX(forIndentLevel: level) - 0.5
            NSRect(x: x, y: 0, width: 1, height: bounds.height).fill()
        }
    }

    private func surfaceColor() -> NSColor {
        let contrast = styleSheet.increaseContrast
        if isPressed { return styleSheet.selection.withAlphaComponent(contrast ? 0.95 : 0.75) }
        if isHovered { return styleSheet.selection.withAlphaComponent(contrast ? 0.8 : 0.55) }
        return .clear
    }

    private func updateSurface(animated: Bool) {
        let color = surfaceColor().cgColor
        guard animated, !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.removeAnimation(forKey: "surface")
            surfaceLayer.backgroundColor = color
            CATransaction.commit()
            updateGlyph(animated: false)
            return
        }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = surfaceLayer.presentation()?.backgroundColor ?? surfaceLayer.backgroundColor
        fade.toValue = color
        fade.duration = Motion.quick
        fade.timingFunction = Motion.timing(.easeOut)
        surfaceLayer.add(fade, forKey: "surface")
        surfaceLayer.backgroundColor = color
        updateGlyph(animated: true)
    }

    private func updateGlyph(animated: Bool) {
        let target: CGFloat = isHovered || isSelected ? 1 : 0
        guard animated, !styleSheet.reduceMotion else {
            jumpGlyph.alphaValue = target
            return
        }
        guard jumpGlyph.alphaValue != target else { return }
        Motion.run(reduceMotion: styleSheet.reduceMotion, duration: Motion.quick) { _ in
            jumpGlyph.animator().alphaValue = target
        }
    }

    private func pulseRowGlow() {
        guard !styleSheet.reduceMotion, window != nil else { return }
        let contrast = styleSheet.increaseContrast
        let glow = styleSheet.accent.panelAlpha(contrast ? 0.18 : 0.12, increaseContrast: contrast)
        let settle = surfaceColor()
        let wash = CAKeyframeAnimation(keyPath: "backgroundColor")
        wash.values = [glow.cgColor, glow.cgColor, settle.cgColor]
        wash.keyTimes = [0, 0.25, 1]
        wash.duration = Motion.deliberate
        wash.timingFunctions = [Motion.timing(.easeOut), Motion.timing(.easeOut)]
        surfaceLayer.add(wash, forKey: "surface")
        surfaceLayer.backgroundColor = settle.cgColor
    }
}

/// The rows below used to keep one image and turn the *view* with
/// `frameCenterRotation`, but under Auto Layout the rotated frame became a
/// moving target for the constraint solver and the glyph drifted a half-row
/// off its title's baseline.  Swapping two pre-rendered images keeps every
/// frame upright and exact; the square canvases share a size, so the swap
/// never nudges the title either.
private enum TaskDisclosureGlyph {
    static let right = make(pointingDown: false)
    static let down = make(pointingDown: true)

    private static func make(pointingDown: Bool) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
        guard let source = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        guard pointingDown else { return source }
        let glyph = source.size
        let side = max(glyph.width, glyph.height)
        let rotated = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX, yBy: rect.midY)
            transform.rotate(byDegrees: -90)
            transform.translateX(by: -glyph.width / 2, yBy: -glyph.height / 2)
            transform.concat()
            source.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        rotated.isTemplate = true
        return rotated
    }
}

private final class TaskSectionRowView: TaskRowSurfaceView {
    var onToggle: (() -> Void)?

    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private var styleSheet: StyleSheet = .current

    override func hoverDidChange() { updateSurface(animated: true) }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(identifier: identifier, ownsBackgroundFade: true)

        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
        chevron.imageScaling = .scaleNone
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)

        titleLabel.font = PanelFont.group
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        statusLabel.font = NSFont.monospacedDigitSystemFont(
            ofSize: PanelFont.secondary.pointSize, weight: .regular
        )
        statusLabel.alignment = .right
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        let rail = TaskRowMetrics.contentInset
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: rail),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8
            ),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -rail),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(title: String, openCount: Int, collapsed: Bool, styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        chevron.setAccessibilityLabel(collapsed ? L10n.tr("Expand section") : L10n.tr("Collapse section"))
        chevron.contentTintColor = styleSheet.textFaint
        setChevron(open: !collapsed, animated: window != nil)
        titleLabel.stringValue = title
        titleLabel.textColor = styleSheet.textSecondary
        statusLabel.stringValue = openCount > 0 ? L10n.tr("%lld left", openCount) : L10n.tr("All done")
        statusLabel.textColor = styleSheet.textFaint
        setAccessibilityRole(.button)
        setAccessibilityLabel(L10n.tr(
            "%@ section, %lld left, %@",
            title,
            openCount,
            collapsed ? L10n.tr("collapsed") : L10n.tr("expanded")
        ))
        updateSurface(animated: false)
    }

    private func setChevron(open: Bool, animated: Bool) {
        let image = open ? TaskDisclosureGlyph.down : TaskDisclosureGlyph.right
        guard chevron.image != image else { return }
        if animated, !styleSheet.reduceMotion, window != nil, let layer = chevron.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Motion.quick
            fade.timingFunction = Motion.timing(.easeOut)
            layer.add(fade, forKey: "disclosure")
        }
        chevron.image = image
    }

    /// Claiming the press keeps the table's own tracking from swallowing the
    /// release, so the click pair always lands on the row.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }

    private func updateSurface(animated: Bool) {
        let contrast = styleSheet.increaseContrast
        let color = isHovered
            ? styleSheet.text.panelAlpha(contrast ? 0.1 : 0.06, increaseContrast: contrast).cgColor
            : CGColor.clear
        titleLabel.textColor = isHovered ? styleSheet.text : styleSheet.textSecondary
        chevron.contentTintColor = isHovered ? styleSheet.textSecondary : styleSheet.textFaint
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.backgroundColor = color
        CATransaction.commit()
    }
}

private final class TaskPileRowView: TaskRowSurfaceView {
    var onToggle: (() -> Void)?

    private let chevron = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var styleSheet: StyleSheet = .current

    override func hoverDidChange() { applyStyle(animated: true) }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(identifier: identifier, ownsBackgroundFade: true)

        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
        chevron.imageScaling = .scaleNone
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)

        label.font = PanelFont.secondary
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            chevron.centerXAnchor.constraint(
                equalTo: leadingAnchor,
                constant: TaskRowMetrics.checkboxInset + TaskRowMetrics.boxSide / 2
            ),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 10),
            label.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: TaskRowMetrics.leading(indentLevel: 0)
            ),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(count: Int, expanded: Bool, styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        chevron.setAccessibilityLabel(expanded ? L10n.tr("Hide completed tasks") : L10n.tr("Show completed tasks"))
        setChevron(open: expanded, animated: window != nil)
        label.stringValue = count == 1 ? L10n.tr("1 completed") : L10n.tr("%lld completed", count)
        setAccessibilityRole(.button)
        setAccessibilityLabel(
            expanded
                ? (count == 1 ? L10n.tr("Hide 1 completed task") : L10n.tr("Hide %lld completed tasks", count))
                : (count == 1 ? L10n.tr("Show 1 completed task") : L10n.tr("Show %lld completed tasks", count))
        )
        applyStyle(animated: false)
    }

    private func setChevron(open: Bool, animated: Bool) {
        let image = open ? TaskDisclosureGlyph.down : TaskDisclosureGlyph.right
        guard chevron.image != image else { return }
        if animated, !styleSheet.reduceMotion, window != nil, let layer = chevron.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Motion.quick
            fade.timingFunction = Motion.timing(.easeOut)
            layer.add(fade, forKey: "disclosure")
        }
        chevron.image = image
    }

    private func applyStyle(animated: Bool) {
        let contrast = styleSheet.increaseContrast
        let warm = isHovered
        label.textColor = warm ? styleSheet.textSecondary : styleSheet.textFaint
        chevron.contentTintColor = warm
            ? styleSheet.textSecondary
            : styleSheet.text.panelAlpha(contrast ? 0.5 : 0.35, increaseContrast: contrast)
        let surface = warm
            ? styleSheet.text.panelAlpha(contrast ? 0.1 : 0.07, increaseContrast: contrast).cgColor
            : CGColor.clear
        guard animated, !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.removeAnimation(forKey: "surface")
            surfaceLayer.backgroundColor = surface
            CATransaction.commit()
            return
        }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = surfaceLayer.presentation()?.backgroundColor ?? surfaceLayer.backgroundColor
        fade.toValue = surface
        fade.duration = Motion.quick
        fade.timingFunction = Motion.timing(.easeOut)
        surfaceLayer.add(fade, forKey: "surface")
        surfaceLayer.backgroundColor = surface
    }

    /// Claiming the press keeps the table's own tracking from swallowing the
    /// release, so the click pair always lands on the row.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }
}

private final class TaskAddRowView: TaskRowSurfaceView, NSTextFieldDelegate {
    var onBeginEdit: (() -> Void)?
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let plusGlyph = NSImageView()
    private let hintLabel = NSTextField(labelWithString: L10n.tr("Add task"))
    let textField = NSTextField()
    private var styleSheet: StyleSheet = .current
    private var editing = false
    private var cancelled = false
    /// Return and focus loss can arrive for the same field edit. The row owns
    /// one commit boundary so either delivery path can finish it, but never
    /// deliver the title twice.
    private var commitSent = false

    override func hoverDidChange() { applyStyle(animated: window != nil) }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(identifier: identifier, ownsBackgroundFade: true)

        plusGlyph.image = NSImage(systemSymbolName: "plus", accessibilityDescription: L10n.tr("Add task"))
        plusGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        plusGlyph.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plusGlyph)

        hintLabel.font = PanelFont.row
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        textField.font = PanelFont.row
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.lineBreakMode = .byTruncatingTail
        textField.placeholderString = L10n.tr("New task")
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.isHidden = true
        addSubview(textField)

        NSLayoutConstraint.activate([
            plusGlyph.centerXAnchor.constraint(
                equalTo: leadingAnchor,
                constant: TaskRowMetrics.checkboxInset + TaskRowMetrics.boxSide / 2
            ),
            plusGlyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            hintLabel.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: TaskRowMetrics.leading(indentLevel: 0)
            ),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            textField.leadingAnchor.constraint(equalTo: hintLabel.leadingAnchor),
            textField.trailingAnchor.constraint(
                equalTo: trailingAnchor, constant: -TaskRowMetrics.contentInset
            ),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(editing: Bool, styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        let wasEditing = self.editing
        self.editing = editing
        if editing != wasEditing || !editing {
            cancelled = false
            commitSent = false
        }
        swapEditorChrome(editing: editing, animated: wasEditing != editing)
        if !editing { textField.stringValue = "" }
        setAccessibilityRole(editing ? nil : .button)
        setAccessibilityLabel(editing ? L10n.tr("New task title") : L10n.tr("Add task"))
        applyStyle(animated: false)
    }

    private func swapEditorChrome(editing: Bool, animated: Bool) {
        let incoming: NSView = editing ? textField : hintLabel
        let outgoing: NSView = editing ? hintLabel : textField
        guard animated, window != nil, !styleSheet.reduceMotion else {
            outgoing.isHidden = true
            outgoing.alphaValue = 1
            incoming.isHidden = false
            incoming.alphaValue = 1
            return
        }
        incoming.alphaValue = 0
        incoming.isHidden = false
        outgoing.isHidden = false
        Motion.run(reduceMotion: false, duration: Motion.quick) { _ in
            incoming.animator().alphaValue = 1
            outgoing.animator().alphaValue = 0
        } completion: { [weak self] in
            guard let self else { return }
            let settled: NSView = self.editing ? self.hintLabel : self.textField
            settled.isHidden = true
            settled.alphaValue = 1
        }
    }

    private func applyStyle(animated: Bool) {
        let contrast = styleSheet.increaseContrast
        let warm = isHovered && !editing
        hintLabel.textColor = warm ? styleSheet.textSecondary : styleSheet.textFaint
        plusGlyph.contentTintColor = warm
            ? styleSheet.accent
            : styleSheet.text.panelAlpha(contrast ? 0.5 : 0.35, increaseContrast: contrast)
        textField.textColor = styleSheet.text
        let surface = warm
            ? styleSheet.text.panelAlpha(contrast ? 0.1 : 0.07, increaseContrast: contrast).cgColor
            : CGColor.clear
        guard animated, !styleSheet.reduceMotion, window != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.removeAnimation(forKey: "surface")
            surfaceLayer.backgroundColor = surface
            CATransaction.commit()
            return
        }
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        fade.fromValue = surfaceLayer.presentation()?.backgroundColor ?? surfaceLayer.backgroundColor
        fade.toValue = surface
        fade.duration = Motion.quick
        fade.timingFunction = Motion.timing(.easeOut)
        surfaceLayer.add(fade, forKey: "surface")
        surfaceLayer.backgroundColor = surface
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if command == #selector(NSResponder.cancelOperation(_:)) {
            guard editing else { return true }
            cancelled = true
            commitSent = true
            onCancel?()
            return true
        }
        if command == #selector(NSResponder.insertNewline(_:)) {
            commitIfNeeded()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitIfNeeded()
    }

    private func commitIfNeeded() {
        guard editing, !cancelled, !commitSent else { return }
        commitSent = true
        onCommit?(textField.stringValue)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Begin editing on press. NSTableView may recycle or select the row
    /// between down and up; waiting for release made Add task intermittent.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !editing else { return super.hitTest(point) }
        let localPoint = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(localPoint) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard !editing else { return }
        onBeginEdit?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !editing else { return false }
        onBeginEdit?()
        return true
    }
}

private final class TaskImmediateActionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        highlight(true)
        _ = sendAction(action, to: target)
        DispatchQueue.main.async { [weak self] in self?.highlight(false) }
    }


    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        return sendAction(action, to: target)
    }
}

private final class TaskUndoPillView: NSView {
    static let height: CGFloat = 28

    var onUndo: (() -> Void)?
    var onVisibilityChange: (() -> Void)?
    var styleSheet: StyleSheet = .current {
        didSet { applyStyle() }
    }

    private let label = NSTextField(labelWithString: "")
    private let undoButton = NSButton()
    private var undoAction: ButtonAction?
    private var dismissTimer: Timer?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = PanelMetrics.capsuleRadius(forHeight: Self.height)
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 5
        layer?.shadowOffset = NSSize(width: 0, height: -1)

        label.font = PanelFont.secondary
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)

        let action = ButtonAction { [weak self] in
            self?.onUndo?()
            self?.dismiss(animated: true)
        }
        undoAction = action
        undoButton.target = action
        undoButton.action = #selector(ButtonAction.fire(_:))
        undoButton.title = L10n.tr("Undo")
        undoButton.isBordered = false
        undoButton.font = PanelFont.system(11.5, weight: .semibold)
        undoButton.setAccessibilityRole(.button)
        undoButton.setAccessibilityLabel(L10n.tr("Undo"))
        undoButton.toolTip = L10n.tr("Undo completing this task")
        undoButton.translatesAutoresizingMaskIntoConstraints = false
        undoButton.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(undoButton)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            undoButton.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            undoButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            undoButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.intrinsicContentSize
        let buttonSize = undoButton.intrinsicContentSize
        return NSSize(
            width: 12 + min(labelSize.width, 210) + 8 + buttonSize.width + 10,
            height: Self.height
        )
    }

    private var wantsVisible = false

    func present(title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        label.stringValue = L10n.tr("Completed ‘%@’", trimmed)
        invalidateIntrinsicContentSize()
        armDismiss(after: 4)
        wantsVisible = true
        guard isHidden else {
            layer?.removeAnimation(forKey: "transform")
            alphaValue = 1
            return
        }
        setHidden(false)
        guard !styleSheet.reduceMotion, window != nil else {
            alphaValue = 1
            return
        }
        alphaValue = 0
        layer?.transform = CATransform3DMakeTranslation(0, 6, 0)
        Motion.run(reduceMotion: false, duration: Motion.deliberate, curve: .structural) { _ in
            self.animator().alphaValue = 1
            self.layer?.transform = CATransform3DIdentity
        }
    }

    func dismiss(animated: Bool) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        wantsVisible = false
        guard animated, !styleSheet.reduceMotion, window != nil else {
            setHidden(true)
            return
        }
        Motion.run(reduceMotion: false, duration: Motion.standard, curve: .easeOut) { _ in
            self.animator().alphaValue = 0
        } completion: {
            guard !self.wantsVisible else { return }
            self.setHidden(true)
            self.layer?.transform = CATransform3DIdentity
        }
    }

    private func setHidden(_ hidden: Bool) {
        guard isHidden != hidden else { return }
        isHidden = hidden
        onVisibilityChange?()
    }

    private func armDismiss(after interval: TimeInterval) {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.dismiss(animated: true)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(&trackingAreaRef, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    override func mouseExited(with event: NSEvent) {
        armDismiss(after: 1.6)
    }

    private func applyStyle() {
        let contrast = styleSheet.increaseContrast
        layer?.backgroundColor = styleSheet.text
            .withAlphaComponent(contrast ? 0.22 : 0.14).cgColor
        layer?.borderWidth = contrast ? 1 : 0.5
        layer?.borderColor = styleSheet.text
            .panelAlpha(contrast ? 0.45 : 0.22, increaseContrast: false).cgColor
        label.textColor = styleSheet.text
        undoButton.contentTintColor = styleSheet.accent
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }
}
