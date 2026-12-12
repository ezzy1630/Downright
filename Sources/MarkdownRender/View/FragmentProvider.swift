import AppKit
import MarkdownCore

final class FragmentProvider: NSObject, NSTextLayoutManagerDelegate {
    let context: FragmentContext

    init(context: FragmentContext) {
        self.context = context
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let plain = {
            ProseFragment(
                textElement: textElement,
                range: textElement.elementRange,
                context: self.context
            )
        }
        guard let manager = textElement.textContentManager, let elementRange = textElement.elementRange else {
            return plain()
        }
        let start = manager.offset(from: manager.documentRange.location, to: elementRange.location)
        let end = manager.offset(from: manager.documentRange.location, to: elementRange.endLocation)
        let source = NSRange(location: start, length: max(0, end - start))

        if context.elision.isElided(source.location) {
            if let hidden = context.cueElision.range(containing: source.location),
               context.paragraphIndex.index(containing: source.location)
                    == context.paragraphIndex.index(containing: hidden.location) {
                return ElisionCueFragment(
                    textElement: textElement,
                    range: elementRange,
                    hiddenRange: hidden,
                    context: context
                )
            }
            return ElidedFragment(textElement: textElement, range: elementRange)
        }

        guard let storage = context.storage, source.location < storage.length,
              let payload = Self.payload(in: storage, paragraph: source)
        else { return plain() }

        guard context.mode != .source else { return plain() }
        let focused = context.isSourceFocused(payload.sourceRange)
        let editing = context.mode == .live && (context.isCaretInside(payload.sourceRange) || focused)
        let revealed = context.mode == .live
            && (context.revealsObject(payload.kind, at: payload.sourceRange) || focused)

        switch payload.kind {
        case .codeBlock, .collapsedCodeBlock:
            return codeFragment(textElement: textElement, elementRange: elementRange,
                                source: source, payload: payload, storage: storage)

        case .table:
            guard !revealed else { return plain() }
            if let delimiter = payload.tableData?.delimiterRange, delimiter.contains(offset: source.location) {
                return ElidedFragment(textElement: textElement, range: elementRange)
            }
            return TableRowFragment.make(textElement: textElement, range: elementRange,
                                         payload: payload, context: context) ?? plain()

        case .blockMath:
            guard !editing, context.mathSourcePayload !== payload else { return plain() }
            return MathFragment(textElement: textElement, range: elementRange, payload: payload, context: context)

        case .mermaid:
            guard !revealed else { return plain() }
            return MermaidFragment(textElement: textElement, range: elementRange, payload: payload, context: context)

        case .plantUML:
            guard !revealed else { return plain() }
            return PlantUMLFragment(textElement: textElement, range: elementRange, payload: payload, context: context)

        case .image:
            guard !revealed else { return plain() }
            return ImageFragment(textElement: textElement, range: elementRange, payload: payload, context: context)

        case .frontMatter:
            guard !revealed, !context.frontMatterFields.isEmpty else { return plain() }
            return FrontMatterFragment(textElement: textElement, range: elementRange, payload: payload,
                                       context: context, fields: context.frontMatterFields)

        case .thematicBreak:
            return ThematicBreakFragment(textElement: textElement, range: elementRange,
                                         payload: payload, context: context)

        case .callout:
            return CalloutFragment(textElement: textElement, range: elementRange,
                                   payload: payload, context: context)

        case .listOrnament:
            return ListOrnamentFragment(textElement: textElement, range: elementRange,
                                        payload: payload, context: context)

        case .inlineMath:
            return plain()
        }
    }

    private func codeFragment(
        textElement: NSTextElement,
        elementRange: NSTextRange,
        source: NSRange,
        payload: FragmentPayload,
        storage: NSTextStorage
    ) -> NSTextLayoutFragment {
        let block = payload.sourceRange
        let lines = lineCount(of: block)
        let collapsed = context.collapseOverrides[block.location] ?? (payload.kind == .collapsedCodeBlock)

        if collapsed {
            guard source.location <= block.location else {
                return ElidedFragment(textElement: textElement, range: elementRange)
            }
            return CodeBlockFragment(textElement: textElement, range: elementRange, payload: payload,
                                     context: context, role: .collapsedChip, lineCount: lines)
        }

        let isFence = Self.paragraphContainsFenceMarker(in: storage, paragraph: source)
        let role: CodeBlockFragment.Role
        if isFence, source.location <= block.location { role = .openChrome }
        else if isFence, source.upperBound >= block.upperBound { role = .closeChrome }
        else { role = .body }

        return CodeBlockFragment(textElement: textElement, range: elementRange, payload: payload,
                                 context: context, role: role, lineCount: lines)
    }

    private func lineCount(of range: NSRange) -> Int {
        let index = context.paragraphIndex
        guard range.length > 0 else { return 0 }
        let first = index.index(containing: range.location)
        let last = index.index(containing: max(range.location, range.upperBound - 1))
        return max(0, last - first - 1)
    }

    static func payload(in storage: NSTextStorage, paragraph source: NSRange) -> FragmentPayload? {
        let start = storage.attribute(.drFragment, at: source.location, effectiveRange: nil) as? FragmentPayload
        if let start, isCode(start.kind) { return start }
        if let code = codePayloadAfterWhitespace(in: storage, paragraph: source) { return code }
        return innermostPayloadAfterIndent(in: storage, paragraph: source) ?? start
    }

    private static func innermostPayloadAfterIndent(
        in storage: NSTextStorage, paragraph source: NSRange
    ) -> FragmentPayload? {
        let probe = containerPrefixEnd(in: storage, paragraph: source)
        guard probe < source.upperBound, probe < storage.length,
              let payload = storage.attribute(.drFragment, at: probe, effectiveRange: nil) as? FragmentPayload,
              payload.sourceRange.location >= source.location,
              payload.sourceRange.location < source.upperBound
        else { return nil }
        return payload
    }

    private static func containerPrefixEnd(in storage: NSTextStorage, paragraph source: NSRange) -> Int {
        let end = min(source.upperBound, source.location + 256)
        let text = storage.string as NSString
        var probe = source.location
        while probe < end {
            switch text.character(at: probe) {
            case 0x20, 0x09, 0x3E: probe += 1
            default: return probe
            }
        }
        return probe
    }

    private static func codePayloadAfterWhitespace(in storage: NSTextStorage, paragraph source: NSRange) -> FragmentPayload? {
        let probe = firstNonWhitespaceOffset(in: storage, paragraph: source)
        guard probe > source.location, probe < source.upperBound,
              let payload = storage.attribute(.drFragment, at: probe, effectiveRange: nil) as? FragmentPayload,
              isCode(payload.kind)
        else { return nil }
        return payload
    }

    private static func isCode(_ kind: FragmentKind) -> Bool {
        switch kind {
        case .codeBlock, .collapsedCodeBlock: return true
        default: return false
        }
    }

    private static func paragraphContainsFenceMarker(in storage: NSTextStorage, paragraph source: NSRange) -> Bool {
        let probe = firstNonWhitespaceOffset(in: storage, paragraph: source)
        guard probe < source.upperBound else { return false }
        return storage.attribute(.drMarker, at: probe, effectiveRange: nil) != nil
    }

    private static func firstNonWhitespaceOffset(in storage: NSTextStorage, paragraph source: NSRange) -> Int {
        let end = min(source.upperBound, source.location + 256)
        let text = storage.string as NSString
        var probe = source.location
        var lastWasDigit = false
        scan: while probe < end {
            let unit = text.character(at: probe)
            switch unit {
            case 0x20, 0x09, 0x3E, 0x2D, 0x2A, 0x2B:
                lastWasDigit = false
                probe += 1
            case 0x30...0x39:
                lastWasDigit = true
                probe += 1
            case 0x2E where lastWasDigit:
                lastWasDigit = false
                probe += 1
            default:
                break scan
            }
        }
        return probe
    }
}
