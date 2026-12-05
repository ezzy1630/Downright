import AppKit
import MarkdownRender

enum PresentationSwipePolicy {
    static let intentThreshold: CGFloat = 12
    static let axisDominance: CGFloat = 1.4
    static let commitFraction: CGFloat = 0.25
    static let minimumCommitDistance: CGFloat = 64
    static let maximumCommitDistance: CGFloat = 140
    static let flickVelocity: CGFloat = 260
    static let maximumGive: CGFloat = 28

    typealias Claim = DocumentSwipePhysics.Claim

    static func claim(horizontal: CGFloat, vertical: CGFloat) -> Claim {
        DocumentSwipePhysics.claim(
            horizontal: horizontal,
            vertical: vertical,
            intentThreshold: intentThreshold,
            axisDominance: axisDominance
        )
    }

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
        guard distance > 0 else { return 0 }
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

    static func give(_ translation: CGFloat) -> CGFloat {
        DocumentSwipePhysics.give(translation, limit: maximumGive)
    }
}


@MainActor
final class PresentationSwipeCoordinator: ScrollGestureHandler {
    struct Host {
        var panes: () -> [MarkdownContainerView]
        var styleSheet: () -> StyleSheet
        var selectedSegment: () -> Int
        var commitSegment: (Int) -> Void
        var trackRail: (CGFloat) -> Void
        var settleRail: (Int) -> Void
        var documentLines: () -> Int
        var setSegment: (Int) -> Void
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
    private var originSegment = 0
    private var targetSegment = 0
    private let drag = PaneDragTrack()
    private let gives = PaneGiveTrack()

    init(host: Host) {
        self.host = host
    }

    var isTracking: Bool { state == .swiping }
    var isSettling: Bool { state == .settling }
    var isClaimingGesture: Bool { isTracking || isSettling }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }

        if !isClaimingGesture, !ScrollGestureModifiers.held(in: event).isEmpty {
            return false
        }

        guard event.momentumPhase.isEmpty else { return state == .settling }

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
        guard state == .swiping || state == .settling else { return }
        state = .idle
        if drag.isEngaged, host.selectedSegment() != originSegment {
            host.setSegment(originSegment)
        }
        drag.release()
        gives.release()
        host.settleRail(host.selectedSegment())
    }


    private func beginGesture(at timestamp: TimeInterval) {
        if state == .settling { finishSettle() }
        state = .undecided
        horizontalTravel = 0
        verticalTravel = 0
        translation = 0
        velocity = 0
        lastTimestamp = timestamp
    }

    private func track(_ event: NSEvent) -> Bool {
        switch state {
        case .idle, .scrolling, .settling:
            return false
        case .undecided:
            horizontalTravel += event.scrollingDeltaX
            verticalTravel += event.scrollingDeltaY
            switch PresentationSwipePolicy.claim(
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
        guard let target = PresentationSwipePolicy.targetSegment(translation: translation)
        else { return false }
        originSegment = host.selectedSegment()
        guard target != originSegment else { return false }
        let widest = host.panes().map(\.bounds.width).max() ?? 0
        guard widest > 1 else { return false }

        targetSegment = target
        paneWidth = widest
        state = .swiping

        guard !host.styleSheet().reduceMotion else { return true }

        if PresentationSwitchBudget.allowsDrag(lines: host.documentLines()),
           drag.engage(host.panes(), direction: translation < 0 ? -1 : 1) {
            host.setSegment(target)
        } else {
            gives.engage(host.panes())
        }
        return true
    }

    private func applyTranslation() {
        if drag.isEngaged {
            drag.place(translation)
        } else {
            gives.place(PresentationSwipePolicy.give(translation))
        }
        host.trackRail(PresentationSwipePolicy.railPosition(
            progress: PresentationSwipePolicy.railProgress(
                translation: translation,
                paneWidth: paneWidth
            ),
            origin: originSegment,
            target: targetSegment
        ))
    }

    private func endGesture(cancelled: Bool) -> Bool {
        guard state == .swiping else {
            if state != .settling { state = .idle }
            return false
        }
        let commit = !cancelled && PresentationSwipePolicy.shouldCommit(
            translation: translation,
            velocity: velocity,
            paneWidth: paneWidth
        )
        host.settleRail(commit ? targetSegment : originSegment)

        if drag.isEngaged {
            state = .settling
            drag.settle(committed: commit, velocity: velocity) { [weak self] in
                guard let self else { return }
                if !commit, self.host.selectedSegment() != self.originSegment {
                    self.host.setSegment(self.originSegment)
                }
                self.drag.release()
                self.state = .idle
            }
            return true
        }

        if commit {
            gives.release()
            state = .idle
            host.commitSegment(targetSegment)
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
        drag.release()
        gives.release()
    }
}
