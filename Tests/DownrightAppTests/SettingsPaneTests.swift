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
    func switchingPanesKeepsTheSizeTheReaderChose() throws {
        try withSettingsDefaults {
            let controller = PreferencesWindowController()
            defer { controller.close() }
            let window = try #require(controller.window)
            window.setContentSize(NSSize(width: 940, height: 700))
            let chosen = try contentSize(of: window)

            for pane in SettingsPane.allCases + SettingsPane.allCases.reversed() {
                controller.select(pane)
                #expect(controller.selectedPane == pane)
                #expect(try contentSize(of: window) == chosen, "\(pane) resized the window")
            }
        }
    }

    @Test
    func aPaneTallerThanTheWindowGrowsItDownwardsAndKeepsItsWidth() throws {
        try withSettingsDefaults {
            let controller = PreferencesWindowController()
            defer { controller.close() }
            let window = try #require(controller.window)
            controller.select(.appearance)
            window.setContentSize(NSSize(width: 900, height: 470))
            let before = try contentSize(of: window)
            let top = window.frame.maxY
            try #require(before.height < 680, "the window starts shorter than the Keys pane")

            controller.select(.keys)

            let after = try contentSize(of: window)
            #expect(after.width == before.width)
            #expect(after.height == 680)
            #expect(window.frame.maxY == top, "the window must grow from its top edge")
        }
    }

    @Test
    func aReopenedSettingsWindowKeepsItsSavedSize() throws {
        try withSettingsDefaults {
            UserDefaults.standard.set(
                SettingsPane.allCases.firstIndex(of: .appearance), forKey: Self.selectedPaneKey
            )
            let previous = PreferencesWindowController()
            let previousWindow = try #require(previous.window)
            previousWindow.setContentSize(NSSize(width: 880, height: 520))
            let saved = try contentSize(of: previousWindow)
            previousWindow.saveFrame(usingName: Self.frameName)
            previous.close()

            let controller = PreferencesWindowController()
            defer { controller.close() }
            let window = try #require(controller.window)

            #expect(try contentSize(of: window) == saved)
        }
    }

    /// The tab view controller may add its toolbar only once the window is
    /// on screen, after the saved frame was applied; reopening must not add
    /// that toolbar's height to the window every time.
    @Test
    func reopeningAShownSettingsWindowDoesNotGrowIt() throws {
        try withSettingsDefaults {
            UserDefaults.standard.set(
                SettingsPane.allCases.firstIndex(of: .appearance), forKey: Self.selectedPaneKey
            )
            var sizes: [NSSize] = []
            for _ in 0..<3 {
                let controller = PreferencesWindowController()
                let window = try #require(controller.window)
                controller.showWindow(nil)
                if sizes.isEmpty { window.setContentSize(NSSize(width: 880, height: 520)) }
                sizes.append(try contentSize(of: window))
                window.saveFrame(usingName: Self.frameName)
                controller.close()
            }
            #expect(Set(sizes.map { "\($0)" }).count == 1, "the window changed size across reopenings: \(sizes)")
        }
    }

    @Test
    func aPaneThatFitsShowsNoScroller() throws {
        let pane = PreferencesPane(pane: .general, rows: {
            [.toggle("Restore windows", help: nil, get: { false }, set: { _ in })]
        })
        let scroll = try #require(pane.view as? NSScrollView)
        scroll.scrollerStyle = .legacy
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 620)
        scroll.layoutSubtreeIfNeeded()
        scroll.tile()

        #expect(scroll.verticalScroller?.isHidden == true, "a legacy scroller draws a track with nothing to scroll")
    }

    @Test
    func aPaneTallerThanItsWindowStillScrolls() throws {
        let rows: [PreferenceRow] = (0..<40).map { index in
            .toggle("Setting \(index)", help: nil, get: { false }, set: { _ in })
        }
        let pane = PreferencesPane(pane: .editor, rows: { rows })
        let scroll = try #require(pane.view as? NSScrollView)
        scroll.scrollerStyle = .legacy
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 200)
        scroll.layoutSubtreeIfNeeded()
        scroll.tile()

        #expect(scroll.verticalScroller?.isHidden == false)
    }

    private func contentSize(of window: NSWindow) throws -> NSSize {
        let content = try #require(window.contentView)
        return content.frame.size
    }

    private static let selectedPaneKey = "settings.selectedPane"
    private static let frameName = "DownrightSettingsWindow"
    private static var frameKey: String { "NSWindow Frame \(frameName)" }

    /// The selected pane and the window frame persist in the user's defaults,
    /// so each test starts without a saved frame and puts both back afterwards.
    private func withSettingsDefaults(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let pane = defaults.object(forKey: Self.selectedPaneKey)
        let frame = defaults.object(forKey: Self.frameKey)
        defaults.removeObject(forKey: Self.frameKey)
        defer {
            defaults.set(pane, forKey: Self.selectedPaneKey)
            defaults.set(frame, forKey: Self.frameKey)
        }
        try body()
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
