import AppKit
import MarkdownRender
import NativeUITestSupport
import Testing
@testable import DownrightApp

struct StarPromptUsageTests {
    @Test func onlyConsecutiveForegroundIntervalsCount() {
        var clock = StarPromptReadingClock()
        #expect(clock.sample(at: 10, isReading: true) == 0)
        #expect(clock.sample(at: 15, isReading: true) == 5)
        #expect(clock.sample(at: 20, isReading: false) == 0)
        #expect(clock.sample(at: 1000, isReading: false) == 0)
        #expect(clock.sample(at: 1005, isReading: true) == 0)
        #expect(clock.sample(at: 1010, isReading: true) == 5)
        #expect(clock.sample(at: 1009, isReading: true) == 0)
        #expect(clock.sample(at: 2000, isReading: true) == StarPromptReadingClock.maximumSampleSeconds)
    }

    @Test func bothUsageThresholdsAreRequired() {
        var usage = StarPromptUsage()
        for _ in 0..<5 { usage.recordOpen(origin: .user) }
        usage.recordForegroundTime(599)
        #expect(!usage.isEligible)
        usage.recordForegroundTime(1)
        #expect(usage.isEligible)

        var reader = StarPromptUsage()
        reader.recordForegroundTime(600)
        for _ in 0..<4 { reader.recordOpen(origin: .user) }
        #expect(!reader.isEligible)
        reader.recordOpen(origin: .user)
        #expect(reader.isEligible)
    }

    @Test func restorationAndTourDoNotCount() {
        var usage = StarPromptUsage()
        for _ in 0..<10 {
            usage.recordOpen(origin: .restoration)
            usage.recordOpen(origin: .tour)
        }
        usage.recordForegroundTime(600)
        #expect(usage.documentOpens == 0)
        #expect(!usage.isEligible)
    }

    @Test func tourIdentitySurvivesReopeningFromRecents() {
        #expect(WelcomeDocument.isTour(WelcomeDocument.materializedURL))
        let otherDocument = FileManager.default.temporaryDirectory
            .appendingPathComponent("User Notes", isDirectory: true)
            .appendingPathComponent("Welcome to Downright.md")
        #expect(!WelcomeDocument.isTour(otherDocument))
    }

    @Test func retirementSurvivesPreferencesRoundTripAndFurtherUse() throws {
        var preferences = Preferences.Values()
        preferences.starPrompt.recordAsk(at: Date())
        var restored = try JSONDecoder().decode(
            Preferences.Values.self, from: JSONEncoder().encode(preferences)
        )
        for _ in 0..<10 { restored.starPrompt.recordOpen(origin: .user) }
        restored.starPrompt.recordForegroundTime(1200)
        #expect(restored.starPrompt.hasBeenOffered)
        #expect(!restored.starPrompt.isEligible)
        #expect(restored.starPrompt == preferences.starPrompt)
    }

    @Test func updatesAskAgainOnlyAfterTwoWeeksAndNeverOnceOpened() throws {
        // Saved by 1.1.3, whose one offer had already been shown.
        let saved = Data(#"{"documentOpens":5,"foregroundSeconds":600,"hasBeenOffered":true}"#.utf8)
        var usage = try JSONDecoder().decode(StarPromptUsage.self, from: saved)
        let first = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let gap = StarPromptUsage.minimumSecondsBetweenAsks
        #expect(!usage.awaitsUpdateAsk)
        usage.recordUpdate(at: first)
        #expect(usage.awaitsUpdateAsk)

        // Quitting before the popup appears keeps the ask.
        usage = try JSONDecoder().decode(StarPromptUsage.self, from: JSONEncoder().encode(usage))
        #expect(usage.awaitsUpdateAsk)
        usage.recordAsk(at: first)
        #expect(!usage.awaitsUpdateAsk)
        usage.recordUpdate(at: first + gap - 1)
        #expect(!usage.awaitsUpdateAsk)
        usage.recordUpdate(at: first + gap)
        #expect(usage.awaitsUpdateAsk)
        usage.recordRepositoryOpened()
        #expect(!usage.awaitsUpdateAsk)
        usage.recordUpdate(at: first + gap * 10)
        #expect(!usage.awaitsUpdateAsk)
    }

    @Test func aClockSetBackDoesNotSilenceTheAsk() {
        var usage = StarPromptUsage()
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        usage.recordAsk(at: now + 365 * 24 * 60 * 60)
        usage.recordUpdate(at: now)
        #expect(usage.awaitsUpdateAsk)
    }

    @Test func legacyPreferencesStartWithoutInventedUsage() throws {
        let preferences = try JSONDecoder().decode(Preferences.Values.self, from: Data("{}".utf8))
        #expect(preferences.starPrompt == StarPromptUsage())
    }

    @Test func countersAreBoundedAndInvalidElapsedTimeIsIgnored() throws {
        var usage = StarPromptUsage()
        usage.recordForegroundTime(-1)
        usage.recordForegroundTime(.infinity)
        usage.recordForegroundTime(.nan)
        #expect(usage.foregroundSeconds == 0)
        for _ in 0..<100 { usage.recordOpen(origin: .user) }
        usage.recordForegroundTime(100_000)
        #expect(usage.documentOpens == 5)
        #expect(usage.foregroundSeconds == 600)

        let decoded = try JSONDecoder().decode(StarPromptUsage.self, from: Data(
            #"{"documentOpens":-1,"foregroundSeconds":-10,"hasBeenOffered":false}"#.utf8
        ))
        #expect(decoded == StarPromptUsage())
    }
}

@Suite(.serialized)
@MainActor
struct StarPromptNoticeTests {
    @Test func noticeTracksHostAppearanceAndThemeUntilDismissed() throws {
        let originalTheme = ThemeStore.shared.current
        defer { ThemeStore.shared.select(named: originalTheme.name) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let notice = StarPromptNotice(parent: window, openRepository: {})
        defer { notice.dismiss(); window.close() }
        notice.show()
        #expect(notice.panel.appearance?.name == .aqua)
        window.appearance = NSAppearance(named: .darkAqua)
        #expect(notice.panel.appearance?.name == .darkAqua)
        ThemeStore.shared.select(named: "Warm Dark")
        #expect(notice.panel.appearance?.name == .darkAqua)
        let expected = StyleSheet(theme: ThemeStore.shared.current, appearance: window.effectiveAppearance)
        #expect(notice.panel.contentView?.layer?.backgroundColor == expected.background.cgColor)
    }

    @Test func successfulInPlaceOpensCountButFailedOpensDoNot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Reading.md")
        let destination = folder.appendingPathComponent("Destination.md")
        try "# Reading\n\nA local document.\n".write(to: file, atomically: true, encoding: .utf8)
        try "# Destination\n".write(to: destination, atomically: true, encoding: .utf8)
        let controller = DocumentWindowController()
        defer { controller.close() }
        var opens = 0
        controller.onDocumentOpen = { opens += 1 }
        try controller.open(file, mode: .live)
        #expect(opens == 0)
        #expect(controller.openInPlace(destination) === controller)
        #expect(opens == 1)
        #expect(controller.openInPlace(folder.appendingPathComponent("Missing.md")) == nil)
        #expect(controller.markdownDocument.url == destination)
        #expect(opens == 1)
    }

    @Test func noticePreservesDocumentGeometryAndFocusAndDismissesCleanly() throws {
        let controller = DocumentWindowController()
        let window = try #require(controller.window)
        let textView = controller.primaryContainer.textView
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(textView)
        let responder = window.firstResponder
        let frame = controller.primaryContainer.frame
        let selection = textView.selectedRange()
        let notice = StarPromptNotice(parent: window, openRepository: {})
        defer { notice.dismiss(); controller.close() }
        notice.show()
        window.contentView?.layoutSubtreeIfNeeded()
        notice.panel.contentView?.layoutSubtreeIfNeeded()
        #expect(window.firstResponder === responder)
        #expect(controller.primaryContainer.frame == frame)
        #expect(textView.selectedRange() == selection)
        #expect(notice.panel.parent === window)
        #expect(notice.panel.frame.width <= window.frame.width)
        notice.dismiss()
        #expect(notice.panel.parent == nil)
        #expect(!notice.panel.isVisible)
    }

    @Test func usagePersistenceDoesNotBroadcastVisualSettingsChanges() {
        let original = Preferences.shared.values
        defer { Preferences.shared.update { $0 = original } }
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Preferences.didChange, object: Preferences.shared, queue: .main
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        Preferences.shared.update { $0.starPrompt.recordAsk(at: Date()) }
        #expect(notifications == 0)
        Preferences.shared.update { $0.showInvisibles.toggle() }
        #expect(notifications == 1)
    }
}

@Suite(.serialized)
@MainActor
struct StarPopupTests {
    private func parent() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func anUpdateAsksOnceOverTheDocument() throws {
        let window = parent()
        defer { window.close() }
        var available: NSWindow?
        var saved = StarPromptUsage()
        var opened = 0
        let coordinator = StarPromptCoordinator(
            usage: StarPromptUsage(), save: { saved = $0 }, document: { nil },
            updateAskWindow: { available }, openRepository: { opened += 1 }
        )
        defer { coordinator.stop() }
        coordinator.askAfterUpdate()
        #expect(coordinator.popup == nil, "Asked without an update")
        coordinator.recordUpdate()
        coordinator.askAfterUpdate()
        #expect(coordinator.popup == nil && saved.awaitsUpdateAsk, "Used up the ask with no window to show it over")

        available = window
        coordinator.askAfterUpdate()
        let popup = try #require(coordinator.popup?.window)
        #expect(abs(popup.frame.midX - window.frame.midX) <= 1)
        #expect(!saved.awaitsUpdateAsk && saved.hasBeenOffered)
        try #require(popup.contentView as? StarPopupView).star.performClick(nil)
        #expect(opened == 1 && !popup.isVisible)

        coordinator.recordUpdate()
        #expect(!saved.awaitsUpdateAsk, "Asked again straight after the next update")
    }

    @Test func openingTheRepositoryFromTheHelpMenuClosesThePopup() throws {
        let window = parent()
        defer { window.close() }
        let coordinator = StarPromptCoordinator(
            usage: StarPromptUsage(), save: { _ in }, document: { nil },
            updateAskWindow: { window }, openRepository: {}
        )
        defer { coordinator.stop() }
        coordinator.recordUpdate()
        coordinator.askAfterUpdate()
        let popup = try #require(coordinator.popup?.window)
        #expect(popup.isVisible)
        coordinator.recordRepositoryOpened()
        #expect(!popup.isVisible)
    }

    @Test func strayKeysDoNotOpenTheRepositoryAndEscapeCloses() throws {
        let window = parent()
        defer { window.close() }
        var opened = 0
        let controller = StarPopupWindowController(openRepository: { opened += 1 })
        controller.show(over: window)
        let popup = try #require(controller.window)
        let input = WindowInput(popup)
        #expect(popup.firstResponder === popup)
        try input.press(.return)
        try input.type(" ")
        #expect(opened == 0 && popup.isVisible)
        try input.press(.escape)
        #expect(opened == 0 && !popup.isVisible)
    }

    @Test func theWordsAndButtonsFit() throws {
        let controller = StarPopupWindowController(openRepository: {})
        defer { controller.close() }
        let view = try #require(controller.window?.contentView as? StarPopupView)
        view.layoutSubtreeIfNeeded()
        for label in view.subviews.compactMap({ $0 as? NSTextField }) {
            #expect(label.frame.height >= label.intrinsicContentSize.height - 0.5)
            #expect(view.bounds.contains(label.frame))
        }
        #expect(view.bounds.contains(view.star.frame) && view.bounds.contains(view.notNow.frame))
        #expect(view.star.frame.minY >= view.notNow.frame.maxY)
    }
}
