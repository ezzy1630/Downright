import AppKit
import MarkdownRender

enum ScrollZoomPolicy {
    enum Intent: Equatable {
        case textSize
        case structuralDetail
    }

    static func intent(for held: NSEvent.ModifierFlags) -> Intent? {
        if held == .command { return .textSize }
        if held == .option { return .structuralDetail }
        return nil
    }

    static let textSizeStepPoints: CGFloat = 26

    static let detailStepPoints: CGFloat = 60

    static let wheelStepLines: CGFloat = 1

    static let maximumWheelLinesPerEvent: CGFloat = 1

    static let detailStepsPerGesture = 1

    static let wheelGestureGap: TimeInterval = 0.2

    static func stepThreshold(_ intent: Intent, precise: Bool) -> CGFloat {
        guard precise else { return wheelStepLines }
        switch intent {
        case .textSize: return textSizeStepPoints
        case .structuralDetail: return detailStepPoints
        }
    }

    /// Precise deltas are already points and are taken as they come.  Coarse
    /// deltas are lines with macOS's acceleration curve baked in, and that
    /// curve is the enemy of a detent, so it is thrown away.
    static func contribution(deltaY: CGFloat, precise: Bool) -> CGFloat {
        guard !precise else { return deltaY }
        return min(max(deltaY, -maximumWheelLinesPerEvent), maximumWheelLinesPerEvent)
    }

    static func allowsFurtherSteps(_ intent: Intent, spent: Int) -> Bool {
        switch intent {
        case .textSize: return true
        case .structuralDetail: return abs(spent) < detailStepsPerGesture
        }
    }

    /// Sign follows `scrollingDeltaY` untouched, which AppKit has already
    /// flipped for the scroll-direction preference — so the direction that
    /// scrolls toward the top of the document is the direction that zooms in,
    /// whichever way the reader has their trackpad set up.
    static func steps(
        _ intent: Intent,
        accumulated: CGFloat,
        spent: Int,
        precise: Bool
    ) -> Int {
        let threshold = stepThreshold(intent, precise: precise)
        guard threshold > 0, allowsFurtherSteps(intent, spent: spent) else { return 0 }
        let earned = Int(accumulated / threshold)
        guard earned != 0 else { return 0 }
        switch intent {
        case .textSize:
            return earned
        case .structuralDetail:
            let remaining = detailStepsPerGesture - abs(spent)
            return max(-remaining, min(remaining, earned))
        }
    }

    static func startsNewWheelGesture(since elapsed: TimeInterval) -> Bool {
        elapsed >= wheelGestureGap
    }
}

@MainActor
final class ScrollZoomCoordinator: ScrollGestureHandler {
    struct Host {
        var stepTextSize: (Int) -> Void
        var stepDetail: (Int) -> Void
        var performHapticFeedback: () -> Void = {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private let host: Host
    private var intent: ScrollZoomPolicy.Intent?
    private var accumulated: CGFloat = 0
    private var spent = 0
    private var lastTimestamp: TimeInterval = -.greatestFiniteMagnitude

    init(host: Host) {
        self.host = host
    }

    var accumulatedTravelForTesting: CGFloat { accumulated }
    var stepsFiredForTesting: Int { spent }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard let intent = ScrollZoomPolicy.intent(for: ScrollGestureModifiers.held(in: event))
        else {
            self.intent = nil
            return false
        }

        let precise = event.hasPreciseScrollingDeltas
        if intent != self.intent { beginGesture(intent, at: event.timestamp) }
        if precise {
            if event.phase == .began { beginGesture(intent, at: event.timestamp) }
        } else if ScrollZoomPolicy.startsNewWheelGesture(since: event.timestamp - lastTimestamp) {
            beginGesture(intent, at: event.timestamp)
        }
        lastTimestamp = event.timestamp

        guard event.momentumPhase.isEmpty else { return true }

        if event.phase == .ended || event.phase == .cancelled {
            endGesture()
            return true
        }

        accumulated += ScrollZoomPolicy.contribution(
            deltaY: event.scrollingDeltaY, precise: precise
        )
        let steps = ScrollZoomPolicy.steps(
            intent, accumulated: accumulated, spent: spent, precise: precise
        )
        guard steps != 0 else { return true }
        accumulated -= CGFloat(steps) * ScrollZoomPolicy.stepThreshold(intent, precise: precise)
        spent += steps

        switch intent {
        case .textSize:
            host.stepTextSize(steps)
        case .structuralDetail:
            host.stepDetail(steps)
            host.performHapticFeedback()
        }
        return true
    }

    private func beginGesture(_ intent: ScrollZoomPolicy.Intent, at timestamp: TimeInterval) {
        self.intent = intent
        accumulated = 0
        spent = 0
        lastTimestamp = timestamp
    }

    private func endGesture() {
        intent = nil
        accumulated = 0
        spent = 0
    }
}
