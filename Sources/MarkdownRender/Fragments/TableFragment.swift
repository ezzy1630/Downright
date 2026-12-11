import AppKit
import MarkdownCore

enum TableCellPresentation {
    static func attributedContent(
        for cell: TableCell,
        in storage: NSAttributedString,
        styleSheet: StyleSheet? = nil
    ) -> NSAttributedString {
        guard cell.contentRange.length > 0,
              cell.contentRange.upperBound <= storage.length else {
            return NSAttributedString()
        }

        let content = NSMutableAttributedString(
            attributedString: storage.attributedSubstring(from: cell.contentRange)
        )
        let math = (styleSheet.map { typesetMath(in: cell.inlines, storage: storage, styleSheet: $0) } ?? [])
            .filter { NSIntersectionRange($0.range, cell.contentRange).length == $0.range.length }
        let typeset = math.map(\.range)
        var edits: [(range: NSRange, attachment: NSTextAttachment?, lineBreak: Bool)] =
            math.map { ($0.range, $0.attachment, false) }
        for marker in markerRanges(in: cell.inlines) {
            for piece in typeset.isEmpty ? [marker] : subtracting(typeset, from: marker) {
                let clipped = NSIntersectionRange(piece, cell.contentRange)
                if clipped.length > 0 { edits.append((clipped, nil, false)) }
            }
        }
        for breakRange in lineBreakRanges(in: cell.inlines, storage: storage) {
            for piece in typeset.isEmpty ? [breakRange] : subtracting(typeset, from: breakRange) {
                let clipped = NSIntersectionRange(piece, cell.contentRange)
                if clipped.length > 0 { edits.append((clipped, nil, true)) }
            }
        }
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            let local = NSRange(location: edit.range.location - cell.contentRange.location, length: edit.range.length)
            guard local.upperBound <= content.length else { continue }
            if let attachment = edit.attachment {
                var attributes = content.attributes(at: local.location, effectiveRange: nil)
                attributes[.attachment] = attachment
                content.replaceCharacters(in: local, with: NSAttributedString(string: "\u{FFFC}", attributes: attributes))
            } else if edit.lineBreak {
                var attributes = content.attributes(at: local.location, effectiveRange: nil)
                attributes[.attachment] = nil
                content.replaceCharacters(in: local, with: NSAttributedString(string: "\n", attributes: attributes))
            } else {
                content.deleteCharacters(in: local)
            }
        }
        if cell.inlines.isEmpty {
            let husk = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "|"))
            while content.length > 0,
                  let last = content.string.unicodeScalars.last, husk.contains(last) {
                content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
            }
            while content.length > 0,
                  let first = content.string.unicodeScalars.first, husk.contains(first) {
                content.deleteCharacters(in: NSRange(location: 0, length: 1))
            }
        }
        return content
    }

    static func plainText(for cell: TableCell, in storage: NSAttributedString) -> String {
        attributedContent(for: cell, in: storage).string
    }

    private static func markerRanges(in spans: [InlineSpan]) -> [NSRange] {
        var result: [NSRange] = []
        func collect(_ span: InlineSpan) {
            result.append(contentsOf: span.markerRanges)
            for child in span.children { collect(child) }
        }
        for span in spans { collect(span) }
        return RangeSet.normalized(result)
    }

    private static func lineBreakRanges(in spans: [InlineSpan], storage: NSAttributedString) -> [NSRange] {
        let text = storage.string as NSString
        var result: [NSRange] = []
        func collect(_ span: InlineSpan) {
            if case .inlineHTML = span.kind, span.range.upperBound <= text.length,
               MathScanner.isLineBreakTag(text.substring(with: span.range)) {
                result.append(span.range)
            }
            for child in span.children { collect(child) }
        }
        for span in spans { collect(span) }
        return RangeSet.disjoint(result)
    }

    private static func typesetMath(
        in spans: [InlineSpan], storage: NSAttributedString, styleSheet: StyleSheet
    ) -> [(range: NSRange, attachment: NSTextAttachment)] {
        var result: [(range: NSRange, attachment: NSTextAttachment)] = []
        func visit(_ span: InlineSpan) {
            if case .inlineMath(let latex) = span.kind {
                guard span.range.length > 0, span.range.upperBound <= storage.length,
                      latex.length > 0, latex.upperBound <= storage.length,
                      let typeset = MathRenderer.inlineAttachment(
                        latex: (storage.string as NSString).substring(with: latex),
                        pointSize: styleSheet.mathPointSize,
                        color: styleSheet.text,
                        font: styleSheet.bodyFont()),
                      let attachment = typeset.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
                else { return }
                result.append((span.range, attachment))
                return
            }
            span.children.forEach(visit)
        }
        spans.forEach(visit)
        return result
    }

    private static func subtracting(_ removed: [NSRange], from range: NSRange) -> [NSRange] {
        var pieces = [range]
        for cut in removed {
            var next: [NSRange] = []
            for piece in pieces {
                guard NSIntersectionRange(piece, cut).length > 0 else {
                    next.append(piece)
                    continue
                }
                if cut.location > piece.location {
                    next.append(NSRange(location: piece.location, length: cut.location - piece.location))
                }
                if piece.upperBound > cut.upperBound {
                    next.append(NSRange(location: cut.upperBound, length: piece.upperBound - cut.upperBound))
                }
            }
            pieces = next
        }
        return pieces
    }

    static func containsMath(_ cell: TableCell) -> Bool {
        func visit(_ span: InlineSpan) -> Bool {
            if case .inlineMath = span.kind { return true }
            return span.children.contains(where: visit)
        }
        return cell.inlines.contains(where: visit)
    }
}

struct TableLayout {
    var columnX: [CGFloat]
    var columnWidths: [CGFloat]
    var alignments: [NSTextAlignment]
    var rowHeights: [CGFloat]
    var totalWidth: CGFloat
    var isStacked: Bool
    var stackedLabelWidth: CGFloat
    var bodyFontScale: CGFloat = 1

    static let minimumCellScale: CGFloat = 0.8

    static func make(data: TableData, storage: NSAttributedString, width: CGFloat, style: StyleSheet) -> TableLayout {
        let columns = max(1, data.columnCount)
        let cellText: [[String]] = data.rows.map { row in
            row.cells.prefix(columns).map { TableCellPresentation.plainText(for: $0, in: storage) }
        }
        let hasMath = data.rows.contains { $0.cells.prefix(columns).contains(where: TableCellPresentation.containsMath) }
        let cellContent = Cells(text: cellText, typeset: hasMath ? data.rows.map { row in
            row.cells.prefix(columns).map { cell in
                TableCellPresentation.containsMath(cell)
                    ? TableCellPresentation.attributedContent(for: cell, in: storage, styleSheet: style) : nil
            }
        } : nil)

        let gaps = RenderMetrics.tableColumnGap * CGFloat(columns - 1)
        let available = max(1, width - gaps)
        let floor = min(28, available / CGFloat(columns))

        var scale: CGFloat = 1
        var demand = columnDemand(rows: data.rows, content: cellContent, columns: columns,
                                  style: style, scale: scale)
        var widths = demand.minimums.map { max(floor, $0) }
        let prose = demand.prose
        let labels = stackedLabels(
            header: data.rows.firstIndex(where: \.isHeader).map { cellText[$0] },
            columns: columns
        )
        let canStack = labels.contains { $0 != nil }

        if widths.reduce(0, +) > available {
            let body = style.bodyFont().pointSize
            let wanted = available / max(1, widths.reduce(0, +))
            let estimate = (body * wanted * 2).rounded(.down) / 2
            let smallest = (body * minimumCellScale).rounded()
            var sizes = [max(estimate, smallest), smallest].filter { $0 < body }
            if sizes.count == 2, sizes[0] == sizes[1] { sizes.removeLast() }
            for size in sizes {
                let tighter = columnDemand(rows: data.rows, content: cellContent, columns: columns,
                                           style: style, scale: size / body, prose: prose)
                let tighterWidths = tighter.minimums.map { max(floor, $0) }
                guard tighterWidths.reduce(0, +) <= available || (!canStack && size == sizes.last) else {
                    continue
                }
                scale = size / body
                demand = tighter
                widths = tighterWidths
                break
            }
        }

        let minimumTotal = widths.reduce(0, +)
        var isStacked = minimumTotal > available && canStack
        let degraded = scale < 1 || minimumTotal > available
        if isStacked {
            widths = [CGFloat](repeating: available / CGFloat(columns), count: columns)
        } else if minimumTotal > available {
            widths = squeezed(widths, into: available, floor: floor)
        } else if demand.natural.reduce(0, +) > 0 {
            var remaining = available - minimumTotal
            var unmet = demand.natural.indices.map { max(0, demand.natural[$0] - widths[$0]) }
            while remaining > 0.5 {
                let wanted = unmet.reduce(0, +)
                guard wanted > 0.5 else { break }
                let budget = remaining
                for index in widths.indices where unmet[index] > 0 {
                    let addition = min(unmet[index], budget * (unmet[index] / wanted))
                    widths[index] += addition
                    unmet[index] -= addition
                    remaining -= addition
                }
            }
        } else {
            widths = [CGFloat](repeating: available / CGFloat(columns), count: columns)
        }

        if degraded, !isStacked, canStack,
           !fitsWithoutClipping(rows: data.rows, content: cellContent, widths: widths,
                                style: style, scale: scale) {
            isStacked = true
            widths = [CGFloat](repeating: available / CGFloat(columns), count: columns)
        }

        var xs: [CGFloat] = []
        var cursor: CGFloat = 0
        for width in widths {
            xs.append(cursor)
            cursor += width + RenderMetrics.tableColumnGap
        }

        let alignments = self.alignments(for: data, cellText: cellText, columns: columns)

        let stackedLabelWidth = min(150, max(72, width * 0.30))
        let stackedLabelHeights: [CGFloat] = isStacked ? labels.map { label in
            guard let label, label.contains("\n") else { return style.lineHeight }
            return stackedLabelHeight(stackedLabel(label, style: style), width: stackedLabelWidth, style: style)
        } : []
        let cellAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont(style: style, scale: scale)]
        let headerAttributes = self.headerAttributes(style: style, scale: scale)
        var rowHeights: [CGFloat] = []
        rowHeights.reserveCapacity(data.rows.count)
        for (rowIndex, row) in data.rows.enumerated() {
            if isStacked {
                guard !row.isHeader else {
                    rowHeights.append(0)
                    continue
                }
                let cellsHeight = cellText[rowIndex].enumerated()
                    .reduce(CGFloat.zero) { partial, entry in
                        let valueWidth = stackedField(hasLabel: labels[entry.offset] != nil,
                                                      labelWidth: stackedLabelWidth,
                                                      in: width).valueWidth
                        let value = cellContent.content(rowIndex, entry.offset)
                            ?? (entry.element.contains("\n")
                                ? TableCellPresentation.attributedContent(for: row.cells[entry.offset], in: storage)
                                : nil)
                        let height = stackedCellHeight(
                            value: entry.element, attributed: value, width: valueWidth, style: style
                        )
                        return partial + max(height, stackedLabelHeights[entry.offset])
                    }
                rowHeights.append(RenderMetrics.snap(
                    cellsHeight + RenderMetrics.tableRowPadding * 2,
                    grid: max(1, style.baselineGrid)
                ))
                continue
            }
            var height = style.lineHeight
            for index in cellText[rowIndex].indices where index < widths.count {
                if cellText[rowIndex][index].contains("\n") {
                    let source = cellContent.content(rowIndex, index)
                        ?? TableCellPresentation.attributedContent(for: row.cells[index], in: storage)
                    if source.string.contains("\n") {
                        let text = TableRowFragment.wrappedCell(
                            source, alignment: alignments[index], isHeader: row.isHeader, style: style, scale: scale
                        )
                        height = max(height, wrappedHeight(text, width: widths[index]))
                        continue
                    }
                }
                let rect = cellContent.boundingRect(
                    rowIndex, index,
                    size: CGSize(width: widths[index], height: style.lineHeight * 3),
                    attributes: row.isHeader ? headerAttributes : cellAttributes
                )
                let lines = min(3, ceil(rect.height / max(1, style.lineHeight)))
                height = max(height, lines * style.lineHeight)
            }
            rowHeights.append(RenderMetrics.snap(height + RenderMetrics.tableRowPadding * 2,
                                                  grid: max(1, style.baselineGrid)))
        }
        return TableLayout(columnX: xs, columnWidths: widths, alignments: alignments,
                           rowHeights: rowHeights,
                           totalWidth: min(width, max(0, cursor - RenderMetrics.tableColumnGap)),
                           isStacked: isStacked,
                           stackedLabelWidth: stackedLabelWidth,
                           bodyFontScale: scale)
    }

    struct ColumnDemand {
        var natural: [CGFloat]
        var minimums: [CGFloat]
        var prose: [[Bool]]
    }

    private static let proseCharacters: CGFloat = 25

    private static func bodyFont(style: StyleSheet, scale: CGFloat) -> NSFont {
        let body = style.bodyFont()
        guard scale < 1 else { return body }
        return body.withSize(body.pointSize * scale)
    }

    static func headerLabel(style: StyleSheet, scale: CGFloat) -> (font: NSFont, kern: CGFloat) {
        let body = style.bodyFont().pointSize
        return (style.emphasisFont(bold: true, italic: false).withSize(body * 0.85 * scale),
                body * 0.06 * scale)
    }

    static func headerAttributes(style: StyleSheet, scale: CGFloat) -> [NSAttributedString.Key: Any] {
        let label = headerLabel(style: style, scale: scale)
        return [.font: label.font, .kern: label.kern]
    }

    struct Cells {
        let text: [[String]]
        let typeset: [[NSAttributedString?]]?

        func content(_ row: Int, _ column: Int) -> NSAttributedString? {
            guard let typeset, row < typeset.count, column < typeset[row].count else { return nil }
            return typeset[row][column]
        }

        func boundingRect(_ row: Int, _ column: Int, size: CGSize,
                          attributes: [NSAttributedString.Key: Any]) -> CGRect {
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            guard let content = content(row, column) else {
                return (text[row][column] as NSString).boundingRect(with: size, options: options, attributes: attributes)
            }
            return TableLayout.measurable(content, attributes: attributes).boundingRect(with: size, options: options)
        }
    }

    static func measurable(
        _ content: NSAttributedString, attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: content.string, attributes: attributes)
        content.enumerateAttribute(.attachment, in: NSRange(location: 0, length: content.length),
                                   options: []) { value, range, _ in
            if let value { result.addAttribute(.attachment, value: value, range: range) }
        }
        return result
    }

    static func columnDemand(
        rows: [TableRow],
        content cells: Cells,
        columns: Int,
        style: StyleSheet,
        scale: CGFloat,
        prose: [[Bool]]? = nil
    ) -> ColumnDemand {
        let measurementSafety: CGFloat = 2
        var natural = [CGFloat](repeating: 0, count: columns)
        var minimums = [CGFloat](repeating: 0, count: columns)
        let cellText = cells.text
        var verdicts = prose ?? cellText.map { [Bool](repeating: false, count: $0.count) }
        let decide = prose == nil
        let proseWidth = style.averageCharacterWidth * proseCharacters
        let cellAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont(style: style, scale: scale)]
        let headerAttributes = self.headerAttributes(style: style, scale: scale)
        for (rowIndex, row) in rows.enumerated() where rowIndex < cellText.count {
            let attributes = row.isHeader ? headerAttributes : cellAttributes
            for (index, text) in cellText[rowIndex].enumerated() where index < columns {
                let typeset = cells.content(rowIndex, index).map { measurable($0, attributes: attributes) }
                // Core Text's fractional advance is not a safe clipping width.
                let measured = ceil(
                    (typeset ?? NSAttributedString(string: text, attributes: attributes)).size().width
                ) + measurementSafety
                natural[index] = max(natural[index], measured)
                let hasVerdict = rowIndex < verdicts.count && index < verdicts[rowIndex].count
                if decide, hasVerdict { verdicts[rowIndex][index] = measured > proseWidth }
                guard hasVerdict, verdicts[rowIndex][index] else {
                    minimums[index] = max(minimums[index], measured)
                    continue
                }
                let longestToken: CGFloat
                if let typeset {
                    longestToken = tokenRanges(in: typeset.string)
                        .map { ceil(typeset.attributedSubstring(from: $0).size().width) + measurementSafety }
                        .max() ?? 0
                } else {
                    longestToken = text
                        .split(whereSeparator: \.isWhitespace)
                        .map {
                            ceil(NSAttributedString(string: String($0), attributes: attributes).size().width)
                                + measurementSafety
                        }
                        .max() ?? 0
                }
                minimums[index] = max(minimums[index], longestToken)
            }
        }
        return ColumnDemand(natural: natural, minimums: minimums, prose: verdicts)
    }

    static func fitsWithoutClipping(
        rows: [TableRow],
        cellText: [[String]],
        widths: [CGFloat],
        style: StyleSheet,
        scale: CGFloat
    ) -> Bool {
        fitsWithoutClipping(rows: rows, content: Cells(text: cellText, typeset: nil),
                            widths: widths, style: style, scale: scale)
    }

    static func fitsWithoutClipping(
        rows: [TableRow],
        content cells: Cells,
        widths: [CGFloat],
        style: StyleSheet,
        scale: CGFloat
    ) -> Bool {
        let cap = style.lineHeight * 3 + 0.5
        let cellAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont(style: style, scale: scale)]
        let headerAttributes = self.headerAttributes(style: style, scale: scale)
        for (rowIndex, row) in rows.enumerated() where rowIndex < cells.text.count {
            for (index, value) in cells.text[rowIndex].enumerated()
            where index < widths.count && !value.isEmpty {
                if (cells.content(rowIndex, index)?.string ?? value).contains("\n") { continue }
                let rect = cells.boundingRect(
                    rowIndex, index,
                    size: CGSize(width: widths[index], height: .greatestFiniteMagnitude),
                    attributes: row.isHeader ? headerAttributes : cellAttributes
                )
                if rect.height > cap { return false }
            }
        }
        return true
    }

    private static func tokenRanges(in string: String) -> [NSRange] {
        string.split(whereSeparator: \.isWhitespace).map { NSRange($0.startIndex..<$0.endIndex, in: string) }
    }

    private static func squeezed(_ widths: [CGFloat], into available: CGFloat, floor: CGFloat) -> [CGFloat] {
        var pinned = Set<Int>()
        var result = widths
        for _ in widths.indices {
            let budget = available - floor * CGFloat(pinned.count)
            let flexible = widths.indices
                .filter { !pinned.contains($0) }
                .reduce(CGFloat.zero) { $0 + widths[$1] }
            guard flexible > 0.5, budget > 0 else { break }
            let factor = budget / flexible
            result = widths.indices.map { pinned.contains($0) ? floor : widths[$0] * factor }
            let starved = result.indices.filter { !pinned.contains($0) && result[$0] < floor }
            guard !starved.isEmpty else { break }
            pinned.formUnion(starved)
        }
        return result
    }

    static func stackedLabels(header: [String]?, columns: Int) -> [String?] {
        (0..<max(1, columns)).map { index in
            guard let header, index < header.count else { return nil }
            let trimmed = header[index].trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func stackedField(
        hasLabel: Bool,
        labelWidth: CGFloat,
        in width: CGFloat
    ) -> (valueOffset: CGFloat, valueWidth: CGFloat) {
        guard hasLabel else { return (0, max(40, width)) }
        let offset = labelWidth + RenderMetrics.tableColumnGap
        return (offset, max(40, width - offset))
    }

    private static func alignments(
        for data: TableData,
        cellText: [[String]],
        columns: Int
    ) -> [NSTextAlignment] {
        var numeric = [Int](repeating: 0, count: columns)
        var counted = [Int](repeating: 0, count: columns)
        for (rowIndex, row) in data.rows.enumerated() where !row.isHeader && rowIndex < cellText.count {
            for (index, text) in cellText[rowIndex].enumerated() where index < columns {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                counted[index] += 1
                if isNumeric(trimmed) { numeric[index] += 1 }
            }
        }
        return (0..<columns).map { index in
            let declared = index < data.alignments.count ? data.alignments[index] : .none
            switch declared {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            case .none:
                let isNumericColumn = counted[index] > 0 && numeric[index] * 5 >= counted[index] * 3
                return isNumericColumn ? .right : .left
            }
        }
    }

    private static func wrappedHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height)
    }

    static func stackedCellHeight(
        value: String, attributed: NSAttributedString?, width: CGFloat, style: StyleSheet
    ) -> CGFloat {
        if let attributed, attributed.string.contains("\n") {
            let text = TableRowFragment.wrappedCell(attributed, style: style)
            return max(style.lineHeight, wrappedHeight(text, width: width)) + style.baselineGrid
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: style.bodyFont()]
        let text = attributed.map { measurable($0, attributes: attributes) }
            ?? NSAttributedString(string: value, attributes: attributes)
        let rect = text.boundingRect(
            with: CGSize(width: width, height: style.lineHeight * 4),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let lines = min(CGFloat(4), max(1, ceil(rect.height / max(1, style.lineHeight))))
        return lines * style.lineHeight + style.baselineGrid
    }

    static func stackedLabel(_ label: String, style: StyleSheet) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = label.contains("\n") ? .byWordWrapping : .byTruncatingTail
        return NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: max(10, style.bodyFont().pointSize * 0.72), weight: .semibold),
            .foregroundColor: style.textSecondary,
            .kern: style.bodyFont().pointSize * 0.045,
            .paragraphStyle: paragraph,
        ])
    }

    static func stackedLabelHeight(_ label: NSAttributedString, width: CGFloat, style: StyleSheet) -> CGFloat {
        guard label.string.contains("\n") else { return style.lineHeight }
        return max(style.lineHeight, wrappedHeight(label, width: width)) + 1
    }

    private static func isNumeric(_ text: String) -> Bool {
        var stripped = text
        for token in ["$", "%", ",", "€", "£", "+"] { stripped = stripped.replacingOccurrences(of: token, with: "") }
        stripped = stripped.trimmingCharacters(in: .whitespaces)
        guard !stripped.isEmpty else { return false }
        return Double(stripped) != nil
    }
}

final class TableRowFragment: DownrightFragment {
    private let data: TableData
    private let rowIndex: Int

    static func make(
        textElement: NSTextElement,
        range: NSTextRange?,
        payload: FragmentPayload,
        context: FragmentContext
    ) -> TableRowFragment? {
        guard payload.tableData != nil else { return nil }
        return TableRowFragment(textElement: textElement, range: range, payload: payload, context: context)
    }

    override init(textElement: NSTextElement, range: NSTextRange?, payload: FragmentPayload, context: FragmentContext) {
        let data = payload.tableData ?? TableData(rows: [], alignments: [], delimiterRange: NSRange(location: 0, length: 0))
        self.data = data
        let elementStart: Int
        if let elementRange = textElement.elementRange, let manager = textElement.textContentManager {
            elementStart = manager.offset(from: manager.documentRange.location, to: elementRange.location)
        } else {
            elementStart = payload.sourceRange.location
        }
        self.rowIndex = data.rows.firstIndex { $0.range.contains(offset: elementStart) } ?? -1
        super.init(textElement: textElement, range: range, payload: payload, context: context)
    }

    required init?(coder: NSCoder) { nil }

    override var suppressesText: Bool { true }

    override var overrideHeight: CGFloat? {
        guard row != nil, let layout = layout(), rowIndex < layout.rowHeights.count else { return 0 }
        return layout.rowHeights[rowIndex]
    }

    private var row: TableRow? {
        rowIndex >= 0 && rowIndex < data.rows.count ? data.rows[rowIndex] : nil
    }

    private func layout() -> TableLayout? {
        guard let context, let style = styleSheet, let storage = context.storage else { return nil }
        let width = contentWidth
        let key = TableLayoutKey(
            location: payload.sourceRange.location,
            width: Int((width * 4).rounded()),
            textRevision: context.textRevision
        )
        if let cached = context.tableLayouts[key] { return cached }
        let made = TableLayout.make(data: data, storage: storage,
                                    width: width, style: style)
        context.tableLayouts[key] = made
        return made
    }

    override func drawObject(at point: CGPoint, in cg: CGContext) {
        guard let style = styleSheet, let layout = layout(), let row else { return }
        let rowHeight = rowIndex < layout.rowHeights.count ? layout.rowHeights[rowIndex] : style.lineHeight
        let frame = CGRect(x: point.x, y: point.y, width: max(contentWidth, layout.totalWidth), height: rowHeight)

        if row.isHeader {
            cg.fillRect(frame, color: style.surface.withAlphaComponent(0.62))
        } else if context?.hoveredTableRow == row.range {
            let hoverAlpha: CGFloat = style.theme.appearance == .light ? 0.038 : 0.055
            cg.fillRect(frame, color: style.text.withAlphaComponent(hoverAlpha), radius: 3)
        }

        if layout.isStacked {
            drawStackedRow(row, frame: frame, layout: layout, style: style, in: cg)
            return
        }

        for (index, cell) in row.cells.enumerated() where index < layout.columnX.count {
            let source: NSAttributedString
            if let storage = context?.storage {
                source = TableCellPresentation.attributedContent(for: cell, in: storage, styleSheet: style)
            } else {
                source = NSAttributedString()
            }
            let text = Self.wrappedCell(source, alignment: layout.alignments[index],
                                        isHeader: row.isHeader, style: style, scale: layout.bodyFontScale)
            let cellRect = CGRect(x: frame.minX + layout.columnX[index],
                                  y: frame.minY + RenderMetrics.tableRowPadding,
                                  width: layout.columnWidths[index],
                                  height: frame.height - RenderMetrics.tableRowPadding)
            let visible = text.string.contains("\n") ? text
                : text.clipped(toHeight: cellRect.height, width: cellRect.width)
            cg.drawText(visible, in: cellRect, flipped: true)
        }

        if row.isHeader {
            cg.fillRect(CGRect(x: frame.minX, y: frame.maxY - RenderMetrics.tableRuleWidth,
                               width: frame.width, height: RenderMetrics.tableRuleWidth),
                        color: style.rule)
        }
    }

    static func wrappedCell(
        _ source: NSAttributedString, alignment: NSTextAlignment = .natural, isHeader: Bool = false,
        style: StyleSheet, scale: CGFloat = 1
    ) -> NSAttributedString {
        guard source.length > 0 else { return source }
        let text = NSMutableAttributedString(attributedString: source)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        let whole = NSRange(location: 0, length: text.length)
        text.addAttribute(.paragraphStyle, value: paragraph, range: whole)
        if isHeader {
            applyHeaderTreatment(to: text, style: style, scale: scale)
        } else if scale < 1 {
            applyCellScale(scale, to: text, style: style)
        }
        return text
    }

    private static func applyHeaderTreatment(
        to text: NSMutableAttributedString,
        style: StyleSheet,
        scale: CGFloat
    ) {
        let whole = NSRange(location: 0, length: text.length)
        let label = TableLayout.headerLabel(style: style, scale: scale)
        let size = label.font.pointSize
        text.addAttributes([
            .foregroundColor: style.textSecondary,
            .kern: label.kern,
        ], range: whole)
        text.enumerateAttribute(.font, in: whole) { value, range, _ in
            let font = value as? NSFont ?? style.bodyFont()
            let label = font.isFixedPitch
                ? style.monoFont(size: size)
                : StyleSheet.resized(
                    style.emphasisFont(bold: true, italic: StyleSheet.isItalic(font)), to: size
                )
            text.addAttribute(.font, value: label, range: range)
        }
    }

    private static func applyCellScale(
        _ scale: CGFloat,
        to text: NSMutableAttributedString,
        style: StyleSheet
    ) {
        let whole = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.font, in: whole) { value, range, _ in
            let font = value as? NSFont ?? style.bodyFont()
            text.addAttribute(.font, value: StyleSheet.resized(font, to: font.pointSize * scale), range: range)
        }
    }

    private func drawStackedRow(
        _ row: TableRow,
        frame: CGRect,
        layout: TableLayout,
        style: StyleSheet,
        in cg: CGContext
    ) {
        guard !row.isHeader, let storage = context?.storage else { return }
        let labels = TableLayout.stackedLabels(
            header: data.rows.first(where: \.isHeader).map { header in
                header.cells.map { TableCellPresentation.plainText(for: $0, in: storage) }
            },
            columns: data.columnCount
        )
        var y = frame.minY + RenderMetrics.tableRowPadding

        for (index, cell) in row.cells.enumerated() {
            let label = index < labels.count ? labels[index] : nil
            let field = TableLayout.stackedField(
                hasLabel: label != nil,
                labelWidth: layout.stackedLabelWidth,
                in: frame.width
            )
            let valueX = frame.minX + field.valueOffset
            let valueWidth = field.valueWidth
            let source = TableCellPresentation.attributedContent(for: cell, in: storage, styleSheet: style)
            let value = Self.wrappedCell(source, style: style)
            let attributed = value.string.contains("\n") || TableCellPresentation.containsMath(cell) ? source : nil
            let valueHeight = TableLayout.stackedCellHeight(
                value: value.string, attributed: attributed, width: valueWidth, style: style
            )
            let labelText = label.map { TableLayout.stackedLabel($0, style: style) }
            let labelHeight = labelText.map {
                TableLayout.stackedLabelHeight($0, width: layout.stackedLabelWidth, style: style)
            } ?? style.lineHeight
            let cellHeight = max(valueHeight, labelHeight)

            if let labelText {
                cg.drawText(
                    labelText,
                    in: CGRect(x: frame.minX, y: y + 1,
                               width: layout.stackedLabelWidth, height: labelHeight),
                    flipped: true
                )
            }

            let visible = value.string.contains("\n") ? value
                : value.clipped(toHeight: valueHeight - style.baselineGrid, width: valueWidth)
            cg.drawText(
                visible,
                in: CGRect(x: valueX, y: y, width: valueWidth, height: valueHeight),
                flipped: true
            )
            y += cellHeight
        }

        cg.fillRect(
            CGRect(x: frame.minX, y: frame.maxY - RenderMetrics.tableRuleWidth,
                   width: frame.width, height: RenderMetrics.tableRuleWidth),
            color: style.rule.withAlphaComponent(0.65)
        )
    }
}
