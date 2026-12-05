import AppKit
import MarkdownCore

enum TableCellPresentation {
    static func attributedContent(
        for cell: TableCell,
        in storage: NSAttributedString
    ) -> NSAttributedString {
        guard cell.contentRange.length > 0,
              cell.contentRange.upperBound <= storage.length else {
            return NSAttributedString()
        }

        let content = NSMutableAttributedString(
            attributedString: storage.attributedSubstring(from: cell.contentRange)
        )
        let markers = markerRanges(in: cell.inlines)
            .compactMap { marker -> NSRange? in
                let intersection = NSIntersectionRange(marker, cell.contentRange)
                guard intersection.length > 0 else { return nil }
                return NSRange(
                    location: intersection.location - cell.contentRange.location,
                    length: intersection.length
                )
            }
            .sorted { $0.location > $1.location }
        for marker in markers where marker.upperBound <= content.length {
            content.deleteCharacters(in: marker)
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

        let gaps = RenderMetrics.tableColumnGap * CGFloat(columns - 1)
        let available = max(1, width - gaps)
        let floor = min(28, available / CGFloat(columns))

        var scale: CGFloat = 1
        var demand = columnDemand(rows: data.rows, cellText: cellText, columns: columns,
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
                let tighter = columnDemand(rows: data.rows, cellText: cellText, columns: columns,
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
           !fitsWithoutClipping(rows: data.rows, cellText: cellText, widths: widths,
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
                        let hasLabel = entry.offset < labels.count && labels[entry.offset] != nil
                        return partial + stackedCellHeight(
                            value: entry.element,
                            width: stackedField(hasLabel: hasLabel,
                                                labelWidth: stackedLabelWidth,
                                                in: width).valueWidth,
                            font: style.bodyFont(),
                            style: style
                        )
                    }
                rowHeights.append(RenderMetrics.snap(
                    cellsHeight + RenderMetrics.tableRowPadding * 2,
                    grid: max(1, style.baselineGrid)
                ))
                continue
            }
            var lines: CGFloat = 1
            for (index, value) in cellText[rowIndex].enumerated() where index < widths.count {
                let rect = (value as NSString).boundingRect(
                    with: CGSize(width: widths[index], height: style.lineHeight * 3),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: row.isHeader ? headerAttributes : cellAttributes
                )
                lines = max(lines, min(3, ceil(rect.height / max(1, style.lineHeight))))
            }
            rowHeights.append(RenderMetrics.snap(style.lineHeight * lines + RenderMetrics.tableRowPadding * 2,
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

    static func columnDemand(
        rows: [TableRow],
        cellText: [[String]],
        columns: Int,
        style: StyleSheet,
        scale: CGFloat,
        prose: [[Bool]]? = nil
    ) -> ColumnDemand {
        let measurementSafety: CGFloat = 2
        var natural = [CGFloat](repeating: 0, count: columns)
        var minimums = [CGFloat](repeating: 0, count: columns)
        var verdicts = prose ?? cellText.map { [Bool](repeating: false, count: $0.count) }
        let decide = prose == nil
        let proseWidth = style.averageCharacterWidth * proseCharacters
        let cellAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont(style: style, scale: scale)]
        let headerAttributes = self.headerAttributes(style: style, scale: scale)
        for (rowIndex, row) in rows.enumerated() where rowIndex < cellText.count {
            let attributes = row.isHeader ? headerAttributes : cellAttributes
            for (index, text) in cellText[rowIndex].enumerated() where index < columns {
                let measured = ceil(
                    NSAttributedString(string: text, attributes: attributes).size().width
                ) + measurementSafety
                natural[index] = max(natural[index], measured)
                let hasVerdict = rowIndex < verdicts.count && index < verdicts[rowIndex].count
                if decide, hasVerdict { verdicts[rowIndex][index] = measured > proseWidth }
                guard hasVerdict, verdicts[rowIndex][index] else {
                    minimums[index] = max(minimums[index], measured)
                    continue
                }
                let longestToken = text
                    .split(whereSeparator: \.isWhitespace)
                    .map {
                        ceil(NSAttributedString(string: String($0), attributes: attributes).size().width)
                            + measurementSafety
                    }
                    .max() ?? 0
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
        let cap = style.lineHeight * 3 + 0.5
        let cellAttributes: [NSAttributedString.Key: Any] = [.font: bodyFont(style: style, scale: scale)]
        let headerAttributes = self.headerAttributes(style: style, scale: scale)
        for (rowIndex, row) in rows.enumerated() where rowIndex < cellText.count {
            for (index, value) in cellText[rowIndex].enumerated()
            where index < widths.count && !value.isEmpty {
                let rect = (value as NSString).boundingRect(
                    with: CGSize(width: widths[index], height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: row.isHeader ? headerAttributes : cellAttributes
                )
                if rect.height > cap { return false }
            }
        }
        return true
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

    static func stackedCellHeight(
        value: String,
        width: CGFloat,
        font: NSFont,
        style: StyleSheet
    ) -> CGFloat {
        let rect = (value as NSString).boundingRect(
            with: CGSize(width: width, height: style.lineHeight * 4),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let lines = min(CGFloat(4), max(1, ceil(rect.height / max(1, style.lineHeight))))
        return lines * style.lineHeight + style.baselineGrid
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
                source = TableCellPresentation.attributedContent(for: cell, in: storage)
            } else {
                source = NSAttributedString()
            }
            let text = NSMutableAttributedString(attributedString: source)
            guard text.length > 0 else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = layout.alignments[index]
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.firstLineHeadIndent = 0
            paragraph.headIndent = 0
            let whole = NSRange(location: 0, length: text.length)
            text.addAttribute(.paragraphStyle, value: paragraph, range: whole)
            if row.isHeader {
                Self.applyHeaderTreatment(to: text, style: style, scale: layout.bodyFontScale)
            } else if layout.bodyFontScale < 1 {
                Self.applyCellScale(layout.bodyFontScale, to: text, style: style)
            }
            let cellRect = CGRect(x: frame.minX + layout.columnX[index],
                                  y: frame.minY + RenderMetrics.tableRowPadding,
                                  width: layout.columnWidths[index],
                                  height: frame.height - RenderMetrics.tableRowPadding)
            let visible = text.clipped(
                toHeight: cellRect.height,
                width: layout.columnWidths[index])
            cg.drawText(visible, in: cellRect, flipped: true)
        }

        if row.isHeader {
            cg.fillRect(CGRect(x: frame.minX, y: frame.maxY - RenderMetrics.tableRuleWidth,
                               width: frame.width, height: RenderMetrics.tableRuleWidth),
                        color: style.rule)
        }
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
            let value = NSMutableAttributedString(
                attributedString: TableCellPresentation.attributedContent(for: cell, in: storage)
            )
            let valueString = value.string
            let cellHeight = TableLayout.stackedCellHeight(
                value: valueString,
                width: valueWidth,
                font: style.bodyFont(),
                style: style
            )

            if let label {
                let labelParagraph = NSMutableParagraphStyle()
                labelParagraph.lineBreakMode = .byTruncatingTail
                let labelText = NSAttributedString(string: label, attributes: [
                    .font: NSFont.systemFont(ofSize: max(10, style.bodyFont().pointSize * 0.72), weight: .semibold),
                    .foregroundColor: style.textSecondary,
                    .kern: style.bodyFont().pointSize * 0.045,
                    .paragraphStyle: labelParagraph,
                ])
                cg.drawText(
                    labelText,
                    in: CGRect(x: frame.minX, y: y + 1,
                               width: layout.stackedLabelWidth, height: style.lineHeight),
                    flipped: true
                )
            }

            if value.length > 0 {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byWordWrapping
                value.addAttribute(.paragraphStyle, value: paragraph,
                                   range: NSRange(location: 0, length: value.length))
                let visible = value.clipped(
                    toHeight: cellHeight - style.baselineGrid, width: valueWidth)
                cg.drawText(
                    visible,
                    in: CGRect(x: valueX, y: y, width: valueWidth, height: cellHeight),
                    flipped: true
                )
            }
            y += cellHeight
        }

        cg.fillRect(
            CGRect(x: frame.minX, y: frame.maxY - RenderMetrics.tableRuleWidth,
                   width: frame.width, height: RenderMetrics.tableRuleWidth),
            color: style.rule.withAlphaComponent(0.65)
        )
    }
}
