import Foundation
import MarkdownCore
import Testing

struct TearSecondTableRegressionTests {
    @Test func insertingAColumnPreservesTrailingWhitespaceWithoutCreatingAnExtraCell() throws {
        let source = "|a|b| \n|---|---| \n|c|d| \n"
        let parsed = MarkdownParser.parse(source)
        let proposal = try #require(TableEditing.proposal(
            parsed, operation: .insertColumn(index: 1, header: "x", cells: ["y"])
        ), "the two-column table allows a middle insertion")
        let output = try #require(proposal.applying(to: source), "the proposal applies to its own source")
        let result = MarkdownParser.parse(output)
        guard let block = result.root.children.first, case .table(let table) = block.content else {
            Issue.record("inserting a column must leave a parseable table")
            return
        }
        #expect(table.columnCount == 3, "trailing whitespace must not become a fourth column")
        #expect(output.split(separator: "\n").allSatisfy { $0.hasSuffix("| ") },
                "the spaces after existing closing pipes stay outside cells")
    }

    @Test func movingAColumnKeepsAQuotedTableInsideItsQuote() throws {
        let source = "> a | b\n> --- | ---\n> c | d\n"
        let parsed = MarkdownParser.parse(source)
        let proposal = try #require(TableEditing.proposal(
            parsed, operation: .moveColumn(from: 0, to: 1)
        ), "the quoted two-column table allows a move")
        let output = try #require(proposal.applying(to: source), "the proposal applies to its own source")
        #expect(output.split(separator: "\n").allSatisfy { $0.hasPrefix("> ") },
                "every row and the delimiter retain their quote prefix")
        let result = MarkdownParser.parse(output)
        let block = try #require(result.root.children.first?.children.first, "the original block quote still has a child")
        guard case .table = block.content else {
            Issue.record("the moved table must still parse inside the block quote")
            return
        }
    }

    @Test func realigningAQuotedTableDoesNotIncreaseItsQuoteDepth() throws {
        let source = "> |a|b|\n> |---|---|\n> |c|d|\n"
        let parsed = MarkdownParser.parse(source)
        let table = try #require(parsed.root.children.first?.children.first, "the quote contains a table")
        let edits = Restructure.realignTable(parsed, tableRange: table.range)
        try #require(!edits.isEmpty, "the compact rows need alignment")
        let output = edits.applied(to: source)
        #expect(output.split(separator: "\n").allSatisfy { $0.hasPrefix("> |") },
                "realigning every row retains exactly one layer of quoting")
        let result = MarkdownParser.parse(output)
        let block = try #require(result.root.children.first?.children.first, "the formatted quote still has a child")
        guard case .table = block.content else {
            Issue.record("realigning must preserve a table at the original quote depth")
            return
        }
    }

    @Test func smartPasteDoesNotEscapeTheClosingBracketAfterABackslash() throws {
        let source = try #require(SmartPaste.linkified(selection: "folder\\", url: "https://example.com"),
                                  "a normal HTTPS URL can be pasted onto the selection")
        let parsed = MarkdownParser.parse(source)
        let span = try #require(parsed.root.children.first?.inlines.first, "smart paste produces an inline")
        guard case .link(let destination, _) = span.kind else {
            Issue.record("a selected phrase ending in a backslash must still become a link")
            return
        }
        #expect(destination == "https://example.com", "smart paste keeps the pasted URL")
    }

    @Test func smartPasteKeepsTheSelectionsOwnEscapes() {
        #expect(SmartPaste.linkified(selection: #"a\*b\*"#, url: "https://example.com") == #"[a\*b\*](https://example.com)"#,
                "doubling these backslashes would turn literal asterisks into emphasis")
        #expect(SmartPaste.linkified(selection: #"folder\\"#, url: "https://example.com") == #"[folder\\](https://example.com)"#,
                "an escaped backslash already leaves the closing bracket alone")
    }

    @Test(arguments: ["  |a|b|\n  |---|---|\n  |c|d|\n", "- x\n\n  |a|b|\n  |---|---|\n  |c|d|\n", "> > |a|b|\n> > |---|---|\n> > |c|d|\n"])
    func realigningAnIndentedTableKeepsEveryRowWhereItWas(_ source: String) throws {
        func tables(_ block: MDBlock) -> [MDBlock] {
            if case .table = block.content { return [block] }
            return block.children.flatMap(tables)
        }
        let parsed = MarkdownParser.parse(source)
        let table = try #require(tables(parsed.root).first, "the source contains a table")
        let output = Restructure.realignTable(parsed, tableRange: table.range).applied(to: source)
        func prefix(_ line: Substring) -> Substring { line.prefix { $0 != "|" } }
        #expect(output.split(separator: "\n").map { String(prefix($0)) } == source.split(separator: "\n").map { String(prefix($0)) })
        #expect(tables(MarkdownParser.parse(output).root).count == 1, "the table still parses")
    }
}
