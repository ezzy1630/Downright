import AppKit
import MarkdownCore
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct ScrollZoomTests {


    private func scroll(
        deltaY: CGFloat = 0,
        deltaX: CGFloat = 0,
        phase: CGScrollPhase? = .changed,
        momentum: CGMomentumScrollPhase = CGMomentumScrollPhase.none,
        precise: Bool = true,
        modifiers: NSEvent.ModifierFlags = [],
        at seconds: TimeInterval = 0
    ) throws -> NSEvent {
        try SyntheticScroll.event(
            deltaX: deltaX, deltaY: deltaY, phase: phase, momentum: momentum,
            precise: precise, modifiers: modifiers, at: seconds
        )
    }

    private final class Recorder {
        var textSteps: [Int] = []
        var detailSteps: [Int] = []
        var haptics = 0

        var host: ScrollZoomCoordinator.Host {
            ScrollZoomCoordinator.Host(
                stepTextSize: { [self] in textSteps.append($0) },
                stepDetail: { [self] in detailSteps.append($0) },
                performHapticFeedback: { [self] in haptics += 1 }
            )
        }
    }

    @Test
    func syntheticEventsCarryModifiersAndBothDeltaKinds() throws {
        let trackpad = try scroll(deltaY: -18, modifiers: .command, at: 1)
        #expect(trackpad.hasPreciseScrollingDeltas)
        #expect(trackpad.modifierFlags.contains(.command))
        #expect(!trackpad.modifierFlags.contains(.option))
        #expect(abs(trackpad.scrollingDeltaY - -18) < 0.001)

        let wheel = try scroll(deltaY: 3, phase: nil, precise: false, modifiers: .option)
        #expect(!wheel.hasPreciseScrollingDeltas)
        #expect(wheel.modifierFlags.contains(.option))
        #expect(abs(wheel.scrollingDeltaY - 3) < 0.001)

        let bare = try scroll(deltaY: 4)
        #expect(ScrollGestureModifiers.held(in: bare).isEmpty)

        let later = try scroll(deltaY: 4, at: 2)
        #expect(abs((later.timestamp - bare.timestamp) - 2) < 0.001)
    }


    @Test
    func onlyExactlyCommandOrExactlyOptionIsAZoom() {
        #expect(ScrollZoomPolicy.intent(for: [.command]) == .textSize)
        #expect(ScrollZoomPolicy.intent(for: [.option]) == .structuralDetail)
        #expect(ScrollZoomPolicy.intent(for: []) == nil)
        #expect(ScrollZoomPolicy.intent(for: [.command, .shift]) == nil)
        #expect(ScrollZoomPolicy.intent(for: [.option, .control]) == nil)
        #expect(ScrollZoomPolicy.intent(for: [.control]) == nil)
        #expect(ScrollZoomPolicy.intent(for: [.shift]) == nil)
    }

    @Test
    func capsLockAndFnRideAlongWithoutCancellingAZoom() throws {
        let event = try scroll(deltaY: -10, modifiers: [.command, .capsLock, .function])
        #expect(ScrollZoomPolicy.intent(for: ScrollGestureModifiers.held(in: event)) == .textSize)
    }

    @Test
    func aWheelsAccelerationIsThrownAwayAndATrackpadsPointsAreNot() {
        #expect(ScrollZoomPolicy.contribution(deltaY: 37.5, precise: true) == 37.5)
        #expect(ScrollZoomPolicy.contribution(deltaY: -37.5, precise: true) == -37.5)
        #expect(ScrollZoomPolicy.contribution(deltaY: 12, precise: false) == 1)
        #expect(ScrollZoomPolicy.contribution(deltaY: -12, precise: false) == -1)
        #expect(ScrollZoomPolicy.contribution(deltaY: 1, precise: false) == 1)
        #expect(ScrollZoomPolicy.contribution(deltaY: 0, precise: false) == 0)
    }

    @Test
    func detailAsksForMoreTravelThanTextSize() {
        #expect(ScrollZoomPolicy.stepThreshold(.structuralDetail, precise: true)
            > ScrollZoomPolicy.stepThreshold(.textSize, precise: true))
        #expect(ScrollZoomPolicy.stepThreshold(.textSize, precise: false)
            == ScrollZoomPolicy.wheelStepLines)
        #expect(ScrollZoomPolicy.stepThreshold(.structuralDetail, precise: false)
            == ScrollZoomPolicy.wheelStepLines)
    }

    @Test
    func textSizeRampsAndStructuralDetailDoesNot() {
        #expect(ScrollZoomPolicy.allowsFurtherSteps(.textSize, spent: 0))
        #expect(ScrollZoomPolicy.allowsFurtherSteps(.textSize, spent: 9))
        #expect(ScrollZoomPolicy.allowsFurtherSteps(.structuralDetail, spent: 0))
        #expect(!ScrollZoomPolicy.allowsFurtherSteps(.structuralDetail, spent: 1))
        #expect(!ScrollZoomPolicy.allowsFurtherSteps(.structuralDetail, spent: -1))
    }

    @Test
    func stepsAreEarnedByTravelAndCappedByWhatTheGestureHasLeft() {
        let text = ScrollZoomPolicy.textSizeStepPoints
        #expect(ScrollZoomPolicy.steps(
            .textSize, accumulated: text - 0.01, spent: 0, precise: true) == 0)
        #expect(ScrollZoomPolicy.steps(
            .textSize, accumulated: text, spent: 0, precise: true) == 1)
        #expect(ScrollZoomPolicy.steps(
            .textSize, accumulated: text * 3.5, spent: 4, precise: true) == 3)
        #expect(ScrollZoomPolicy.steps(
            .textSize, accumulated: -text * 2, spent: 0, precise: true) == -2)

        let detail = ScrollZoomPolicy.detailStepPoints
        #expect(ScrollZoomPolicy.steps(
            .structuralDetail, accumulated: detail - 0.01, spent: 0, precise: true) == 0)
        #expect(ScrollZoomPolicy.steps(
            .structuralDetail, accumulated: detail, spent: 0, precise: true) == 1)
        #expect(ScrollZoomPolicy.steps(
            .structuralDetail, accumulated: detail * 5, spent: 0, precise: true) == 1)
        #expect(ScrollZoomPolicy.steps(
            .structuralDetail, accumulated: -detail * 5, spent: 0, precise: true) == -1)
        #expect(ScrollZoomPolicy.steps(
            .structuralDetail, accumulated: detail * 5, spent: 1, precise: true) == 0)
    }

    @Test
    func aWheelsGestureIsTheQuietAroundIt() {
        #expect(!ScrollZoomPolicy.startsNewWheelGesture(since: 0))
        #expect(!ScrollZoomPolicy.startsNewWheelGesture(since: 0.03))
        #expect(!ScrollZoomPolicy.startsNewWheelGesture(
            since: ScrollZoomPolicy.wheelGestureGap - 0.001))
        #expect(ScrollZoomPolicy.startsNewWheelGesture(
            since: ScrollZoomPolicy.wheelGestureGap))
        #expect(ScrollZoomPolicy.startsNewWheelGesture(since: 5))
    }


    @Test
    func anUnmodifiedScrollIsNeverClaimedAndNeverZooms() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(!zoom.handle(try scroll(phase: .began, at: 0)))
        for step in 1...20 {
            #expect(!zoom.handle(try scroll(deltaY: -40, at: TimeInterval(step) * 0.008)))
        }
        #expect(!zoom.handle(try scroll(phase: .ended, at: 0.2)))
        #expect(recorder.textSteps.isEmpty)
        #expect(recorder.detailSteps.isEmpty)
    }


    @Test
    func commandScrollBanksTravelAndReleasesWholeSteps() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)
        let step = ScrollZoomPolicy.textSizeStepPoints

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .command, at: 0)))
        #expect(zoom.handle(try scroll(deltaY: step / 2, modifiers: .command, at: 0.008)))
        #expect(recorder.textSteps.isEmpty)

        #expect(zoom.handle(try scroll(deltaY: step / 2, modifiers: .command, at: 0.016)))
        #expect(recorder.textSteps == [1])
        #expect(abs(zoom.accumulatedTravelForTesting) < 0.001)

        #expect(zoom.handle(try scroll(deltaY: step * 2, modifiers: .command, at: 0.024)))
        #expect(recorder.textSteps == [1, 2])
        #expect(recorder.detailSteps.isEmpty)
        #expect(recorder.haptics == 0)
    }

    @Test
    func commandScrollTheOtherWayMakesTextSmaller() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .command, at: 0)))
        #expect(zoom.handle(try scroll(
            deltaY: -ScrollZoomPolicy.textSizeStepPoints, modifiers: .command, at: 0.008)))
        #expect(recorder.textSteps == [-1])
    }

    @Test
    func theMomentumTailIsSwallowedButNeverZooms() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)
        let step = ScrollZoomPolicy.textSizeStepPoints

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .command, at: 0)))
        #expect(zoom.handle(try scroll(deltaY: step, modifiers: .command, at: 0.008)))
        #expect(zoom.handle(try scroll(phase: .ended, modifiers: .command, at: 0.016)))
        #expect(recorder.textSteps == [1])

        for tick in 1...20 {
            let event = try scroll(
                deltaY: 200, phase: nil, momentum: .continuous,
                modifiers: .command, at: 0.016 + TimeInterval(tick) * 0.008
            )
            #expect(zoom.handle(event))
        }
        #expect(recorder.textSteps == [1])
    }

    @Test
    func lettingGoOfTheModifierHandsTheRestOfTheGestureBack() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)
        let step = ScrollZoomPolicy.textSizeStepPoints

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .command, at: 0)))
        #expect(zoom.handle(try scroll(deltaY: step, modifiers: .command, at: 0.008)))
        #expect(recorder.textSteps == [1])
        #expect(!zoom.handle(try scroll(deltaY: step * 4, at: 0.016)))
        #expect(recorder.textSteps == [1])
    }


    @Test
    func optionScrollSpendsExactlyOneLevelPerTrackpadGesture() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .option, at: 0)))
        for step in 1...20 {
            let event = try scroll(
                deltaY: -40, modifiers: .option, at: TimeInterval(step) * 0.008
            )
            #expect(zoom.handle(event))
        }
        #expect(recorder.detailSteps == [-1])
        #expect(recorder.haptics == 1)
        #expect(zoom.handle(try scroll(phase: .ended, modifiers: .option, at: 0.2)))

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .option, at: 0.4)))
        for step in 1...20 {
            let event = try scroll(
                deltaY: -40, modifiers: .option, at: 0.4 + TimeInterval(step) * 0.008
            )
            #expect(zoom.handle(event))
        }
        #expect(recorder.detailSteps == [-1, -1])
        #expect(recorder.haptics == 2)
    }

    @Test
    func aShortOptionNudgeDoesNotMoveTheDetailLevel() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .option, at: 0)))
        #expect(zoom.handle(try scroll(
            deltaY: -(ScrollZoomPolicy.detailStepPoints - 1), modifiers: .option, at: 0.008)))
        #expect(zoom.handle(try scroll(phase: .ended, modifiers: .option, at: 0.016)))
        #expect(recorder.detailSteps.isEmpty)
        #expect(zoom.accumulatedTravelForTesting == 0)
        #expect(zoom.stepsFiredForTesting == 0)
    }

    @Test
    func optionScrollUpwardShowsMoreDetail() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .option, at: 0)))
        #expect(zoom.handle(try scroll(
            deltaY: ScrollZoomPolicy.detailStepPoints, modifiers: .option, at: 0.008)))
        #expect(recorder.detailSteps == [1])
    }


    @Test
    func oneWheelNotchIsOneTextSizeStepHoweverHardItIsSpun() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(
            deltaY: 1, phase: nil, precise: false, modifiers: .command, at: 1)))
        #expect(recorder.textSteps == [1])
        #expect(zoom.handle(try scroll(
            deltaY: 12, phase: nil, precise: false, modifiers: .command, at: 1.03)))
        #expect(recorder.textSteps == [1, 1])
        #expect(zoom.handle(try scroll(
            deltaY: 12, phase: nil, precise: false, modifiers: .command, at: 1.06)))
        #expect(recorder.textSteps == [1, 1, 1])
    }

    @Test
    func aSpinOfTheWheelIsOneStructuralLevelAndADeliberateNotchIsAnother() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        for tick in 0...9 {
            let event = try scroll(
                deltaY: -8, phase: nil, precise: false, modifiers: .option,
                at: 1 + TimeInterval(tick) * 0.03
            )
            #expect(zoom.handle(event))
        }
        #expect(recorder.detailSteps == [-1])

        #expect(zoom.handle(try scroll(
            deltaY: -1, phase: nil, precise: false, modifiers: .option,
            at: 1 + 9 * 0.03 + ScrollZoomPolicy.wheelGestureGap + 0.05
        )))
        #expect(recorder.detailSteps == [-1, -1])
        #expect(recorder.haptics == 2)
    }

    @Test
    func switchingModifierMidStreamStartsTheOtherScaleFromZero() throws {
        let recorder = Recorder()
        let zoom = ScrollZoomCoordinator(host: recorder.host)

        #expect(zoom.handle(try scroll(phase: .began, modifiers: .option, at: 0)))
        #expect(zoom.handle(try scroll(
            deltaY: -(ScrollZoomPolicy.detailStepPoints - 5), modifiers: .option, at: 0.008)))
        #expect(recorder.detailSteps.isEmpty)

        #expect(zoom.handle(try scroll(deltaY: -5, modifiers: .command, at: 0.016)))
        #expect(recorder.textSteps.isEmpty)
        #expect(recorder.detailSteps.isEmpty)
        #expect(zoom.handle(try scroll(
            deltaY: -ScrollZoomPolicy.textSizeStepPoints, modifiers: .command, at: 0.024)))
        #expect(recorder.textSteps == [-1])
    }


    @Test
    func optionScrollMovesTheDocumentsDetailLevelThroughTheRealCommands() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        controller.window?.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
        controller.window?.layoutIfNeeded()
        #expect(controller.containerTextView.zoomLevel == .everything)

        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .began, modifiers: .option, at: 0))
        for step in 1...10 {
            let event = try scroll(
                deltaY: -30, modifiers: .option, at: TimeInterval(step) * 0.008
            )
            #expect(controller.documentScrollGestures.handle(event))
        }
        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .ended, modifiers: .option, at: 0.1))

        #expect(controller.containerTextView.zoomLevel == .skeleton)
        #expect(controller.markdownDocument.state.zoomLevel == .skeleton)
    }

    @Test
    func commandScrollMovesTheReadingTextSize() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        controller.window?.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
        controller.window?.layoutIfNeeded()

        let original = Preferences.shared.values.textSizeAdjustment
        defer { Preferences.shared.update { $0.textSizeAdjustment = original } }
        Preferences.shared.update { $0.textSizeAdjustment = 0 }

        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .began, modifiers: .command, at: 0))
        #expect(controller.documentScrollGestures.handle(try scroll(
            deltaY: ScrollZoomPolicy.textSizeStepPoints * 2, modifiers: .command, at: 0.008)))
        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .ended, modifiers: .command, at: 0.016))

        #expect(Preferences.shared.values.textSizeAdjustment == 2)
    }

    @Test
    func aModifiedSidewaysScrollNeverSwitchesPresentation() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        controller.window?.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
        controller.window?.layoutIfNeeded()
        controller.primaryContainer.layoutSubtreeIfNeeded()

        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .began, modifiers: .command, at: 0))
        for step in 1...12 {
            let event = try scroll(
                deltaX: -20, modifiers: .command, at: TimeInterval(step) * 0.008
            )
            #expect(controller.documentScrollGestures.handle(event))
        }
        _ = controller.documentScrollGestures.handle(
            try scroll(phase: .ended, modifiers: .command, at: 0.12))

        #expect(controller.presentationSegment == 0)
        #expect(!controller.presentationSwipe.isTracking)
    }
}
