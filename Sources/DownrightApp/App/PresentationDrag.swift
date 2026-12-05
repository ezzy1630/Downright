import AppKit
import MarkdownRender

@MainActor
enum PresentationSwitchBudget {
    static let engagement: Double = 50

    static let fixedCost: Double = 14

    private(set) static var millisecondsPerLine: Double = 0.030

    static func record(cost: Double, lines: Int) {
        guard lines >= 200, cost > 0, cost.isFinite else { return }
        let sample = cost / Double(lines)
        millisecondsPerLine = millisecondsPerLine * 0.7 + sample * 0.3
    }

    static func estimatedCost(lines: Int) -> Double {
        fixedCost + millisecondsPerLine * Double(max(0, lines))
    }

    static func allowsDrag(lines: Int) -> Bool {
        estimatedCost(lines: lines) <= engagement
    }

    static func resetCalibrationForTesting(millisecondsPerLine value: Double = 0.030) {
        millisecondsPerLine = value
    }
}


@MainActor
final class PaneDrag {
    private(set) weak var pane: MarkdownContainerView?
    private let still = CALayer()
    private let wasMasking: Bool
    let width: CGFloat

    private static let stillScale: CGFloat = 0.5

    init?(pane: MarkdownContainerView) {
        guard pane.bounds.width > 1, pane.bounds.height > 1 else { return nil }
        pane.wantsLayer = true
        pane.scrollView.wantsLayer = true
        guard let paneLayer = pane.layer,
              let scrollLayer = pane.scrollView.layer,
              let image = PresentationStill.capture(of: pane.scrollView, scale: PaneDrag.stillScale)
        else { return nil }

        self.pane = pane
        width = pane.scrollView.bounds.width
        wasMasking = paneLayer.masksToBounds
        paneLayer.masksToBounds = true

        still.contents = image
        still.contentsGravity = .resize
        still.frame = pane.scrollView.frame
        still.isOpaque = true
        still.backgroundColor = pane.styleSheet.background.cgColor
        still.zPosition = scrollLayer.zPosition + 1
        paneLayer.addSublayer(still)
    }

    func place(translation: CGFloat, direction: CGFloat) {
        guard let scrollLayer = pane?.scrollView.layer else { return }
        let travel = min(max(translation, -width), width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.transform = CATransform3DMakeTranslation(travel, 0, 0)
        scrollLayer.transform = CATransform3DMakeTranslation(travel - direction * width, 0, 0)
        CATransaction.commit()
    }

    func release() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.removeFromSuperlayer()
        pane?.scrollView.layer?.transform = CATransform3DIdentity
        pane?.layer?.masksToBounds = wasMasking
        CATransaction.commit()
    }

}

@MainActor
enum PresentationStill {
    static func capture(of view: NSView, scale: CGFloat) -> CGImage? {
        guard let layer = view.layer else { return nil }
        let pixelsWide = Int((view.bounds.width * scale).rounded())
        let pixelsHigh = Int((view.bounds.height * scale).rounded())
        guard pixelsWide > 1, pixelsHigh > 1,
              let representation = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: representation)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        if view.isFlipped {
            context.cgContext.translateBy(x: 0, y: CGFloat(pixelsHigh))
            context.cgContext.scaleBy(x: scale, y: -scale)
        } else {
            context.cgContext.scaleBy(x: scale, y: scale)
        }
        layer.render(in: context.cgContext)
        return representation.cgImage
    }
}


@MainActor
final class PaneDragTrack {
    private var surfaces: [PaneDrag] = []
    private var driver: Motion.SpringDriver?
    private var offset = Motion.SpringScalar(
        value: 0,
        perceptualDuration: Motion.springStandard
    )
    private var direction: CGFloat = 1
    private var landing: (() -> Void)?
    private var pendingLanding = false

    deinit { driver?.park() }

    private(set) var isSettling = false
    var isEngaged: Bool { !surfaces.isEmpty }

    private var completedTravel: CGFloat {
        direction * (surfaces.map(\.width).max() ?? 0)
    }

    @discardableResult
    func engage(_ panes: [MarkdownContainerView], direction: CGFloat) -> Bool {
        release()
        self.direction = direction < 0 ? -1 : 1
        surfaces = panes.compactMap(PaneDrag.init(pane:))
        offset.snap(to: 0)
        return !surfaces.isEmpty
    }

    func place(_ value: CGFloat) {
        offset.snap(to: value)
        for surface in surfaces { surface.place(translation: value, direction: direction) }
    }

    func settle(committed: Bool, velocity: CGFloat, completion: @escaping () -> Void) {
        guard !surfaces.isEmpty else {
            completion()
            return
        }
        isSettling = true
        landing = completion
        let destination = committed ? completedTravel : 0
        offset.target(destination)
        let remaining = destination - offset.value
        if remaining != 0, (velocity < 0) == (remaining < 0) { offset.kick(velocity) }

        guard let anchor = surfaces.first?.pane, anchor.window != nil else {
            land(at: destination)
            return
        }
        let driver = self.driver ?? Motion.SpringDriver(
            view: anchor,
            advance: { [weak self] dt in self?.tick(dt: dt) ?? false },
            apply: { [weak self] in self?.apply() }
        )
        self.driver = driver
        if !driver.arm() { land(at: destination) }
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

    private func land(at destination: CGFloat) {
        offset.snap(to: destination)
        pendingLanding = false
        for surface in surfaces { surface.place(translation: destination, direction: direction) }
        finish()
    }

    private func tick(dt: CGFloat) -> Bool {
        let moving = offset.advance(dt: dt)
        if !moving { pendingLanding = true }
        return moving
    }

    private func apply() {
        for surface in surfaces { surface.place(translation: offset.value, direction: direction) }
        if pendingLanding {
            pendingLanding = false
            finish()
        }
    }

    private func finish() {
        isSettling = false
        driver?.park()
        let completion = landing
        landing = nil
        completion?()
    }
}
