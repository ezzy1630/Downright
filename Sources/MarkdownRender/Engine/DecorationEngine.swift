import AppKit
import MarkdownCore

/// What one `decorate` call did.  Counts rather than ranges: the engine is on
/// the keystroke path (§12) and building a report object per edit would be the
/// kind of cost that makes the budget by accident and misses it later.
public struct DecorationResult: Sendable {
    /// Number of attribute applications performed.
    public var attributeRanges: Int
    public var fragmentCount: Int
    public var elapsed: TimeInterval

    public init(attributeRanges: Int = 0, fragmentCount: Int = 0, elapsed: TimeInterval = 0) {
        self.attributeRanges = attributeRanges
        self.fragmentCount = fragmentCount
        self.elapsed = elapsed
    }
}

/// Turns a `ParsedDocument` into attributes on an `NSTextStorage`.
///
/// **The invariant this whole file exists to hold: it never mutates a single
/// character** (§3.1).  `decorate` calls `setAttributes` and `addAttributes`
/// and nothing else, so a file that passes through Downright is byte-identical
/// on the way out, including its odd spacing and its trailing newline.  Marker
/// *hiding* is not this type's job — it is a display-string substitution
/// driven by `hiddenRanges` and `DisplayMap`, which is why it cannot leak into
/// the storage.
///
/// §14's warning is taken literally as well: nothing dynamic goes through
/// `NSTextLayoutManager.addRenderingAttribute`.  Everything is on the storage.
public final class DecorationEngine {
    public var rendersPlantUML = false

    // MARK: Configuration

    /// Assigning always rebuilds the derived styles and drops the cache.
    /// `StyleSheet.revision` tracks the *theme store*, not the resolved sheet,
    /// so it cannot distinguish a light/dark switch from no change at all —
    /// and a stale cached font is worse than a rebuild that costs microseconds
    /// on a path that runs when the user changes theme, not when they type.
    public var styleSheet: StyleSheet {
        didSet {
            styles = BlockStyleFactory(styleSheet: styleSheet)
            cachedSeparatorStyle = nil
            programCache.removeAll(keepingCapacity: true)
            programSeen.removeAll(keepingCapacity: true)
            syntaxCache.removeAll()
        }
    }

    public var policy: DecorationPolicy {
        didSet {
            guard policy != oldValue else { return }
            programCache.removeAll(keepingCapacity: true)
            programSeen.removeAll(keepingCapacity: true)
        }
    }

    /// Whether HTTPS images become fragments after the host's explicit opt-in.
    /// The engine never fetches them; Quick Look leaves this off.
    public var loadsRemoteImages = false {
        didSet {
            guard loadsRemoteImages != oldValue else { return }
            programCache.removeAll(keepingCapacity: true)
            programSeen.removeAll(keepingCapacity: true)
        }
    }

    public var codeCollapseLineCount: Int {
        get { collapseLineCount }
        set { collapseLineCount = min(10_000, max(1, newValue)) }
    }

    private let highlighter: SyntaxHighlighter
    private var collapseLineCount = RenderMetrics.codeCollapseLineCount
    private var styles: BlockStyleFactory
    private let syntaxCache = SyntaxRunCache()

    // MARK: Source-mode typography (§3.2)

    /// Source starts with its final uniform typography. Semantic decoration
    /// adds colours and actions without splitting those font/paragraph runs.
    private var discardsTypography = false

    /// The policy shape Source mode uses: markers styled in place rather than
    /// hidden, and nothing rendered as an object.  Live and Read both hide
    /// markers and both render fragments, so this cannot be true for either.
    private var policyIsSourceShaped: Bool {
        !policy.rendersFragments && !policy.hidesBlockMarkers && !policy.hidesInlineMarkers
    }

    public init(styleSheet: StyleSheet, highlighter: SyntaxHighlighter = BuiltinSyntaxHighlighter.shared) {
        self.styleSheet = styleSheet
        self.highlighter = highlighter
        self.styles = BlockStyleFactory(styleSheet: styleSheet)
        self.policy = RenderMode.read.policy
    }

    // MARK: Per-block program cache (§12)

    /// One attribute application, with `range` relative to the block's start so
    /// a cached program survives the block moving because text above it
    /// changed.
    private struct AttributeOp {
        var range: NSRange
        var attributes: AttributeSet
    }

    /// Cache-eligible leaves have one base paragraph style. Hard-wrap and
    /// heading-position adjustments are reapplied against the live document.
    private struct AttributeProgram {
        let length: Int
        let paragraphStyle: NSParagraphStyle?
        let operations: [AttributeOp]
    }

    private struct ProgramKey: Hashable {
        var hash: UInt64
        var kind: Int
        var listDepth: Int
        var quoteDepth: Int
        var length: Int
        /// A task label reserves the checkbox column, a bullet does not
        /// (§11.3).  Two paragraphs with identical text at the same depth hash
        /// identically (the subtree hash covers the label, not the marker), so
        /// the key must carry the task bit or the cache records the wrong
        /// marker column for one of them.
        var task: Bool
        /// A program recorded during a wholesale Source pass carries no font
        /// and no paragraph style, because the source presentation was about
        /// to overwrite both.  Replaying that program anywhere else leaves the
        /// paragraph with no typography at all, so the two shapes must never
        /// share an entry — the policy change that ends Source mode already
        /// drops the cache, but an incremental commit *inside* Source mode does
        /// not, and that is the one that would have hit a stale entry.
        var plainTypography: Bool
    }

    private var programCache: [ProgramKey: AttributeProgram] = [:]
    /// Keys seen exactly once.  Recording a program costs a scratch pass, so a
    /// block is only worth caching the *second* time it appears — in a
    /// document of all-unique paragraphs the recorder would otherwise double
    /// the work of every wholesale pass and never pay it back.
    private var programSeen: Set<ProgramKey> = []
    private let programCacheCapacity = 4096

    // MARK: - Decorate

    /// The ranges `decorate` will actually rewrite, which are wider than the
    /// dirty set: each range grows to whole blocks.
    ///
    /// Published because decoration *wipes* the attributes it is about to
    /// rewrite, and one of them — `drHidden` — is not the engine's to know: what
    /// is hidden is the view's decision, taken per caret.  The view therefore has
    /// to lay its mirror back over exactly this much, and computing the bounds a
    /// second time from the same rule is how the two come to disagree.
    public func decoratedBounds(for dirty: DirtySet, in document: ParsedDocument, length: Int) -> [NSRange] {
        let full = NSRange(location: 0, length: length)
        guard full.length > 0 else { return [] }
        guard !dirty.isWholesale else { return [full] }
        return RangeSet.normalized(dirty.ranges.compactMap { clip(blockBounds(of: $0, in: document), to: full) })
    }

    /// Applies attributes for the given source ranges.  `dirty.isWholesale`
    /// means redecorate everything.  `hidden` is marked `drHidden` along the
    /// way, for a caller that already knows what it will hide.
    @discardableResult
    public func decorate(
        _ storage: NSTextStorage, document: ParsedDocument, dirty: DirtySet, hidden: [NSRange] = []
    ) -> DecorationResult {
        let started = CFAbsoluteTimeGetCurrent()
        var result = autoreleasepool {
            decorateStorage(storage, document: document, dirty: dirty, hidden: hidden)
        }
        result.elapsed = CFAbsoluteTimeGetCurrent() - started
        return result
    }

    private func decorateStorage(
        _ storage: NSTextStorage, document: ParsedDocument, dirty: DirtySet, hidden: [NSRange]
    ) -> DecorationResult {
        let full = NSRange(location: 0, length: storage.length)
        guard full.length > 0 else { return DecorationResult() }

        // Settle the document's direction before any paragraph style is built.
        // The factory drops its cache only when the answer actually changes, so
        // for the overwhelmingly common case — an edit that leaves the opening
        // sentence alone — this costs one bounded scan and nothing else.
        styles.baseWritingDirection = WritingDirection.of(document.text)

        let targets: [NSRange]
        if dirty.isWholesale {
            targets = Self.sections(of: document, length: full.length)
            // Only repetition within a presentation justifies recording a
            // program. Seeing every unique paragraph on a second wholesale
            // pass otherwise adds a scratch decoration for each of them.
            programSeen.removeAll(keepingCapacity: true)
        } else if dirty.ranges.isEmpty {
            return DecorationResult()
        } else {
            // Grow each dirty range to whole blocks: a paragraph's style is a
            // property of the paragraph, not of the characters that changed.
            targets = RangeSet.normalized(dirty.ranges.compactMap { clip(blockBounds(of: $0, in: document), to: full) })
        }
        guard !targets.isEmpty else { return DecorationResult() }

        discardsTypography = policyIsSourceShaped
        defer { discardsTypography = false }

        var baseAttributes = documentBaseAttributes()
        if policyIsSourceShaped {
            baseAttributes.merge(SourceTypography.attributes(for: styleSheet)) { _, source in source }
        }
        let documentBase = AttributeSet(baseAttributes, isShared: true)
        let hiddenSyntax = AttributeSet([.drHidden: true], isShared: true)
        var state = DecorateState(document: document, text: storage.mutableString)

        storage.beginEditing()
        // One run over everything a wholesale pass replaces, so each section's
        // runs are appended to storage instead of inserted among old ones.
        if dirty.isWholesale { storage.setAttributes(baseAttributes, range: full) }
        for target in targets {
            autoreleasepool {
                // Start clean so no attribute from a previous parse survives;
                // the walk below re-establishes everything inside `target`.
                // Text that belongs to no block at all (the blank lines between
                // them) keeps the document base and therefore the body metrics.
                state.canvas.reset(length: target.length, base: documentBase)
                state.attributeRanges += 1
                state.target = target
                for childIndex in Self.intersectingChildIndices(document.root.children, target: target) {
                    walk(document.root.children[childIndex], context: .root, state: &state)
                }
                collapseSeparators(state: &state)
                for range in RangeSet.intersecting(hidden, target) {
                    state.add(hiddenSyntax, to: range)
                }
                state.canvas.write(to: storage, at: target.location)
            }
        }
        storage.endEditing()

        if programCache.count > programCacheCapacity {
            programCache.removeAll(keepingCapacity: true)
            programSeen.removeAll(keepingCapacity: true)
        }

        return DecorationResult(
            attributeRanges: state.attributeRanges,
            fragmentCount: state.fragmentCount
        )
    }

    /// Splits the document at line starts between blocks into stretches of a
    /// few thousand characters.
    ///
    /// An attributed string keeps its runs in one array, so splitting a run
    /// shifts every run after it.  Attributes go on in several passes, and over
    /// a whole document at once that shifting grew with the square of its
    /// length: a 1 MB file spent a second on it.
    private static func sections(of document: ParsedDocument, length: Int) -> [NSRange] {
        var sections: [NSRange] = []
        var start = 0
        var previousEnd = 0
        func consider(_ block: MDBlock) {
            let location = block.range.location
            defer { previousEnd = max(previousEnd, block.range.upperBound) }
            guard location - start >= sectionLength, location < length else { return }
            let lineStart = document.lineStarts[document.line(at: location) - 1]
            guard lineStart > start, lineStart >= previousEnd else { return }
            sections.append(NSRange(location: start, length: lineStart - start))
            start = lineStart
        }
        for block in document.root.children {
            if case .list = block.content {
                block.children.forEach(consider)
            } else {
                consider(block)
            }
        }
        sections.append(NSRange(location: start, length: length - start))
        return sections
    }

    private static let sectionLength = 8192

    // MARK: - Block separators

    /// Blank lines *between* blocks are separators, not content.
    ///
    /// Markdown puts a blank line between every pair of blocks, and those lines
    /// belong to no block — so left alone they keep the document's body metrics
    /// and each costs a full line box.  On a 35KB document that is around a
    /// thousand empty lines, roughly two thirds of the laid-out height.  The
    /// visible result is a page spaced out like a collection of essays, and a
    /// scroll range mostly pointing at nothing: scroll into it, or restore a
    /// reading position that lands in it (§8.2), and the viewport can contain
    /// no text at all while the breadcrumb still names a sensible heading.
    ///
    /// Inter-block air is `paragraphSpacing`'s job (see `BlockStyleFactory`),
    /// so these collapse to a hairline.  Not to zero: TextKit reads a zero
    /// `minimumLineHeight` as "use the font's natural height", and a caret has
    /// to have somewhere to sit on an empty line in Live mode.
    ///
    /// Source mode is exempt — the whole point of that mode is seeing the
    /// markdown exactly as it is written (§3.2).
    private func collapseSeparators(state: inout DecorateState) {
        guard policy.hidesBlockMarkers else { return }
        let separator = styles.paragraph(separatorParagraphStyle())
        let document = state.document
        let text = document.text as NSString
        let length = text.length

        // Work line by line rather than by the gaps between block ranges.  A
        // gap spans the newline that *terminates* the preceding block as well
        // as the blank line itself, and collapsing that terminator would
        // squash the block's own last line.  Whole blank lines are unambiguous.
        for index in Self.lineIndices(intersecting: state.target, lineStarts: document.lineStarts) {
            let lineStart = document.lineStarts[index]
            let nextStart = index + 1 < document.lineStarts.count ? document.lineStarts[index + 1] : length
            guard nextStart > lineStart else { continue }

            // Content of the line, terminator excluded.
            var contentEnd = nextStart
            while contentEnd > lineStart {
                let ch = text.character(at: contentEnd - 1)
                guard ch == 0x0A || ch == 0x0D else { break }
                contentEnd -= 1
            }
            guard contentEnd > lineStart ? false : true else { continue }

            // Blank lines inside a fence, a math block, front matter or a table
            // are content: they hold the shape of the thing they are inside.
            if let block = document.root.block(at: lineStart) {
                switch block.content {
                case .codeBlock, .mermaid, .mathBlock, .frontMatter, .table, .htmlBlock:
                    continue
                default:
                    break
                }
            }

            let lineRange = NSRange(location: lineStart, length: nextStart - lineStart)
            guard let clipped = clip(lineRange, to: state.target), clipped.length > 0 else { continue }
            state.add(separator, to: clipped)
        }
    }

    /// Returns the line indices whose full source ranges intersect `target`.
    /// `lineStarts` is sorted, so two binary searches avoid scanning unrelated
    /// lines on a local edit.
    private static func lineIndices(intersecting target: NSRange, lineStarts: [Int]) -> Range<Int> {
        guard target.length > 0, !lineStarts.isEmpty else { return 0..<0 }

        var lower = 0
        var upper = lineStarts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineStarts[middle] <= target.location {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let first = max(0, lower - 1)

        lower = 0
        upper = lineStarts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if lineStarts[middle] < target.upperBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return first..<max(first, lower)
    }

    /// Child blocks are sorted and non-overlapping, so only the contiguous
    /// slice that intersects `target` needs to enter the recursive walk.
    private static func intersectingChildIndices(_ children: [MDBlock], target: NSRange) -> Range<Int> {
        guard target.length > 0, !children.isEmpty else { return 0..<0 }

        var lower = 0
        var upper = children.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if children[middle].range.upperBound <= target.location {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let first = lower

        upper = children.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if children[middle].range.location < target.upperBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return first..<max(first, lower)
    }

    private var cachedSeparatorStyle: NSParagraphStyle?

    private func separatorParagraphStyle() -> NSParagraphStyle {
        if let cachedSeparatorStyle { return cachedSeparatorStyle }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 1
        style.maximumLineHeight = 1
        style.lineSpacing = 0
        style.paragraphSpacing = 0
        style.paragraphSpacingBefore = 0
        let frozen = style.copy() as? NSParagraphStyle ?? NSParagraphStyle.default
        cachedSeparatorStyle = frozen
        return frozen
    }

    private struct DecorateState {
        let document: ParsedDocument
        /// The whole source.  Like every range here, in source offsets.
        let text: NSString
        var target = NSRange(location: 0, length: 0)
        /// Where `target`'s attributes are assembled before they reach storage.
        var canvas = AttributeCanvas(length: 0, base: AttributeSet([:]))
        var attributeRanges = 0
        var fragmentCount = 0

        init(document: ParsedDocument, text: NSString) {
            self.document = document
            self.text = text
        }

        /// `range` must lie inside `target`.
        mutating func add(_ attributes: AttributeSet, to range: NSRange) {
            canvas.add(attributes, to: NSRange(location: range.location - target.location, length: range.length))
            attributeRanges += 1
        }

        func paragraphStyle(at offset: Int) -> NSParagraphStyle? {
            guard target.contains(offset: offset) else { return nil }
            return canvas.attributes(at: offset - target.location)[.paragraphStyle] as? NSParagraphStyle
        }
    }

    /// Base attributes for text that belongs to no block.
    private func documentBaseAttributes() -> [NSAttributedString.Key: Any] {
        let zero = NSRange(location: 0, length: 0)
        return styles.baseAttributes(
            for: MDBlock(content: .paragraph, range: zero, contentRange: zero), context: .root)
    }

    /// Smallest range covering every leaf block that intersects `range`.  A
    /// paragraph's style is a property of the paragraph, not of the characters
    /// that changed, so a one-character edit still redecorates its whole block
    /// — and only its block.
    private func blockBounds(of range: NSRange, in document: ParsedDocument) -> NSRange {
        var bounds = range
        func include(_ block: MDBlock, inListItem: Bool = false) {
            let ownsListPrefix: Bool
            if case .listItem = block.content { ownsListPrefix = true }
            else { ownsListPrefix = inListItem }
            if block.children.isEmpty {
                bounds = bounds.union(block.range)
                if ownsListPrefix {
                    // A local edit clears metadata from the whole physical
                    // paragraph. Reinstall its list carrier even when the
                    // dirty leaf begins after the source marker.
                    let lineStart = document.lineStarts[document.line(at: block.range.location) - 1]
                    bounds = bounds.union(NSRange(location: lineStart, length: block.range.upperBound - lineStart))
                }
            } else {
                for index in Self.intersectingChildIndices(block.children, target: range) {
                    include(block.children[index], inListItem: ownsListPrefix)
                }
            }
        }
        for index in Self.intersectingChildIndices(document.root.children, target: range) {
            include(document.root.children[index])
        }
        return bounds
    }

    private func clip(_ range: NSRange, to bounds: NSRange) -> NSRange? {
        let lo = max(range.location, bounds.location)
        let hi = min(range.upperBound, bounds.upperBound)
        return hi > lo ? NSRange(location: lo, length: hi - lo) : nil
    }

    // MARK: - Walk

    private func walk(_ block: MDBlock, context: BlockContext, state: inout DecorateState) {
        guard block.range.location < state.target.upperBound,
              state.target.location < block.range.upperBound else { return }

        // Attribute mutation creates Foundation temporaries. A wholesale pass
        // over a large file must not keep all of them until the next event-loop
        // drain. Storage and cached programs retain the attributes they need.
        autoreleasepool {
            decorateBlock(block, context: context, state: &state)
        }
    }

    private func decorateBlock(_ block: MDBlock, context: BlockContext, state: inout DecorateState) {
        var childContext = context
        switch block.content {
        case .document:
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: context, state: &state)
            }
            return

        case .list:
            childContext.listDepth += 1
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: childContext, state: &state)
            }
            applyTrailingListSpacing(block, state: &state)
            return

        case .blockQuote:
            emitFragment(.callout, block: block, detail: "", state: &state)
            childContext.quoteDepth += 1
            childContext.calloutKind = nil
            applyBase(block, context: context, state: &state)
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: childContext, state: &state)
            }
            return

        case .callout(let kind, let title):
            emitFragment(.callout, block: block,
                         detail: kind.rawValue + "|" + (title ?? ""), state: &state)
            childContext.quoteDepth += 1
            childContext.calloutKind = kind
            applyBase(block, context: context, state: &state)
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: childContext, state: &state)
            }
            if let title, !title.isEmpty {
                let source = state.document.substring(block.range) as NSString
                let bracket = source.range(of: "]")
                let searchStart = bracket.location != NSNotFound ? bracket.location + 1 : 0
                let searchRange = NSRange(location: searchStart, length: source.length - searchStart)
                let found = source.range(of: title, options: [], range: searchRange)
                if found.location != NSNotFound {
                    apply([
                        .font: NSFont.systemFont(ofSize: styleSheet.bodyFont().pointSize, weight: .semibold),
                        .foregroundColor: styleSheet.calloutColor(kind),
                    ], to: NSRange(location: block.range.location + found.location, length: found.length), state: &state)
                }
            }
            return

        case .listItem(let ordinal, let checkbox):
            childContext.ordinal = ordinal
            // A task's own text is a child paragraph block; it needs the task
            // marker column (not the bullet column) so the checkbox the list
            // ornament draws has room (§11.3).
            childContext.task = checkbox != nil
            applyBase(block, context: childContext, state: &state)
            applyBlockMarker(block, context: childContext, state: &state)
            let ornament: String
            if let checkbox { ornament = checkbox.isChecked ? "task:checked" : "task:unchecked" }
            else if let ordinal { ornament = "ordered:\(ordinal)" }
            else { ornament = "unordered:\(max(1, context.listDepth))" }
            emitFragment(.listOrnament, block: block, detail: ornament, state: &state)
            if let checkbox {
                apply([.drCheckbox: checkbox.isChecked], to: checkbox.markRange, state: &state)
            }
            applyInlinesIfLeaf(block, context: context, state: &state)
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: childContext, state: &state)
            }
            if checkbox?.isChecked == true {
                let completed: [NSAttributedString.Key: Any] = [
                    .foregroundColor: styleSheet.text.withAlphaComponent(0.55),
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: styleSheet.text.withAlphaComponent(0.40),
                ]
                // A completed task strikes out *its own* text and stops.
                // `contentRange` spans the item's whole subtree, so styling it
                // wholesale also crossed out every nested item — including ones
                // still open, which states the opposite of their real state.
                // Sub-items own their completion, so they are left to style
                // themselves; the item's other blocks (a second paragraph, a
                // code sample it owns) are struck with it.
                if block.children.isEmpty {
                    apply(completed, to: block.contentRange, state: &state)
                } else {
                    for child in block.children where !child.content.isList {
                        apply(completed, to: child.range, state: &state)
                    }
                }
            }
            return

        case .codeBlock(let language, _, let contentRange):
            if rendersPlantUML, policy.rendersFragments, PlantUMLFence.accepts(language) {
                applyBase(block, context: context, state: &state)
                emitFragment(.plantUML, block: block, detail: state.document.substring(contentRange), state: &state)
                return
            }
            decorateCodeBlock(block, language: language, contentRange: contentRange, context: context, state: &state)
            return

        case .mermaid(let sourceRange):
            applyBase(block, context: context, state: &state)
            emitFragment(.mermaid, block: block, detail: state.document.substring(sourceRange), state: &state)
            return

        case .mathBlock(let latexRange):
            applyBase(block, context: context, state: &state)
            emitFragment(.blockMath, block: block, detail: state.document.substring(latexRange), state: &state)
            return

        case .table(let data):
            applyBase(block, context: context, state: &state)
            let payload = emitFragment(.table, block: block, detail: "", state: &state)
            payload?.tableData = data
            for row in data.rows {
                for cell in row.cells {
                    applyInlines(cell.inlines, context: context, blockFont: styles.font(for: block.content),
                                 bold: false, italic: false, state: &state)
                }
            }
            return

        case .thematicBreak:
            applyBase(block, context: context, state: &state)
            emitFragment(.thematicBreak, block: block, detail: "", state: &state)
            return

        case .frontMatter(let matter):
            applyBase(block, context: context, state: &state)
            emitFragment(.frontMatter, block: block, detail: matter.fields.first?.key ?? "", state: &state)
            for field in matter.fields {
                apply([.foregroundColor: styleSheet.accent], to: field.keyRange, state: &state)
                apply([.foregroundColor: styleSheet.text], to: field.valueRange, state: &state)
            }
            return

        case .heading, .paragraph, .htmlBlock, .footnoteDefinition:
            if let html = block.safeHTML, html.isSafe {
                applyBase(block, context: context, state: &state)
                applySafeHTML(html, block: block, state: &state)
            } else if let program = cachedProgram(for: block, context: context) {
                applyProgram(program, at: block.range.location, state: &state)
                let style = styles.paragraphStyle(for: block, context: context)
                applyFirstHeadingSpacing(block, style: style, state: &state)
                applyHardWrapContinuationSpacing(block, style: style, state: &state)
            } else {
                applyBase(block, context: context, state: &state)
                applyBlockMarker(block, context: context, state: &state)
                applyInlinesIfLeaf(block, context: context, state: &state)
            }
            emitBlockImageLines(block, state: &state)
            for childIndex in Self.intersectingChildIndices(block.children, target: state.target) {
                walk(block.children[childIndex], context: context, state: &state)
            }
            return
        }
    }

    // MARK: - Attribute application

    private func applyTrailingListSpacing(_ list: MDBlock, state: inout DecorateState) {
        guard !discardsTypography else { return }
        guard let last = list.children.last, last.range.length > 0 else { return }
        let source = state.text
        let offset = min(source.length - 1, max(last.range.location, last.range.upperBound - 1))
        guard offset >= 0 else { return }
        let paragraph = source.paragraphRange(for: NSRange(location: offset, length: 0))
        guard paragraph.location < state.target.upperBound,
              state.target.location < paragraph.upperBound,
              let existing = state.paragraphStyle(at: offset),
              let spaced = existing.mutableCopy() as? NSMutableParagraphStyle
        else { return }
        spaced.paragraphSpacing = RenderMetrics.snap(
            styleSheet.lineHeight * 0.45,
            grid: max(1, styleSheet.baselineGrid)
        )
        apply([.paragraphStyle: spaced.copy() as Any], to: paragraph, state: &state)
    }

    private func apply(
        _ attributes: [NSAttributedString.Key: Any],
        to range: NSRange,
        state: inout DecorateState
    ) {
        apply(AttributeSet(attributes), to: range, state: &state)
    }

    private func apply(_ attributes: AttributeSet, to range: NSRange, state: inout DecorateState) {
        guard let clipped = clip(range, to: state.target), clipped.length > 0 else { return }
        // The one place the Source shortcut is enforced, so a call site that
        // forgets it still cannot write typography that the source
        // presentation is about to overwrite.  An operation that carried
        // nothing but a font or a paragraph style disappears entirely rather
        // than splitting an attribute run for nothing.
        let surviving = discardsTypography ? attributes.withoutTypography : attributes
        guard !surviving.values.isEmpty else { return }
        state.add(surviving, to: clipped)
    }

    private func applyBase(_ block: MDBlock, context: BlockContext, state: inout DecorateState) {
        let base = styles.base(for: block, context: context)
        var paragraphStyle = base.paragraph
        if !discardsTypography,
           styleSheet.theme.typography.opticalMargins,
           context.listDepth == 0,
           case .paragraph = block.content,
           let first = state.document.substring(block.contentRange).first,
           "\"'“‘".contains(first),
           let paragraph = paragraphStyle.mutableCopy() as? NSMutableParagraphStyle {
            paragraph.firstLineHeadIndent -= styles.font(for: block.content).pointSize * 0.34
            paragraphStyle = paragraph.copy() as? NSParagraphStyle ?? paragraphStyle
        }

        // A paragraph style must reach only paragraphs that *begin* inside this
        // block's own content.  Applying it over `block.range` would cross into
        // nested children's paragraphs, and NSTextStorage's paragraph fixup
        // then flattens a child item's deeper indent back to the parent's —
        // the nested-task indentation bug.  The split also keeps the base
        // font/colour over the whole block, which the fixup does not touch.
        apply(base.text, to: block.range, state: &state)
        applyOwnParagraphStyle(paragraphStyle, over: block, state: &state)
        applyFirstHeadingSpacing(block, style: paragraphStyle, state: &state)
        applyHardWrapContinuationSpacing(block, style: paragraphStyle, state: &state)
    }

    /// Applies `style` paragraph by paragraph across the block, skipping any
    /// paragraph that *begins* inside a child block.  Applying the style over
    /// `block.range` wholesale would cross into nested children's paragraphs,
    /// and NSTextStorage's paragraph fixup then flattens a child item's deeper
    /// indent back to the parent's — the nested-task indentation bug.  Leaf
    /// blocks (a fenced code block, say) have no children, so every paragraph
    /// — fences included — keeps the block's own style.
    private func applyOwnParagraphStyle(
        _ style: NSParagraphStyle,
        over block: MDBlock,
        state: inout DecorateState
    ) {
        guard !discardsTypography else { return }
        let text = state.text
        let children = block.children
        let attributes = styles.paragraph(style)
        var cursor = block.range.location
        let end = block.range.upperBound
        while cursor < end && cursor < text.length {
            let paragraph = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            guard paragraph.length > 0 else { break }
            let ownedByChild = children.contains { child in
                child.range.length > 0 && child.range.contains(offset: paragraph.location)
            }
            if !ownedByChild, let clipped = clip(paragraph, to: state.target), clipped.length > 0 {
                apply(attributes, to: paragraph, state: &state)
            }
            guard paragraph.upperBound > cursor else { break }
            cursor = paragraph.upperBound
        }
    }

    private func applyFirstHeadingSpacing(
        _ block: MDBlock,
        style original: NSParagraphStyle,
        state: inout DecorateState
    ) {
        guard !discardsTypography else { return }
        guard case .heading = block.content else { return }
        let isFirst = state.document.headings.first?.range.location == block.range.location
        // Space before a heading exists to separate it from the prose it follows.
        // A heading that follows another heading has no prose to be separated
        // from, and the full gap there reads as a missing section rather than as
        // hierarchy — an H2 immediately followed by its H3 looked exactly as far
        // apart as an H2 and the paragraph above it.
        let follows = followsAnotherHeading(block, in: state)
        guard isFirst || follows,
              let paragraph = original.mutableCopy() as? NSMutableParagraphStyle else { return }
        paragraph.paragraphSpacingBefore = isFirst
            ? 0
            : (original.paragraphSpacingBefore * 0.4).rounded()
        apply([.paragraphStyle: paragraph.copy() as? NSParagraphStyle ?? original],
              to: block.range, state: &state)
    }

    /// True when the nearest block above this heading is itself a heading.
    private func followsAnotherHeading(_ block: MDBlock, in state: DecorateState) -> Bool {
        let headings = state.document.headings
        guard let index = headings.firstIndex(where: { $0.range.location == block.range.location }),
              index > 0 else { return false }
        let previous = headings[index - 1]
        // Nothing but whitespace between the two means they are adjacent even
        // though the parser reports them as separate blocks.
        let between = NSRange(
            location: previous.range.upperBound,
            length: max(0, block.range.location - previous.range.upperBound)
        )
        guard between.length > 0, between.upperBound <= state.document.length else { return true }
        return state.document.substring(between).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Air belongs to the *logical* paragraph, not to the source lines it
    /// happens to be typed across: its opening keeps the space before it, its
    /// close keeps the space after it, and the joins in between get neither.
    ///
    /// This used to end by zeroing both on the whole block, which deleted the
    /// space *after* every hard-wrapped paragraph in the document.  Since blank
    /// source lines collapse to a hairline (`collapseSeparators`) on the
    /// understanding that `paragraphSpacing` supplies the air, two consecutive
    /// hard-wrapped paragraphs then met with one point between them and read as
    /// a single block of text.
    private func applyHardWrapContinuationSpacing(
        _ block: MDBlock,
        style original: NSParagraphStyle,
        state: inout DecorateState
    ) {
        guard !discardsTypography else { return }
        guard case .paragraph = block.content,
              state.document.substring(block.contentRange).contains("\n")
        else { return }
        let lines = physicalParagraphs(of: block, in: state)
        guard lines.count > 1 else { return }
        for (index, line) in lines.enumerated() {
            let style = styles.wrappedRow(of: original, opens: index == 0, closes: index == lines.count - 1)
            apply(styles.paragraph(style), to: line, state: &state)
        }
    }

    /// Hangs every code row's wraps off that row's own indentation.
    ///
    /// The column never scrolls horizontally, so a long statement has to wrap
    /// somewhere; where it resumes is what decides whether the result still
    /// reads as code.  One `headIndent` for the whole block resumed a wrapped
    /// row at the block's left edge — to the *left* of the statement it belongs
    /// to, so a continuation impersonated a new line of source.
    private func applyCodeRowIndents(
        _ block: MDBlock, context: BlockContext, state: inout DecorateState
    ) {
        guard !discardsTypography else { return }
        let base = styles.paragraphStyle(for: block, context: context)
        let text = state.text
        for line in physicalParagraphs(of: block, in: state) {
            let columns = BlockStyleFactory.indentColumns(of: text.substring(with: line) as NSString)
            guard columns > 0 else { continue }
            apply(styles.paragraph(styles.codeRowStyle(base: base, indentColumns: columns)),
                  to: line, state: &state)
        }
    }

    /// The physical paragraphs a block is typed across, terminators included —
    /// the last one's terminator is the paragraph's own, and it is what carries
    /// the trailing air.
    private func physicalParagraphs(of block: MDBlock, in state: DecorateState) -> [NSRange] {
        let text = state.text
        guard block.range.length > 0, block.range.upperBound <= text.length else { return [] }
        var lines: [NSRange] = []
        var cursor = block.range.location
        while cursor < block.range.upperBound {
            let line = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            guard line.length > 0 else { break }
            lines.append(line)
            cursor = max(line.upperBound, cursor + 1)
        }
        return lines
    }

    /// Block markers are attributed but never revealed inline (§6.1a); the
    /// gutter rail draws their text and `drGutterMarker` is what it reads.
    private func applyBlockMarker(_ block: MDBlock, context: BlockContext, state: inout DecorateState) {
        guard let marker = block.markerRange, marker.length > 0 else { return }
        let gutter = Self.gutterText(for: block, context: context)
        apply(styles.marker(dimmed: !policy.highlightsMarkers, gutter: gutter), to: marker, state: &state)
        if let trailing = block.trailingMarkerRange, trailing.length > 0 {
            apply(styles.marker(dimmed: !policy.highlightsMarkers), to: trailing, state: &state)
        }
    }

    private func applyInlinesIfLeaf(_ block: MDBlock, context: BlockContext, state: inout DecorateState) {
        guard !block.inlines.isEmpty else { return }
        applyInlines(block.inlines, context: context, blockFont: styles.font(for: block.content),
                     bold: false, italic: false, state: &state)
    }

    private func applyInlines(
        _ spans: [InlineSpan],
        context: BlockContext,
        blockFont: NSFont,
        bold: Bool,
        italic: Bool,
        state: inout DecorateState
    ) {
        for span in spans {
            guard span.range.location < state.target.upperBound, state.target.location < span.range.upperBound else { continue }
            var bold = bold
            var italic = italic

            switch span.kind {
            case .strong:
                // The trait still has to propagate into the children even when
                // the face itself is about to be overwritten: a `**bold _and_
                // italic**` span resolves its emphasis from both flags.
                bold = true
                if !discardsTypography {
                    apply(styles.font(emphasized(blockFont, bold: true, italic: italic)), to: span.contentRange, state: &state)
                }
            case .emphasis:
                italic = true
                if !discardsTypography {
                    apply(styles.font(emphasized(blockFont, bold: bold, italic: true)), to: span.contentRange, state: &state)
                }
            case .strikethrough:
                apply([
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: styleSheet.textFaint,
                    .foregroundColor: styleSheet.textFaint,
                ], to: span.contentRange, state: &state)
            case .inlineCode:
                apply(styles.inlineCode(beside: blockFont), to: span.contentRange, state: &state)
            case .link(let destination, _):
                applyLink(destination, span: span, state: &state)
            case .autolink(let destination):
                applyLink(destination, span: span, state: &state)
            case .wikilink(let target, _):
                applyLink(target, span: span, state: &state)
            case .image(let source, _):
                apply([
                    .drLink: source,
                    .foregroundColor: styleSheet.textSecondary,
                ], to: span.contentRange, state: &state)
            case .inlineMath(let latexRange):
                let payload = FragmentPayload(
                    kind: .inlineMath, sourceRange: span.range,
                    blockIdentity: BlockIdentity(kind: 9, ordinal: span.range.location),
                    detail: state.document.substring(latexRange))
                apply([.drFragment: payload], to: span.range, state: &state)
                state.fragmentCount += 1
            case .pathToken(let token):
                // §8.4: the engine marks it; only the app knows whether the
                // file is there, so `drPathExists` starts optimistic and the
                // view refines it through the delegate.
                var attributes: [NSAttributedString.Key: Any] = [
                    .drPathToken: token,
                    .drPathExists: true,
                    .drInlineCode: true,
                    .foregroundColor: styleSheet.textSecondary,
                ]
                if !discardsTypography {
                    attributes[.font] = styleSheet.monoFont(size: blockFont.pointSize * 0.94)
                }
                apply(attributes, to: span.range, state: &state)
            case .footnoteReference(let identifier):
                // The raised baseline survives into Source — only the smaller
                // face is overwritten — so the offset is still measured from
                // the block's own font here.
                var attributes: [NSAttributedString.Key: Any] = [
                    .drReference: identifier,
                    .foregroundColor: styleSheet.accent,
                    .baselineOffset: blockFont.xHeight * 0.42,
                ]
                if !discardsTypography {
                    attributes[.font] = blockFont.withSize(blockFont.pointSize * 0.62)
                }
                apply(attributes, to: span.range, state: &state)
            case .inlineHTML:
                apply([.foregroundColor: styleSheet.textFaint], to: span.range, state: &state)
            case .text, .softBreak, .lineBreak:
                break
            }

            for marker in span.markerRanges where marker.length > 0 {
                apply(styles.marker(dimmed: !policy.highlightsMarkers), to: marker, state: &state)
            }
            if !span.children.isEmpty {
                applyInlines(span.children, context: context, blockFont: blockFont,
                             bold: bold, italic: italic, state: &state)
            }
        }
    }

    private func applyLink(_ destination: String, span: InlineSpan, state: inout DecorateState) {
        // A link has to be findable without colour: WCAG 1.4.1, and readers who
        // cannot separate the link hue from body text otherwise have no way to
        // see one at all.  The rest at low contrast, so the page stays calm;
        // hover still strengthens it (§7.1).
        apply([
            .drLink: destination,
            .link: destination,
            .foregroundColor: styleSheet.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: styleSheet.link.withAlphaComponent(
                styleSheet.increaseContrast ? 0.75 : 0.35
            ),
        ], to: span.contentRange.length > 0 ? span.contentRange : span.range, state: &state)
    }

    /// Applies a conservative native presentation to README-style HTML while
    /// leaving every source character in storage. MarkerPolicy controls when
    /// the original tags are shown for editing.
    private func applySafeHTML(
        _ html: SafeHTMLDocument,
        block: MDBlock,
        state: inout DecorateState
    ) {
        let bodyFont = styleSheet.bodyFont()
        for annotation in html.annotations {
            for tagRange in annotation.tagRanges {
                apply(styles.marker(dimmed: true), to: tagRange, state: &state)
            }
            switch annotation.kind {
            case .paragraph(let alignment):
                guard !discardsTypography,
                      let alignment, annotation.contentRange.length > 0 else { continue }
                let current = state.paragraphStyle(at: annotation.contentRange.location)
                let paragraph = current?.mutableCopy() as? NSMutableParagraphStyle
                    ?? NSMutableParagraphStyle()
                switch alignment {
                case .left: paragraph.alignment = .left
                case .center: paragraph.alignment = .center
                case .right: paragraph.alignment = .right
                case .justify: paragraph.alignment = .justified
                }
                let physicalParagraph = state.text.paragraphRange(for: annotation.range)
                apply([.paragraphStyle: paragraph.copy() as Any], to: physicalParagraph, state: &state)

            case .heading(let level):
                apply([
                    .font: styleSheet.headingFont(level: level),
                    .foregroundColor: styleSheet.headingColor(level: level),
                    .drHeading: level,
                ], to: annotation.contentRange, state: &state)

            case .strong:
                apply([.font: emphasized(bodyFont, bold: true, italic: false)],
                      to: annotation.contentRange, state: &state)

            case .emphasis:
                apply([.font: emphasized(bodyFont, bold: false, italic: true)],
                      to: annotation.contentRange, state: &state)

            case .link(let destination, _):
                apply([
                    .drLink: destination,
                    .link: destination,
                    .foregroundColor: styleSheet.link,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                ], to: annotation.contentRange, state: &state)

            case .image(let source, let alt):
                applyHTMLImage(source: source, alt: alt, annotation: annotation, block: block, state: &state)

            case .remoteImage(let source, let alt):
                if loadsRemoteImages {
                    applyHTMLImage(source: source, alt: alt, annotation: annotation, block: block, state: &state)
                } else {
                    apply([.foregroundColor: styleSheet.textFaint],
                          to: annotation.range, state: &state)
                }

            case .summary:
                // Keep the summary visually distinct even though the source
                // tags are hidden in Read/Live. The disclosure glyph is a
                // source-preserving display-map substitution; this treatment
                // gives VoiceOver/text selection and a narrow window a stable
                // semantic anchor without inserting a character into source.
                apply([
                    .font: emphasized(bodyFont, bold: true, italic: false),
                    .backgroundColor: styleSheet.surface.withAlphaComponent(0.34),
                ], to: annotation.contentRange, state: &state)

            case .tableCell(let header, let alignment):
                if header {
                    apply([.font: emphasized(bodyFont, bold: true, italic: false)],
                          to: annotation.contentRange, state: &state)
                }
                if !discardsTypography, let alignment, annotation.contentRange.length > 0 {
                    let current = state.paragraphStyle(at: annotation.contentRange.location)
                    let paragraph = current?.mutableCopy() as? NSMutableParagraphStyle
                        ?? NSMutableParagraphStyle()
                    switch alignment {
                    case .left: paragraph.alignment = .left
                    case .center: paragraph.alignment = .center
                    case .right: paragraph.alignment = .right
                    case .justify: paragraph.alignment = .justified
                    }
                    apply([.paragraphStyle: paragraph], to: annotation.contentRange, state: &state)
                }
                // HTML tables commonly omit whitespace between cells. A small
                // trailing kern is a visual column gutter that does not alter
                // the source string or its source/display coordinate mapping.
                if annotation.contentRange.length > 0 {
                    let trailing = NSRange(
                        location: annotation.contentRange.upperBound - 1,
                        length: 1
                    )
                    apply([
                        .kern: RenderMetrics.tableColumnGap * 0.5,
                        .backgroundColor: styleSheet.surface.withAlphaComponent(header ? 0.26 : 0.12),
                    ], to: trailing, state: &state)
                    apply([
                        .backgroundColor: styleSheet.surface.withAlphaComponent(header ? 0.26 : 0.12),
                    ], to: annotation.contentRange, state: &state)
                }

            case .inert:
                apply([.foregroundColor: styleSheet.textFaint],
                      to: annotation.range, state: &state)

            case .lineBreak, .details, .detailsClosing, .table, .tableRow:
                break
            }
        }
    }

    private func applyHTMLImage(
        source: String, alt: String, annotation: SafeHTMLAnnotation, block: MDBlock, state: inout DecorateState
    ) {
        let payload = FragmentPayload(
            kind: .image,
            sourceRange: annotation.range,
            blockIdentity: block.identity,
            detail: source
        )
        apply([
            .drFragment: payload,
            .drLink: source,
            .drReference: alt,
        ], to: annotation.range, state: &state)
        state.fragmentCount += 1
    }

    /// Bold and italic inside a heading must stay at the heading's size, so
    /// traits are derived from the block's own font unless the block is at body
    /// size — where the theme's `emphasisFont` gets to make the call (§11.1).
    private func emphasized(_ base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return base }
        if abs(base.pointSize - styleSheet.bodyFont().pointSize) < 0.5 {
            return styleSheet.emphasisFont(bold: bold, italic: italic)
        }
        return StyleSheet.applying(bold: bold, italic: italic, to: base)
    }

    // MARK: - Code blocks (§11.3)

    private func decorateCodeBlock(
        _ block: MDBlock,
        language: String?,
        contentRange: NSRange,
        context: BlockContext,
        state: inout DecorateState
    ) {
        applyBase(block, context: context, state: &state)

        let lineCount = Self.lineCount(of: contentRange, in: state.document)
        let collapses = policy.collapsesLongCodeBlocks && lineCount > collapseLineCount
        let payload = emitFragment(collapses ? .collapsedCodeBlock : .codeBlock,
                                   block: block, detail: language ?? "", state: &state)
        payload?.isCollapsed = collapses
        payload?.codeContentRange = contentRange

        // Fences stay in the text (see `MarkerPolicy.blockMarkersAreHidden`);
        // the fragment absorbs them as the band's chrome, so they are styled
        // as markers rather than as code.
        if let marker = block.markerRange {
            apply(styles.marker(dimmed: true), to: marker, state: &state)
        }
        if let trailing = block.trailingMarkerRange {
            apply(styles.marker(dimmed: true), to: trailing, state: &state)
        }
        applyCodeRowIndents(block, context: context, state: &state)
        guard contentRange.length > 0, contentRange.upperBound <= state.text.length else { return }

        let code = state.document.substring(contentRange)
        let runs = syntaxCache.runs(for: code, language: language, highlighter: highlighter)
        let isDiff = (language?.lowercased() == "diff")
        if isDiff {
            let ns = code as NSString
            var cursor = 0
            while cursor < ns.length {
                let line = ns.lineRange(for: NSRange(location: cursor, length: 0))
                if line.length > 0 {
                    let first = ns.character(at: line.location)
                    if first == 0x2B || first == 0x2D {
                        let token: SyntaxToken = first == 0x2B ? .diffAdded : .diffRemoved
                        apply([.backgroundColor: styleSheet.codeColor(token).withAlphaComponent(0.12)],
                              to: NSRange(location: contentRange.location + line.location, length: line.length),
                              state: &state)
                    }
                }
                cursor = max(cursor + 1, line.upperBound)
            }
        }
        for run in runs {
            let absolute = NSRange(location: contentRange.location + run.range.location, length: run.range.length)
            // §11.3: ```diff fences get real diff colouring, which means a
            // tinted line, not just a coloured `+`.
            apply(styles.code(run.token), to: absolute, state: &state)
        }
    }

    private static func lineCount(of range: NSRange, in document: ParsedDocument) -> Int {
        guard range.length > 0 else { return 0 }
        return document.line(at: range.upperBound - 1) - document.line(at: range.location) + 1
    }

    // MARK: - Fragments

    @discardableResult
    private func emitFragment(
        _ kind: FragmentKind,
        block: MDBlock,
        detail: String,
        state: inout DecorateState
    ) -> FragmentPayload? {
        guard block.range.length > 0 else { return nil }
        // Source keeps code payloads for Copy Code, but list ornaments have
        // no source-mode reader. Their unique ranges otherwise split every
        // task's attribute dictionaries during a wholesale Source pass.
        if kind == .listOrnament && !policy.rendersFragments { return nil }
        let payload = FragmentPayload(kind: kind, sourceRange: block.range,
                                      blockIdentity: block.identity, detail: detail)
        if kind == .plantUML { payload.parsedBlockHash = block.subtreeHash }
        if kind == .listOrnament {
            // The provider reads paragraph prefixes. Extending this unique
            // payload across every label prevents Foundation from sharing
            // otherwise identical attribute dictionaries across a long list.
            // Continuation prefixes retain the enclosing item's payload.
            for paragraph in physicalParagraphs(of: block, in: state) {
                let start = max(paragraph.location, block.range.location)
                apply([.drFragment: payload], to: NSRange(location: start, length: 1), state: &state)
            }
        } else {
            apply([.drFragment: payload], to: block.range, state: &state)
        }
        state.fragmentCount += 1
        return payload
    }

    private func emitBlockImageLines(_ block: MDBlock, state: inout DecorateState) {
        for image in BlockImageLines.images(in: block, text: state.document.text as NSString) {
            let payload = FragmentPayload(kind: .image, sourceRange: image.range,
                                          blockIdentity: block.identity, detail: image.source)
            payload.imageSyntaxRange = image.syntaxRange
            apply([.drFragment: payload, .drLink: image.source, .drReference: image.alt], to: image.range, state: &state)
            state.fragmentCount += 1
        }
    }

    // MARK: - Program cache

    private func cachedProgram(for block: MDBlock, context: BlockContext) -> AttributeProgram? {
        guard block.safeHTML == nil else { return nil }
        guard block.subtreeHash != 0, block.children.isEmpty, block.content.isLeafText else { return nil }
        // Inline math carries its LaTeX as a payload read out of the document,
        // which the range-shifted recorder cannot resolve.  Rare enough that
        // skipping the cache for those paragraphs costs nothing measurable.
        guard !Self.containsInlineMath(block.inlines) else { return nil }
        let key = ProgramKey(hash: block.subtreeHash, kind: BlockStyleFactory.kindCode(block.content),
                             listDepth: context.listDepth, quoteDepth: context.quoteDepth,
                             length: block.range.length, task: context.task,
                             plainTypography: discardsTypography)
        if let hit = programCache[key] { return hit }
        guard programSeen.contains(key) else {
            programSeen.insert(key)
            return nil
        }
        let program = recordProgram(for: block, context: context)
        programCache[key] = program
        return program
    }

    /// Runs the same code paths as the live decorator against a scratch state,
    /// capturing the operations instead of applying them.  One implementation,
    /// so a cached block and a freshly decorated one cannot diverge.
    private func recordProgram(for block: MDBlock, context: BlockContext) -> AttributeProgram {
        let shifted = MDBlock(
            content: block.content,
            range: NSRange(location: 0, length: block.range.length),
            contentRange: shift(block.contentRange, by: -block.range.location),
            markerRange: block.markerRange.map { shift($0, by: -block.range.location) },
            trailingMarkerRange: block.trailingMarkerRange.map { shift($0, by: -block.range.location) },
            children: [],
            inlines: block.inlines.map { shift($0, by: -block.range.location) },
            depth: block.depth, quoteDepth: block.quoteDepth,
            subtreeHash: block.subtreeHash, identity: block.identity)

        var scratch = DecorateState(document: .empty, text: String(repeating: " ", count: block.range.length) as NSString)
        scratch.target = NSRange(location: 0, length: block.range.length)
        scratch.canvas.reset(length: block.range.length, base: AttributeSet([:], isShared: true))
        applyBase(shifted, context: context, state: &scratch)
        applyBlockMarker(shifted, context: context, state: &scratch)
        applyInlinesIfLeaf(shifted, context: context, state: &scratch)

        let paragraphStyle = scratch.canvas.attributes(at: 0)[.paragraphStyle] as? NSParagraphStyle
        var ops: [AttributeOp] = []
        scratch.canvas.forEachRun { range, set in
            var attributes = set.values
            attributes.removeValue(forKey: .paragraphStyle)
            if !attributes.isEmpty {
                ops.append(AttributeOp(range: range, attributes: AttributeSet(attributes, isShared: true)))
            }
        }
        return AttributeProgram(length: block.range.length, paragraphStyle: paragraphStyle, operations: ops)
    }

    private static func containsInlineMath(_ spans: [InlineSpan]) -> Bool {
        for span in spans {
            if case .inlineMath = span.kind { return true }
            if containsInlineMath(span.children) { return true }
        }
        return false
    }

    private func applyProgram(_ program: AttributeProgram, at origin: Int, state: inout DecorateState) {
        if let style = program.paragraphStyle {
            let text = state.text
            let range = NSRange(location: origin, length: program.length)
            if range.upperBound <= text.length {
                // The live path styles the whole physical paragraph, including
                // a list prefix before the leaf. Apply this once, rather than
                // repeating the same paragraph mutation for each inline run.
                apply(styles.paragraph(style), to: text.paragraphRange(for: range), state: &state)
            }
        }
        for op in program.operations {
            apply(op.attributes, to: shift(op.range, by: origin), state: &state)
        }
    }

    private func shift(_ range: NSRange, by delta: Int) -> NSRange {
        NSRange(location: range.location + delta, length: range.length)
    }

    private func shift(_ span: InlineSpan, by delta: Int) -> InlineSpan {
        InlineSpan(
            kind: shift(span.kind, by: delta),
            range: shift(span.range, by: delta),
            contentRange: shift(span.contentRange, by: delta),
            leadingMarkerRange: span.leadingMarkerRange.map { shift($0, by: delta) },
            trailingMarkerRange: span.trailingMarkerRange.map { shift($0, by: delta) },
            children: span.children.map { shift($0, by: delta) })
    }

    private func shift(_ kind: InlineKind, by delta: Int) -> InlineKind {
        if case .inlineMath(let latexRange) = kind { return .inlineMath(latexRange: shift(latexRange, by: delta)) }
        return kind
    }

    // MARK: - Hidden ranges (§6.1)

    /// Ranges of syntax markers that must be omitted from the display string,
    /// given the current policy and caret.  Ascending, non-overlapping.
    public func hiddenRanges(document: ParsedDocument, caret: Int?, selections: [NSRange]) -> [NSRange] {
        MarkerPolicy.hiddenRanges(document: document, policy: policy, caret: caret, selections: selections)
    }

    // MARK: - Gutter markers (§6.1a)

    /// Gutter marker text per block, keyed by the block's start offset.
    ///
    /// Derived from the block's *kind*, not from the source substring: a
    /// marker that has scrolled out of alignment with its text (`*` where the
    /// document elsewhere uses `-`) still reads as one rail rather than as
    /// noise, and a block whose `markerRange` the parser left `nil` still gets
    /// a rail entry.
    public func gutterMarkers(document: ParsedDocument) -> [(offset: Int, text: String, level: Int)] {
        var out: [(offset: Int, text: String, level: Int)] = []
        collectGutterMarkers(document.root, context: .root, into: &out)
        out.sort { $0.offset < $1.offset }
        return out
    }

    private func collectGutterMarkers(
        _ block: MDBlock,
        context: BlockContext,
        into out: inout [(offset: Int, text: String, level: Int)]
    ) {
        var childContext = context
        switch block.content {
        case .list: childContext.listDepth += 1
        case .blockQuote, .callout: childContext.quoteDepth += 1
        case .listItem(let ordinal, _): childContext.ordinal = ordinal
        default: break
        }
        if let text = Self.gutterText(for: block, context: context) {
            out.append((offset: block.range.location, text: text, level: Self.gutterLevel(for: block, context: context)))
        }
        for child in block.children { collectGutterMarkers(child, context: childContext, into: &out) }
    }

    /// What a block writes into the left rail — and, just as important, what it
    /// does *not*.
    ///
    /// The rail exists so block syntax never sits inline (§6.1a).  It is not a
    /// second rendering of syntax the page already shows: a list item draws a
    /// real bullet, ordinal, or checkbox in its hanging column, so repeating
    /// `-`, `1.`, `- [ ]` in the rail put the same marker on screen twice.  A
    /// heading keeps its `##` because nothing else states the level as a
    /// number, and a quote keeps its `>` because the rule alone is very quiet.
    ///
    /// Whatever is returned has to *fit* `RenderMetrics.gutterWidth`.  The
    /// spelled-out `> [!WARNING]` did not: at the rail's font it measured half
    /// again as wide as the rail and the view clipped it mid-token, so callouts
    /// read `> [!WAR` down the margin.  A callout's kind is already carried by
    /// its icon and its title, so the rail only has to say "quote".
    static func gutterText(for block: MDBlock, context: BlockContext) -> String? {
        switch block.content {
        case .heading(let level):
            return "H\(max(1, min(level, 6)))"
        default:
            return nil
        }
    }

    private static func gutterLevel(for block: MDBlock, context: BlockContext) -> Int {
        switch block.content {
        case .heading(let level): return level
        case .listItem: return context.listDepth
        case .blockQuote, .callout: return context.quoteDepth
        default: return 0
        }
    }
}
