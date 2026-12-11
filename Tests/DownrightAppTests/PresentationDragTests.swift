import AppKit
import MarkdownRender
import Testing
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct PresentationDragTests {
    @Test(arguments: [240, 10_000])
    func presentationRebuildsOnlyOnCommitAndKeepsTheReadingLine(lines: Int) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("presentation-drag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("corpus.md")
        let rows = (0..<lines).map { $0.isMultiple(of: 2) ? "Paragraph \($0) with **strong** text." : "" }
        let source = rows.joined(separator: "\n")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let controller = DocumentWindowController()
        defer { controller.presentationSwipe.cancelInFlight(); controller.close() }
        try controller.open(file, mode: .live)
        controller.window?.layoutIfNeeded()
        let pane = controller.primaryContainer!
        pane.layoutSubtreeIfNeeded()
        controller.activeStyleSheet = StyleSheet(
            theme: controller.activeStyleSheet.theme,
            appearance: pane.effectiveAppearance,
            reduceMotionOverride: false
        )
        let view = pane.textView
        let readingOffset = rows.prefix(lines / 2).reduce(0) { $0 + $1.utf16.count + 1 }
        let selection = NSRange(location: readingOffset + 4, length: 3)
        view.setSourceSelectedRanges([selection])
        view.scroll(toOffset: readingOffset, position: .top, animated: false)
        view.prepareForDisplay()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        let original = view.captureViewportAnchor()
        let swipe = controller.presentationSwipe
        _ = swipe.handle(try SyntheticScroll.event(phase: .began, at: 0))
        _ = swipe.handle(try SyntheticScroll.event(deltaX: -24, at: 0.008))
        #expect(controller.presentationSegment == 0)
        _ = swipe.handle(try SyntheticScroll.event(phase: .ended, at: 0.3))
        #expect(controller.presentationSegment == 0)
        #expect(view.captureViewportAnchor() == original)
        #expect(view.sourceSelectedRanges == [selection])

        _ = swipe.handle(try SyntheticScroll.event(phase: .began, at: 0.4))
        _ = swipe.handle(try SyntheticScroll.event(deltaX: -180, at: 0.408))
        #expect(controller.presentationSegment == 0)
        _ = swipe.handle(try SyntheticScroll.event(phase: .ended, at: 0.415))
        #expect(controller.presentationSegment == 1)
        swipe.cancelInFlight()
        #expect(controller.presentationSegment == 1)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        let text = source as NSString
        let new = view.captureViewportAnchor()
        #expect(text.lineRange(for: NSRange(location: new.offset, length: 0))
            == text.lineRange(for: NSRange(location: original.offset, length: 0)))
        #expect(view.sourceSelectedRanges == [selection])
        #expect(view.textStorage?.string == source)
        #expect(controller.window?.firstResponder === view)
    }

    @Test
    func aWindowlessCaptureUsesBackingResolution() throws {
        let pane = MarkdownContainerView(storage: NSTextStorage(string: "Page"))
        pane.frame = NSRect(x: 0, y: 0, width: 420, height: 380)
        pane.layoutSubtreeIfNeeded()
        let track = PanePresentationTrack()
        track.takeHold([pane])
        defer { track.release() }
        let previous = pane.layer?.sublayers ?? []
        track.commit(direction: -1) {}
        let still = try #require(pane.layer?.sublayers?.first { layer in
            guard !previous.contains(where: { $0 === layer }),
                  let contents = layer.contents else { return false }
            return CFGetTypeID(contents as CFTypeRef) == CGImage.typeID
        })
        let contents = try #require(still.contents as CFTypeRef?)
        try #require(CFGetTypeID(contents) == CGImage.typeID)
        let image = contents as! CGImage
        #expect(still.contentsScale == 2)
        #expect(image.width == Int((pane.scrollView.bounds.width * 2).rounded()))
        #expect(image.height == Int((pane.scrollView.bounds.height * 2).rounded()))
    }
}
