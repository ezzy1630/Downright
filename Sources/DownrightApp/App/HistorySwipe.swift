import AppKit
import MarkdownRender

enum HistorySwipePolicy {
    enum Direction: Equatable {
        case back
        case forward
    }

    static let modifiers: NSEvent.ModifierFlags = [.shift]

    static func isSpelledCorrectly(_ held: NSEvent.ModifierFlags) -> Bool {
        held == modifiers
    }

    static let intentThreshold: CGFloat = 14
    static let axisDominance: CGFloat = 1.5
    static let commitFraction: CGFloat = 0.2
    static let minimumCommitDistance: CGFloat = 56
    static let maximumCommitDistance: CGFloat = 120
    static let flickVelocity: CGFloat = 260
    static let maximumGive: CGFloat = 30

    typealias Claim = DocumentSwipePhysics.Claim

    static func claim(horizontal: CGFloat, vertical: CGFloat) -> Claim {
        DocumentSwipePhysics.claim(
            horizontal: horizontal,
            vertical: vertical,
            intentThreshold: intentThreshold,
            axisDominance: axisDominance
        )
    }

    /// `translation` is accumulated `scrollingDeltaX`, which AppKit has
    /// already flipped for the trackpad's scroll-direction preference, so this
    /// never reads the setting itself.  Positive pushes the page right and
    /// uncovers what sits to its left, which is where you have already been.
    static func direction(translation: CGFloat) -> Direction? {
        if translation > 0 { return .back }
        if translation < 0 { return .forward }
        return nil
    }

    static func commitDistance(paneWidth: CGFloat) -> CGFloat {
        DocumentSwipePhysics.commitDistance(
            paneWidth: paneWidth,
            fraction: commitFraction,
            minimum: minimumCommitDistance,
            maximum: maximumCommitDistance
        )
    }

    static func shouldCommit(
        translation: CGFloat,
        velocity: CGFloat,
        paneWidth: CGFloat
    ) -> Bool {
        DocumentSwipePhysics.shouldCommit(
            translation: translation,
            velocity: velocity,
            distance: commitDistance(paneWidth: paneWidth),
            flickVelocity: flickVelocity
        )
    }

    static func give(_ translation: CGFloat) -> CGFloat {
        DocumentSwipePhysics.give(translation, limit: maximumGive)
    }
}

@MainActor
final class HistorySwipeCoordinator: ScrollGestureHandler {
    struct Host {
        var panes: () -> [MarkdownContainerView]
        var styleSheet: () -> StyleSheet
        var canMove: (HistorySwipePolicy.Direction) -> Bool
        var takePage: () -> Void = {}
        var move: (HistorySwipePolicy.Direction) -> Void
        var performHapticFeedback: () -> Void = {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private enum State {
        case idle
        case undecided
        case scrolling
        case swiping
        case settling
    }

    private let host: Host
    private var state: State = .idle
    private var horizontalTravel: CGFloat = 0
    private var verticalTravel: CGFloat = 0
    private var translation: CGFloat = 0
    private var velocity: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0
    private var paneWidth: CGFloat = 0
    private var direction: HistorySwipePolicy.Direction = .back
    private var passedCommitPoint = false
    private var swallowsMomentum = false
    private let gives = PaneGiveTrack()

    init(host: Host) {
        self.host = host
    }

    var isTracking: Bool { state == .swiping }
    var isSettling: Bool { state == .settling }
    var isClaimingGesture: Bool { isTracking || isSettling }
    var trackedDirectionForTesting: HistorySwipePolicy.Direction? {
        isTracking ? direction : nil
    }

    func newPhysicalGesture() {
        swallowsMomentum = false
        cancelInFlight()
    }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }

        guard event.momentumPhase.isEmpty else {
            let swallow = swallowsMomentum || state == .settling
            if !event.momentumPhase.intersection([.ended, .cancelled]).isEmpty {
                swallowsMomentum = false
            }
            return swallow
        }

        if event.phase == .began { newPhysicalGesture() }

        if !isClaimingGesture,
           !HistorySwipePolicy.isSpelledCorrectly(ScrollGestureModifiers.held(in: event)) {
            if state == .undecided { state = .scrolling }
            return false
        }

        switch event.phase {
        case .began:
            beginGesture(at: event.timestamp)
            return false
        case .changed:
            return track(event)
        case .ended, .cancelled:
            return endGesture(cancelled: event.phase == .cancelled)
        default:
            return state == .swiping
        }
    }

    func cancelInFlight() {
        let heldPage = isClaimingGesture
        state = .idle
        if heldPage { gives.release() }
    }

    private func beginGesture(at timestamp: TimeInterval) {
        state = .undecided
        horizontalTravel = 0
        verticalTravel = 0
        translation = 0
        velocity = 0
        passedCommitPoint = false
        swallowsMomentum = false
        lastTimestamp = timestamp
    }

    private func track(_ event: NSEvent) -> Bool {
        switch state {
        case .idle, .scrolling, .settling:
            return false
        case .undecided:
            horizontalTravel += event.scrollingDeltaX
            verticalTravel += event.scrollingDeltaY
            switch HistorySwipePolicy.claim(
                horizontal: horizontalTravel,
                vertical: verticalTravel
            ) {
            case .undecided:
                return false
            case .scroll:
                state = .scrolling
                return false
            case .swipe:
                translation = horizontalTravel
                lastTimestamp = event.timestamp
                guard beginSwipe() else {
                    state = .scrolling
                    return false
                }
            }
        case .swiping:
            translation += event.scrollingDeltaX
            velocity = DocumentSwipePhysics.velocity(
                current: velocity,
                delta: event.scrollingDeltaX,
                elapsed: event.timestamp - lastTimestamp
            )
            lastTimestamp = event.timestamp
        }

        applyTranslation()
        return true
    }

    private func beginSwipe() -> Bool {
        guard let heading = HistorySwipePolicy.direction(translation: translation) else {
            return false
        }
        guard host.canMove(heading) else { return false }
        let widest = host.panes().map(\.bounds.width).max() ?? 0
        guard widest > 1 else { return false }

        direction = heading
        paneWidth = widest
        state = .swiping
        swallowsMomentum = true
        host.takePage()
        if !host.styleSheet().reduceMotion {
            gives.engage(host.panes())
        }
        return true
    }

    private func applyTranslation() {
        gives.place(HistorySwipePolicy.give(translation))
        let past = abs(translation) >= HistorySwipePolicy.commitDistance(paneWidth: paneWidth)
        if past != passedCommitPoint {
            passedCommitPoint = past
            if past { host.performHapticFeedback() }
        }
    }

    private func endGesture(cancelled: Bool) -> Bool {
        guard state == .swiping else {
            if state != .settling { state = .idle }
            return false
        }
        let commit = !cancelled
            && HistorySwipePolicy.shouldCommit(
                translation: translation,
                velocity: velocity,
                paneWidth: paneWidth
            )
            && host.canMove(direction)

        if commit {
            gives.release()
            state = .idle
            host.move(direction)
            return true
        }

        guard gives.isEngaged else {
            state = .idle
            return true
        }
        state = .settling
        gives.settle { [weak self] in self?.finishSettle() }
        return true
    }

    private func finishSettle() {
        guard state == .settling else { return }
        state = .idle
        gives.release()
    }
}
