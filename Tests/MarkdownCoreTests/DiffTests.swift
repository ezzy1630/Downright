import Foundation
import Testing
@testable import MarkdownCore

@Suite struct ASTDiffTests {

    @Test func firstParseIsWholesale() {
        let doc = MarkdownParser.parse("# A\n")
        #expect(ASTDiff.dirtySet(old: nil, new: doc).isWholesale)
    }

    @Test func identicalTextIsClean() {
        let text = Corpus.kitchenSink
        let a = MarkdownParser.parse(text)
        let b = MarkdownParser.parse(text)
        #expect(ASTDiff.dirtySet(old: a, new: b).isEmpty)
    }

    @Test func normalizationOnlyChangeHasNewSourceCoordinates() throws {
        let old = MarkdownParser.parse("caf\u{E9}\n\nTail")
        let new = MarkdownParser.parse("cafe\u{301}\n\nTail")
        try #require(old.text == new.text)
        #expect(new.length == old.length + 1)
        let dirty = ASTDiff.dirtySet(old: old, new: new)
        #expect(!dirty.isWholesale)
        let first = try #require(new.root.children.first)
        #expect(dirty.ranges == [first.range])
    }

    @Test func editingOneParagraphDirtiesOneBlock() {
        let original = Corpus.manyBlocks(count: 200)
        let edited = original.replacingOccurrences(
            of: "Paragraph number 101 with some words in it.",
            with: "Paragraph number 101 with different words in it."
        )
        #expect(original != edited)

        let old = MarkdownParser.parse(original)
        let new = MarkdownParser.parse(edited)
        let dirty = ASTDiff.dirtySet(old: old, new: new)

        #expect(!dirty.isWholesale)
        #expect(dirty.ranges.count == 1)
        #expect(new.substring(dirty.ranges[0]) == "Paragraph number 101 with different words in it.")
    }

    @Test func insertionNearTheTopStaysLocal() {
        let original = Corpus.manyBlocks(count: 200)
        let edited = original.replacingOccurrences(
            of: "Paragraph number 1 with some words in it.\n",
            with: "Paragraph number 1 with some words in it.\n\nA brand new paragraph.\n"
        )
        let old = MarkdownParser.parse(original)
        let new = MarkdownParser.parse(edited)
        let dirty = ASTDiff.dirtySet(old: old, new: new)

        #expect(!dirty.isWholesale)
        #expect(dirty.ranges.count == 1)
        #expect(new.substring(dirty.ranges[0]) == "A brand new paragraph.")
    }

    @Test func editInsideAListItemDirtiesTheItemNotTheList() {
        let old = MarkdownParser.parse("# H\n\n- one\n- two\n- three\n")
        let new = MarkdownParser.parse("# H\n\n- one\n- TWO\n- three\n")
        let dirty = ASTDiff.dirtySet(old: old, new: new)
        #expect(!dirty.isWholesale)
        #expect(dirty.ranges.count == 1)
        #expect(new.substring(dirty.ranges[0]) == "TWO")
    }

    @Test func togglingTaskMarkerDirtiesTheListItem() {
        let old = MarkdownParser.parse("- [ ] Ship the fix\n")
        let new = MarkdownParser.parse("- [x] Ship the fix\n")
        let dirty = ASTDiff.dirtySet(old: old, new: new)

        #expect(!dirty.isWholesale)
        #expect(dirty.ranges.count == 1)
        #expect(new.substring(dirty.ranges[0]) == "- [x] Ship the fix")
    }

    @Test func blankQuoteMarkerEditDirtiesTheQuote() {
        let old = MarkdownParser.parse("> a\n> b\n>\n")
        let new = MarkdownParser.parse("> a\n> b\n")
        let dirty = ASTDiff.dirtySet(old: old, new: new)
        #expect(!dirty.isWholesale)
        #expect(!dirty.isEmpty)

        let reverse = ASTDiff.dirtySet(old: new, new: old)
        #expect(!reverse.isWholesale)
        #expect(!reverse.isEmpty)
    }

    @Test func majorStructuralChangeGoesWholesale() {
        let old = MarkdownParser.parse(Corpus.manyBlocks(count: 40))
        let new = MarkdownParser.parse("# Completely different\n")
        #expect(ASTDiff.dirtySet(old: old, new: new).isWholesale)
    }

    @Test func dirtyRangesAreAscendingAndDisjoint() {
        let original = Corpus.manyBlocks(count: 60)
        let edited = original
            .replacingOccurrences(of: "Paragraph number 3 ", with: "Paragraph number three ")
            .replacingOccurrences(of: "Paragraph number 44 ", with: "Paragraph number forty-four ")
        let dirty = ASTDiff.dirtySet(
            old: MarkdownParser.parse(original), new: MarkdownParser.parse(edited)
        )
        #expect(dirty.ranges.count == 2)
        #expect(dirty.ranges[0].upperBound <= dirty.ranges[1].location)
    }

    @Test func subtreeHashIgnoresPositionButNotContent() {
        let a = MarkdownParser.parse("# A\n\nalpha\n\nbeta\n")
        let b = MarkdownParser.parse("# A\n\nbeta\n\nalpha\n")
        let aHashes = Set(a.root.children.map(\.subtreeHash))
        let bHashes = Set(b.root.children.map(\.subtreeHash))
        #expect(aHashes == bHashes)

        let c = MarkdownParser.parse("# A\n\nalpha!\n\nbeta\n")
        #expect(Set(c.root.children.map(\.subtreeHash)) != aHashes)
    }

    @Test func containerReconciliationWithShiftedOffsetsDoesNotDirtyUnchangedContainer() {
        let old = MarkdownParser.parse("""
        # Title

        > Quote paragraph 1
        > Quote paragraph 2

        Footer
        """)
        let new = MarkdownParser.parse("""
        # Title

        Inserted preamble line that shifts all offsets downstream.

        > Quote paragraph 1
        > Quote paragraph 2

        Footer
        """)
        let dirty = ASTDiff.dirtySet(old: old, new: new)
        #expect(!dirty.isWholesale)
        #expect(dirty.ranges.count == 1)
        #expect(new.substring(dirty.ranges[0]) == "Inserted preamble line that shifts all offsets downstream.")
    }
}

@Suite struct TextDiffTests {

    @Test func identicalTextHasNoHunks() {
        #expect(TextDiff.hunks(old: Corpus.kitchenSink, new: Corpus.kitchenSink).isEmpty)
    }

    @Test func pureInsertionIsAnInsertHunk() {
        let hunks = TextDiff.hunks(old: "a\nb\n", new: "a\nnew\nb\n")
        #expect(hunks.count == 1)
        #expect(hunks[0].kind == .inserted)
        #expect(("a\nnew\nb\n" as NSString).substring(with: hunks[0].newRange) == "new\n")
        #expect(hunks[0].oldRange.length == 0)
    }

    @Test func pureDeletionIsADeleteHunk() {
        let hunks = TextDiff.hunks(old: "a\ngone\nb\n", new: "a\nb\n")
        #expect(hunks.count == 1)
        #expect(hunks[0].kind == .deleted)
        #expect(("a\ngone\nb\n" as NSString).substring(with: hunks[0].oldRange) == "gone\n")
        #expect(hunks[0].newRange.length == 0)
    }

    @Test func modifiedHunksCarryWordRangesInTheNewText() {
        let old = "The quick brown fox jumps over the lazy dog.\n"
        let new = "The quick red fox leaps over the lazy dog.\n"
        let hunks = TextDiff.hunks(old: old, new: new)
        #expect(hunks.count == 1)
        #expect(hunks[0].kind == .modified)

        let ns = new as NSString
        let words = hunks[0].wordRanges.map { ns.substring(with: $0) }
        #expect(words == ["red", "leaps"])
        for range in hunks[0].wordRanges {
            #expect(range.location >= hunks[0].newRange.location)
            #expect(range.upperBound <= hunks[0].newRange.upperBound)
        }
    }

    @Test func adjacentChangedWordsMergeIntoOneHighlight() {
        let hunks = TextDiff.hunks(old: "one two three four\n", new: "one alpha beta four\n")
        #expect(hunks.count == 1)
        let words = hunks[0].wordRanges.map { ("one alpha beta four\n" as NSString).substring(with: $0) }
        #expect(words == ["alpha beta"])
    }

    @Test func multipleSeparatedEditsProduceSeparateHunks() {
        let old = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let new = old
            .replacingOccurrences(of: "line 3", with: "line three")
            .replacingOccurrences(of: "line 17", with: "line seventeen")
        let hunks = TextDiff.hunks(old: old, new: new)
        #expect(hunks.count == 2)
        #expect(hunks.allSatisfy { $0.kind == .modified })
        #expect(hunks[0].newRange.upperBound <= hunks[1].newRange.location)
    }

    @Test func handlesFiveThousandLinesQuickly() {
        let old = (0..<5000).map { "line number \($0) of the document" }.joined(separator: "\n") + "\n"
        let new = old.replacingOccurrences(
            of: "line number 2500 of the document",
            with: "line number 2500 of the rewritten document"
        )
        let start = Date()
        let hunks = TextDiff.hunks(old: old, new: new)
        let elapsed = Date().timeIntervalSince(start)
        #expect(hunks.count == 1)
        #expect(elapsed < 1.0, "5k-line diff took \(elapsed)s")
    }

    @Test func unrelatedDocumentsDegradeToOneHunkRatherThanHanging() {
        let old = (0..<3000).map { "alpha \($0)" }.joined(separator: "\n")
        let new = (0..<3000).map { "beta \($0)" }.joined(separator: "\n")
        let start = Date()
        let hunks = TextDiff.hunks(old: old, new: new)
        let elapsed = Date().timeIntervalSince(start)
        #expect(!hunks.isEmpty)
        #expect(elapsed < 2.0, "worst-case diff took \(elapsed)s")
    }
}

@Suite struct MyersTests {

    @Test func producesAMinimalScript() {
        let script = Myers.diff([1, 2, 3, 4], [1, 3, 4])
        #expect(script != nil)
        var deletes = 0, inserts = 0, equals = 0
        for step in script! {
            switch step {
            case .delete: deletes += 1
            case .insert: inserts += 1
            case .equal: equals += 1
            }
        }
        #expect(deletes == 1)
        #expect(inserts == 0)
        #expect(equals == 3)
    }

    @Test func handlesEmptyInputs() {
        #expect(Myers.diff([], [1, 2])?.count == 2)
        #expect(Myers.diff([1, 2], [])?.count == 2)
        #expect(Myers.diff([], [])?.isEmpty == true)
    }

    @Test func givesUpBeyondTheDistanceCap() {
        #expect(Myers.diff([1, 2, 3, 4], [5, 6, 7, 8], maxDistance: 2) == nil)
    }

    @Test func trimmedEdgesStillProduceACompleteScript() {
        let old: [UInt64] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
        let new: [UInt64] = [0, 1, 2, 99, 100, 7, 8, 9]
        let script = try! #require(Myers.diff(old, new))
        let deletes = script.filter { if case .delete = $0 { true } else { false } }.count
        let inserts = script.filter { if case .insert = $0 { true } else { false } }.count
        let equals = script.filter { if case .equal = $0 { true } else { false } }.count
        #expect(deletes == 4)
        #expect(inserts == 2)
        #expect(equals == 6)
        var oi = 0, ni = 0
        for step in script {
            switch step {
            case .equal(let o, let n):
                #expect(old[o] == new[n])
                #expect(o == oi)
                #expect(n == ni)
                oi += 1; ni += 1
            case .delete(let o):
                #expect(o == oi); oi += 1
            case .insert(let n):
                #expect(n == ni); ni += 1
            }
        }
        #expect(oi == old.count)
        #expect(ni == new.count)
    }

    @Test func largeDisjointInputsBailWithoutBuildingTheTrace() {
        let old = (0..<4000).map { UInt64($0) }
        let new = (0..<4000).map { UInt64($0 + 1_000_000) }
        let start = Date()
        let result = Myers.diff(old, new)
        #expect(result == nil)
        #expect(Date().timeIntervalSince(start) < 5.0)
    }

    @Test func largeReordersRemainDiffable() {
        let base = (0..<2000).map { "chunk \($0)" }
        let old = (base + Array(base.prefix(500).reversed())).map { FNV.hash($0) }
        let new = (Array(base.prefix(500).reversed()) + base).map { FNV.hash($0) }
        let result = Myers.diff(old, new)
        #expect(result != nil)
    }

    @Test func nearCapDisjointInputsBailWithoutBuildingTheTrace() {
        let count = 2050
        let old = (0..<count).map { UInt64($0) }
        let new = (1..<count).map { UInt64($0 + 1_000_000) } + [0]
        let start = Date()
        let result = Myers.diff(old, new)
        #expect(result == nil)
        #expect(Date().timeIntervalSince(start) < 5.0)
    }
}

@Suite struct BufferedTextDiffTests {
    @Test(arguments: ["\n", "\r", "\r\n"])
    func externalRewriteKeepsSourceRangesAndTrailingLines(_ separator: String) {
        let old = "α😀" + separator + "unchanged" + separator + "old" + separator + "tail"
        let new = "α😀" + separator + "unchanged" + separator + "new" + separator + "tail"
        let hunks = TextDiff.hunks(old: old, new: new)
        #expect(hunks.count == 1)
        #expect(hunks.first?.kind == .modified)
        if let hunk = hunks.first {
            #expect((old as NSString).substring(with: hunk.oldRange) == "old" + separator)
            #expect((new as NSString).substring(with: hunk.newRange) == "new" + separator)
        }
        #expect(TextDiff.hunks(old: "", new: new).first?.newRange == NSRange(location: 0, length: new.utf16.count))
        #expect(TextDiff.hunks(old: old, new: "").first?.oldRange == NSRange(location: 0, length: old.utf16.count))
    }
}
