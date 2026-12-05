import AppKit
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct PresentationSwipeTests {


    private func scroll(
        deltaX: CGFloat = 0,
        deltaY: CGFloat = 0,
        phase: CGScrollPhase? = .changed,
        momentum: CGMomentumScrollPhase = CGMomentumScrollPhase.none,
        precise: Bool = true,
        at seconds: TimeInterval = 0
    ) throws -> NSEvent {
        let event = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = []
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(deltaY))
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(deltaX))
        if let phase {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        }
        event.setIntegerValueField(
            .scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue)
        )
        event.timestamp = UInt64(max(0, seconds) * 1_000_000_000)
        return try #require(NSEvent(cgEvent: event))
    }

    private func sizedController(reduceMotion: Bool) -> DocumentWindowController {
        let controller = DocumentWindowController()
        controller.window?.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
        controller.window?.layoutIfNeeded()
        controller.primaryContainer.layoutSubtreeIfNeeded()
        controller.activeStyleSheet = StyleSheet(
            theme: controller.activeStyleSheet.theme,
            appearance: controller.window?.effectiveAppearance ?? NSAppearance.currentDrawing(),
            reduceMotionOverride: reduceMotion
        )
        return controller
    }

    @Test
    func syntheticScrollEventsCarryTrackpadPhasesAndPreciseDeltas() throws {
        let event = try scroll(deltaX: -20, deltaY: 3, phase: .began, at: 1)
        #expect(event.hasPreciseScrollingDeltas)
        #expect(event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty)
        #expect(event.phase == .began)
        #expect(event.momentumPhase.isEmpty)
        #expect(abs(event.scrollingDeltaX - -20) < 0.001)
        #expect(abs(event.scrollingDeltaY - 3) < 0.001)

        let ended = try scroll(phase: .ended)
        #expect(ended.phase == .ended)

        let coasting = try scroll(deltaX: -8, phase: nil, momentum: .continuous)
        #expect(!coasting.momentumPhase.isEmpty)
    }


    @Test
    func swipeIsClaimedOnlyWhenItIsDecidedlySideways() {
        #expect(PresentationSwipePolicy.claim(horizontal: 4, vertical: 2) == .undecided)
        #expect(PresentationSwipePolicy.claim(horizontal: -11, vertical: 0) == .undecided)
        #expect(PresentationSwipePolicy.claim(horizontal: -12, vertical: 0) == .swipe)
        #expect(PresentationSwipePolicy.claim(horizontal: 30, vertical: 20) == .swipe)
        #expect(PresentationSwipePolicy.claim(horizontal: 30, vertical: 25) == .scroll)
        #expect(PresentationSwipePolicy.claim(horizontal: 10, vertical: 40) == .scroll)
        #expect(PresentationSwipePolicy.claim(horizontal: 0, vertical: -12) == .scroll)
        #expect(PresentationSwipePolicy.claim(horizontal: 9, vertical: 8) == .undecided)
    }

    @Test
    func contentFollowsTheFingersOntoTheRail() {
        #expect(PresentationSwipePolicy.targetSegment(translation: -40) == 1)
        #expect(PresentationSwipePolicy.targetSegment(translation: 40) == 0)
        #expect(PresentationSwipePolicy.targetSegment(translation: 0) == nil)
    }

    @Test
    func commitDistanceStaysReachableAtEveryPaneWidth() {
        #expect(PresentationSwipePolicy.commitDistance(paneWidth: 120)
            == PresentationSwipePolicy.minimumCommitDistance)
        #expect(PresentationSwipePolicy.commitDistance(paneWidth: 2400)
            == PresentationSwipePolicy.maximumCommitDistance)
        #expect(PresentationSwipePolicy.commitDistance(paneWidth: 400) == 100)
    }

    @Test
    func railFillsExactlyWhereReleasingWouldCommit() {
        let width: CGFloat = 900
        let distance = PresentationSwipePolicy.commitDistance(paneWidth: width)
        #expect(PresentationSwipePolicy.railProgress(translation: 0, paneWidth: width) == 0)
        #expect(abs(
            PresentationSwipePolicy.railProgress(translation: -distance / 2, paneWidth: width) - 0.5
        ) < 0.001)
        #expect(PresentationSwipePolicy.railProgress(translation: -distance, paneWidth: width) == 1)
        #expect(PresentationSwipePolicy.railProgress(
            translation: -width, paneWidth: width) == 1)
    }

    @Test
    func railPositionRunsFromTheModeYouAreInTowardTheOneYouAreHeadingFor() {
        #expect(PresentationSwipePolicy.railPosition(progress: 0, origin: 0, target: 1) == 0)
        #expect(PresentationSwipePolicy.railPosition(progress: 0.5, origin: 0, target: 1) == 0.5)
        #expect(PresentationSwipePolicy.railPosition(progress: 1, origin: 0, target: 1) == 1)
        #expect(PresentationSwipePolicy.railPosition(progress: 0.25, origin: 1, target: 0) == 0.75)
        #expect(PresentationSwipePolicy.railPosition(progress: 4, origin: 1, target: 0) == 0)
    }

    @Test
    func aShortSwipeCommitsOnlyWhenItIsStillTravelling() {
        let width: CGFloat = 900
        let distance = PresentationSwipePolicy.commitDistance(paneWidth: width)

        #expect(PresentationSwipePolicy.shouldCommit(
            translation: -distance, velocity: 0, paneWidth: width))
        #expect(!PresentationSwipePolicy.shouldCommit(
            translation: -distance + 1, velocity: 0, paneWidth: width))
        #expect(PresentationSwipePolicy.shouldCommit(
            translation: -20, velocity: -600, paneWidth: width))
        #expect(!PresentationSwipePolicy.shouldCommit(
            translation: -20, velocity: 600, paneWidth: width))
        #expect(!PresentationSwipePolicy.shouldCommit(
            translation: 0, velocity: -900, paneWidth: width))
    }

    @Test
    func thePageGivesAgainstTheFingersAndNeverArrives() {
        let limit = PresentationSwipePolicy.maximumGive
        #expect(PresentationSwipePolicy.give(0) == 0)
        #expect(PresentationSwipePolicy.give(-8) < -1)
        #expect(PresentationSwipePolicy.give(40) > 0)
        #expect(PresentationSwipePolicy.give(-40) < 0)
        #expect(abs(PresentationSwipePolicy.give(-40)) < abs(PresentationSwipePolicy.give(-140)))
        #expect(abs(PresentationSwipePolicy.give(-10_000)) < limit)
        #expect(abs(PresentationSwipePolicy.give(-10_000)) > limit * 0.99)
    }


    @Test
    func railTracksTheSwipeAndLandsWithoutSwitchingTwice() {
        var changes: [Int] = []
        var haptics = 0
        let control = ToolbarPresentationControl(
            onChange: { changes.append($0) },
            performHapticFeedback: { haptics += 1 }
        )
        control.frame = NSRect(x: 0, y: 0, width: 184, height: 34)
        control.layoutSubtreeIfNeeded()
        let documentCenter = control.selectedSegmentCenterForTesting

        control.trackSwipe(position: 0.25)
        #expect(control.selectionIndicatorFrameForTesting.midX > documentCenter)
        #expect(control.selectedSegment == 0)
        #expect(haptics == 0)

        control.trackSwipe(position: 1)
        #expect(haptics == 1)
        #expect(changes.isEmpty)

        control.settleSwipe(at: 1)
        #expect(control.selectedSegment == 1)
        #expect(changes.isEmpty)
        #expect(abs(
            control.selectionIndicatorFrameForTesting.midX
                - control.selectedSegmentCenterForTesting
        ) < 0.01)
    }

    @Test
    func railReturnsToWhereItStartedWhenTheSwipeIsAbandoned() {
        let control = ToolbarPresentationControl(onChange: { _ in })
        control.frame = NSRect(x: 0, y: 0, width: 184, height: 34)
        control.layoutSubtreeIfNeeded()
        let documentCenter = control.selectedSegmentCenterForTesting

        control.trackSwipe(position: 0.8)
        #expect(control.selectionIndicatorFrameForTesting.midX > documentCenter)

        control.settleSwipe(at: 0)
        #expect(control.selectedSegment == 0)
        #expect(abs(control.selectionIndicatorFrameForTesting.midX - documentCenter) < 0.01)
    }


    @Test
    func scrollingThePageIsNeverTakenForASwipe() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }

        #expect(!controller.presentationSwipe.handle(try scroll(phase: .began, at: 0)))
        for step in 1...12 {
            let event = try scroll(deltaX: -1, deltaY: -30, at: TimeInterval(step) * 0.008)
            #expect(!controller.presentationSwipe.handle(event))
        }
        #expect(!controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.2)))
        #expect(controller.presentationSegment == 0)
        #expect(!controller.presentationSwipe.isTracking)
    }

    @Test
    func aWheelWithoutPreciseDeltasIsLeftToTheScrollView() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }

        let event = try scroll(deltaX: -80, phase: .changed, precise: false)
        #expect(!controller.presentationSwipe.handle(event))
        #expect(controller.presentationSegment == 0)
    }

    @Test
    func swipingLeftClaimsTheGestureAndLandsOnSource() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }
        let rail = try #require(controller.toolbarPresentationControl)

        #expect(!controller.presentationSwipe.handle(try scroll(phase: .began, at: 0)))
        #expect(!controller.presentationSwipe.handle(try scroll(deltaX: -6, at: 0.008)))
        #expect(controller.presentationSwipe.handle(try scroll(deltaX: -10, at: 0.016)))
        #expect(controller.presentationSwipe.isTracking)
        #expect(rail.selectionIndicatorFrameForTesting.midX
            > rail.selectedSegmentCenterForTesting)

        for step in 3...12 {
            let event = try scroll(deltaX: -20, at: TimeInterval(step) * 0.008)
            #expect(controller.presentationSwipe.handle(event))
        }
        #expect(controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.12)))
        #expect(controller.presentationSegment == 1)
        #expect(rail.selectedSegment == 1)
        #expect(!controller.presentationSwipe.isTracking)
    }

    @Test
    func abandonedSwipeLeavesTheDocumentWhereItWas() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }
        let rail = try #require(controller.toolbarPresentationControl)

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        #expect(controller.presentationSwipe.handle(try scroll(deltaX: -16, at: 0.008)))
        #expect(controller.presentationSwipe.handle(try scroll(deltaX: -4, at: 0.4)))
        #expect(controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.8)))

        #expect(controller.presentationSegment == 0)
        #expect(rail.selectedSegment == 0)
        #expect(!controller.presentationSwipe.isTracking)
    }

    @Test
    func swipingTowardTheModeYouAreAlreadyInIsNotClaimed() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        #expect(!controller.presentationSwipe.handle(try scroll(deltaX: 40, at: 0.008)))
        #expect(!controller.presentationSwipe.isTracking)
        #expect(controller.presentationSegment == 0)
    }

    @Test
    func swipingBackFromSourceReturnsToTheDocument() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }
        controller.changePresentation(to: 1)
        #expect(controller.presentationSegment == 1)

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        for step in 1...10 {
            let event = try scroll(deltaX: 24, at: TimeInterval(step) * 0.008)
            #expect(controller.presentationSwipe.handle(event))
        }
        #expect(controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.1)))
        #expect(controller.presentationSegment == 0)
    }

    @Test
    func theGivePathRendersNothingUntilTheFingersLift() throws {
        PresentationSwitchBudget.resetCalibrationForTesting(millisecondsPerLine: 100)
        defer { PresentationSwitchBudget.resetCalibrationForTesting() }

        let controller = sizedController(reduceMotion: false)
        defer {
            controller.presentationSwipe.cancelInFlight()
            controller.close()
        }
        let paneSubviews = controller.primaryContainer.subviews.count

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        #expect(controller.presentationSwipe.handle(try scroll(deltaX: -40, at: 0.008)))
        let scrollLayer = try #require(controller.primaryContainer.scrollView.layer)

        #expect(controller.presentationSegment == 0)
        #expect(controller.primaryContainer.subviews.count == paneSubviews)
        #expect(scrollLayer.transform.m41 < 0)
        #expect(abs(scrollLayer.transform.m41) <= PresentationSwipePolicy.maximumGive)
        #expect(controller.primaryContainer.layer?.masksToBounds == true)

        controller.presentationSwipe.cancelInFlight()
        #expect(controller.presentationSegment == 0)
        #expect(scrollLayer.transform.m41 == 0)
    }

    @Test
    func theGivePutsThePageBackBeforeTheSwitchDraws() throws {
        PresentationSwitchBudget.resetCalibrationForTesting(millisecondsPerLine: 100)
        defer { PresentationSwitchBudget.resetCalibrationForTesting() }
        let controller = sizedController(reduceMotion: false)
        defer { controller.close() }
        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        for step in 1...10 {
            _ = controller.presentationSwipe.handle(
                try scroll(deltaX: -20, at: TimeInterval(step) * 0.008))
        }
        let scrollLayer = try #require(controller.primaryContainer.scrollView.layer)
        #expect(scrollLayer.transform.m41 < 0)
        #expect(controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.1)))

        #expect(scrollLayer.transform.m41 == 0)
        #expect(controller.presentationSegment == 1)
        #expect(!controller.presentationSwipe.isTracking)
        #expect(!controller.presentationSwipe.isSettling)
    }

    @Test
    func aSwipeInSplitViewCarriesBothPanes() throws {
        let controller = sizedController(reduceMotion: true)
        defer { controller.close() }
        controller.toggleSplitView()
        controller.window?.layoutIfNeeded()
        let split = try #require(controller.splitContainer)
        #expect(controller.documentPanes.count == 2)

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        for step in 1...10 {
            let event = try scroll(deltaX: -24, at: TimeInterval(step) * 0.008)
            #expect(controller.presentationSwipe.handle(event))
        }
        #expect(controller.presentationSwipe.handle(try scroll(phase: .ended, at: 0.1)))

        #expect(controller.primaryContainer.textView.sourceFocus != .none)
        #expect(split.textView.sourceFocus != .none)
    }

    @Test
    func aResizeMidSwipeGroundsItRatherThanFlyingStaleStills() throws {
        let controller = sizedController(reduceMotion: false)
        defer { controller.close() }

        _ = controller.presentationSwipe.handle(try scroll(phase: .began, at: 0))
        #expect(controller.presentationSwipe.handle(try scroll(deltaX: -40, at: 0.008)))
        #expect(controller.presentationSwipe.isTracking)

        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        #expect(controller.presentationSegment == 0)
        #expect(controller.primaryContainer.scrollView.layer?.transform.m41 == 0)
        #expect(!controller.presentationSwipe.isTracking)
        #expect(!controller.presentationSwipe.isSettling)
    }
}
