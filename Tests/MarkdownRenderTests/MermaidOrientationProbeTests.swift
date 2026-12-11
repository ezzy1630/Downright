import AppKit
import Foundation
import Testing
import MarkdownCore
import BeautifulMermaid
@testable import MarkdownRender

/// The library ships two AppKit render paths: `MermaidImageRenderer._renderPrepared`
/// (which our bridge used to call and which skips the y-flip) and
/// `MermaidLayer.renderImage` (the path the library's own views use).  The bridge
/// now replicates the flipped `MermaidLayer` sequence, so its bitmap must match the
/// known-good upright output; the fragment then draws that
/// bitmap through `drawNSImage`, whose orientation behaviour is unchanged from the
/// pipeline that produced the audited screenshots.
@Test @MainActor func mermaidBridgeMatchesKnownGoodPath() throws {
    let sheet = StyleSheet(theme: .fallback, appearance: NSAppearance(named: .aqua) ?? .currentDrawing())
    let source = """
    flowchart LR
        A["Start"] --> B["Process"]
        B --> C{"Decision"}
        C -->|yes| D["Done"]
    """
    let theme = MermaidRendererBridge.theme(from: sheet)
    let config = LayoutConfig()

    let layer = MermaidLayer()
    layer.source = source
    layer.theme = theme
    layer.layoutConfig = config
    let knownGood = layer.renderImage(scale: 2)

    let ours = MermaidRendererBridge.image(source: source, styleSheet: sheet)

    guard let knownGood, let ours else {
        Issue.record("renderer returned nil: knownGood=\(knownGood != nil) ours=\(ours != nil)")
        return
    }
    dumpForInspection(ours, name: "mermaid-ours.png")
    dumpForInspection(knownGood, name: "mermaid-known-good.png")

    let a = bitmapRep(of: ours)
    let b = bitmapRep(of: knownGood)
    guard let a, let b, let aData = a.bitmapData, let bData = b.bitmapData else {
        Issue.record("no bitmap reps")
        return
    }
    guard let inkA = inkBox(a), let inkB = inkBox(b) else {
        Issue.record("one of the renders is blank")
        return
    }
    let xScale = CGFloat(inkB.width) / CGFloat(inkA.width)
    let yScale = CGFloat(inkB.height) / CGFloat(inkA.height)
    var differing = 0
    var total = 0
    for y in stride(from: inkA.minY, to: inkA.maxY, by: 2) {
        for x in stride(from: inkA.minX, to: inkA.maxX, by: 2) {
            let ox = min(inkB.minX + Int(CGFloat(x - inkA.minX) * xScale), b.pixelsWide - 1)
            let oy = min(inkB.minY + Int(CGFloat(y - inkA.minY) * yScale), b.pixelsHigh - 1)
            let o = y * a.bytesPerRow + x * a.samplesPerPixel
            let p = oy * b.bytesPerRow + ox * b.samplesPerPixel
            let dr = abs(Int(aData[o]) - Int(bData[p]))
            let dg = abs(Int(aData[o + 1]) - Int(bData[p + 1]))
            let db = abs(Int(aData[o + 2]) - Int(bData[p + 2]))
            if dr + dg + db > 60 { differing += 1 }
            total += 1
        }
    }
    let fraction = Double(differing) / Double(max(1, total))
    print("MERMAID bridge-vs-known-good diff=\(String(format: "%.3f", fraction))")
    #expect(fraction < 0.05, "bridge no longer matches known-good render path")
}

@Test @MainActor func mermaidBridgeTrimsToItsOwnInk() throws {
    let sheet = StyleSheet(theme: .fallback, appearance: NSAppearance(named: .aqua) ?? .currentDrawing())
    let source = """
    sequenceDiagram
        Agent->>Disk: write temp file
        Agent->>Disk: rename() over target
        Disk->>Downright: FSEvents on parent directory
    """
    guard let image = MermaidRendererBridge.image(source: source, styleSheet: sheet),
          let rep = bitmapRep(of: image), let ink = inkBox(rep) else {
        Issue.record("diagram did not render")
        return
    }

    #expect(ink.minX == 0, "\(ink.minX) blank columns on the left edge")
    #expect(ink.minY == 0, "\(ink.minY) blank rows on the top edge")
    #expect(ink.maxX == rep.pixelsWide, "\(rep.pixelsWide - ink.maxX) blank columns on the right edge")
    #expect(ink.maxY == rep.pixelsHigh, "\(rep.pixelsHigh - ink.maxY) blank rows on the bottom edge")
}

@Test @MainActor func mermaidBridgeBitmapIsUpright() throws {
    let sheet = StyleSheet(theme: .fallback, appearance: NSAppearance(named: .aqua) ?? .currentDrawing())
    let source = """
    flowchart LR
        A["Start"] --> B["Process"]
        B --> C{"Decision"}
        C -->|yes| D["Done"]
    """
    guard let image = MermaidRendererBridge.image(source: source, styleSheet: sheet),
          let rep = bitmapRep(of: image) else {
        Issue.record("bridge produced no renderable bitmap")
        return
    }
    #expect(crossbarFraction(of: rep) <= 0.5, "bridge bitmap has upside-down labels")
}

private func crossbarFraction(of rep: NSBitmapImageRep) -> Double {
    let width = rep.pixelsWide
    let height = rep.pixelsHigh
    guard let data = rep.bitmapData, width > 0, height > 0 else { return 0.5 }

    var minY = height
    var maxY = -1
    for y in stride(from: 0, to: height, by: 2) {
        for x in stride(from: 0, to: width, by: 2) {
            let offset = y * rep.bytesPerRow + x * rep.samplesPerPixel
            let brightness = Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])
            if brightness > 120 {
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
    }
    guard maxY > minY else { return 0.5 }

    var widest = 0
    var widestY = minY
    for y in stride(from: minY, through: maxY, by: 2) {
        var count = 0
        for x in stride(from: 0, to: width, by: 2) {
            let offset = y * rep.bytesPerRow + x * rep.samplesPerPixel
            let brightness = Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])
            if brightness > 120 { count += 1 }
        }
        if count > widest {
            widest = count
            widestY = y
        }
    }
    return Double(widestY - minY) / Double(maxY - minY)
}

private func inkBox(_ rep: NSBitmapImageRep) -> (minX: Int, minY: Int, maxX: Int, maxY: Int, width: Int, height: Int)? {
    guard let data = rep.bitmapData, rep.samplesPerPixel >= 4 else {
        guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
        return (0, 0, rep.pixelsWide, rep.pixelsHigh, rep.pixelsWide, rep.pixelsHigh)
    }
    var minX = rep.pixelsWide, minY = rep.pixelsHigh, maxX = -1, maxY = -1
    for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide where data[y * rep.bytesPerRow + x * rep.samplesPerPixel + 3] > 8 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    return (minX, minY, maxX + 1, maxY + 1, maxX - minX + 1, maxY - minY + 1)
}

private func bitmapRep(of image: NSImage) -> NSBitmapImageRep? {
    if let direct = image.representations.first as? NSBitmapImageRep { return direct }
    guard let tiff = image.tiffRepresentation else { return nil }
    return NSBitmapImageRep(data: tiff)
}

private func dumpForInspection(_ image: NSImage, name: String) {
    guard let directory = ProcessInfo.processInfo.environment["DOWNRIGHT_RENDER_DUMP"] else { return }
    guard let rep = bitmapRep(of: image),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? png.write(to: url)
}

struct MermaidPixelLimitTests {
    @Test @MainActor func tallFlowchartRendersAtRetinaWithinThePixelBudget() throws {
        let sheet = StyleSheet(theme: .fallback, appearance: NSAppearance(named: .aqua) ?? .currentDrawing())
        let source = "flowchart TD\n" + (1..<12).map {
            "N\($0)[Step \($0)] --> N\($0 + 1)[Step \($0 + 1)]"
        }.joined(separator: "\n")
        let renderer = MermaidImageRenderer(theme: MermaidRendererBridge.theme(from: sheet), config: LayoutConfig())
        let prepared = try #require(try renderer.prepare(from: source))
        let standard = try #require(MermaidRendererBridge.render(prepared, scale: 1))
        let retina = try #require(MermaidRendererBridge.render(prepared, scale: 2))
        #expect(abs(retina.size.width - standard.size.width) <= 2)
        #expect(abs(retina.size.height - standard.size.height) <= 2)
        #expect(retina.representations.allSatisfy { max($0.pixelsWide, $0.pixelsHigh) <= 2048 })
    }

    @Test func rasterScaleCapsTheLongestAxis() {
        #expect(MermaidRendererBridge.rasterScale(width: 800, height: 600, requested: 2) == 2)
        #expect(MermaidRendererBridge.rasterScale(width: 5000, height: 100, requested: 2) == 2048.0 / 5000)
        #expect(MermaidRendererBridge.rasterScale(width: 100, height: 5000, requested: 2) == 2048.0 / 5000)
    }

    @Test func nonFiniteOrEmptyGeometryIsRefused() {
        #expect(MermaidRendererBridge.rasterScale(width: .nan, height: 100, requested: 2) == nil)
        #expect(MermaidRendererBridge.rasterScale(width: 100, height: .infinity, requested: 2) == nil)
        #expect(MermaidRendererBridge.rasterScale(width: 0, height: 100, requested: 2) == nil)
        #expect(MermaidRendererBridge.rasterScale(width: -10, height: 100, requested: 2) == nil)
    }
}
