import AppKit
import Testing
@testable import DownrightApp


@Suite(.serialized)
@MainActor
struct SettingsPaneTests {
    @Test
    func everyPaneNamesItselfBeforeItsViewLoads() {
        for pane in SettingsPane.allCases {
            let controller = PreferencesWindowController.controller(for: pane)
            #expect(!controller.isViewLoaded, "\(pane) loaded its view during construction")
            #expect(controller.title == pane.title)
            #expect(NSTabViewItem(viewController: controller).label == pane.title)
        }
    }

    @Test
    func settingsTabsAreLabelledWithPaneNames() {
        let controller = PreferencesWindowController()
        defer { controller.close() }

        #expect(controller.tabLabelsForTesting == SettingsPane.allCases.map(\.title))
        #expect(!controller.tabLabelsForTesting.contains { $0.contains("DownrightApp.") })
    }

    @Test
    func aShortPaneSitsAtTheTopOfItsScrollView() throws {
        let pane = PreferencesPane(pane: .general, rows: {
            [.section("On open"), .toggle("Restore windows", help: nil, get: { false }, set: { _ in })]
        })
        let scroll = try #require(pane.view as? NSScrollView)
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 620)
        scroll.layoutSubtreeIfNeeded()

        let form = try #require(scroll.documentView as? NSStackView)
        let firstRow = try #require(form.arrangedSubviews.first)
        #expect(form.isFlipped, "the document stack must use top-left coordinates")
        #expect(form.frame.height >= scroll.contentView.bounds.height)
        #expect(form.frame.minY == 0)
        #expect(scroll.contentView.bounds.origin.y == 0)
        #expect(firstRow.frame.minY <= 24, "the first row must stay at the top of a short pane")
    }

    @Test
    func filteringReturnsThePaneToItsFirstRow() throws {
        let rows: [PreferenceRow] = (0..<40).map { index in
            .toggle("Setting \(index)", help: nil, get: { false }, set: { _ in })
        }
        let pane = PreferencesPane(pane: .editor, rows: { rows })
        let scroll = try #require(pane.view as? NSScrollView)
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 200)
        scroll.layoutSubtreeIfNeeded()

        let form = try #require(scroll.documentView)
        #expect(form.frame.height > scroll.contentView.bounds.height, "the list must overflow")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.contentView.bounds.origin.y > 0)

        pane.searchQuery = "Setting 3"
        scroll.layoutSubtreeIfNeeded()
        #expect(scroll.contentView.bounds.origin.y == 0)
        #expect(form.frame.minY == 0)
    }
}
