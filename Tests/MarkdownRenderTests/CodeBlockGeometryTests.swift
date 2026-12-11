import AppKit
import Foundation
import MarkdownCore
import Testing

@testable import MarkdownRender

@Suite("Code block geometry")
@MainActor
struct CodeBlockGeometryTests {

    private static func makeContainer(_ text: String) -> MarkdownContainerView {
        let storage = NSTextStorage(string: text)
        let container = MarkdownContainerView(storage: storage)
        container.frame = NSRect(x: 0, y: 0, width: 1000, height: 900)
        container.layoutSubtreeIfNeeded()
        container.textView.mode = .read
        container.textView.update(document: MarkdownParser.parse(text), dirty: .wholesale)
        container.textView.resizeToFitContent()
        return container
    }

    private static func codeFragments(in container: MarkdownContainerView)
        -> [(source: NSRange, role: CodeBlockFragment.Role, band: CGRect, headIndent: CGFloat)] {
        guard let layout = container.textView.textLayoutManager else { return [] }
        layout.ensureLayout(for: layout.documentRange)
        var result: [(NSRange, CodeBlockFragment.Role, CGRect, CGFloat)] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location,
                                            options: [.ensuresLayout]) { fragment in
            guard let code = fragment as? CodeBlockFragment else { return true }
            // TextKit calls `draw(at:in:)` in rendering-surface coordinates,
            // not at the layout frame's document origin. Recreate that local
            // point so this probe tests the same geometry the live app draws.
            let surface = code.renderingSurfaceBounds
            let drawPoint = CGPoint(x: -surface.minX, y: -surface.minY)
            result.append((
                code.elementSourceRange,
                code.role,
                code.bandRect(at: drawPoint),
                code.paragraphStyle?.firstLineHeadIndent ?? -1
            ))
            return true
        }
        return result
    }

    @Test("top-level band is flush with the column, right edge on the bleed lane")
    func topLevelBandFlushesWithColumn() {
        let text = "# Top\n\n```swift\nfunc top() {}\n```\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)
        let column = container.textView.columnWidth

        #expect(abs(column - (container.textView.styleSheet.measureWidth + RenderMetrics.codeBleed)) < 0.5,
                "the column should be the measure plus one bleed lane")

        let roles: [CodeBlockFragment.Role] = [.openChrome, .body, .closeChrome]
        for role in roles {
            let fragment = fragments.first { $0.role == role }
            #expect(fragment != nil, "missing \(role) fragment")
            guard let fragment else { continue }
            #expect(abs(fragment.band.minX) < 0.5, "band starts right of the column")
            #expect(abs(fragment.band.maxX - column) < 0.5, "band does not reach the bleed lane")
        }
    }

    @Test(arguments: [
        ("Intro\n\n```swift\nlet sample = 1\n```\n\nAfter.\n", "let sample = 1"),
        ("- Intro\n\n  ```swift\n  let sample = 1\n  ```\n\nAfter.\n", "  let sample = 1"),
    ])
    func codeCopyIsReachableAtOpeningAndClosingFences(text: String, expected: String) throws {
        let container = Self.makeContainer(text)
        let view = container.textView
        let layout = try #require(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        var controls: [(CodeBlockFragment.Role, NSRange, CGPoint)] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
            guard let code = fragment as? CodeBlockFragment, let button = code.copyButtonInTextContainer else { return true }
            let origin = view.textContainerOrigin
            controls.append((code.role, code.payload.sourceRange,
                             CGPoint(x: button.midX + origin.x, y: button.midY + origin.y)))
            return true
        }
        #expect(controls.map(\.0) == [.openChrome, .closeChrome])
        for (role, range, point) in controls {
            view.updateHover(at: point)
            #expect(view.fragmentContext.hoveredFragmentRange == range, "\(role)")
            let pasteboard = NSPasteboard.withUniqueName()
            let copied = view.handleCodeBlockChrome(at: point, pasteboard: pasteboard)
            #expect(copied, "\(role)")
            #expect(pasteboard.string(forType: .string) == expected, "\(role)")
            view.clearHoverState()
            #expect(view.fragmentContext.hoveredFragmentRange == nil)
        }
    }

    @Test("prose keeps the reading measure while code takes the lane")
    func proseKeepsTheMeasure() {
        let text = "Some prose.\n\n```swift\nfunc top() {}\n```\n"
        let container = Self.makeContainer(text)
        let sheet = container.textView.styleSheet
        guard let storage = container.textView.textStorage else { return }
        let prose = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect(abs((prose?.tailIndent ?? 0) + RenderMetrics.codeBleed) < 0.5,
                "prose tail indent \(prose?.tailIndent ?? 0) does not hold it to the measure")

        let codeStart = (text as NSString).range(of: "func top").location
        let code = storage.attribute(.paragraphStyle, at: codeStart, effectiveRange: nil) as? NSParagraphStyle
        #expect(abs((code?.tailIndent ?? 0) + RenderMetrics.codeInsetX) < 0.5,
                "code should stop one inset short of the column, not one bleed lane")
        #expect(sheet.measureWidth > 0)
    }

    @Test("code wraps on word boundaries and hangs its continuations")
    func codeWrapsOnWordBoundaries() {
        let text = "```swift\nfunc decorate(_ storage: NSTextStorage, document: ParsedDocument) {}\n```\n"
        let container = Self.makeContainer(text)
        guard let storage = container.textView.textStorage else { return }
        let codeStart = (text as NSString).range(of: "func decorate").location
        let style = storage.attribute(.paragraphStyle, at: codeStart, effectiveRange: nil) as? NSParagraphStyle
        #expect(style?.lineBreakMode == .byWordWrapping,
                "code still breaks mid-token")
        #expect((style?.headIndent ?? 0) > (style?.firstLineHeadIndent ?? 0),
                "wrapped code rows do not hang")
    }

    @Test("nested code inside a list keeps its chrome and its list indent")
    func nestedCodeKeepsChromeAndListIndent() {
        let text = "- Item:\n\n  ```python\n  def nested():\n      pass\n  ```\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)
        let column = container.textView.columnWidth

        let openFragments = fragments.filter { $0.role == .openChrome }
        #expect(!openFragments.isEmpty, "nested opening fence never became chrome")

        let bodyIndent = fragments.first { $0.role == .body }?.headIndent ?? 0
        #expect(bodyIndent > RenderMetrics.codeInsetX + 8, "nested code lost its list indent")

        if let open = openFragments.first {
            #expect(open.band.minX > 1, "nested band should indent with its list")
            #expect(abs(open.band.maxX - column) < 0.5, "nested band does not end on the column")
        }
    }

    @Test("nested code inside a blockquote keeps its chrome and its quote indent")
    func nestedCodeInBlockquoteKeepsChrome() {
        let text = "> ```swift\n> func quoted() {}\n> ```\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)

        let roles: [CodeBlockFragment.Role] = [.openChrome, .body, .closeChrome]
        for role in roles {
            let fragment = fragments.first { $0.role == role }
            #expect(fragment != nil, "missing \(role) fragment inside a blockquote")
        }
    }

    @Test func lastLineOfUnclosedFenceAcceptsCaret() throws {
        let text = "```text\nfirst line\nclick this line"
        let container = Self.makeContainer(text)
        let view = container.textView
        view.mode = .live
        view.prepareForDisplay()

        let target = (text as NSString).range(of: "this line").location
        let rect = try #require(view.rect(forOffset: target))
        let point = NSPoint(x: rect.minX + 1, y: rect.midY)
        #expect(view.sourceOffset(at: point) == target)
        #expect(view.redirectedCodeFenceCaret(at: point) == nil)
    }

    @Test("deeper list nesting keeps the band on the item's content edge")
    func deepNestingKeepsBandOnContentEdge() {
        let text = "- One\n  - Two\n\n    ```python\n    def deep():\n        pass\n    ```\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)
        let column = container.textView.columnWidth

        let open = fragments.first { $0.role == .openChrome }
        #expect(open != nil, "depth-2 opening fence never became chrome")
        guard let open else { return }

        let bodyIndent = fragments.first { $0.role == .body }?.headIndent ?? 0
        #expect(abs(open.band.minX - (bodyIndent - RenderMetrics.codeInsetX)) < 0.5,
                "band \(open.band.minX) diverged from content edge \(bodyIndent - RenderMetrics.codeInsetX)")
        #expect(abs(open.band.maxX - column) < 0.5, "depth-2 band does not end on the column")
    }

    @Test("the closing band never overhangs its own frame vertically")
    func closingBandStaysInsideItsFrame() {
        let text = "# Top\n\n```swift\nfunc a() {}\n```\n\nAfter.\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)

        guard let close = fragments.first(where: { $0.role == .closeChrome }) else {
            Issue.record("missing closeChrome fragment")
            return
        }
        #expect(abs(close.band.height - RenderMetrics.codeInsetY) < 0.5,
                "closing band height \\(close.band.height) is not codeInsetY — it overhangs its frame")
    }

    @Test("header and footer bands are exactly their own chrome heights")
    func chromeBandsAreFlushWithTheirFrames() {
        let text = "# Top\n\n```swift\nfunc a() {}\n```\n"
        let container = Self.makeContainer(text)
        let fragments = Self.codeFragments(in: container)

        let open = fragments.first { $0.role == .openChrome }
        let close = fragments.first { $0.role == .closeChrome }
        #expect(open != nil && close != nil)
        if let open {
            #expect(abs(open.band.height - RenderMetrics.codeHeaderHeight) < 0.5,
                    "header band should be exactly codeHeaderHeight, no downward overdraw")
        }
        if let close {
            #expect(abs(close.band.height - RenderMetrics.codeInsetY) < 0.5,
                    "footer band should be exactly codeInsetY, no upward overdraw")
        }
    }
}
