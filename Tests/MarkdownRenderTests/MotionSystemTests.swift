import AppKit
import Foundation
import Testing

@testable import MarkdownRender

@Suite("Motion system")
struct MotionSystemTests {

    @Test("A long trip lands, rather than stopping short of its target")
    func longTripsDoNotSnapVisibly() {
        var spring = Motion.SpringScalar(value: 0, perceptualDuration: Motion.springDeliberate)
        spring.target(800)

        var lastValue = spring.value
        var lastVelocity = spring.velocity
        var frames = 0
        while spring.advance(dt: 1.0 / 120.0), frames < 1000 {
            lastValue = spring.value
            lastVelocity = spring.velocity
            frames += 1
        }

        let visibleGap = abs(800 - lastValue)
        let frameTravel = abs(lastVelocity) / 120
        #expect(visibleGap <= Motion.SpringScalar.maximumSettleBand + frameTravel)
        #expect(visibleGap < 1)
        #expect(abs(lastVelocity) < 25)
        #expect(spring.value == 800)
    }

    @Test("The absolute cap never coarsens a sub-unit spring")
    func capDoesNotCoarsenSmallTravel() {
        var glow = Motion.SpringScalar(value: 0, perceptualDuration: Motion.springQuick)
        glow.target(0.12)
        var steps = 0
        while glow.advance(dt: 1.0 / 60.0), steps < 1000 { steps += 1 }
        #expect(steps > 4)
    }


    @Test("Retargeting mid-flight preserves velocity")
    func retargetingKeepsSpeed() {
        var spring = Motion.SpringScalar(value: 0, perceptualDuration: Motion.springStandard)
        spring.target(500)
        for _ in 0..<6 { _ = spring.advance(dt: 1.0 / 120.0) }

        let speedBefore = spring.velocity
        let positionBefore = spring.value
        #expect(speedBefore > 0)

        spring.target(900)
        #expect(spring.value == positionBefore)
        #expect(spring.velocity == speedBefore)
    }

    @Test("Snapping grounds both position and velocity")
    func snappingGrounds() {
        var spring = Motion.SpringScalar(value: 0, perceptualDuration: Motion.springStandard)
        spring.target(500)
        for _ in 0..<6 { _ = spring.advance(dt: 1.0 / 120.0) }
        spring.snap(to: 42)
        #expect(spring.value == 42)
        #expect(spring.velocity == 0)
    }


    @Test("The morph cut leaves a gap where neither content is drawn")
    func morphCutHasAnEmptyGap() {
        #expect(Motion.MorphCut.outgoing(0) == 1)
        #expect(Motion.MorphCut.outgoing(Motion.MorphCut.handoff) == 0)
        #expect(Motion.MorphCut.outgoing(1) == 0)

        #expect(Motion.MorphCut.incoming(0) == 0)
        #expect(Motion.MorphCut.incoming(Motion.MorphCut.handoff) == 0)
        #expect(Motion.MorphCut.incoming(1) == 1)

        let inGap: CGFloat = 0.32
        #expect(Motion.MorphCut.inFlight(inGap))
        #expect(Motion.MorphCut.outgoing(inGap) == 0)
        #expect(Motion.MorphCut.incoming(inGap) == 0)

        for step in 0...100 {
            let p = CGFloat(step) / 100
            let both = Motion.MorphCut.outgoing(p) > 0 && Motion.MorphCut.incoming(p) > 0
            #expect(!both, "contents overlap at progress \(p)")
        }
    }

    @Test("The handoff sits inside the flight, not at either end")
    func handoffIsMidFlight() {
        #expect(Motion.MorphCut.handoff > 0)
        #expect(Motion.MorphCut.handoff < 1)
        #expect(!Motion.MorphCut.inFlight(0))
        #expect(!Motion.MorphCut.inFlight(1))
    }


    @Test("A delayed spring releases from elapsed frames, not from an event")
    func delayedSpringsReleaseOnTheirOwn() {
        var pip = DensityGutterView.PipSimulation(
            centre: CGPoint.zero,
            diameter: 4,
            color: NSColor.systemRed.cgColor
        )
        pip.retarget(
            centre: CGPoint.zero,
            diameter: 4,
            color: NSColor.systemRed.cgColor,
            delay: Motion.previewStagger * 3,
            releaseNow: false
        )
        #expect(!pip.engaged)

        var frames = 0
        while !pip.engaged, frames < 600 {
            _ = pip.advance(dt: 1.0 / 120.0)
            frames += 1
        }
        #expect(pip.engaged, "a scheduled step never joined the cascade")

        var settling = 0
        while pip.advance(dt: 1.0 / 120.0), settling < 2000 { settling += 1 }
        #expect(settling < 2000, "the driver would spin for ever on this pip")
    }


    @Test("A colour survives the round trip through OKLab")
    func colourRoundTrips() {
        let probes: [NSColor] = [
            .init(srgbRed: 0, green: 0, blue: 0, alpha: 1),
            .init(srgbRed: 1, green: 1, blue: 1, alpha: 1),
            .init(srgbRed: 0.20, green: 0.45, blue: 0.78, alpha: 1),
            .init(srgbRed: 0.93, green: 0.71, blue: 0.13, alpha: 0.6),
            .init(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1),
        ]
        for probe in probes {
            let settled = Motion.SpringColor(value: probe).value
            guard let a = probe.usingColorSpace(.sRGB),
                  let b = settled.usingColorSpace(.sRGB) else {
                Issue.record("probe did not convert to sRGB")
                continue
            }
            #expect(abs(a.redComponent - b.redComponent) < 0.001)
            #expect(abs(a.greenComponent - b.greenComponent) < 0.001)
            #expect(abs(a.blueComponent - b.blueComponent) < 0.001)
            #expect(abs(a.alphaComponent - b.alphaComponent) < 0.001)
        }
    }

    @Test("A greyscale colour does not spring through black")
    func greyscaleColoursSurvive() {
        var spring = Motion.SpringColor(value: .white)
        let white = spring.value.usingColorSpace(.sRGB)
        #expect((white?.redComponent ?? 0) > 0.95)
        #expect((white?.alphaComponent ?? 0) > 0.95)

        spring.target(.black)
        _ = spring.advance(dt: 1.0 / 120.0)
        let stepped = spring.value.usingColorSpace(.sRGB)
        #expect((stepped?.redComponent ?? 0) > 0.5)
    }

    @Test("A hue transition does not darken through its middle")
    func hueTransitionKeepsItsLightness() {
        let from = NSColor(srgbRed: 0.10, green: 0.45, blue: 0.85, alpha: 1)
        let to = NSColor(srgbRed: 0.95, green: 0.72, blue: 0.15, alpha: 1)
        let floor = min(
            Motion.OKLab.oklab(of: from).L,
            Motion.OKLab.oklab(of: to).L
        )

        var spring = Motion.SpringColor(value: from, perceptualDuration: Motion.springStandard)
        spring.target(to)
        var sampled = 0
        while spring.advance(dt: 1.0 / 120.0), sampled < 1000 {
            sampled += 1
            let lightness = Motion.OKLab.oklab(of: spring.value).L
            #expect(lightness >= floor - 0.01, "darkened to \(lightness) below \(floor)")
        }
        #expect(sampled > 4)
    }


    @Test("Scroll duration scales with distance, within the system's bounds")
    func scrollDurationScales() {
        let hop = Motion.scrollDuration(for: 40)
        let page = Motion.scrollDuration(for: 900)
        let chapter = Motion.scrollDuration(for: 6000)
        #expect(hop < page)
        #expect(page < chapter)
        #expect(hop >= 0.18)
        #expect(chapter <= 0.55)
        #expect(Motion.scrollDuration(for: 0) == 0.18)
        #expect(Motion.scrollDuration(for: -100) == 0.18)
    }
}
