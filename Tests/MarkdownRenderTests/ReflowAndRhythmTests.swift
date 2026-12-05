import AppKit
import Foundation
import MarkdownCore
import Testing

@testable import MarkdownRender


private func sheet() -> StyleSheet {
    StyleSheet(theme: .fallback, appearance: NSAppearance(named: .darkAqua) ?? NSAppearance.currentDrawing())
}

private func liveEngine() -> DecorationEngine {
    let engine = DecorationEngine(styleSheet: sheet())
    engine.policy = RenderMode.live.policy
    return engine
}

private func decorated(_ source: String) -> NSTextStorage {
    let storage = NSTextStorage(string: source)
    liveEngine().decorate(
        storage,
        document: MarkdownParser.parse(source),
        dirty: DirtySet(
            ranges: [NSRange(location: 0, length: (source as NSString).length)],
            isWholesale: true
        )
    )
    return storage
}

private func plan(_ source: String) -> (plan: HardWrapReflow.Plan, map: DisplayMap, text: NSString) {
    let text = source as NSString
    let document = MarkdownParser.parse(source)
    let hidden = liveEngine().hiddenRanges(document: document, caret: nil, selections: [])
    let made = HardWrapReflow.plan(document: document, text: text, hiddenRanges: hidden, enabled: true)
    let fillers = hidden.map { range in
        DisplaySubstitution(
            sourceRange: range,
            displayLength: range.length,
            replacement: NSAttributedString(string: String(repeating: joiner, count: range.length)),
            isHidden: true,
            preservesSourceOffsets: true
        )
    }
    let map = DisplayMap(
        paragraphs: ParagraphIndex(text: text),
        substitutions: fillers + made.substitutions.filter(\.isHardWrapReflow)
    )
    return (made, map, text)
}

private let joiner = "\u{2060}"
private let pad = "\u{200B}"

private func style(_ storage: NSTextStorage, at offset: Int) -> NSParagraphStyle? {
    storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle
}


private let wrappedListItem = """
3. **No WebView. Anywhere.** Math via SwiftMath, diagrams via
   beautiful-mermaid-swift, code via a native lexer, everything else through
   Core Text.

"""

@Test func aListItemsContinuationIndentIsNotAnExplicitBreakMarker() {
    let document = MarkdownParser.parse(wrappedListItem)
    var kinds: [InlineKind] = []
    document.root.walk { block in
        for span in block.inlines {
            span.walk { if case .softBreak = $0.kind { kinds.append($0.kind) }
                        if case .lineBreak = $0.kind { kinds.append($0.kind) } }
        }
    }
    #expect(kinds.count == 2)
    #expect(kinds.allSatisfy { if case .softBreak = $0 { return true } else { return false } })
}

@Test func hardWrappedListProseJoinsWithSingleSpaces() {
    let (made, map, text) = plan(wrappedListItem)
    #expect(made.ranges.count == 1)
    guard let group = made.ranges.first else { return }
    let shown = map.displayString(forSourceRange: group, in: NSAttributedString(string: wrappedListItem))?.string
    guard let shown else {
        Issue.record("the list item produced no display string")
        return
    }
    #expect((shown as NSString).length == group.length)
    #expect(!shown.dropLast().contains("\n"))
    #expect(!shown.contains("  "))
    #expect(shown.contains("diagrams via \(pad)\(pad)\(pad)beautiful-mermaid-swift"))
    _ = text
}

@Test func aReflowedListItemKeepsItsMarkerOnTheSameRow() {
    let (made, _, _) = plan(wrappedListItem)
    #expect(made.ranges.first?.location == 0)
}

@Test func anExplicitTwoSpaceBreakStillSurvivesReflow() {
    let source = "line one with an explicit break  \nline two after it\n"
    let (made, _, _) = plan(source)
    #expect(made.ranges.isEmpty)
}

@Test func aBackslashBreakStillSurvivesReflow() {
    let source = "line one with a backslash break\\\nline two after it\n"
    let (made, _, _) = plan(source)
    #expect(made.ranges.isEmpty)
}

@Test func aStaleDocumentLongerThanTheBufferDoesNotOverrunIndents() {
    let source = "line one\n   line two\n"
    let document = MarkdownParser.parse(source)
    let truncated = String(source.prefix(12)) as NSString
    let made = HardWrapReflow.plan(document: document, text: truncated, hiddenRanges: [], enabled: true)
    #expect(made.substitutions.allSatisfy { $0.sourceRange.upperBound <= truncated.length })
    #expect(made.substitutions.contains { $0.sourceRange == NSRange(location: 9, length: 3) })
}

@Test func aCalloutBodyDoesNotOpenWithASpace() {
    let source = """
    > [!NOTE]
    > Agents emit these constantly, so they get a real treatment: a coloured left
    > rule and an icon, never a filled box.

    """
    let (made, map, _) = plan(source)
    guard let group = made.ranges.first,
          let shown = map.displayString(forSourceRange: group, in: NSAttributedString(string: source))?.string
    else {
        Issue.record("the callout body produced no group")
        return
    }
    #expect(!shown.hasPrefix(" "))
    #expect(shown.hasPrefix(pad), "the terminator that opens the element contributes no space")
    #expect(shown.contains("coloured left \(joiner)\(joiner)rule"))
}


@Test func adjacentBlockAndInlineMarkersKeepSeparateRanges() {
    let source = "3. **No WebView.** Math via SwiftMath.\n"
    let hidden = liveEngine().hiddenRanges(
        document: MarkdownParser.parse(source), caret: nil, selections: [])
    #expect(hidden.contains(NSRange(location: 0, length: 3)))
    #expect(hidden.contains(NSRange(location: 3, length: 2)))
    #expect(!hidden.contains(NSRange(location: 0, length: 5)))
}

@Test func rangeSetDisjointFusesOverlapsAndKeepsNeighbours() {
    let fused = RangeSet.disjoint([
        NSRange(location: 0, length: 3),
        NSRange(location: 3, length: 2),
        NSRange(location: 4, length: 4),
    ])
    #expect(fused == [NSRange(location: 0, length: 3), NSRange(location: 3, length: 5)])
}

@Test func aNestedItemsContainerIndentIsHidden() {
    let source = "- [x] Notarise and publish\n  - [ ] Sparkle appcast\n"
    let hidden = liveEngine().hiddenRanges(
        document: MarkdownParser.parse(source), caret: nil, selections: [])
    let indent = NSRange(location: 27, length: 2)
    #expect(hidden.contains { NSIntersectionRange($0, indent).length == indent.length })
}


@Test func aHardWrappedParagraphKeepsTheAirAfterIt() {
    let source = """
    Reading position persists per file regardless of whether the bytes changed, so
    long documents behave like books.

    The density gutter shows the whole shape of a document at a glance.

    """
    let storage = decorated(source)
    let text = source as NSString
    let opening = style(storage, at: 0)
    let closing = style(storage, at: text.range(of: "long documents").location)
    #expect(opening?.paragraphSpacing == 0)
    #expect((closing?.paragraphSpacing ?? 0) > 0)
    #expect(closing?.paragraphSpacingBefore == 0)
}

@Test func lineHeightLandsOnAnEvenPointAtTheDefaultBody() {
    let style = sheet()
    #expect(style.bodyFont().pointSize == 16)
    #expect(style.lineHeight == 26)
    #expect(style.baselineGrid == 6.5)
}

@Test func aHeadingFollowingAHeadingBindsTighterThanOneFollowingProse() {
    let stacked = decorated("## Section\n\n### Subsection\n\nBody text here.\n")
    let afterProse = decorated("## Section\n\nBody text here.\n\n### Subsection\n\nMore body.\n")
    let stackedBefore = style(stacked, at: ("## Section\n\n### Subsection\n\nBody text here.\n" as NSString)
        .range(of: "### Subsection").location)?.paragraphSpacingBefore ?? 0
    let proseBefore = style(afterProse, at: ("## Section\n\nBody text here.\n\n### Subsection\n\nMore body.\n" as NSString)
        .range(of: "### Subsection").location)?.paragraphSpacingBefore ?? 0
    #expect(stackedBefore < proseBefore)
}


@Test func aWrappedCodeRowHangsPastItsOwnIndent() {
    let source = """
    ```swift
    func decorate(_ storage: NSTextStorage, document: ParsedDocument) {
        let markers = hiddenRanges(document: document, caret: nil, selections: [])
    }
    ```

    """
    let storage = decorated(source)
    let text = source as NSString
    let outer = style(storage, at: text.range(of: "func decorate").location)
    let inner = style(storage, at: text.range(of: "let markers").location)
    guard let outer, let inner else {
        Issue.record("a code row carried no paragraph style")
        return
    }
    #expect(inner.firstLineHeadIndent == outer.firstLineHeadIndent)
    #expect(inner.headIndent > outer.headIndent)
    #expect(inner.defaultTabInterval > 0)
}

@Test func codeRowIndentColumnsCountTabsToTheirStops() {
    #expect(BlockStyleFactory.indentColumns(of: "    let x = 1" as NSString) == 4)
    #expect(BlockStyleFactory.indentColumns(of: "\tlet x = 1" as NSString) == RenderMetrics.codeTabColumns)
    #expect(BlockStyleFactory.indentColumns(of: "no indent" as NSString) == 0)
}


@Test @MainActor func theHiddenAttributeMirrorsWhatTheMapHides() {
    let source = """
    # Title with **bold** in it

    Prose with `code` and *emphasis*, then a table and a callout below.

    | | |
    |---|---|
    | `⌘E` | Use selection for Find |

    > [!NOTE]
    > A callout whose header line is hidden syntax.

    - [x] A task whose marker is hidden too

    """
    let text = source as NSString
    let whole = NSRange(location: 0, length: text.length)
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 1400), storage: storage, styleSheet: sheet())
    view.mode = .live
    view.update(document: MarkdownParser.parse(source), dirty: DirtySet(ranges: [whole], isWholesale: true))
    view.prepareForDisplay()

    func mirrored() -> [NSRange] {
        var out: [NSRange] = []
        storage.enumerateAttribute(.drHidden, in: whole) { value, range, _ in
            if value != nil { out.append(range) }
        }
        return RangeSet.normalized(out)
    }
    func owed() -> [NSRange] {
        RangeSet.normalized(liveEngine().hiddenRanges(
            document: MarkdownParser.parse(source),
            caret: view.primarySourceCaret,
            selections: view.sourceSelectedRanges))
    }

    #expect(mirrored() == owed(), "first paint")

    let word = text.range(of: "Prose")
    view.changeMarks = [.init(kind: .modified, range: word, words: [word], visited: false, deletedText: "")]
    #expect(mirrored() == owed(), "after an overlay change")

    let elsewhere = [
        text.range(of: "> [!NOTE]"),
        text.range(of: "- [x] "),
    ]
    for probe in ["bold", "emphasis", "hidden syntax", "A task whose"] {
        let target = text.range(of: probe)
        view.setSourceSelectedRanges([NSRange(location: target.location, length: 0)])
        let after = mirrored()
        for range in elsewhere where !range.contains(offset: target.location) {
            #expect(
                after.contains { NSIntersectionRange($0, range).length == range.length },
                "caret at \(probe) kept \(text.substring(with: range).debugDescription) mirrored"
            )
        }
    }
}

@Test @MainActor func anIncrementalReparseRepairsTheMirrorOverWholeBlocks() {
    let source = """
    Prose with `code` and *emphasis* that an agent is about to rewrite.

    A second paragraph with `more code` left alone.

    """
    let text = source as NSString
    let whole = NSRange(location: 0, length: text.length)
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 900), storage: storage, styleSheet: sheet())
    view.mode = .live
    view.update(document: MarkdownParser.parse(source), dirty: DirtySet(ranges: [whole], isWholesale: true))
    view.prepareForDisplay()

    func mirroredMarkers() -> [String] {
        var out: [String] = []
        storage.enumerateAttribute(.drHidden, in: whole) { value, range, _ in
            if value != nil { out.append(text.substring(with: range)) }
        }
        return out
    }
    let before = mirroredMarkers()
    #expect(before == ["`", "`", "*", "*", "`", "`"], "every inline marker starts out mirrored")

    let word = text.range(of: "rewrite")
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [word], isWholesale: false))
    #expect(mirroredMarkers() == before, "the block's other markers stay mirrored")
}


@Test func theTaskCheckboxTickCarriesItsOwnFieldInEveryTheme() {
    for theme in ThemeStore().themes {
        for appearance in [NSAppearance(named: .aqua), NSAppearance(named: .darkAqua)].compactMap({ $0 }) {
            let sheet = StyleSheet(theme: theme, appearance: appearance)
            let field = composite(sheet.taskFieldColor, over: sheet.background)
            let tick = composite(sheet.taskTickColor, over: field)
            let ratio = StyleSheet.contrastRatio(tick, field)
            #expect(ratio >= 3, "\(theme.name)/\(appearance.name.rawValue): tick on field is \(ratio):1")
        }
    }
}

@Test func anOpenCheckboxRingStaysVisibleAgainstThePage() {
    for theme in ThemeStore().themes {
        let sheet = StyleSheet(theme: theme, appearance: NSAppearance(named: .aqua) ?? .currentDrawing())
        let ring = composite(sheet.taskRingColor(checked: false), over: sheet.background)
        let ratio = StyleSheet.contrastRatio(ring, sheet.background)
        #expect(ratio >= 2.9, "\(theme.name): open ring is \(ratio):1 against the page")
    }
}

private func composite(_ color: NSColor, over background: NSColor) -> NSColor {
    ColorResolver.blend(background, color.withAlphaComponent(1), color.alphaComponent)
}


@Test func anEmptyTableCellHasNoContentOfItsOwn() {
    let source = """
    | | |
    |---|---|
    | `⌘E` | Use selection for Find |

    """
    let document = MarkdownParser.parse(source)
    var header: TableRow?
    document.root.walk { block in
        if case .table(let data) = block.content { header = data.headerRow }
    }
    guard let header else {
        Issue.record("the table did not parse")
        return
    }
    for cell in header.cells {
        #expect(cell.contentRange.length == 0, "an empty cell has no content")
        #expect(cell.inlines.isEmpty)
        let text = (source as NSString).substring(with: cell.contentRange)
        #expect(!text.contains("|"))
    }
}


@Test func aTableThatWouldClipACellIsNotWorthKeepingInColumns() {
    let source = """
    | Source | Detail |
    |---|---|
    | short | A cell carrying several sentences of prose, far more than three lines of it once the column has been squeezed down, which is exactly the case that must not be kept in columns. |

    """
    let storage = decorated(source)
    let style = sheet()
    var table: TableData?
    MarkdownParser.parse(source).root.walk { block in
        if case .table(let data) = block.content { table = data }
    }
    guard let table else {
        Issue.record("the table did not parse")
        return
    }

    #expect(TableLayout.fitsWithoutClipping(
        rows: table.rows,
        cellText: table.rows.map { $0.cells.map { TableCellPresentation.plainText(for: $0, in: storage) } },
        widths: [80, 460], style: style, scale: 1
    ))
    #expect(!TableLayout.fitsWithoutClipping(
        rows: table.rows,
        cellText: table.rows.map { $0.cells.map { TableCellPresentation.plainText(for: $0, in: storage) } },
        widths: [80, 120], style: style, scale: 1
    ))
}


@Test @MainActor func adjacentReflowGroupsStaySeparateElements() {
    let source = """
    - Parent item wrapped in the source across two physical lines here so it
      needs a reflow group of its own.
      - Child item also wrapped in the source across two physical lines so it
        needs one too.

    """
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 1200), storage: storage, styleSheet: sheet())
    view.mode = .live
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    guard let manager = view.textLayoutManager else {
        Issue.record("the view had no layout manager")
        return
    }
    manager.ensureLayout(for: manager.documentRange)
    var indents: [CGFloat] = []
    manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: []) { fragment in
        guard let paragraph = fragment.textElement as? NSTextParagraph,
              paragraph.attributedString.length > 0,
              let style = paragraph.attributedString
                .attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        else { return true }
        indents.append(style.headIndent)
        return true
    }
    #expect(indents.count >= 2, "the parent and the child must be separate elements")
    if indents.count >= 2 {
        #expect(indents[1] > indents[0], "the child element lays out one level deeper")
    }
}


@Test @MainActor func aChangeHighlightNeverTintsARunWithNoGlyphs() {
    let source = """
    Prose with a changed word in it.

    | | |
    |---|---|
    | `⌘E` | Use selection for Find |

    > [!NOTE]
    > A callout whose header line is hidden syntax.

    """
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 1200), storage: storage, styleSheet: sheet())
    view.mode = .live
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    let row = text.range(of: "| `⌘E` | Use selection for Find |")
    let calloutHeader = text.range(of: "> [!NOTE]")
    let word = text.range(of: "changed word")
    view.changeMarks = [
        .init(kind: .modified, range: word, words: [word], visited: false, deletedText: ""),
        .init(kind: .modified, range: row, words: [row], visited: false, deletedText: ""),
        .init(kind: .modified, range: calloutHeader, words: [calloutHeader], visited: false, deletedText: ""),
    ]
    view.prepareForDisplay()

    var tinted: [NSRange] = []
    storage.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
        if value != nil { tinted.append(range) }
    }
    #expect(tinted == [word])
}

@Test @MainActor func anInlineCodePillNeverPaintsOverAGlyphReplacedFragment() throws {
    let source = """
    Prose with `inline code` in it.

    | | |
    |---|---|
    | `⌘E` | Use selection for Find |

    """
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 1200), storage: storage, styleSheet: sheet())
    view.mode = .read
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    let bands = pillBandsByFragment(in: view)

    let prose = bands.first { $0.text.contains("inline code") }
    #expect(prose?.bands.isEmpty == false)

    #expect(bands.filter { $0.text.contains("⌘E") }.allSatisfy { $0.bands.isEmpty })
}

@Test @MainActor func anInlineCodePillIsMeasuredFromTheLineItSitsOn() throws {
    var source = ""
    for index in 1...40 {
        source += "## Section \(index)\n\nProse for section \(index) that runs on long enough to wrap.\n\n"
    }
    source += "Then a paragraph with `a code span` in the middle of it.\n"
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 900), storage: storage, styleSheet: sheet())
    view.mode = .read
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    func pillSitsOnItsText() throws {
        let layout = try #require(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        var checked = false
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
            let bands = fragment.inlineCodePillBands(at: .zero)
            guard let band = bands.first else { return true }
            let line = try? #require(fragment.textLineFragments.first { $0.typographicBounds.intersects(band) })
            guard let line else { return true }
            #expect(abs(band.minY - line.typographicBounds.minY) < 0.01)
            #expect(abs(band.height - line.typographicBounds.height) < 0.01)
            #expect(band.width > 8 && band.width < line.typographicBounds.width)
            #expect(band.minX >= -NSTextLayoutFragment.inlineCodePillPadX)
            checked = true
            return true
        }
        #expect(checked, "the document has a code span, so some fragment must have a pill")
    }

    try pillSitsOnItsText()
    view.applyResponsiveMeasure(420)
    try pillSitsOnItsText()
    view.applyResponsiveMeasure(700)
    try pillSitsOnItsText()
}

@Test @MainActor func anInlineCodePillSurvivesEndingItsLine() throws {
    let source = """
    - `Scripts/bundle-app.sh`
    - `Package.swift` — the package manifest

    """
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 400), storage: storage, styleSheet: sheet())
    view.mode = .read
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    let bands = pillBandsByFragment(in: view)
    let ending = try #require(bands.first { $0.text.contains("bundle-app.sh") })
    let middle = try #require(bands.first { $0.text.contains("package manifest") })
    #expect(ending.bands.count == 1)
    #expect(middle.bands.count == 1)
    #expect((ending.bands.first?.width ?? 0) > (middle.bands.first?.width ?? 0))
}

@Test @MainActor func invisibleMarksAreMeasuredFromTheLineTheySitOn() throws {
    let source = "Two words here.\n"
    let text = source as NSString
    let storage = NSTextStorage(string: source)
    let view = MarkdownTextView(
        frame: NSRect(x: 0, y: 0, width: 620, height: 400), storage: storage, styleSheet: sheet())
    view.mode = .source
    view.configuration.showInvisibles = true
    view.update(
        document: MarkdownParser.parse(source),
        dirty: DirtySet(ranges: [NSRange(location: 0, length: text.length)], isWholesale: true))
    view.prepareForDisplay()

    let layout = try #require(view.textLayoutManager)
    layout.ensureLayout(for: layout.documentRange)
    var boxes: [(box: CGRect, isTab: Bool)] = []
    layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
        boxes += fragment.invisibleMarkBoxes(at: .zero)
        return true
    }
    #expect(boxes.count == 2)
    #expect(boxes.allSatisfy { !$0.isTab && $0.box.width > 0 && $0.box.width < 20 })
    #expect(boxes.allSatisfy { $0.box.minY == 0 })

    view.configuration.showInvisibles = false
    layout.ensureLayout(for: layout.documentRange)
    var remaining = 0
    layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
        remaining += fragment.invisibleMarkBoxes(at: .zero).count
        return true
    }
    #expect(remaining == 0)
}

@MainActor func pillBandsByFragment(
    in view: MarkdownTextView
) -> [(text: String, bands: [CGRect])] {
    guard let layout = view.textLayoutManager else { return [] }
    var out: [(String, [CGRect])] = []
    layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
        let text = fragment.textLineFragments
            .map { $0.attributedString.string }
            .joined()
        let bands = (fragment as? DownrightFragment)?.suppressesText == true
            ? []
            : fragment.inlineCodePillBands(at: .zero)
        out.append((text, bands))
        return true
    }
    return out
}
