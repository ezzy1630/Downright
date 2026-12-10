import AppKit
import Foundation
@testable import MarkdownRender
import Testing

@testable import DownrightApp

@Suite("Vertical tab list")
struct DocumentTabListTests {
    @Test func settingsStartOffAndSurviveAFileTheyCannotRead() throws {
        func decode(_ json: String) throws -> VerticalTabsSettings {
            try JSONDecoder().decode(Preferences.Values.self, from: Data(json.utf8)).verticalTabs
        }
        var expected = VerticalTabsSettings()
        #expect(!expected.isOn && expected.side == .left && !expected.isCollapsed)
        #expect(try decode("{}") == expected)

        expected.isOn = true
        #expect(try decode(#"{"verticalTabs":{"isOn":true,"side":"above","isCollapsed":3}}"#) == expected)

        expected.side = .right
        expected.isCollapsed = true
        var values = Preferences.Values()
        values.verticalTabs = expected
        let saved = try JSONEncoder().encode(values)
        #expect(try JSONDecoder().decode(Preferences.Values.self, from: saved).verticalTabs == expected)
    }

    @Test func foldersAppearOnlyWhereNamesRepeatAndSayJustEnough() {
        func labels(_ paths: String...) -> [String?] {
            DocumentTabs.folderLabels(paths.map {
                let url = URL(fileURLWithPath: $0)
                return (url.lastPathComponent, url)
            })
        }
        #expect(labels("/a/one.md", "/a/two.md") == [nil, nil])
        #expect(labels("/a/README.md", "/b/readme.md", "/b/x.md") == ["a", "b", nil])
        #expect(labels("/p/web/docs/i.md", "/p/api/docs/i.md") == ["web/docs", "api/docs"])
        #expect(labels("/docs/i.md", "/p/docs/i.md") == ["docs", "p/docs"])
        #expect(DocumentTabs.folderLabels([("Untitled", nil), ("Untitled", nil)]) == [nil, nil])
    }

    @Test(arguments: [
        ("README.md", "R"), ("design-tokens.md", "DT"), ("2026-12-10-standup.md", "S"),
        ("2026-12-10.md", "21"), ("日记.md", "日"), (".md", "M"), ("", "#"), ("---.md", "#"),
    ])
    func everyDocumentGetsAMonogram(name: String, expected: String) {
        let tab = DocumentTab(id: ObjectIdentifier(NSNull()), name: name, isEdited: false)
        #expect(tab.monogram == expected)
    }

    @Test func reorderingLandsOnTheRightTabWithoutMovingTheSelectedOne() {
        for count in 1...5 {
            for from in 0..<count {
                for to in 0..<count {
                    for selected in 0..<count {
                        var order = Array(0..<count)
                        for step in DocumentTabs.reorderSteps(from: from, to: to, selected: selected) {
                            #expect(order[step.from] != selected, "re-inserting the selected tab switches documents")
                            order.insert(order.remove(at: step.from), at: step.to)
                        }
                        var expected = Array(0..<count)
                        expected.insert(expected.remove(at: from), at: to)
                        #expect(order == expected)
                    }
                }
            }
        }
    }
}

/// Real document windows, never ordered in.
@Suite("Vertical tabs in a window", .serialized)
@MainActor
struct VerticalTabsWindowTests {
    private static let body = "# Title\n\n" + (0..<80).map {
        "## Section \($0)\n\n" + String(repeating: "Some words that wrap. ", count: 12)
    }.joined(separator: "\n\n")

    @MainActor
    private final class Group {
        let controllers: [DocumentWindowController]
        private let directory: URL
        private let previous = Preferences.shared.values

        init(_ names: [String], configure: (inout VerticalTabsSettings) -> Void = { $0.isOn = true }) throws {
            var settings = VerticalTabsSettings()
            configure(&settings)
            Preferences.shared.update { $0.verticalTabs = settings }
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("vertical-tabs-\(UUID().uuidString)")
            let directory = directory
            controllers = try names.map { name in
                let url = directory.appendingPathComponent(name)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data(VerticalTabsWindowTests.body.utf8).write(to: url)
                let controller = DocumentWindowController()
                try controller.open(url, mode: .live)
                return controller
            }
            let first = try #require(first.window)
            for controller in controllers.dropFirst() {
                let window = try #require(controller.window)
                let group = try #require(first.tabGroup)
                group.insertWindow(window, at: group.windows.count)
            }
            resize(to: NSSize(width: 1000, height: 700))
        }

        var first: DocumentWindowController { controllers[0] }
        var list: VerticalTabsView? { first.verticalTabs }
        var names: [String] { list?.tabs.map(\.name) ?? [] }

        func resize(to size: NSSize) {
            for controller in controllers {
                controller.window?.setContentSize(size)
                controller.window?.layoutIfNeeded()
            }
        }

        func update(_ change: (inout VerticalTabsSettings) -> Void) {
            Preferences.shared.update { change(&$0.verticalTabs) }
            controllers.forEach { $0.window?.layoutIfNeeded() }
        }

        func close() {
            let previous = previous
            Preferences.shared.update { $0 = previous }
            for controller in controllers {
                controller.window?.isDocumentEdited = false
                controller.close()
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func nativeTabBar(_ controller: DocumentWindowController) -> NSTitlebarAccessoryViewController? {
        controller.window?.titlebarAccessoryViewControllers.first { $0.layoutAttribute == .bottom }
    }

    @Test func offLeavesTheWindowAlone() throws {
        let group = try Group(["a.md", "b.md"]) { _ in }
        defer { group.close() }
        let root = try #require(group.first.rootView)
        #expect(group.list == nil)
        #expect(group.first.verticalTabsObserver == nil)
        #expect(group.first.toolbarDocumentIdentityView?.leadingAccessory == nil)
        #expect(group.first.primaryContainer.frame.minX == 0)
        #expect(group.first.primaryContainer.frame.width == root.bounds.width)
        #expect(nativeTabBar(group.first)?.isHidden == false)
        #expect(!group.first.canCollapseVerticalTabs)
    }

    @Test func turningItOffPutsEverythingBack() async throws {
        let group = try Group(["a.md", "b.md"]) { _ in }
        defer { group.close() }
        let first = group.first
        let window = try #require(first.window)
        let page = first.primaryContainer.frame
        let minimum = window.contentMinSize
        let identity = first.toolbarDocumentIdentityView?.intrinsicContentSize

        group.update { $0.isOn = true }
        #expect(await waitForAppKitState("the list to fill") { group.names == ["a.md", "b.md"] })
        for controller in group.controllers { #expect(nativeTabBar(controller)?.isHidden == true) }
        #expect(first.primaryContainer.frame.minX == VerticalTabsView.Metrics.expandedWidth)
        #expect(window.contentMinSize.width > minimum.width)

        group.update { $0.isOn = false }
        for controller in group.controllers { #expect(nativeTabBar(controller)?.isHidden == false) }
        #expect(group.list == nil && first.verticalTabsObserver == nil)
        #expect(await waitForAppKitState("the page to return") {
            window.layoutIfNeeded()
            return first.primaryContainer.frame == page && window.contentMinSize == minimum
        })
        #expect(first.toolbarDocumentIdentityView?.intrinsicContentSize == identity)
    }

    @Test func theListMirrorsTheTabGroup() async throws {
        let group = try Group(["web/README.md", "notes.md", "api/README.md"])
        defer { group.close() }
        let first = group.first
        #expect(await waitForAppKitState("every tab") { group.names.count == 3 })
        #expect(group.names == ["README.md", "notes.md", "README.md"])
        #expect(group.list?.tabs.map(\.folder) == ["web", nil, "api"])
        for controller in group.controllers {
            let window = try #require(controller.window)
            #expect(controller.verticalTabs?.activeID == ObjectIdentifier(window))
            #expect(nativeTabBar(controller)?.isHidden == true)
        }
        let list = try #require(group.list)
        #expect(list.table.selectedRow == 0)

        // Unsaved, spoken as well as shown.
        group.controllers[1].window?.isDocumentEdited = true
        #expect(await waitForAppKitState("the unsaved mark") { list.tabs[1].isEdited })
        list.layoutSubtreeIfNeeded()
        let unsaved = try #require(list.table.view(atColumn: 0, row: 1, makeIfNecessary: true))
        #expect(unsaved.accessibilityLabel() == "notes.md")
        #expect(unsaved.accessibilityValue() as? String == L10n.tr("Edited"))
        let twin = try #require(list.table.view(atColumn: 0, row: 2, makeIfNecessary: true))
        #expect(twin.accessibilityLabel() == "README.md, api")
        #expect(twin.accessibilityCustomActions()?.map(\.name) == [L10n.tr("Close Tab")])
        #expect(!twin.isAccessibilitySelected())

        // Reordering an unselected tab.
        let window = try #require(first.window)
        let moved = try #require(group.controllers[2].window)
        let selected = window.tabGroup?.selectedWindow
        #expect(first.verticalTabs(list, move: ObjectIdentifier(moved), to: 1))
        #expect(await waitForAppKitState("the new order") { list.tabs.map(\.folder) == ["web", "api", nil] })
        #expect(window.tabGroup?.selectedWindow === selected)

        // A saved document closes without asking.
        first.verticalTabs(list, close: ObjectIdentifier(moved))
        #expect(await waitForAppKitState("the row to leave") { group.names == ["README.md", "notes.md"] })
        #expect(list.tabs[0].folder == nil)
        for controller in group.controllers { #expect(controller.window?.isVisible != true) }
    }

    @Test func droppingCountsWithoutTheDraggedRow() throws {
        let list = VerticalTabsView(styleSheet: .current)
        let ids = (0..<4).map { _ in NSObject() }
        list.update(
            tabs: ids.map { DocumentTab(id: ObjectIdentifier($0), name: "x", isEdited: false) },
            activeID: ObjectIdentifier(ids[0]), animated: false
        )
        let dragged = ObjectIdentifier(ids[1])
        #expect((0...4).map { list.dropIndex(of: dragged, above: $0) } == [0, 1, 1, 2, 3])
        #expect(list.dropIndex(of: ObjectIdentifier(NSNull()), above: 2) == 2)
    }

    @Test(arguments: [VerticalTabsSettings.Side.left, .right])
    func eachSideTakesItsWidthFromThePage(side: VerticalTabsSettings.Side) throws {
        let group = try Group(["a.md"]) { $0.isOn = true; $0.side = side }
        defer { group.close() }
        let first = group.first
        let list = try #require(group.list)
        let root = try #require(first.rootView)

        func check(_ width: CGFloat) {
            #expect(list.frame.width == width)
            #expect(list.frame.minX == (side == .left ? 0 : root.bounds.width - width))
            let page = first.primaryContainer.frame
            #expect(page.width == root.bounds.width - width)
            #expect(page.minX == (side == .left ? width : 0))
        }
        check(VerticalTabsView.Metrics.expandedWidth)

        let surface = FloatingPanelSurface(styleSheet: .current, content: NSView())
        let panel = first.floatingFrame(for: surface, in: root, width: 300, cap: 400)
        #expect(panel.maxX <= first.primaryContainer.frame.maxX)

        #expect(first.perform(.collapseVerticalTabs))
        root.layoutSubtreeIfNeeded()
        #expect(Preferences.shared.values.verticalTabs.isCollapsed)
        #expect(list.isCollapsed)
        check(VerticalTabsView.Metrics.railWidth)

        #expect(first.perform(.collapseVerticalTabs))
        root.layoutSubtreeIfNeeded()
        check(VerticalTabsView.Metrics.expandedWidth)
    }

    @Test func aNarrowWindowShowsIconsAndSaysWhy() throws {
        let group = try Group(["a.md"])
        defer { group.close() }
        let first = group.first
        group.resize(to: NSSize(width: 600, height: 500))
        #expect(group.list?.isCollapsed == true)
        #expect(group.list?.frame.width == VerticalTabsView.Metrics.railWidth)
        #expect(!first.canCollapseVerticalTabs)
        #expect(!first.perform(.collapseVerticalTabs))
        #expect(first.verticalTabsButton?.isEnabled == false)
        #expect(first.verticalTabsButton?.toolTip == L10n.tr("Widen the window to show document names"))
        #expect(!Preferences.shared.values.verticalTabs.isCollapsed, "a narrow window is not a choice to remember")

        group.resize(to: NSSize(width: 1000, height: 500))
        #expect(group.list?.isCollapsed == false)
        #expect(first.canCollapseVerticalTabs)
    }

    @Test func focusModeAndSplitViewKeepTheirRoom() throws {
        let group = try Group(["a.md"])
        defer { group.close() }
        let first = group.first
        let root = try #require(first.rootView)

        first.toggleSplitView()
        root.layoutSubtreeIfNeeded()
        for pane in first.documentPanes {
            let frame = pane.convert(pane.bounds, to: root)
            #expect(frame.minX >= VerticalTabsView.Metrics.expandedWidth)
            #expect(frame.maxX <= root.bounds.width)
        }
        first.toggleSplitView()

        first.applyFocusMode(true, animated: false)
        root.layoutSubtreeIfNeeded()
        #expect(group.list?.isHidden == true)
        #expect(first.primaryContainer.frame.minX == 0)
        #expect(first.primaryContainer.frame.width == root.bounds.width)

        first.applyFocusMode(false, animated: false)
        root.layoutSubtreeIfNeeded()
        #expect(group.list?.isHidden == false)
        #expect(first.primaryContainer.frame.minX == VerticalTabsView.Metrics.expandedWidth)
    }

    @Test func thePageKeepsItsReadingLine() async throws {
        let group = try Group(["a.md"])
        defer { group.close() }
        let view = group.first.primaryContainer.textView
        let target = (Self.body as NSString).range(of: "## Section 40").location
        #expect(await waitForAppKitState("the page to be laid out") {
            view.pendingResizeRequestForTesting == nil && view.string.contains("Section 40")
        })
        view.scroll(toOffset: target, position: .top, animated: false)
        let clip = group.first.primaryContainer.scrollView.contentView
        func distanceFromTop() throws -> CGFloat {
            clip.convert(try #require(view.rect(forOffset: target)), from: view).minY - clip.bounds.minY
        }
        let before = try distanceFromTop()
        for collapsed in [true, false] {
            group.update { $0.isCollapsed = collapsed }
            // Already right when the command returns, and still right later.
            let now = try distanceFromTop()
            #expect(abs(now - before) < 2, "\(now - before)")
            #expect(await waitForAppKitState("the page to settle") { view.pendingResizeRequestForTesting == nil })
            let later = try distanceFromTop()
            #expect(abs(later - before) < 2, "\(later - before)")
        }
    }

    @Test func changingTheListDoesNotRestyleDocuments() throws {
        let previous = Preferences.shared.values
        defer { Preferences.shared.update { $0 = previous } }
        Preferences.shared.update { $0.verticalTabs = VerticalTabsSettings() }
        var restyles = 0
        var listChanges = 0
        let tokens = [
            NotificationCenter.default.addObserver(forName: Preferences.didChange, object: nil, queue: nil) { _ in
                restyles += 1
            },
            NotificationCenter.default.addObserver(
                forName: Preferences.verticalTabsDidChange, object: nil, queue: nil
            ) { _ in listChanges += 1 },
        ]
        defer { tokens.forEach(NotificationCenter.default.removeObserver) }
        Preferences.shared.update { $0.verticalTabs.side = .right }
        #expect(restyles == 0 && listChanges == 1)
        Preferences.shared.update { $0.showStatusBar.toggle() }
        #expect(restyles == 1 && listChanges == 1)
    }
}
