import AppKit
import ImageIO
import MarkdownCore
import Testing
import UniformTypeIdentifiers
@testable import MarkdownRender

@Suite("Bounded native image playback", .serialized)
@MainActor
struct AnimatedImageSourceTests {
    static func gif() -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 3, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 2]] as CFDictionary)
        for color in [NSColor.red, .blue, .green] {
            let image = NSImage(size: NSSize(width: 80, height: 40), flipped: false) { rect in color.setFill(); rect.fill(); return true }
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
            CGImageDestinationAddImage(destination, cgImage, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }
    @Test func metadataAndDecodedFramesStayBounded() throws {
        let animation = try #require(AnimatedImageSource(data: Self.gif()))
        #expect(animation.frameCount == 3)
        #expect(animation.loopCount == 2)
        #expect(animation.delays.allSatisfy { abs($0 - 0.1) < 0.001 })
        let source = try #require(animation.makeImageSource())
        let frame = try #require(AnimatedImageSource.frame(1, of: source, maxPixelDimension: 16))
        #expect(frame.width <= 16 && frame.height <= 16)
    }
    @Test func malformedTimingsNeverScheduleAnInvalidTimer() {
        #expect(AnimatedImageSource.normalized(0) == 0.1)
        #expect(AnimatedImageSource.normalized(.nan) == 0.1)
        #expect(AnimatedImageSource.normalized(.infinity) == 0.1)
        #expect(AnimatedImageSource.normalized(0.2) == 0.2)
    }
    @Test func playbackStartsPausedAndHasAnAccessibleControl() throws {
        let animation = try #require(AnimatedImageSource(data: Self.gif()))
        let view = AnimatedImagePlaybackView(image: NSImage(size: NSSize(width: 80, height: 40)), animation: animation, background: .white)
        #expect(!view.wantsPlayback)
        let button = try #require(view.subviews.compactMap { $0 as? NSButton }.first)
        #expect(button.accessibilityLabel() == "Play image")
    }
    @Test func finitePlaybackCanReplayEveryAuthoredLoop() {
        var cycle = AnimatedImagePlaybackCycle()
        for _ in 0..<2 {
            #expect(cycle.nextFrame(after: 0, frameCount: 3, loopCount: 2) == 1)
            #expect(cycle.nextFrame(after: 1, frameCount: 3, loopCount: 2) == 2)
            #expect(cycle.nextFrame(after: 2, frameCount: 3, loopCount: 2) == 0)
            #expect(cycle.nextFrame(after: 0, frameCount: 3, loopCount: 2) == 1)
            #expect(cycle.nextFrame(after: 1, frameCount: 3, loopCount: 2) == 2)
            #expect(cycle.nextFrame(after: 2, frameCount: 3, loopCount: 2) == nil)
            #expect(cycle.nextFrame(after: 2, frameCount: 3, loopCount: 2) == 0)
        }
    }
    @Test func playbackButtonReceivesHitTestsInsideTheTextView() throws {
        let animation = try #require(AnimatedImageSource(data: Self.gif()))
        let storage = NSTextStorage(string: "A document")
        let textView = MarkdownTextView(frame: .zero, storage: storage)
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        textView.frame = parent.bounds
        parent.addSubview(textView)
        let view = AnimatedImagePlaybackView(image: NSImage(size: NSSize(width: 80, height: 40)), animation: animation, background: .white)
        view.frame = NSRect(x: 100, y: 100, width: 80, height: 40)
        textView.addSubview(view)
        view.layout()
        let button = try #require(view.subviews.compactMap { $0 as? NSButton }.first)
        let point = view.convert(NSPoint(x: view.bounds.maxX - 10, y: 10), to: textView)
        #expect(view.hitTest(point) === button)
        #expect(parent.hitTest(textView.convert(point, to: parent)) === button)
    }

    @Test func editingKeepsTheVisibleAnimationPlayingAtItsNewPosition() async throws {
        let syntax = "![](https://example.com/a.gif)"
        let storage = NSTextStorage(string: "Before.\n\n\(syntax)\n\nAfter.\n")
        let view = try makeEditor(storage)
        let initial = try await drawBlockImages(in: view, syntax: [syntax])
        let player = try #require(initial.first)
        let originalY = player.frame.minY
        player.playButton.performClick(nil)
        #expect(player.playButton.accessibilityLabel() == "Pause image")

        let after = (storage.string as NSString).range(of: "After.")
        try #require(view.performSourceEdit(range: after, replacement: "After typing."))
        reparse(view, storage: storage)
        let typed = try await drawBlockImages(in: view, syntax: [syntax])
        #expect(typed.first === player)
        #expect(player.wantsPlayback)

        let prefix = "🐈 Above the image.\n\n"
        try #require(view.performSourceEdit(range: NSRange(location: 0, length: 0), replacement: prefix))
        reparse(view, storage: storage)
        let shifted = try await drawBlockImages(in: view, syntax: [syntax])
        #expect(shifted.first === player)
        #expect(player.frame.minY > originalY)
        #expect(player.wantsPlayback)
        #expect(storage.string == "\(prefix)Before.\n\n\(syntax)\n\nAfter typing.\n")
    }

    @Test func sourceModeAndDuplicateInsertionPreserveOnlyTheOriginalImagesPlayState() async throws {
        let syntax = "![](https://example.com/a.gif)"
        let storage = NSTextStorage(string: "Before.\n\n\(syntax)\n\nAfter.\n")
        let view = try makeEditor(storage)
        let initial = try await drawBlockImages(in: view, syntax: [syntax])
        try #require(initial.first).playButton.performClick(nil)

        view.mode = .source
        #expect(players(in: view).isEmpty)
        let start = (storage.string as NSString).range(of: syntax).location
        try #require(view.performSourceEdit(range: NSRange(location: start, length: 0), replacement: syntax + "\n\n"))
        reparse(view, storage: storage)
        #expect(players(in: view).isEmpty)
        view.mode = .live
        let duplicated = try await drawBlockImages(in: view, syntax: [syntax, syntax])
        #expect(duplicated.map(\.wantsPlayback) == [false, true])

        let original = (storage.string as NSString).range(of: syntax, options: .backwards)
        let replacement = "![](https://example.com/b.gif)"
        try #require(view.performSourceEdit(range: original, replacement: replacement))
        reparse(view, storage: storage)
        view.mode = .read
        let replaced = try await drawBlockImages(in: view, syntax: [syntax, replacement])
        #expect(replaced.map(\.wantsPlayback) == [false, false])
    }

    @Test func removedImagesAndASecondDocumentStartPaused() async throws {
        let syntax = "![](https://example.com/a.gif)"
        let text = "Before.\n\n\(syntax)\n\nAfter.\n"
        let storage = NSTextStorage(string: text)
        let view = try makeEditor(storage)
        let initial = try await drawBlockImages(in: view, syntax: [syntax])
        try #require(initial.first).playButton.performClick(nil)

        let range = (text as NSString).range(of: syntax)
        try #require(view.performSourceEdit(range: range, replacement: ""))
        reparse(view, storage: storage)
        #expect(players(in: view).isEmpty)
        try #require(view.performSourceEdit(range: NSRange(location: range.location, length: 0), replacement: syntax))
        reparse(view, storage: storage)
        let reinserted = try await drawBlockImages(in: view, syntax: [syntax])
        let player = try #require(reinserted.first)
        #expect(player.playButton.accessibilityLabel() == "Play image")
        player.playButton.performClick(nil)

        view.update(document: MarkdownParser.parse(text), dirty: .wholesale, preservingSelection: false)
        let reopened = try await drawBlockImages(in: view, syntax: [syntax])
        #expect(reopened.map(\.wantsPlayback) == [false])
    }

    private final class CachedAnimation: RemoteImageLoading {
        let image: NSImage

        @MainActor init() throws {
            image = NSImage(size: CGSize(width: 80, height: 40), flipped: false) { rect in
                NSColor.red.setFill()
                rect.fill()
                return true
            }
            image.animatedSource = try #require(AnimatedImageSource(data: AnimatedImageSourceTests.gif()))
        }

        func cachedImage(for url: URL, maxPixelDimension: Int) -> NSImage? { image }
        func hasFailed(_ url: URL) -> Bool { false }
        func loadImage(for url: URL, maxPixelDimension: Int, completion: @escaping @MainActor (NSImage?) -> Void) {}
    }

    private func makeEditor(_ storage: NSTextStorage) throws -> MarkdownTextView {
        _ = NSApplication.shared
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 400), storage: storage)
        view.remoteImageLoader = try CachedAnimation()
        view.update(document: MarkdownParser.parse(storage.string), dirty: .wholesale)
        return view
    }

    private func reparse(_ view: MarkdownTextView, storage: NSTextStorage) {
        let document = MarkdownParser.parse(storage.string)
        view.update(document: document, dirty: ASTDiff.dirtySet(old: view.parsedDocument, new: document))
    }

    private func players(in view: MarkdownTextView) -> [AnimatedImagePlaybackView] {
        view.subviews.compactMap { $0 as? AnimatedImagePlaybackView }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func drawBlockImages(in view: MarkdownTextView, syntax: [String]) async throws -> [AnimatedImagePlaybackView] {
        view.prepareForDisplay()
        let text = view.parsedDocument.text as NSString
        let manager = try #require(view.textLayoutManager)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 600,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        var start = 0
        for literal in syntax {
            let found = text.range(of: literal, options: .literal, range: NSRange(location: start, length: text.length - start))
            try #require(found.location != NSNotFound)
            let offset = view.currentDisplayMap.textKitOffset(forSource: found.location)
            let location = try #require(manager.textContentManager?.location(manager.documentRange.location, offsetBy: offset))
            let fragment = try #require(manager.textLayoutFragment(for: location) as? ImageFragment)
            fragment.drawObject(at: .zero, in: graphics.cgContext)
            start = found.upperBound
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        return players(in: view)
    }

    @Test func svgRasterizationIsBounded() throws {
        let data = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="10000" height="2000"><rect width="10000" height="2000" fill="blue"/></svg>"#.utf8)
        let image = try #require(SVGImageDecoder.decode(data, maxPixelDimension: 200))
        #expect(image.size == CGSize(width: 200, height: 40))
    }
}
