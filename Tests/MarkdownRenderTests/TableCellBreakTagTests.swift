import AppKit
import MarkdownCore
import Testing

@testable import MarkdownRender

@Suite
@MainActor
struct TableCellBreakTagTests {
    private static let style = StyleSheet(theme: .fallback,
                                          appearance: NSAppearance(named: .aqua) ?? .currentDrawing())

    @Test(arguments: ["<br>", "<br/>", "<br />", "<BR>", "<Br />"])
    func breakTagVariantsStartANewLineInACell(tag: String) throws {
        let source = "| Name | Address |\n|---|---|\n| Janet | Line one\(tag)Line two |\n"
        let (cell, storage) = try bodyCell(source, row: 0, column: 1)
        let presented = TableCellPresentation.plainText(for: cell, in: storage)
        #expect(presented == "Line one\nLine two",
                "Cell \(source.debugDescription) presented \(presented.debugDescription)")
    }

    @Test func adjacentBreakTagsEachProduceANewLine() throws {
        let source = "| Name | Address |\n|---|---|\n| Janet | Line one<br><br>Line two |\n"
        let (cell, storage) = try bodyCell(source, row: 0, column: 1)
        let presented = TableCellPresentation.plainText(for: cell, in: storage)
        #expect(presented == "Line one\n\nLine two",
                "Adjacent breaks presented \(presented.debugDescription)")
    }

    @Test func issueTablePresentsEachBreakAsANewLine() throws {
        let source = """
            | Michael XXX | Ellen\u{2019}s brother |
            | --- | --- |
            | Janet XXX | Ellen\u{2019}s friend<br>111 Street<br>Somewhere, XX<br>Cell: 123-456=7890<br><xxxx@yyy.org> |
            """
        let (cell, storage) = try bodyCell(source, row: 0, column: 1)
        let presented = TableCellPresentation.plainText(for: cell, in: storage)
        #expect(presented == "Ellen\u{2019}s friend\n111 Street\nSomewhere, XX\nCell: 123-456=7890\nxxxx@yyy.org",
                "Presented \(presented.debugDescription)")
    }

    @Test func breakTagInsideCodeStaysLiteral() throws {
        let source = "| A | B |\n|---|---|\n| `<br>` | text |\n"
        let (cell, storage) = try bodyCell(source, row: 0, column: 0)
        let presented = TableCellPresentation.plainText(for: cell, in: storage)
        #expect(presented == "<br>", "Code span presented \(presented.debugDescription)")
    }

    @Test func nonBreakHTMLStaysAsWritten() throws {
        let source = "| A | B |\n|---|---|\n| a <b>bold</b> c | text |\n"
        let (cell, storage) = try bodyCell(source, row: 0, column: 0)
        let presented = TableCellPresentation.plainText(for: cell, in: storage)
        #expect(presented == "a <b>bold</b> c", "Presented \(presented.debugDescription)")
    }

    @Test func breakPaddedMathStillTypesetsWithoutStrayBreaks() throws {
        let source = "| A | B |\n|---|---|\n| $$ <br> x^2 <br> $$ | text |\n"
        let (cell, storage) = try bodyCell(source, row: 0, column: 0)
        let presented = TableCellPresentation.attributedContent(for: cell, in: storage, styleSheet: Self.style)
        #expect(!presented.string.contains("<br"), "Break leaks into \(presented.string.debugDescription)")
        #expect(!presented.string.contains("\n"), "Stray newline in \(presented.string.debugDescription)")
    }

    @Test func brokenCellMeasuresByItsWidestSegment() throws {
        let source = "| Name | Address |\n|---|---|\n| Janet | 111 Street<br>Somewhere, XX |\n"
        let document = MarkdownParser.parse(source)
        let block = try #require(document.root.children.first, "No block parsed")
        guard case .table(let table) = block.content else {
            Issue.record("Not parsed as a table: \(source.debugDescription)")
            return
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.style.bodyFont()]
        let widest = ceil(NSAttributedString(string: "Somewhere, XX", attributes: attributes).size().width) + 2
        let demand = TableLayout.columnDemand(
            rows: table.rows,
            content: TableLayout.Cells(
                text: table.rows.map { row in
                    row.cells.map { TableCellPresentation.plainText(for: $0, in: NSAttributedString(string: source)) }
                },
                typeset: nil),
            columns: table.columnCount, style: Self.style, scale: 1)
        #expect(demand.natural[1] <= widest + 4,
                "Address column wants \(demand.natural[1])pt; widest segment is \(widest)pt")
    }

    @Test func brokenCellRowIsTallerThanSingleLineRow() throws {
        let source = "| Name | Address |\n|---|---|\n| Janet | Line one<br>Line two<br>Line three |\n"
        let document = MarkdownParser.parse(source)
        let block = try #require(document.root.children.first, "No block parsed")
        guard case .table(let table) = block.content else {
            Issue.record("Not parsed as a table: \(source.debugDescription)")
            return
        }
        let layout = TableLayout.make(
            data: table, storage: NSAttributedString(string: source),
            width: 600, style: Self.style)
        #expect(layout.rowHeights.count == 2, "Row heights \(layout.rowHeights)")
        #expect(layout.rowHeights[1] > layout.rowHeights[0],
                "Broken row \(layout.rowHeights) is not taller than the header row")
        #expect(!layout.isStacked, "A fitting broken table stacked")
    }

    @Test func addressRowsKeepTheirLastLines() throws {
        let source = """
            | Michael XXX | Ellen’s brother |
            | --- | --- |
            | Janet XXX | Ellen’s friend<br>111 Street<br>Somewhere, XX<br>Cell: 123-456=7890<br><xxxx@yyy.org> |
            | Mary XXX | Ellen’s friend<br>111 St<br>Elsewhere, SS<br>Home: 987-654-3210<br>Cell: 321=456=7890<br><yyyy@yyy.com> |
            """
        let storage = NSAttributedString(string: source, attributes: [.font: Self.style.bodyFont()])
        let block = try #require(MarkdownParser.parse(source).root.children.first)
        guard case .table(let table) = block.content else { throw TableFixtureError(source: source) }
        let layout = TableLayout.make(data: table, storage: storage, width: 600, style: Self.style)
        try #require(!layout.isStacked)

        for (index, row) in table.rows.enumerated() where !row.isHeader {
            let address = TableCellPresentation.attributedContent(for: row.cells[1], in: storage)
            let visible = address.clipped(
                toHeight: layout.rowHeights[index] - RenderMetrics.tableRowPadding,
                width: layout.columnWidths[1])
            #expect(visible.string == address.string)
        }
    }

    @Test(arguments: [false, true])
    func stackedRowsKeepTheirLastLines(breaksInLabel: Bool) throws {
        let lines = (1...12).map { "Line \($0)" }.joined(separator: "<br>")
        let label = breaksInLabel ? lines : "A long label"
        let value = breaksInLabel ? "Value" : lines
        let source = "| \(label) | Another wide label |\n| --- | --- |\n| \(value) | |"
        let storage = NSAttributedString(string: source, attributes: [.font: Self.style.bodyFont()])
        let block = try #require(MarkdownParser.parse(source).root.children.first)
        guard case .table(let table) = block.content else { throw TableFixtureError(source: source) }
        let layout = TableLayout.make(data: table, storage: storage, width: 125, style: Self.style)
        try #require(layout.isStacked)

        let font = breaksInLabel
            ? NSFont.systemFont(ofSize: max(10, Self.style.bodyFont().pointSize * 0.72), weight: .semibold)
            : Self.style.bodyFont()
        let minimumHeight = 12 * (font.ascender - font.descender)
        #expect(layout.rowHeights[1] >= minimumHeight)
    }

    private func bodyCell(_ source: String, row: Int, column: Int) throws -> (TableCell, NSAttributedString) {
        let document = MarkdownParser.parse(source)
        let block = try #require(document.root.children.first, "No block parsed")
        guard case .table(let table) = block.content else {
            throw TableFixtureError(source: source)
        }
        let cell = try #require(table.bodyRows[row].cells[column], "No cell at \(row),\(column)")
        return (cell, NSAttributedString(string: source))
    }

    private struct TableFixtureError: Error, CustomStringConvertible {
        let source: String
        var description: String { "Not parsed as a table: \(source.debugDescription)" }
    }
}
