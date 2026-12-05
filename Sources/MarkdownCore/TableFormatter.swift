import Foundation


enum TableFormatter {
    struct Model {
        var rows: [[String]]
        var alignments: [TableAlignment]
        var indent: String
        var lineTerminators: [String] = []
        var columnCount: Int { Swift.max(alignments.count, rows.map(\.count).max() ?? 0) }
    }

    static func model(of table: TableData, in text: NSString) -> Model {
        let indent = table.rows.first.map { row -> String in
            String(text.substring(with: NSRange(
                location: text.lineStart(before: row.range.location),
                length: row.range.location - text.lineStart(before: row.range.location)
            )).prefix { $0 == " " || $0 == "\t" || $0 == ">" })
        } ?? ""
        let rows = table.rows.map { row in
            row.cells.map { text.substring(with: $0.range).trimmingCharacters(in: .whitespaces) }
        }
        return Model(
            rows: rows, alignments: table.alignments, indent: indent,
            lineTerminators: lineTerminators(of: table, in: text)
        )
    }

    private static func lineTerminators(of table: TableData, in text: NSString) -> [String] {
        let range = sourceRange(of: table, fallback: NSRange(location: 0, length: 0))
        var terminators: [String] = []
        var offset = range.location
        while offset < range.upperBound {
            let lineEnd = min(text.length, text.lineEnd(after: offset))
            var contentEnd = lineEnd
            if contentEnd > offset, text.character(at: contentEnd - 1) == 0x0A { contentEnd -= 1 }
            if contentEnd > offset, text.character(at: contentEnd - 1) == 0x0D { contentEnd -= 1 }
            terminators.append(text.substring(with: NSRange(
                location: contentEnd, length: max(0, lineEnd - contentEnd)
            )))
            offset = lineEnd
        }
        return terminators
    }

    static func render(_ model: Model) -> String {
        let columns = model.columnCount
        guard columns > 0, !model.rows.isEmpty else { return "" }

        var widths = [Int](repeating: 3, count: columns)
        for row in model.rows {
            for (index, cell) in row.enumerated() where index < columns {
                widths[index] = Swift.max(widths[index], displayWidth(cell))
            }
        }

        var lines: [String] = []
        lines.append(renderRow(model.rows[0], widths: widths, alignments: model.alignments, indent: model.indent))
        lines.append(renderDelimiter(widths: widths, alignments: model.alignments, indent: model.indent))
        for row in model.rows.dropFirst() {
            lines.append(renderRow(row, widths: widths, alignments: model.alignments, indent: model.indent))
        }
        var out = ""
        for (index, line) in lines.enumerated() {
            out += line
            if index < lines.count - 1 {
                let captured = model.lineTerminators.indices.contains(index)
                    ? model.lineTerminators[index]
                    : ""
                out += captured.isEmpty ? "\n" : captured
            }
        }
        return out
    }

    private static func renderRow(
        _ cells: [String], widths: [Int], alignments: [TableAlignment], indent: String
    ) -> String {
        var out = indent + "|"
        for index in widths.indices {
            let cell = index < cells.count ? cells[index] : ""
            let alignment = index < alignments.count ? alignments[index] : .none
            out += " " + pad(cell, to: widths[index], alignment: alignment) + " |"
        }
        return out
    }

    private static func renderDelimiter(
        widths: [Int], alignments: [TableAlignment], indent: String
    ) -> String {
        var out = indent + "|"
        for index in widths.indices {
            let width = widths[index]
            let alignment = index < alignments.count ? alignments[index] : .none
            switch alignment {
            case .none: out += " " + String(repeating: "-", count: width) + " |"
            case .left: out += " :" + String(repeating: "-", count: width - 1) + " |"
            case .right: out += " " + String(repeating: "-", count: width - 1) + ": |"
            case .center: out += " :" + String(repeating: "-", count: width - 2) + ": |"
            }
        }
        return out
    }

    private static func pad(_ cell: String, to width: Int, alignment: TableAlignment) -> String {
        let slack = width - displayWidth(cell)
        guard slack > 0 else { return cell }
        switch alignment {
        case .right:
            return String(repeating: " ", count: slack) + cell
        case .center:
            let left = slack / 2
            return String(repeating: " ", count: left) + cell + String(repeating: " ", count: slack - left)
        case .none, .left:
            return cell + String(repeating: " ", count: slack)
        }
    }

    private static func displayWidth(_ cell: String) -> Int { cell.count }

    static func sourceRange(of table: TableData, fallback: NSRange) -> NSRange {
        guard let first = table.rows.first?.range else {
            return table.delimiterRange.length > 0 ? table.delimiterRange : fallback
        }
        var range = first
        for row in table.rows.dropFirst() { range = range.union(row.range) }
        if table.delimiterRange.length > 0 { range = range.union(table.delimiterRange) }
        return range
    }
}
