import AppKit
import Foundation
import MarkdownCore
import Testing

@testable import MarkdownRender

@Suite("Callout geometry")
@MainActor
struct CalloutGeometryTests {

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

    private static func calloutFragments(in container: MarkdownContainerView) -> [CalloutFragment] {
        guard let layout = container.textView.textLayoutManager else { return [] }
        layout.ensureLayout(for: layout.documentRange)
        var result: [CalloutFragment] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location,
                                            options: [.ensuresLayout]) { fragment in
            if let callout = fragment as? CalloutFragment { result.append(callout) }
            return true
        }
        return result
    }

    @Test("body text is inset from the rule by the icon column")
    func bodyTextClearsTheRule() {
        let text = "> [!NOTE] Heads up\n> Agents emit these constantly, so they get a real treatment.\n"
        let container = Self.makeContainer(text)
        let fragments = Self.calloutFragments(in: container)
        #expect(!fragments.isEmpty, "no callout fragments were built")

        let inset = RenderMetrics.calloutIconInsetX
        for fragment in fragments {
            let band = fragment.bandRect(at: .zero, reservedInset: inset)
            #expect(abs(band.minX + inset) < 0.5,
                    "band starts at \(band.minX), expected \(-inset) — text would sit on the rule")
        }
    }

    @Test("a plain quote uses the quote inset, not the callout inset")
    func plainQuoteUsesItsOwnInset() {
        let text = "> Just a quote, no kind marker at all.\n"
        let container = Self.makeContainer(text)
        let fragments = Self.calloutFragments(in: container)
        #expect(!fragments.isEmpty, "no quote fragments were built")

        let inset = RenderMetrics.calloutInsetX
        for fragment in fragments {
            let band = fragment.bandRect(at: .zero, reservedInset: inset)
            #expect(abs(band.minX + inset) < 0.5,
                    "quote band starts at \(band.minX), expected \(-inset)")
        }
    }

    @Test("a nested list inside a callout does not step the band right")
    func nestedContentKeepsOneBandEdge() {
        let text = """
        > [!TIP] With a list
        > Intro line.
        >
        > - first
        > - second

        """
        let container = Self.makeContainer(text)
        let fragments = Self.calloutFragments(in: container)
        #expect(fragments.count > 1, "expected several slices of one callout")

        let inset = RenderMetrics.calloutIconInsetX
        let edges = fragments.map {
            $0.bandRect(at: .zero, reservedInset: inset).minX + $0.layoutFragmentFrame.origin.x
        }
        guard let first = edges.first else { return }
        for edge in edges {
            #expect(abs(edge - first) < 0.5,
                    "band edges disagree across slices: \(edges)")
        }
    }

    @Test("callout and blockquote paragraphs do not share a cached style")
    func calloutAndQuoteKeepSeparateIndents() {
        let sheet = MarkdownTextView.fallbackStyleSheet()
        let factory = BlockStyleFactory(styleSheet: sheet)
        let doc = MarkdownParser.parse("> plain quote\n\n> [!NOTE] kind\n> body\n")

        var quoteBody: CGFloat?
        var calloutBody: CGFloat?
        func walk(_ block: MDBlock, _ context: BlockContext) {
            var child = context
            switch block.content {
            case .list: child.listDepth += 1
            case .blockQuote: child.quoteDepth += 1; child.calloutKind = nil
            case .callout(let kind, _): child.quoteDepth += 1; child.calloutKind = kind
            case .listItem(let ordinal, _): child.ordinal = ordinal
            default: break
            }
            if case .paragraph = block.content, context.quoteDepth > 0 {
                let indent = factory.paragraphStyle(for: block, context: context).headIndent
                if context.calloutKind == nil { quoteBody = indent } else { calloutBody = indent }
            }
            for c in block.children { walk(c, child) }
        }
        walk(doc.root, .root)

        #expect(quoteBody != nil && calloutBody != nil, "did not reach both bodies")
        #expect(quoteBody != calloutBody,
                "quote and callout bodies both got \(quoteBody ?? -1) — the cache key aliases them")
        #expect(calloutBody == RenderMetrics.calloutIconInsetX,
                "callout body indent \(calloutBody ?? -1) is not the icon column")
    }
}
