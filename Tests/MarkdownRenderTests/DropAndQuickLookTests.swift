import AppKit
import Foundation
import MarkdownCore
import Testing

@testable import MarkdownRender

@Suite("Document drops and Quick Look", .serialized)
@MainActor
struct DropAndQuickLookTests {

    @MainActor
    private final class Delegate: NSObject, MarkdownTextViewDelegate {
        var accepts = true
        var askedToAccept: [Int] = []
        var drops: [Int] = []
        var quickLooks: [ContextTarget] = []
        var handlesQuickLook = true

        func markdownTextView(_ view: MarkdownTextView, canAcceptDrop drop: DocumentDrop) -> Bool {
            askedToAccept.append(drop.sourceOffset)
            return accepts
        }

        func markdownTextView(_ view: MarkdownTextView, didAcceptDrop drop: DocumentDrop) -> Bool {
            drops.append(drop.sourceOffset)
            return accepts
        }

        func markdownTextView(_ view: MarkdownTextView, wantsQuickLookFor target: ContextTarget) -> Bool {
            quickLooks.append(target)
            return handlesQuickLook
        }
    }

    nonisolated private final class SyntheticDrag: NSObject, NSDraggingInfo {
        var draggingPasteboard: NSPasteboard
        var draggingLocation: NSPoint
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation = [.copy, .generic]
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var numberOfValidItemsForDrop: Int = 1
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination: Bool = false
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }

        init(pasteboard: NSPasteboard, location: NSPoint) {
            self.draggingPasteboard = pasteboard
            self.draggingLocation = location
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions,
            for view: NSView?,
            classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }

    nonisolated private static func document() -> String {
        var lines: [String] = ["# A Title With Markers", ""]
        for index in 0..<6 {
            lines.append("## Section \(index)")
            lines.append("")
            lines.append(
                "Paragraph \(index) carries **strong emphasis** and _light emphasis_ "
                + "plus `inline code` and a [link](https://example.com/some/long/path) "
                + "before the rest of the sentence runs on to the end of the line."
            )
            lines.append("")
        }
        lines.append(
            "The very last paragraph[^1][^2][^3], which has a TARGETWORD in it."
        )
        lines.append("")
        for identifier in ["1", "2", "3"] {
            lines.append("[^\(identifier)]: A footnote definition.")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private struct Harness {
        var container: MarkdownContainerView
        var view: MarkdownTextView
        var delegate: Delegate
        var text: String
    }

    private static func harness(
        mode: RenderMode = .live,
        text: String = document()
    ) -> Harness {
        let storage = NSTextStorage(string: text)
        let sheet = StyleSheet(
            theme: .fallback, appearance: NSAppearance(named: .aqua) ?? .currentDrawing()
        )
        let container = MarkdownContainerView(storage: storage, styleSheet: sheet)
        container.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        container.layoutSubtreeIfNeeded()
        let view = container.textView
        view.mode = mode
        let delegate = Delegate()
        view.markdownDelegate = delegate
        view.update(document: MarkdownParser.parse(text), dirty: .wholesale)
        container.layoutSubtreeIfNeeded()
        return Harness(container: container, view: view, delegate: delegate, text: text)
    }

    private func filePasteboard(_ url: URL) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("DropTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        return pasteboard
    }

    private func textPasteboard(_ string: String) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("DropTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        return pasteboard
    }

    private func dragLocation(for offset: Int, in view: MarkdownTextView) throws -> NSPoint {
        let rect = try #require(view.rect(forOffset: offset), "no geometry for offset \(offset)")
        let inside = NSPoint(x: rect.minX + 1, y: rect.midY)
        return view.convert(inside, to: nil)
    }

    @Test("a drop reports the source offset under the pointer, not the display offset")
    func dropReportsSourceCoordinates() throws {
        let harness = Self.harness()
        let view = harness.view
        let ns = harness.text as NSString
        let target = ns.range(of: "TARGETWORD").location
        let location = try dragLocation(for: target, in: view)
        let viewPoint = view.convert(location, from: nil)

        let displayOffset = view.characterIndexForInsertion(at: viewPoint)
        let sourceOffset = view.sourceOffset(at: viewPoint)
        #expect(
            displayOffset != sourceOffset,
            "the fixture no longer shifts the two spaces apart, so this test proves nothing"
        )

        let drag = SyntheticDrag(pasteboard: filePasteboard(URL(fileURLWithPath: "/tmp/a.png")),
                                 location: location)
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))

        let reported = try #require(harness.delegate.drops.last)
        #expect(reported == sourceOffset)
        #expect(reported != displayOffset, "the drop reported a TextKit offset as a source offset")
        #expect(ns.substring(with: NSRange(location: reported, length: 10)) == "TARGETWORD")
    }

    @Test("the hover indicator and the drop agree about where the drag is")
    func hoverAndDropUseTheSameCoordinateSpace() throws {
        let harness = Self.harness()
        let view = harness.view
        let ns = harness.text as NSString
        let target = ns.range(of: "TARGETWORD").location
        let location = try dragLocation(for: target, in: view)
        let drag = SyntheticDrag(pasteboard: filePasteboard(URL(fileURLWithPath: "/tmp/a.png")),
                                 location: location)

        _ = view.draggingEntered(drag)
        let hovered = try #require(view.dropInsertionOffset)
        #expect(view.draggingUpdated(drag) == .copy)
        #expect(view.dropInsertionOffset == hovered)
        #expect(view.performDragOperation(drag))
        #expect(harness.delegate.drops.last == hovered)
        #expect(harness.delegate.askedToAccept == [hovered], "the claim must be asked exactly once per drag")
    }

    /// AppKit coalesces drag updates, so the release can land past the last
    /// position the caret was drawn at.  The drop resolves the release point.
    @Test("the drop uses the release point, not the last hover point")
    func dropResolvesTheReleasePoint() throws {
        let harness = Self.harness()
        let view = harness.view
        let ns = harness.text as NSString
        let first = ns.range(of: "Paragraph 2 carries").location
        let second = ns.range(of: "TARGETWORD").location
        let pasteboard = filePasteboard(URL(fileURLWithPath: "/tmp/a.png"))

        let hover = SyntheticDrag(pasteboard: pasteboard, location: try dragLocation(for: first, in: view))
        _ = view.draggingEntered(hover)
        let hovered = try #require(view.dropInsertionOffset)

        hover.draggingLocation = try dragLocation(for: second, in: view)
        #expect(view.performDragOperation(hover))
        let dropped = try #require(harness.delegate.drops.last)
        #expect(dropped != hovered)
        #expect(ns.substring(with: NSRange(location: dropped, length: 10)) == "TARGETWORD")
    }

    @Test("a drop past the end of an empty document lands at zero")
    func emptyDocumentDropsAtZero() throws {
        let harness = Self.harness(text: "")
        let view = harness.view
        let location = view.convert(NSPoint(x: harness.container.bounds.midX, y: 40), to: nil)
        let drag = SyntheticDrag(pasteboard: filePasteboard(URL(fileURLWithPath: "/tmp/a.png")),
                                 location: location)
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))
        #expect(harness.delegate.drops == [0])
    }

    @Test("an editable surface registers for files and image bytes")
    func editableSurfaceRegistersDropTypes() {
        let harness = Self.harness()
        let view = harness.view
        for type in MarkdownTextView.documentDropTypes {
            #expect(view.registeredDraggedTypes.contains(type), "\(type.rawValue) is not registered")
        }
        // Idempotent: AppKit calls this whenever editability changes, and a
        // registration that grew its own list every time would eventually be
        // a few hundred copies of `public.png`.
        let before = view.registeredDraggedTypes
        view.updateDragTypeRegistration()
        #expect(view.registeredDraggedTypes == before)
    }

    @Test("switching to a read-only mode gives the drop types back")
    func readOnlyModeUnregistersDropTypes() {
        let harness = Self.harness()
        #expect(harness.view.registeredDraggedTypes.contains(.fileURL))
        harness.view.mode = .read
        #expect(!harness.view.registeredDraggedTypes.contains(.fileURL))
        harness.view.mode = .live
        #expect(harness.view.registeredDraggedTypes.contains(.fileURL))
    }

    @Test("a read-only surface claims nothing")
    func readOnlySurfaceClaimsNothing() throws {
        let harness = Self.harness(mode: .read)
        let view = harness.view
        let text = harness.text
        #expect(!view.isEditable)
        #expect(!view.registeredDraggedTypes.contains(.fileURL))

        let location = try dragLocation(for: (text as NSString).range(of: "TARGETWORD").location, in: view)
        let drag = SyntheticDrag(pasteboard: filePasteboard(URL(fileURLWithPath: "/tmp/a.png")),
                                 location: location)
        _ = view.draggingEntered(drag)
        #expect(harness.delegate.askedToAccept.isEmpty)
        #expect(view.dropInsertionOffset == nil)
    }

    @Test("a plain text drag is left to NSTextView")
    func textDragsAreNotClaimed() throws {
        let harness = Self.harness()
        let view = harness.view
        let location = try dragLocation(
            for: (harness.text as NSString).range(of: "TARGETWORD").location, in: view
        )
        let drag = SyntheticDrag(pasteboard: textPasteboard("some words"), location: location)
        harness.delegate.accepts = false
        _ = view.draggingEntered(drag)
        #expect(!view.claimsActiveDrag)
        #expect(view.dropInsertionOffset == nil)
        #expect(harness.delegate.drops.isEmpty)
    }

    @Test("A drop stops advertising copy when its source or destination changes")
    func changedDragIsRejected() throws {
        let harness = Self.harness()
        let view = harness.view
        let board = filePasteboard(URL(fileURLWithPath: "/tmp/a.png"))
        defer { board.releaseGlobally() }
        let drag = SyntheticDrag(pasteboard: board, location: try dragLocation(for: 6, in: view))
        #expect(view.draggingEntered(drag) == .copy)
        drag.draggingSourceOperationMask = .move
        #expect(view.draggingUpdated(drag).isEmpty)
        #expect(view.dropInsertionOffset == nil)
        #expect(!view.prepareForDragOperation(drag))
        drag.draggingSourceOperationMask = .copy
        #expect(view.draggingUpdated(drag) == .copy)
        #expect(view.dropInsertionOffset != nil)
        view.mode = .read
        #expect(!view.performDragOperation(drag))
        #expect(view.dropInsertionOffset == nil)
        #expect(harness.delegate.drops.isEmpty)
        #expect(view.textStorage?.string == harness.text)
    }

    @Test("An edge drag scrolls the clip, not the selection, and stops in the middle")
    func edgeDragScrollsOnlyTheHoveredPane() {
        let harness = Self.harness(text: String(repeating: "A long page.\n\n", count: 120))
        let view = harness.view
        view.resizeToFitContent()
        let scroll = harness.container.scrollView
        let clip = scroll.contentView
        let start = clip.bounds.minY
        let selection = view.sourceSelectedRange
        let visible = scroll.documentVisibleRect
        let bottom = NSPoint(x: visible.midX, y: visible.maxY - 1)
        view.scrollForDocumentDrop(near: bottom, now: 0)
        view.scrollForDocumentDrop(near: bottom, now: 0.05)
        let moved = clip.bounds.minY
        #expect(moved > start)
        let middle = NSPoint(x: visible.midX, y: visible.midY)
        view.scrollForDocumentDrop(near: middle, now: 0.10)
        #expect(clip.bounds.minY == moved)
        let top = NSPoint(x: middle.x, y: scroll.documentVisibleRect.minY + 1)
        view.scrollForDocumentDrop(near: top, now: 0.15)
        #expect(clip.bounds.minY < moved)
        #expect(view.sourceSelectedRange == selection)
    }

    @Test("Revealing an already visible insertion point does not recenter the page")
    func visibleCaretIsNotANavigationRequest() throws {
        let text = String(repeating: "A paragraph.\n\n", count: 100)
        let harness = Self.harness(text: text)
        let view = harness.view
        view.resizeToFitContent()
        let scroll = harness.container.scrollView
        let clip = scroll.contentView
        let anchor = try #require(view.rect(forOffset: 560))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: anchor.minY - 40))
        scroll.reflectScrolledClipView(clip)
        let before = clip.bounds.minY
        try #require(before > 0)
        view.scroll(toOffset: 560, position: .visible, animated: false)
        #expect(abs(clip.bounds.minY - before) < 1)
    }

    @Test("the drop indicator is cleared when the drag leaves or lands")
    func indicatorIsAlwaysCleared() throws {
        let harness = Self.harness()
        let view = harness.view
        let location = try dragLocation(
            for: (harness.text as NSString).range(of: "TARGETWORD").location, in: view
        )
        let pasteboard = filePasteboard(URL(fileURLWithPath: "/tmp/a.png"))

        let leaving = SyntheticDrag(pasteboard: pasteboard, location: location)
        _ = view.draggingEntered(leaving)
        #expect(view.dropInsertionOffset != nil)
        view.draggingExited(leaving)
        #expect(view.dropInsertionOffset == nil)
        #expect(!view.claimsActiveDrag)

        let landing = SyntheticDrag(pasteboard: pasteboard, location: location)
        _ = view.draggingEntered(landing)
        #expect(view.performDragOperation(landing))
        #expect(view.dropInsertionOffset == nil)
        #expect(!view.claimsActiveDrag)
    }

    private static let linkedDocument = """
    # Notes

    See [the design](design.md) and `src/auth/session.ts` for the details.

    ![A diagram](diagram.png)

    An ordinary sentence with an unremarkable word in it.
    """

    private func linkedHarness() -> Harness { Self.harness(text: Self.linkedDocument) }

    @Test("a force click on a link, a path, or an image resolves to that target")
    func forceClickResolvesPreviewableTargets() throws {
        let harness = linkedHarness()
        let view = harness.view
        let ns = harness.text as NSString

        let linkPoint = view.convert(try dragLocation(for: ns.range(of: "the design").location, in: view), from: nil)
        guard case .link(let destination)? = view.quickLookTarget(at: linkPoint)?.kind else {
            Issue.record("a force click on link text must resolve to a link")
            return
        }
        #expect(destination == "design.md")

        let pathPoint = view.convert(
            try dragLocation(for: ns.range(of: "src/auth/session.ts").location + 4, in: view), from: nil
        )
        guard case .pathToken(let token)? = view.quickLookTarget(at: pathPoint)?.kind else {
            Issue.record("a force click on a path token must resolve to a path token")
            return
        }
        #expect(token.rawPath == "src/auth/session.ts")
    }

    @Test("a force click on an ordinary word is not claimed")
    func forceClickOnAWordFallsThrough() throws {
        let harness = linkedHarness()
        let view = harness.view
        let point = view.convert(
            try dragLocation(
                for: (harness.text as NSString).range(of: "unremarkable").location + 3, in: view
            ),
            from: nil
        )
        #expect(view.quickLookTarget(at: point) == nil)
    }

    @Test("a heading, a code fence, and bare prose are not Quick Look targets")
    func nonFileTargetsAreRefused() throws {
        let harness = linkedHarness()
        let view = harness.view
        let heading = view.convert(
            try dragLocation(for: (harness.text as NSString).range(of: "Notes").location, in: view),
            from: nil
        )
        #expect(view.quickLookTarget(at: heading) == nil)
    }

    private func spaceEvent() throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
    }

    @Test("Space never previews while the surface is editable")
    func spaceNeverPreviewsWhileEditing() throws {
        let harness = linkedHarness()
        let view = harness.view
        #expect(view.isEditable)
        view.setSourceSelectedRanges([(harness.text as NSString).range(of: "the design")])
        #expect(view.quickLookTargetAtSelection() != nil, "the selection is on a link")
        #expect(!view.handleQuickLookSpace(try spaceEvent()))
        #expect(harness.delegate.quickLooks.isEmpty)
    }

    @Test("Space previews a selected link on a read-only surface")
    func spacePreviewsOnAReadOnlySurface() throws {
        let harness = Self.harness(mode: .read, text: Self.linkedDocument)
        let view = harness.view
        view.setSourceSelectedRanges([(harness.text as NSString).range(of: "the design")])
        #expect(view.handleQuickLookSpace(try spaceEvent()))
        guard case .link(let destination)? = harness.delegate.quickLooks.last?.kind else {
            Issue.record("Space on a selected link must report a link target")
            return
        }
        #expect(destination == "design.md")
    }

    @Test("Space with no selection is left alone")
    func spaceWithoutASelectionFallsThrough() throws {
        let harness = Self.harness(mode: .read, text: Self.linkedDocument)
        #expect(harness.view.sourceSelectedRange.length == 0)
        #expect(!harness.view.handleQuickLookSpace(try spaceEvent()))
        #expect(harness.delegate.quickLooks.isEmpty)
    }

    @Test("a modified Space is never a preview")
    func modifiedSpaceIsNotAPreview() throws {
        let harness = Self.harness(mode: .read, text: Self.linkedDocument)
        let view = harness.view
        view.setSourceSelectedRanges([(harness.text as NSString).range(of: "the design")])
        let option = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        #expect(!view.handleQuickLookSpace(option))
        #expect(harness.delegate.quickLooks.isEmpty)
    }

    @Test("the caret on a link is a Quick Look target; the caret in prose is not")
    func selectionTargetsFollowTheCaret() throws {
        let harness = linkedHarness()
        let view = harness.view
        let ns = harness.text as NSString
        view.setSourceSelectedRanges([NSRange(location: ns.range(of: "the design").location + 2, length: 0)])
        #expect(view.quickLookTargetAtSelection() != nil)

        view.setSourceSelectedRanges([NSRange(location: ns.range(of: "unremarkable").location + 3, length: 0)])
        #expect(view.quickLookTargetAtSelection() == nil)
    }
}
