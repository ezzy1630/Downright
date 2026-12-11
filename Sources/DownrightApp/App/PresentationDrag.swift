import AppKit
import MarkdownRender

/// Moves the live scroll surface until the switch is committed. Only a
/// committed switch captures the outgoing viewport, at its backing scale.
@MainActor
final class PanePresentationTrack {
    private var surfaces: [Surface] = []
    private var animationGeneration = 0

    private(set) var isSettling = false
    var isEngaged: Bool { !surfaces.isEmpty }

    func takeHold(_ panes: [MarkdownContainerView]) {
        if surfaces.isEmpty { surfaces = panes.compactMap(Surface.init) }
        animationGeneration &+= 1
        isSettling = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces { surface.takeHold() }
        CATransaction.commit()
    }

    func place(distance: CGFloat, direction: CGFloat) {
        guard isEngaged else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces { surface.place(distance: distance, direction: direction) }
        CATransaction.commit()
    }

    /// Let the compositor continue the hand's movement while the next
    /// presentation is being prepared. The old page keeps covering the
    /// viewport if the rebuild takes longer than this movement.
    func carryRelease(direction: CGFloat) {
        isSettling = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces { surface.carryRelease(direction: direction) }
        CATransaction.commit()
    }

    func commit(direction: CGFloat, velocity: CGFloat = 0, switchPresentation: () -> Void) {
        guard isEngaged else {
            switchPresentation()
            return
        }
        let captures = surfaces.map { $0.capture() }
        guard captures.allSatisfy({ $0 != nil }) else {
            release()
            switchPresentation()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switchPresentation()
        for surface in surfaces { surface.prepareForDisplay() }
        // Sample after layout: CA could have moved the old viewport while
        // TextKit was busy. The new page tiles against that current position.
        for (surface, capture) in zip(surfaces, captures) {
            if let capture { surface.install(capture, direction: direction) }
        }
        settle(velocity: velocity)
        CATransaction.commit()
    }

    func settle(velocity: CGFloat) {
        guard isEngaged else { return }
        isSettling = true
        animationGeneration &+= 1
        let generation = animationGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self, self.animationGeneration == generation else { return }
                self.release()
            }
        }
        for surface in surfaces { surface.settle(velocity: velocity) }
        CATransaction.commit()
    }

    func release() {
        guard isEngaged else { return }
        animationGeneration &+= 1
        isSettling = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces { surface.release() }
        surfaces.removeAll()
        CATransaction.commit()
    }
}

extension PanePresentationTrack {
    @MainActor
    private final class Surface {
        private static let animationKey = "presentation-slide"

        private weak var pane: MarkdownContainerView?
        private let parent: CALayer
        private let live: CALayer
        private let content: [CALayer]
        private let wasMasking: Bool
        private let width: CGFloat
        private var still: CALayer?
        private var stillDisplacement: CGFloat = 0
        private var heldOffset: CGFloat = 0

        init?(_ pane: MarkdownContainerView) {
            guard pane.scrollView.bounds.width > 1, pane.scrollView.bounds.height > 1 else { return nil }
            pane.wantsLayer = true
            let views = pane.presentationContentViews
            for view in views where view.layer == nil { view.wantsLayer = true }
            guard let parent = pane.layer, let live = pane.scrollView.layer else { return nil }
            self.pane = pane
            self.parent = parent
            self.live = live
            content = views.compactMap(\.layer)
            width = pane.scrollView.bounds.width
            wasMasking = parent.masksToBounds
            parent.masksToBounds = true
        }

        func takeHold() {
            heldOffset = offset
            stopAnimating()
            setOffset(heldOffset)
        }

        func place(distance: CGFloat, direction: CGFloat) {
            let travel = direction * PresentationSwipePolicy.pageTravel(distance: distance, paneWidth: width)
            setOffset(min(width, max(-width, heldOffset + travel)))
        }

        func carryRelease(direction: CGFloat) {
            let start = offset
            let destination = start + direction * min(32, max(0, width * 0.35 - abs(start)))
            animate(from: start, to: destination, duration: Motion.deliberate)
        }

        func capture() -> CALayer? {
            guard let pane else { return nil }
            let scale = pane.window?.backingScaleFactor ?? 2
            let frame = pane.scrollView.frame
            let views = pane.presentationContentViews
            guard let image = PresentationStill.capture(frame: frame, views: views, scale: scale) else { return nil }
            let capture = CALayer()
            capture.contents = image
            capture.contentsScale = scale
            capture.frame = frame
            capture.backgroundColor = pane.styleSheet.background.cgColor
            return capture
        }

        func prepareForDisplay() {
            pane?.layoutSubtreeIfNeeded()
            pane?.textView.prepareForDisplay()
            pane?.displayIfNeeded()
        }

        func install(_ capture: CALayer, direction: CGFloat) {
            let outgoingOffset = offset
            stopAnimating()
            still?.removeFromSuperlayer()
            still = capture
            stillDisplacement = direction * width
            if let top = parent.sublayers?.last(where: { layer in content.contains { $0 === layer } }) {
                capture.zPosition = top.zPosition
                parent.insertSublayer(capture, above: top)
            } else {
                parent.addSublayer(capture)
            }
            setOffset(outgoingOffset - stillDisplacement)
        }

        func settle(velocity: CGFloat) {
            // After installing the still the model holds both pages at the
            // handoff. Precompute the shared spring so CA can play it without
            // a main-thread display link.
            let start = live.transform.m41
            setOffset(0)
            guard start != 0 else { return }
            var spring = Motion.SpringScalar(value: start)
            spring.target(0)
            if start * velocity < 0 {
                spring.kick(min(abs(velocity), abs(start) * 12) * (start < 0 ? 1 : -1))
            }
            let interval = 1.0 / 120
            var positions = [start]
            while spring.advance(dt: interval) { positions.append(spring.value) }
            positions.append(0)
            for layer in content { animate(layer, positions: positions, interval: interval) }
            if let still {
                animate(still, positions: positions.map { $0 + stillDisplacement }, interval: interval)
            }
        }

        func release() {
            stopAnimating()
            still?.removeFromSuperlayer()
            still = nil
            setOffset(0)
            parent.masksToBounds = wasMasking
        }

        private var offset: CGFloat {
            guard live.animation(forKey: Self.animationKey) != nil else { return live.transform.m41 }
            return live.presentation()?.transform.m41 ?? live.transform.m41
        }

        private func stopAnimating() {
            for layer in content { layer.removeAnimation(forKey: Self.animationKey) }
            still?.removeAnimation(forKey: Self.animationKey)
        }

        private func setOffset(_ x: CGFloat) {
            let transform = CATransform3DMakeTranslation(x, 0, 0)
            for layer in content { layer.transform = transform }
            still?.transform = CATransform3DMakeTranslation(x + stillDisplacement, 0, 0)
        }

        private func animate(from start: CGFloat, to destination: CGFloat, duration: TimeInterval) {
            setOffset(destination)
            guard start != destination else { return }
            for layer in content {
                animate(layer, from: start, to: destination, duration: duration)
            }
            if let still {
                animate(still, from: start + stillDisplacement, to: destination + stillDisplacement,
                        duration: duration)
            }
        }

        private func animate(_ layer: CALayer, positions: [CGFloat], interval: TimeInterval) {
            let slide = CAKeyframeAnimation(keyPath: "transform.translation.x")
            slide.values = positions
            slide.duration = Double(positions.count - 1) * interval
            layer.add(slide, forKey: Self.animationKey)
        }

        private func animate(_ layer: CALayer, from start: CGFloat, to end: CGFloat, duration: TimeInterval) {
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = start
            slide.toValue = end
            slide.duration = duration
            slide.timingFunction = Motion.timing(.decelerate)
            layer.add(slide, forKey: Self.animationKey)
        }
    }
}

/// Capture existing viewport layers without asking TextKit to draw a second time.
@MainActor
enum PresentationStill {
    static func capture(frame: CGRect, views: [NSView], scale: CGFloat) -> CGImage? {
        let pixelsWide = Int((frame.width * scale).rounded())
        let pixelsHigh = Int((frame.height * scale).rounded())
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
        let graphics = context.cgContext
        graphics.translateBy(x: 0, y: CGFloat(pixelsHigh))
        graphics.scaleBy(x: scale, y: -scale)
        for view in views where !view.isHidden {
            guard let layer = view.layer else { continue }
            graphics.saveGState()
            graphics.translateBy(x: view.frame.minX - frame.minX, y: view.frame.minY - frame.minY)
            if !view.isFlipped {
                graphics.translateBy(x: 0, y: view.frame.height)
                graphics.scaleBy(x: 1, y: -1)
            }
            layer.render(in: graphics)
            graphics.restoreGState()
        }
        return representation.cgImage
    }
}
