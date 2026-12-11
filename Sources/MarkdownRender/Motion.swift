import AppKit
import QuartzCore

public enum Motion {
    public static let quick: TimeInterval = 0.12
    public static let standard: TimeInterval = 0.20
    public static let deliberate: TimeInterval = 0.32

    public static let liquidSettle: TimeInterval = 0.38

    public static let hover: TimeInterval = 0.10
    public static let pressIn: TimeInterval = 0.07
    public static let pressOut: TimeInterval = 0.11
    public static let selection: TimeInterval = 0.15
    public static let emphasis: TimeInterval = 0.11

    public static let breathe: TimeInterval = quick
    public static let previewStagger: TimeInterval = quick / 3

    public static let previewCrossfade: TimeInterval = 0.06

    public static let floatingContentRevealLead: TimeInterval = 0.08

    public static let floatingSurfaceSliverOpacity: CGFloat = 0.82
    public static let floatingSurfacePresenceFraction: CGFloat = 0.25

    public static let jumpPunchKick: CGFloat = 480

    /// The mode springs are carried by `SpringScalar`; there is no
    /// `CASpringAnimation` in the vocabulary because CA's initial-velocity
    /// parameter is normalised by the from→to distance and cannot take a raw
    /// sampled velocity — the state a handoff actually has.
    public static let springQuick: TimeInterval = quick
    public static let springStandard: TimeInterval = standard
    public static let springDeliberate: TimeInterval = deliberate

    public struct SpringScalar {
        public private(set) var value: CGFloat
        public private(set) var velocity: CGFloat
        public let angularFrequency: CGFloat
        public let dampingRatio: CGFloat
        private var targetValue: CGFloat
        private var settleBand: CGFloat

        static let maximumSettleBand: CGFloat = 0.5
        static let minimumSettleBand: CGFloat = 0.0006

        static let windup: CGFloat = 4.744

        public init(
            value: CGFloat = 0,
            velocity: CGFloat = 0,
            perceptualDuration: TimeInterval = Motion.springStandard,
            bounce: CGFloat = 0
        ) {
            self.value = value
            self.velocity = velocity
            let tau = CGFloat(max(0.02, perceptualDuration))
            self.angularFrequency = Self.windup / tau
            self.dampingRatio = max(0, 1 - bounce * 0.7)
            self.targetValue = value
            self.settleBand = Self.minimumSettleBand
        }

        public mutating func retune(perceptualDuration: TimeInterval, bounce: CGFloat? = nil) {
            guard perceptualDuration > 0.02 else { return }
            let heldTarget = targetValue
            let heldBounce = bounce ?? (dampingRatio < 1 ? (1 - dampingRatio) / 0.7 : 0)
            let newSpring = Self(
                value: value,
                velocity: velocity,
                perceptualDuration: perceptualDuration,
                bounce: heldBounce
            )
            self = newSpring
            targetValue = heldTarget
        }

        public mutating func snap(to target: CGFloat) {
            value = target
            velocity = 0
            targetValue = target
            settleBand = Self.minimumSettleBand
        }

        public mutating func target(_ target: CGFloat) {
            guard target != targetValue else { return }
            settleBand = min(
                max(abs(target - value) * 0.008, Self.minimumSettleBand),
                Self.maximumSettleBand
            )
            targetValue = target
        }

        public mutating func kick(_ impulse: CGFloat) {
            velocity += impulse
        }

        @discardableResult
        public mutating func advance(dt: CGFloat) -> Bool {
            let dt = max(0, dt)
            let omega = angularFrequency
            let zeta = dampingRatio
            let x0 = value - targetValue
            let v0 = velocity
            let damped = zeta * omega
            let exponent = exp(-damped * dt)

            let x: CGFloat
            let v: CGFloat
            if zeta >= 1 - 0.000_001 {
                let s = sqrt(max(0, zeta * zeta - 1)) * omega
                if s > 0.000_001 {
                    let lambdaPlus = -damped + s
                    let lambdaMinus = -damped - s
                    let c1 = (v0 + (damped + s) * x0) / (2 * s)
                    let c2 = x0 - c1
                    x = c1 * exp(lambdaPlus * dt) + c2 * exp(lambdaMinus * dt)
                    v = c1 * lambdaPlus * exp(lambdaPlus * dt) + c2 * lambdaMinus * exp(lambdaMinus * dt)
                } else {
                    let a = x0
                    let b = v0 + omega * x0
                    x = exponent * (a + b * dt)
                    v = exponent * (b - omega * (a + b * dt))
                }
            } else {
                let omegaD = omega * sqrt(max(0, 1 - zeta * zeta))
                let a = x0
                let b = omegaD > 0.000_001 ? (v0 + damped * x0) / omegaD : 0
                let ct = cos(omegaD * dt)
                let st = sin(omegaD * dt)
                x = exponent * (a * ct + b * st)
                v = exponent * ((b * omegaD - a * damped) * ct - (a * omegaD + b * damped) * st)
            }

            if abs(x) < settleBand && abs(v) < settleBand * omega {
                value = targetValue
                velocity = 0
                return false
            }
            value = targetValue + x
            velocity = v
            return true
        }

        public var target: CGFloat { targetValue }
    }

    public struct SpringPoint {
        public var x: SpringScalar
        public var y: SpringScalar

        public init(value: CGPoint = .zero, perceptualDuration: TimeInterval = Motion.springStandard, bounce: CGFloat = 0) {
            x = SpringScalar(value: value.x, perceptualDuration: perceptualDuration, bounce: bounce)
            y = SpringScalar(value: value.y, perceptualDuration: perceptualDuration, bounce: bounce)
        }

        public var value: CGPoint { CGPoint(x: x.value, y: y.value) }
        public var target: CGPoint { CGPoint(x: x.target, y: y.target) }

        public mutating func snap(to value: CGPoint) {
            x.snap(to: value.x)
            y.snap(to: value.y)
        }

        public mutating func target(_ value: CGPoint) {
            x.target(value.x)
            y.target(value.y)
        }

        public mutating func retune(perceptualDuration: TimeInterval) {
            x.retune(perceptualDuration: perceptualDuration)
            y.retune(perceptualDuration: perceptualDuration)
        }

        public mutating func retune(perceptualDuration: TimeInterval, bounce: CGFloat?) {
            x.retune(perceptualDuration: perceptualDuration, bounce: bounce)
            y.retune(perceptualDuration: perceptualDuration, bounce: bounce)
        }

        @discardableResult
        public mutating func advance(dt: CGFloat) -> Bool {
            var moving = false
            moving = x.advance(dt: dt) || moving
            moving = y.advance(dt: dt) || moving
            return moving
        }
    }

    public struct SpringSize {
        public var width: SpringScalar
        public var height: SpringScalar

        public init(value: CGSize = .zero, perceptualDuration: TimeInterval = Motion.springStandard, bounce: CGFloat = 0) {
            width = SpringScalar(value: value.width, perceptualDuration: perceptualDuration, bounce: bounce)
            height = SpringScalar(value: value.height, perceptualDuration: perceptualDuration, bounce: bounce)
        }

        public var value: CGSize { CGSize(width: width.value, height: height.value) }
        public var target: CGSize { CGSize(width: width.target, height: height.target) }

        public mutating func snap(to value: CGSize) {
            width.snap(to: value.width)
            height.snap(to: value.height)
        }

        public mutating func target(_ value: CGSize) {
            width.target(value.width)
            height.target(value.height)
        }

        public mutating func retune(perceptualDuration: TimeInterval) {
            width.retune(perceptualDuration: perceptualDuration)
            height.retune(perceptualDuration: perceptualDuration)
        }

        public mutating func retune(perceptualDuration: TimeInterval, bounce: CGFloat?) {
            width.retune(perceptualDuration: perceptualDuration, bounce: bounce)
            height.retune(perceptualDuration: perceptualDuration, bounce: bounce)
        }

        @discardableResult
        public mutating func advance(dt: CGFloat) -> Bool {
            var moving = false
            moving = width.advance(dt: dt) || moving
            moving = height.advance(dt: dt) || moving
            return moving
        }
    }

    public struct SpringRect {
        public var centre: SpringPoint
        public var size: SpringSize

        public init(rect: CGRect = .zero, perceptualDuration: TimeInterval = Motion.springStandard, bounce: CGFloat = 0) {
            centre = SpringPoint(
                value: CGPoint(x: rect.midX, y: rect.midY),
                perceptualDuration: perceptualDuration, bounce: bounce
            )
            size = SpringSize(
                value: rect.size,
                perceptualDuration: perceptualDuration, bounce: bounce
            )
        }

        public var rect: CGRect {
            let size = size.value
            return CGRect(
                x: centre.value.x - size.width / 2,
                y: centre.value.y - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

        public var target: CGRect {
            let size = size.target
            let centre = centre.target
            return CGRect(
                x: centre.x - size.width / 2,
                y: centre.y - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

        public mutating func snap(to rect: CGRect) {
            centre.snap(to: CGPoint(x: rect.midX, y: rect.midY))
            size.snap(to: rect.size)
        }

        public mutating func target(_ rect: CGRect) {
            centre.target(CGPoint(x: rect.midX, y: rect.midY))
            size.target(rect.size)
        }

        public mutating func retune(perceptualDuration: TimeInterval) {
            centre.retune(perceptualDuration: perceptualDuration)
            size.retune(perceptualDuration: perceptualDuration)
        }

        public mutating func retune(perceptualDuration: TimeInterval, bounce: CGFloat?) {
            centre.retune(perceptualDuration: perceptualDuration, bounce: bounce)
            size.retune(perceptualDuration: perceptualDuration, bounce: bounce)
        }

        @discardableResult
        public mutating func advance(dt: CGFloat) -> Bool {
            var moving = false
            moving = centre.advance(dt: dt) || moving
            moving = size.advance(dt: dt) || moving
            return moving
        }
    }

    struct SpringLab {
        var L: SpringScalar
        var a: SpringScalar
        var b: SpringScalar

        init(perceptualDuration: TimeInterval, bounce: CGFloat = 0) {
            L = SpringScalar(value: 0.5, perceptualDuration: perceptualDuration, bounce: bounce)
            a = SpringScalar(value: 0, perceptualDuration: perceptualDuration, bounce: bounce)
            b = SpringScalar(value: 0, perceptualDuration: perceptualDuration, bounce: bounce)
        }
    }

    public struct SpringColor {
        private var lab: SpringLab
        private var alpha: SpringScalar
        public let perceptualDuration: TimeInterval
        public let bounce: CGFloat

        public init(value: NSColor = .clear, perceptualDuration: TimeInterval = Motion.springQuick, bounce: CGFloat = 0) {
            self.perceptualDuration = perceptualDuration
            self.bounce = bounce
            lab = SpringLab(perceptualDuration: perceptualDuration, bounce: bounce)
            alpha = SpringScalar(value: 1, perceptualDuration: perceptualDuration, bounce: bounce)
            snap(to: value)
        }

        public mutating func snap(to color: NSColor) {
            let (l, a, b) = OKLab.oklab(of: color)
            lab.L.snap(to: l)
            lab.a.snap(to: a)
            lab.b.snap(to: b)
            alpha.snap(to: color.alphaComponent)
        }

        public mutating func target(_ color: NSColor) {
            let (l, a, b) = OKLab.oklab(of: color)
            lab.L.target(l)
            lab.a.target(a)
            lab.b.target(b)
            alpha.target(color.alphaComponent)
        }

        public mutating func retune(perceptualDuration: TimeInterval) {
            lab.L.retune(perceptualDuration: perceptualDuration)
            lab.a.retune(perceptualDuration: perceptualDuration)
            lab.b.retune(perceptualDuration: perceptualDuration)
            alpha.retune(perceptualDuration: perceptualDuration)
        }

        public mutating func kickAlpha(_ impulse: CGFloat) {
            alpha.kick(impulse)
        }

        @discardableResult
        public mutating func advance(dt: CGFloat) -> Bool {
            var moving = false
            moving = lab.L.advance(dt: dt) || moving
            moving = lab.a.advance(dt: dt) || moving
            moving = lab.b.advance(dt: dt) || moving
            moving = alpha.advance(dt: dt) || moving
            return moving
        }

        public var value: NSColor {
            OKLab.sRGB(L: lab.L.value, a: lab.a.value, b: lab.b.value, alpha: alpha.value)
        }

        public var target: NSColor {
            OKLab.sRGB(L: lab.L.target, a: lab.a.target, b: lab.b.target, alpha: alpha.target)
        }
    }

    enum OKLab {
        @inline(__always) private static func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }

        @inline(__always) private static func gamma(_ c: CGFloat) -> CGFloat {
            c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
        }

        @inline(__always) private static func cbrt(_ x: CGFloat) -> CGFloat {
            x < 0 ? -pow(-x, 1 / 3) : pow(x, 1 / 3)
        }

        static func oklab(of color: NSColor) -> (L: CGFloat, a: CGFloat, b: CGFloat) {
            guard let srgb = color.usingColorSpace(.sRGB) else { return (0.5, 0, 0) }
            let r = linear(srgb.redComponent)
            let g = linear(srgb.greenComponent)
            let b = linear(srgb.blueComponent)
            let l = 0.412_221_470_8 * r + 0.536_332_536_3 * g + 0.051_445_992_9 * b
            let m = 0.211_903_498_2 * r + 0.680_699_545_1 * g + 0.107_396_956_6 * b
            let s = 0.088_302_461_9 * r + 0.281_718_837_6 * g + 0.629_978_700_5 * b
            let l_ = cbrt(l), m_ = cbrt(m), s_ = cbrt(s)
            return (
                0.210_454_255_3 * l_ + 0.793_617_785_0 * m_ - 0.004_072_046_8 * s_,
                1.977_998_495_1 * l_ - 2.428_592_205_0 * m_ + 0.450_593_709_9 * s_,
                0.025_904_037_1 * l_ + 0.782_771_766_2 * m_ - 0.808_675_766_0 * s_
            )
        }

        static func sRGB(L: CGFloat, a: CGFloat, b: CGFloat, alpha: CGFloat) -> NSColor {
            let l_ = L + 0.396_337_777_4 * a + 0.215_803_757_3 * b
            let m_ = L - 0.105_561_345_8 * a - 0.063_854_172_8 * b
            let s_ = L - 0.089_484_177_5 * a - 1.291_485_548_0 * b
            let l = l_ * l_ * l_, m = m_ * m_ * m_, s = s_ * s_ * s_
            let r = 4.076_741_662_1 * l - 3.307_711_591_3 * m + 0.230_969_929_2 * s
            let g = -1.268_438_004_6 * l + 2.609_757_401_1 * m - 0.341_319_396_5 * s
            let b = -0.004_196_086_3 * l - 0.703_418_614_7 * m + 1.707_614_701_0 * s
            return NSColor(
                srgbRed: min(1, max(0, gamma(r))),
                green: min(1, max(0, gamma(g))),
                blue: min(1, max(0, gamma(b))),
                alpha: min(1, max(0, alpha))
            )
        }
    }

    struct FrameClock {
        private var lastTick: CFTimeInterval = 0
        private(set) var isRunning = false

        @discardableResult
        mutating func start(now: CFTimeInterval) -> Bool {
            guard !isRunning else { return false }
            lastTick = now
            isRunning = true
            return true
        }

        mutating func stop() {
            isRunning = false
            lastTick = 0
        }

        mutating func tick(now: CFTimeInterval) -> CGFloat {
            let dt = max(0, now - lastTick)
            lastTick = now
            return CGFloat(dt)
        }
    }

    /// The link is created through `NSView.displayLink(target:selector:)`, not
    /// `CADisplayLink.displayLink`, because that call binds to the display the
    /// view is actually on — a ProMotion internal panel beside a 60 Hz
    /// external monitor each get the refresh rate they can show.  A driver is
    /// owned by its view, never by the app: this is a per-view clock, and
    /// surfaces that handed one link an extra frame of ticks on the wrong
    /// display never got the coast bug out until the lifecycle was examined.
    public final class SpringDriver {
        private weak var view: NSView?
        private var link: CADisplayLink?
        private var clock = FrameClock()

        public var advance: (CGFloat) -> Bool
        public var apply: () -> Void

        public init(view: NSView, advance: @escaping (CGFloat) -> Bool, apply: @escaping () -> Void) {
            self.view = view
            self.advance = advance
            self.apply = apply
        }

        public var isRunning: Bool { clock.isRunning }

        @discardableResult
        public func arm() -> Bool {
            if clock.isRunning { return true }
            guard let view, view.window != nil else { return false }
            clock.start(now: CACurrentMediaTime())
            let link = view.displayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
            return true
        }

        /// Tear the link down immediately — window teardown, explicit stop,
        /// lifecycle end. The display link retains its target, so a parked
        /// driver is also the only way a driver stops being retained.
        public func park() {
            link?.invalidate()
            link = nil
            clock.stop()
        }

        public func viewDidMoveToWindow(window: NSWindow?) {
            if window == nil { park() }
        }

        @objc private func step(_ link: CADisplayLink) {
            let dt = clock.tick(now: CACurrentMediaTime())
            let moving = advance(dt)
            apply()
            if !moving { park() }
        }
    }

    open class SpringSurfaceView: NSView {
        private var springDriver: Motion.SpringDriver?

        open func springTick(dt: CGFloat) -> Bool { false }

        open func springApply() {}

        open func springsSettleImmediately() {}

        @discardableResult
        public func armSprings() -> Bool {
            guard !inLiveResize else {
                springsSettleImmediately()
                return false
            }
            let driver = springDriver ?? makeSpringDriver()
            let armed = driver.arm()
            if !armed {
                springsSettleImmediately()
            }
            return armed
        }

        public func parkSprings() { springDriver?.park() }

        open override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            springDriver?.viewDidMoveToWindow(window: window)
        }

        open override func viewWillStartLiveResize() {
            super.viewWillStartLiveResize()
            parkSprings()
            springsSettleImmediately()
        }

        open override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            springsSettleImmediately()
        }

        deinit {
            springDriver?.park()
        }

        private func makeSpringDriver() -> Motion.SpringDriver {
            let driver = Motion.SpringDriver(
                view: self,
                advance: { [weak self] dt in self?.springTick(dt: dt) ?? false },
                apply: { [weak self] in self?.springApply() }
            )
            springDriver = driver
            return driver
        }
    }

    public enum Curve {
        case easeOut
        case decelerate
        case snap
        case structural
    }

    private static func controlPoints(_ curve: Curve) -> (x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat) {
        switch curve {
        case .easeOut:
            (0.0, 0.0, 0.58, 1.0)
        case .decelerate:
            (0.22, 0.82, 0.28, 1.0)
        case .snap:
            (0.16, 1.0, 0.3, 1.0)
        case .structural:
            (0.30, 0.30, 0.20, 1.0)
        }
    }

    public static func timing(_ curve: Curve = .decelerate) -> CAMediaTimingFunction {
        switch curve {
        case .easeOut:
            return CAMediaTimingFunction(name: .easeOut)
        case .decelerate, .snap, .structural:
            let p = controlPoints(curve)
            return CAMediaTimingFunction(
                controlPoints: Float(p.x1), Float(p.y1), Float(p.x2), Float(p.y2)
            )
        }
    }

    public static func scrollDuration(for distance: CGFloat) -> TimeInterval {
        var duration = 0.0115 * sqrt(max(0, distance))
        duration = min(0.55, max(0.18, duration))
        return duration
    }

    public static func pop(
        from start: CGFloat,
        overshoot: CGFloat = 1.06,
        duration: TimeInterval = standard,
        travelAxis: CGVector? = nil,
        cornerRadius: CGFloat? = nil
    ) -> CAAnimation {
        let peakAlong = overshoot
        let peakCross = travelAxis == nil ? overshoot : 1 - (overshoot - 1) * 0.45
        let timingFunctions = [Motion.timing(.decelerate), Motion.timing(.easeOut)]

        let scale: CAKeyframeAnimation
        if let travelAxis {
            let length = hypot(travelAxis.dx, travelAxis.dy)
            guard length > 0.000_1 else {
                return pop(from: start, overshoot: overshoot, duration: duration, cornerRadius: cornerRadius)
            }
            let ux = travelAxis.dx / length
            let uy = travelAxis.dy / length
            func transform(along: CGFloat, cross: CGFloat) -> CATransform3D {
                let sx = 1 + (along - 1) * ux * ux + (cross - 1) * uy * uy
                let sy = 1 + (along - 1) * uy * uy + (cross - 1) * ux * ux
                return CATransform3DMakeScale(sx, sy, 1)
            }
            scale = CAKeyframeAnimation(keyPath: "transform")
            scale.values = [
                NSValue(caTransform3D: transform(along: start, cross: start)),
                NSValue(caTransform3D: transform(along: peakAlong, cross: peakCross)),
                NSValue(caTransform3D: CATransform3DIdentity),
            ]
        } else {
            scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [start, peakAlong, 1]
        }
        scale.keyTimes = [0, 0.55, 1] as [NSNumber]
        scale.duration = duration
        scale.timingFunctions = timingFunctions

        guard let cornerRadius, cornerRadius > 0 else { return scale }
        return popGroup(scale: scale, cornerRadius: cornerRadius, duration: duration)
    }

    private static func popGroup(
        scale: CAKeyframeAnimation,
        cornerRadius: CGFloat,
        duration: TimeInterval
    ) -> CAAnimation {
        let radius = CAKeyframeAnimation(keyPath: "cornerRadius")
        radius.values = [cornerRadius, cornerRadius * 1.15, cornerRadius]
        radius.keyTimes = scale.keyTimes
        radius.duration = duration
        radius.timingFunctions = scale.timingFunctions
        let group = CAAnimationGroup()
        group.animations = [scale, radius]
        group.duration = duration
        group.beginTime = scale.beginTime
        group.fillMode = scale.fillMode
        return group
    }

    public static func run(
        reduceMotion: Bool,
        duration: TimeInterval = standard,
        curve: Curve = .decelerate,
        changes: (NSAnimationContext) -> Void,
        completion: (() -> Void)? = nil
    ) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduceMotion ? 0 : duration
            context.allowsImplicitAnimation = !reduceMotion
            context.timingFunction = timing(curve)
            changes(context)
        }, completionHandler: completion)
    }

    public struct MorphAnchor: Equatable {
        public var frame: CGRect
        public var cornerRadius: CGFloat
        public var tint: NSColor?

        public init(frame: CGRect = .zero, cornerRadius: CGFloat = 0, tint: NSColor? = nil) {
            self.frame = frame
            self.cornerRadius = cornerRadius
            self.tint = tint
        }
    }

    public enum MorphCut {
        public static let handoff: CGFloat = 0.30

        public static func outgoing(_ p: CGFloat) -> CGFloat {
            clamp01(1 - p / handoff)
        }

        public static func incoming(_ p: CGFloat) -> CGFloat {
            guard p > 0.35 else { return 0 }
            guard p < 0.75 else { return 1 }
            return (p - 0.35) / 0.40
        }

        public static func inFlight(_ p: CGFloat) -> Bool {
            p > 0.30 && p < 0.35
        }

        private static func clamp01(_ v: CGFloat) -> CGFloat {
            min(1, max(0, v))
        }
    }
}
