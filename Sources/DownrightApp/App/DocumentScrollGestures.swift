import AppKit
import MarkdownRender

enum ScrollGestureModifiers {
    static let considered: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    static func held(in event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection(considered)
    }
}

@MainActor
protocol ScrollGestureHandler: AnyObject {
    @discardableResult
    func handle(_ event: NSEvent) -> Bool

    var isClaimingGesture: Bool { get }

    func newPhysicalGesture()
}

extension ScrollGestureHandler {
    var isClaimingGesture: Bool { false }
    func newPhysicalGesture() {}
}

@MainActor
final class ScrollGestureChain {
    private let handlers: [any ScrollGestureHandler]

    init(_ handlers: [any ScrollGestureHandler]) {
        self.handlers = handlers
    }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        if event.hasPreciseScrollingDeltas, event.phase == .began, event.momentumPhase.isEmpty {
            for handler in handlers { handler.newPhysicalGesture() }
        }
        if let owner = handlers.first(where: { $0.isClaimingGesture }) {
            return owner.handle(event)
        }
        for handler in handlers {
            if handler.handle(event) { return true }
        }
        return false
    }
}

enum DocumentSwipePhysics {
    enum Claim: Equatable {
        case undecided
        case swipe
        case scroll
    }

    static func claim(
        horizontal: CGFloat,
        vertical: CGFloat,
        intentThreshold: CGFloat,
        axisDominance: CGFloat
    ) -> Claim {
        let across = abs(horizontal)
        let along = abs(vertical)
        if across >= intentThreshold, across >= along * axisDominance { return .swipe }
        if along >= intentThreshold { return .scroll }
        return .undecided
    }

    static func commitDistance(
        paneWidth: CGFloat,
        fraction: CGFloat,
        minimum: CGFloat,
        maximum: CGFloat
    ) -> CGFloat {
        min(max(paneWidth * fraction, minimum), maximum)
    }

    static func shouldCommit(
        translation: CGFloat,
        velocity: CGFloat,
        distance: CGFloat,
        flickVelocity: CGFloat
    ) -> Bool {
        guard translation != 0 else { return false }
        if abs(translation) >= distance { return true }
        return abs(velocity) >= flickVelocity && (velocity < 0) == (translation < 0)
    }

    static func give(_ translation: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        let sign: CGFloat = translation < 0 ? -1 : 1
        let distance = abs(translation)
        return sign * limit * (1 - 1 / (distance / (limit * 0.9) + 1))
    }

    static func velocity(
        current: CGFloat,
        delta: CGFloat,
        elapsed: TimeInterval
    ) -> CGFloat {
        guard elapsed > 0.0005 else { return current }
        let instantaneous = delta / CGFloat(elapsed)
        return current == 0 ? instantaneous : current * 0.6 + instantaneous * 0.4
    }
}

@MainActor
final class PaneGive {
    private(set) weak var pane: MarkdownContainerView?
    private let wasMasking: Bool

    init?(pane: MarkdownContainerView) {
        guard pane.bounds.width > 1 else { return nil }
        pane.wantsLayer = true
        pane.scrollView.wantsLayer = true
        guard let paneLayer = pane.layer, pane.scrollView.layer != nil else { return nil }
        self.pane = pane
        wasMasking = paneLayer.masksToBounds
        paneLayer.masksToBounds = true
    }

    func place(_ offset: CGFloat) {
        guard let layer = pane?.scrollView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(offset, 0, 0)
        CATransaction.commit()
    }

    func release() {
        guard let pane else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pane.scrollView.layer?.transform = CATransform3DIdentity
        pane.layer?.masksToBounds = wasMasking
        CATransaction.commit()
    }
}

@MainActor
final class PaneGiveTrack {
    private var surfaces: [PaneGive] = []
    private var driver: Motion.SpringDriver?
    private var offset = Motion.SpringScalar(
        value: 0,
        perceptualDuration: Motion.springQuick
    )
    private var landing: (() -> Void)?
    private var pendingLanding = false

    deinit { driver?.park() }

    private(set) var isSettling = false
    var isEngaged: Bool { !surfaces.isEmpty }

    func engage(_ panes: [MarkdownContainerView]) {
        release()
        surfaces = panes.compactMap(PaneGive.init(pane:))
        offset.snap(to: 0)
    }

    func place(_ value: CGFloat) {
        offset.snap(to: value)
        for surface in surfaces { surface.place(value) }
    }

    func settle(completion: @escaping () -> Void) {
        guard !surfaces.isEmpty else {
            completion()
            return
        }
        isSettling = true
        landing = completion
        offset.target(0)
        guard let anchor = surfaces.first?.pane, anchor.window != nil else {
            land()
            return
        }
        let driver = self.driver ?? Motion.SpringDriver(
            view: anchor,
            advance: { [weak self] dt in self?.tick(dt: dt) ?? false },
            apply: { [weak self] in self?.apply() }
        )
        self.driver = driver
        if !driver.arm() { land() }
    }

    func release() {
        isSettling = false
        pendingLanding = false
        landing = nil
        driver?.park()
        let finishing = surfaces
        surfaces = []
        for surface in finishing { surface.release() }
    }

    private func land() {
        offset.snap(to: 0)
        pendingLanding = false
        for surface in surfaces { surface.place(0) }
        finish()
    }

    private func tick(dt: CGFloat) -> Bool {
        let moving = offset.advance(dt: dt)
        if !moving { pendingLanding = true }
        return moving
    }

    private func apply() {
        for surface in surfaces { surface.place(offset.value) }
        if pendingLanding {
            pendingLanding = false
            finish()
        }
    }

    private func finish() {
        guard isSettling else { return }
        let completion = landing
        landing = nil
        isSettling = false
        completion?()
    }
}
