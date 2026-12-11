import AppKit
import MarkdownRender

enum PresentationSwipePolicy {
    static let intentThreshold: CGFloat = 12
    static let axisDominance: CGFloat = 1.4
    static let commitFraction: CGFloat = 0.25
    static let minimumCommitDistance: CGFloat = 64
    static let maximumCommitDistance: CGFloat = 140
    static let flickVelocity: CGFloat = 260

    typealias Claim = DocumentSwipePhysics.Claim

    static func claim(horizontal: CGFloat, vertical: CGFloat) -> Claim {
        DocumentSwipePhysics.claim(
            horizontal: horizontal,
            vertical: vertical,
            intentThreshold: intentThreshold,
            axisDominance: axisDominance
        )
    }

    /// AppKit applies the user's scroll direction to the deltas. The page
    /// follows the fingers, so moving left reveals Source to its right.
    static func targetSegment(translation: CGFloat) -> Int? {
        if translation < 0 { return 1 }
        if translation > 0 { return 0 }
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

    static func railProgress(translation: CGFloat, paneWidth: CGFloat) -> CGFloat {
        let distance = commitDistance(paneWidth: paneWidth)
        return min(1, abs(translation) / distance)
    }

    static func railPosition(progress: CGFloat, origin: Int, target: Int) -> CGFloat {
        let start = CGFloat(min(max(origin, 0), 1))
        let end = CGFloat(min(max(target, 0), 1))
        return start + (end - start) * min(max(progress, 0), 1)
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

    /// Spend the intent threshold once. Beyond ordinary finger travel the
    /// live page resists, keeping most of the current viewport in view until
    /// the switch is committed.
    static func pageTravel(distance: CGFloat, paneWidth: CGFloat) -> CGFloat {
        let travel = max(0, distance - intentThreshold)
        let linear = min(commitDistance(paneWidth: paneWidth), paneWidth * 0.16)
        let resistance = DocumentSwipePhysics.give(max(0, travel - linear), limit: paneWidth * 0.08)
        return min(travel, linear) + resistance
    }

    /// A pause ages out the last flick without any timer or display link.
    static func releaseVelocity(_ velocity: CGFloat, idleFor seconds: TimeInterval) -> CGFloat {
        velocity * exp2(-max(0, seconds) / 0.032)
    }
}

@MainActor
final class PresentationSwipeCoordinator: ScrollGestureHandler {
    struct Host {
        var panes: () -> [MarkdownContainerView]
        var reduceMotion: () -> Bool
        var selectedSegment: () -> Int
        var setSegment: (Int) -> Void
        var trackRail: (CGFloat) -> Void
        var settleRail: (Int) -> Void
    }

    private enum State {
        case idle
        case undecided
        case scrolling
        case swiping
    }

    private let host: Host
    private let track = PanePresentationTrack()
    private var state = State.idle
    private var horizontalTravel: CGFloat = 0
    private var verticalTravel: CGFloat = 0
    private var velocity: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0
    private var paneWidth: CGFloat = 0
    private var originSegment = 0
    private var targetSegment = 0
    private var swallowsMomentum = false
    private var pendingSwitch: PendingSwitch?

    private final class PendingSwitch {
        let segment: Int
        let velocity: CGFloat

        init(segment: Int, velocity: CGFloat) {
            self.segment = segment
            self.velocity = velocity
        }
    }

    init(host: Host) {
        self.host = host
    }

    var isTracking: Bool { state == .swiping }
    var isSettling: Bool { track.isSettling }
    var isClaimingGesture: Bool { isTracking }

    func newPhysicalGesture() {
        swallowsMomentum = false
        // The system can drop a gesture's end. Put the page back rather than
        // leave it out of place for a gesture that may only be a scroll.
        if isTracking {
            host.settleRail(originSegment)
            track.settle(velocity: 0)
        }
        state = .idle
    }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        guard event.momentumPhase.isEmpty else {
            let swallow = swallowsMomentum
            if !event.momentumPhase.intersection([.ended, .cancelled]).isEmpty {
                swallowsMomentum = false
            }
            return swallow
        }
        if event.phase == .began { newPhysicalGesture() }
        if !isTracking, !ScrollGestureModifiers.held(in: event).isEmpty {
            if state == .undecided { state = .scrolling }
            return false
        }

        switch event.phase {
        case .began:
            state = .undecided
            horizontalTravel = 0
            verticalTravel = 0
            velocity = 0
            lastTimestamp = event.timestamp
            return follow(event)
        case .changed:
            return follow(event)
        case .ended, .cancelled:
            return endGesture(cancelled: event.phase == .cancelled, at: event.timestamp)
        default:
            return isTracking
        }
    }

    /// Toolbar changes use the same page motion as a released swipe.
    func changeSegment(to segment: Int) {
        if let pendingSwitch { complete(pendingSwitch) }
        state = .idle
        if !host.reduceMotion(), segment != host.selectedSegment() {
            track.takeHold(host.panes())
        } else {
            track.release()
        }
        switchSegment(to: segment, carryRelease: false)
    }

    func cancelInFlight(finishingSwitch: Bool = true) {
        let wasTracking = isTracking
        state = .idle
        guard wasTracking || track.isEngaged || pendingSwitch != nil else { return }
        let segment = pendingSwitch?.segment
        pendingSwitch = nil
        track.release()
        if finishingSwitch, let segment { host.setSegment(segment) }
        host.settleRail(host.selectedSegment())
    }

    private func follow(_ event: NSEvent) -> Bool {
        guard state == .undecided || isTracking else { return false }
        horizontalTravel += event.scrollingDeltaX
        let elapsed = event.timestamp - lastTimestamp
        velocity = DocumentSwipePhysics.velocity(
            current: PresentationSwipePolicy.releaseVelocity(velocity, idleFor: elapsed),
            delta: event.scrollingDeltaX,
            elapsed: elapsed
        )
        lastTimestamp = event.timestamp

        if state == .undecided {
            verticalTravel += event.scrollingDeltaY
            switch PresentationSwipePolicy.claim(horizontal: horizontalTravel, vertical: verticalTravel) {
            case .undecided:
                return false
            case .scroll:
                state = .scrolling
                return false
            case .swipe:
                guard beginSwipe() else {
                    state = .scrolling
                    return false
                }
            }
        }

        let direction: CGFloat = targetSegment == 1 ? -1 : 1
        let distance = max(0, horizontalTravel * direction)
        track.place(distance: distance, direction: direction)
        host.trackRail(PresentationSwipePolicy.railPosition(
            progress: PresentationSwipePolicy.railProgress(translation: distance, paneWidth: paneWidth),
            origin: originSegment,
            target: targetSegment
        ))
        return true
    }

    private func beginSwipe() -> Bool {
        guard let target = PresentationSwipePolicy.targetSegment(translation: horizontalTravel) else { return false }
        let selected = pendingSwitch?.segment ?? host.selectedSegment()
        guard target != selected else { return false }
        let panes = host.panes()
        let width = panes.map(\.scrollView.bounds.width).max() ?? 0
        guard width > 1 else { return false }

        if let pendingSwitch { complete(pendingSwitch) }
        paneWidth = width
        originSegment = selected
        targetSegment = target
        state = .swiping
        if !host.reduceMotion() { track.takeHold(panes) }
        return true
    }

    private func endGesture(cancelled: Bool, at timestamp: TimeInterval) -> Bool {
        let claimed = isTracking
        state = .idle
        guard claimed else { return false }
        swallowsMomentum = !cancelled
        let velocity = PresentationSwipePolicy.releaseVelocity(velocity, idleFor: timestamp - lastTimestamp)
        let direction: CGFloat = targetSegment == 1 ? -1 : 1
        let commit = !cancelled && horizontalTravel * direction > 0 && PresentationSwipePolicy.shouldCommit(
            translation: horizontalTravel, velocity: velocity, paneWidth: paneWidth
        )

        if commit {
            switchSegment(to: targetSegment, carryRelease: true, velocity: velocity)
        } else {
            host.settleRail(originSegment)
            track.settle(velocity: velocity)
        }
        return true
    }

    private func switchSegment(to segment: Int, carryRelease: Bool, velocity: CGFloat = 0) {
        host.settleRail(segment)
        if host.reduceMotion() { track.release() }
        guard track.isEngaged else {
            host.setSegment(segment)
            return
        }

        let request = PendingSwitch(segment: segment, velocity: velocity)
        pendingSwitch = request
        if carryRelease, host.panes().contains(where: { $0.window?.isVisible == true }) {
            track.carryRelease(direction: segment == 1 ? -1 : 1)
            DispatchQueue.main.async { [weak self, weak request] in
                guard let request else { return }
                CATransaction.flush()
                self?.complete(request)
            }
        } else {
            complete(request)
        }
    }

    private func complete(_ request: PendingSwitch) {
        guard pendingSwitch === request else { return }
        pendingSwitch = nil
        track.commit(direction: request.segment == 1 ? -1 : 1, velocity: request.velocity) {
            host.setSegment(request.segment)
        }
    }
}
