import AppKit
import MarkdownCore

public struct BlockContext: Hashable, Sendable {
    public var listDepth: Int
    public var quoteDepth: Int
    public var calloutKind: CalloutKind?
    public var ordinal: Int?
    public var task: Bool

    public static let root = BlockContext(listDepth: 0, quoteDepth: 0, calloutKind: nil, ordinal: nil, task: false)

    public init(listDepth: Int, quoteDepth: Int, calloutKind: CalloutKind?, ordinal: Int?, task: Bool) {
        self.listDepth = listDepth
        self.quoteDepth = quoteDepth
        self.calloutKind = calloutKind
        self.ordinal = ordinal
        self.task = task
    }
}

enum WritingDirection {
    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x05FF,  // Hebrew
             0x0600...0x06FF,  // Arabic
             0x0700...0x074F,  // Syriac
             0x0750...0x077F,  // Arabic Supplement
             0x0780...0x07BF,  // Thaana
             0x07C0...0x08FF,  // NKo, Samaritan, Mandaic, Arabic Extended-A
             0xFB1D...0xFDFF,  // Hebrew and Arabic presentation forms
             0xFE70...0xFEFF:  // Arabic presentation forms B
            return true
        default:
            return false
        }
    }

    static func of(_ text: String, limit: Int = 1024) -> NSWritingDirection {
        for scalar in text.unicodeScalars.prefix(limit) {
            if isRightToLeft(scalar) { return .rightToLeft }
            let v = scalar.value
            if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 128 && scalar.properties.isAlphabetic) {
                return .leftToRight
            }
        }
        return .leftToRight
    }
}

final class BlockStyleFactory {
    let styleSheet: StyleSheet
    private var paragraphCache: [StyleKey: NSParagraphStyle] = [:]
    private var attributeCache: [StyleKey: [NSAttributedString.Key: Any]] = [:]
    private let grid: CGFloat
    private let indentUnit: CGFloat
    private let codeContinuationIndent: CGFloat

    /// It has to be one decision for the document, not `.natural` per
    /// paragraph.  `.natural` asks each paragraph to resolve its own direction
    /// from its own first strong character, so a single Hebrew or Arabic bullet
    /// in an English list became right-aligned on its own — flung to the far
    /// margin with its bullet on the opposite side, while its siblings stayed
    /// left.  The list stopped having a left edge.
    var baseWritingDirection: NSWritingDirection = .leftToRight {
        didSet {
            guard baseWritingDirection != oldValue else { return }
            // Everything below holds paragraph styles built for one direction.
            paragraphCache.removeAll(keepingCapacity: true)
            attributeCache.removeAll(keepingCapacity: true)
            codeRowCache.removeAll(keepingCapacity: true)
            baseCache.removeAll(keepingCapacity: true)
            wrappedRowCache.removeAll(keepingCapacity: true)
            paragraphSets.removeAll(keepingCapacity: true)
        }
    }

    private let monoAdvance: CGFloat
    private var codeRowCache: [CodeRowKey: NSParagraphStyle] = [:]

    private var baseCache: [StyleKey: Base] = [:]
    private var wrappedRowCache: [WrappedRowKey: WrappedRow] = [:]
    private var paragraphSets: [ObjectIdentifier: AttributeSet] = [:]
    private var fontSets: [ObjectIdentifier: AttributeSet] = [:]
    private var inlineCodeSets: [CGFloat: AttributeSet] = [:]
    private var markerSets: [MarkerKey: AttributeSet] = [:]
    private var codeSets: [SyntaxToken: AttributeSet] = [:]

    /// A block's starting attributes, with its paragraph style kept apart
    /// because the two reach different ranges.
    struct Base {
        let text: AttributeSet
        let paragraph: NSParagraphStyle
    }

    private struct WrappedRowKey: Hashable {
        var style: ObjectIdentifier
        var opens: Bool
        var closes: Bool
    }

    private struct WrappedRow {
        /// Held so that its identity, the key, cannot be reused.
        let original: NSParagraphStyle
        let style: NSParagraphStyle
    }

    private struct MarkerKey: Hashable {
        var dimmed: Bool
        var gutter: String?
    }

    private struct CodeRowKey: Hashable {
        var columns: Int
        var head: CGFloat
    }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        self.grid = max(1, styleSheet.baselineGrid)
        self.indentUnit = RenderMetrics.indentUnit(bodySize: styleSheet.bodyFont().pointSize)
        let mono = styleSheet.monoFont()
        let advance = NSAttributedString(string: "MM", attributes: [.font: mono]).size().width
        self.codeContinuationIndent = (advance > 1 ? advance : mono.pointSize).rounded()
        self.monoAdvance = advance > 1 ? advance / 2 : mono.pointSize / 2
    }

    static func indentColumns(of line: NSString) -> Int {
        var columns = 0
        var index = 0
        while index < line.length {
            switch line.character(at: index) {
            case 0x20: columns += 1
            case 0x09: columns += RenderMetrics.codeTabColumns - (columns % RenderMetrics.codeTabColumns)
            default: return columns
            }
            index += 1
        }
        return columns
    }

    func codeRowStyle(base: NSParagraphStyle, indentColumns columns: Int) -> NSParagraphStyle {
        let key = CodeRowKey(columns: columns, head: base.firstLineHeadIndent)
        if let cached = codeRowCache[key] { return cached }
        guard let style = base.mutableCopy() as? NSMutableParagraphStyle else { return base }
        style.headIndent = base.firstLineHeadIndent
            + CGFloat(columns) * monoAdvance
            + codeContinuationIndent
        let frozen = style.copy() as? NSParagraphStyle ?? base
        codeRowCache[key] = frozen
        return frozen
    }

    struct StyleKey: Hashable {
        var kind: Int
        var level: Int
        var listDepth: Int
        var quoteDepth: Int
        var ordinalDigits: Int
        var task: Bool
        var callout: Bool
    }

    static func kindCode(_ content: BlockContent) -> Int {
        switch content {
        case .document: return 0
        case .heading: return 1
        case .paragraph: return 2
        case .blockQuote: return 3
        case .callout: return 4
        case .list: return 5
        case .listItem: return 6
        case .codeBlock: return 7
        case .mermaid: return 8
        case .mathBlock: return 9
        case .table: return 10
        case .thematicBreak: return 11
        case .htmlBlock: return 12
        case .frontMatter: return 13
        case .footnoteDefinition: return 14
        }
    }

    private static func level(_ content: BlockContent) -> Int {
        if case .heading(let l) = content { return l }
        return 0
    }

    func key(for block: MDBlock, context: BlockContext) -> StyleKey {
        StyleKey(
            kind: Self.kindCode(block.content),
            level: Self.level(block.content),
            listDepth: min(context.listDepth, 8),
            quoteDepth: min(context.quoteDepth, 6),
            ordinalDigits: context.ordinal.map { max(1, String(abs($0)).count) } ?? 0,
            task: context.task,
            callout: context.calloutKind != nil
        )
    }

    func font(for content: BlockContent) -> NSFont {
        switch content {
        case .heading(let level): return styleSheet.headingFont(level: level)
        case .codeBlock, .mermaid, .mathBlock: return styleSheet.monoFont()
        case .frontMatter: return styleSheet.monoFont(size: styleSheet.bodyFont().pointSize * 0.9)
        default: return styleSheet.bodyFont()
        }
    }

    private func color(for content: BlockContent, context: BlockContext) -> NSColor {
        switch content {
        case .heading(let level): return styleSheet.headingColor(level: level)
        case .blockQuote: return styleSheet.text
        case .callout(let kind, _): return context.quoteDepth > 0 ? styleSheet.calloutColor(kind) : styleSheet.text
        case .thematicBreak, .frontMatter: return styleSheet.textSecondary
        default: return styleSheet.text
        }
    }

    func lineHeight(for content: BlockContent) -> CGFloat {
        let f = font(for: content)
        switch content {
        case .codeBlock, .mermaid:
            let ideal = f.pointSize * 1.35
            let snapped = RenderMetrics.snap(
                ideal, grid: max(1, grid / 2), rounding: .toNearestOrAwayFromZero
            )
            return max(snapped, RenderMetrics.snap(
                f.ascender - f.descender, grid: max(1, grid / 2)
            ))
        default:
            break
        }
        let natural = f.ascender - f.descender + f.leading
        let base = max(styleSheet.lineHeight, natural * 1.02)
        return RenderMetrics.snap(base, grid: grid)
    }

    static func isFullBleed(_ content: BlockContent) -> Bool {
        switch content {
        case .codeBlock, .mermaid, .table, .mathBlock: return true
        default: return false
        }
    }

    func indent(for content: BlockContent, context: BlockContext) -> CGFloat {
        var levels = CGFloat(max(0, context.listDepth - 1) + context.quoteDepth)
        if case .codeBlock = content { levels += 0 }
        var result = levels * indentUnit
        if context.calloutKind != nil {
            result += RenderMetrics.calloutIconInsetX - indentUnit
        }
        if case .codeBlock = content, context.listDepth > 0 {
            result += markerColumn(context: context, task: false)
        }
        return result
    }

    func paragraphStyle(for block: MDBlock, context: BlockContext) -> NSParagraphStyle {
        let k = key(for: block, context: context)
        if let cached = paragraphCache[k] { return cached }

        let style = NSMutableParagraphStyle()
        let h = lineHeight(for: block.content)
        style.minimumLineHeight = h
        style.maximumLineHeight = h
        style.lineSpacing = 0
        style.lineBreakMode = .byWordWrapping
        style.alignment = .natural
        style.baseWritingDirection = baseWritingDirection

        if !Self.isFullBleed(block.content) {
            style.tailIndent = -RenderMetrics.codeBleed
        }

        let indent = self.indent(for: block.content, context: context)
        style.firstLineHeadIndent = indent
        style.headIndent = indent

        switch block.content {
        case .heading(let level):
            let spacing = styleSheet.headingSpacing(level: level)
            style.paragraphSpacingBefore = RenderMetrics.snap(spacing.before, grid: grid)
            style.paragraphSpacing = RenderMetrics.snap(spacing.after, grid: grid)
        case .codeBlock, .mermaid, .mathBlock, .frontMatter:
            style.paragraphSpacingBefore = 0
            style.paragraphSpacing = 0
            style.firstLineHeadIndent = indent + RenderMetrics.codeInsetX
            style.headIndent = indent + RenderMetrics.codeInsetX
        case .listItem(_, let checkbox):
            style.paragraphSpacingBefore = 0
            style.paragraphSpacing = checkbox == nil ? 0 : grid
            if context.listDepth > 0 {
                let contentEdge = indent + markerColumn(context: context, task: checkbox != nil)
                style.firstLineHeadIndent = contentEdge
                style.headIndent = contentEdge
            }
        case .table, .thematicBreak:
            style.paragraphSpacingBefore = 0
            style.paragraphSpacing = 0
        case .callout:
            let inset = RenderMetrics.calloutIconInsetX
            style.firstLineHeadIndent = indent + inset
            style.headIndent = indent + inset
            style.paragraphSpacingBefore = 0
            style.paragraphSpacing = 0
        case .blockQuote:
            let inset = RenderMetrics.calloutInsetX
            style.firstLineHeadIndent = indent + inset
            style.headIndent = indent + inset
            style.paragraphSpacingBefore = 0
            style.paragraphSpacing = 0
        default:
            style.paragraphSpacing = RenderMetrics.snap(h * (context.listDepth > 0 ? 0.15 : 0.45), grid: grid)
            if context.listDepth > 0 {
                let contentEdge = indent + markerColumn(context: context, task: context.task)
                style.firstLineHeadIndent = contentEdge
                style.headIndent = contentEdge
            }
        }

        if case .codeBlock = block.content {
            style.lineBreakMode = .byWordWrapping
            style.headIndent = style.firstLineHeadIndent + codeContinuationIndent
            style.tailIndent = -RenderMetrics.codeInsetX
            style.tabStops = []
            style.defaultTabInterval = CGFloat(RenderMetrics.codeTabColumns) * monoAdvance
        }

        let frozen = style.copy() as? NSParagraphStyle ?? NSParagraphStyle.default
        paragraphCache[k] = frozen
        return frozen
    }

    func baseAttributes(for block: MDBlock, context: BlockContext) -> [NSAttributedString.Key: Any] {
        let k = key(for: block, context: context)
        if let cached = attributeCache[k] { return cached }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font(for: block.content),
            .foregroundColor: color(for: block.content, context: context),
            .paragraphStyle: paragraphStyle(for: block, context: context),
        ]
        if case .heading(let level) = block.content {
            attrs[.drHeading] = level
            let pointSize = font(for: block.content).pointSize
            if pointSize > 28 { attrs[.kern] = pointSize * -0.022 }
            else if pointSize >= 20 { attrs[.kern] = pointSize * -0.014 }
            else if level == 5 { attrs[.kern] = pointSize * 0.04 }
            else if level == 6 { attrs[.kern] = pointSize * 0.06 }
        }
        if styleSheet.theme.typography.monoLigatures == false, isMono(block.content) {
            attrs[.ligature] = 0
        }
        attributeCache[k] = attrs
        return attrs
    }

    private func markerColumn(context: BlockContext, task: Bool) -> CGFloat {
        if task { return RenderMetrics.taskMarkerColumn }
        let bodySize = styleSheet.bodyFont().pointSize
        let gap = bodySize * 0.5
        guard let ordinal = context.ordinal else {
            return max(bodySize * 1.1, bodySize * 0.625 + gap)
        }
        let digits = max(1, String(abs(ordinal)).count)
        let font = NSFont.monospacedDigitSystemFont(ofSize: bodySize * 0.92, weight: .regular)
        let marker = NSAttributedString(
            string: String(repeating: "8", count: digits) + ".",
            attributes: [.font: font]
        )
        return marker.size().width + gap
    }

    private func isMono(_ content: BlockContent) -> Bool {
        switch content {
        case .codeBlock, .mermaid, .mathBlock, .frontMatter: return true
        default: return false
        }
    }

    func base(for block: MDBlock, context: BlockContext) -> Base {
        let k = key(for: block, context: context)
        if let cached = baseCache[k] { return cached }
        var attributes = baseAttributes(for: block, context: context)
        attributes.removeValue(forKey: .paragraphStyle)
        let base = Base(text: AttributeSet(attributes, isShared: true),
                        paragraph: paragraphStyle(for: block, context: context))
        baseCache[k] = base
        return base
    }

    // MARK: Shared attribute sets

    /// `style` as a set, the same instance each time.
    func paragraph(_ style: NSParagraphStyle) -> AttributeSet {
        if let cached = paragraphSets[ObjectIdentifier(style)] { return cached }
        // A style made for one paragraph would otherwise stay here for good.
        if paragraphSets.count > 512 { paragraphSets.removeAll(keepingCapacity: true) }
        let set = AttributeSet([.paragraphStyle: style], isShared: true)
        paragraphSets[ObjectIdentifier(style)] = set
        return set
    }

    /// One source line of a hard-wrapped paragraph styled `original`.
    func wrappedRow(of original: NSParagraphStyle, opens: Bool, closes: Bool) -> NSParagraphStyle {
        let key = WrappedRowKey(style: ObjectIdentifier(original), opens: opens, closes: closes)
        if let cached = wrappedRowCache[key] { return cached.style }
        guard let row = original.mutableCopy() as? NSMutableParagraphStyle else { return original }
        if !opens { row.paragraphSpacingBefore = 0 }
        if !closes { row.paragraphSpacing = 0 }
        let style = row.copy() as? NSParagraphStyle ?? original
        if wrappedRowCache.count > 512 { wrappedRowCache.removeAll(keepingCapacity: true) }
        wrappedRowCache[key] = WrappedRow(original: original, style: style)
        return style
    }

    func font(_ font: NSFont) -> AttributeSet {
        if let cached = fontSets[ObjectIdentifier(font)] { return cached }
        let set = AttributeSet([.font: font], isShared: true)
        fontSets[ObjectIdentifier(font)] = set
        return set
    }

    func inlineCode(beside font: NSFont) -> AttributeSet {
        if let cached = inlineCodeSets[font.pointSize] { return cached }
        let set = AttributeSet([
            .foregroundColor: styleSheet.text,
            .drInlineCode: true,
            .font: styleSheet.monoFont(size: font.pointSize * 0.94),
        ], isShared: true)
        inlineCodeSets[font.pointSize] = set
        return set
    }

    func code(_ token: SyntaxToken) -> AttributeSet {
        if let cached = codeSets[token] { return cached }
        let set = AttributeSet([.foregroundColor: styleSheet.codeColor(token)], isShared: true)
        codeSets[token] = set
        return set
    }

    func marker(dimmed: Bool, gutter: String? = nil) -> AttributeSet {
        let key = MarkerKey(dimmed: dimmed, gutter: gutter)
        if let cached = markerSets[key] { return cached }
        var attributes: [NSAttributedString.Key: Any] = [
            .drMarker: true,
            .foregroundColor: dimmed ? styleSheet.marker : styleSheet.textSecondary,
        ]
        if let gutter { attributes[.drGutterMarker] = gutter }
        let set = AttributeSet(attributes, isShared: true)
        markerSets[key] = set
        return set
    }
}
