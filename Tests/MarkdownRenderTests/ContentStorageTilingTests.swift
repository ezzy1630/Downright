import AppKit
import Foundation
import Testing

@testable import MarkdownRender

// `MarkdownContentStorage` vends custom TextKit 2 element ranges so grouped
// prose can wrap against the document measure.  The load-bearing invariant is
// that those ranges *tile* `[0, length)`: first starts at 0, each starts where
// the previous ended, and the last ends at the document length.  TextKit
// resumes enumeration from the location the storage returns, so a set that
// covers nothing — a paragraph index built before the text landed produced a
// single `{0, 0}` range for a 5041-character document — or that leaves a gap
// makes `enumerateTextElements` hand back the location it was given.
// `NSTextLayoutManager.ensureLayoutForBounds` then asks for the same location
// forever, and the app hangs on opening any document.

@Suite("Content storage tiling")
@MainActor
struct ContentStorageTilingTests {

    @Test func invalidatingOneVisualObjectKeepsOtherElementIdentities() throws {
        let text = "First.\nImage.\nLast."
        let (content, storage) = Self.makeStorage(text)
        content.configure(paragraphIndex: ParagraphIndex(text: text as NSString),
                          reflowRanges: [], displayMap: .identity)
        func elements() -> [NSTextElement] {
            var result: [NSTextElement] = []
            _ = content.enumerateTextElements(from: nil) { element in
                result.append(element)
                return true
            }
            return result
        }
        let before = elements()
        try #require(before.count == 3)
        content.invalidateElements(in: (text as NSString).range(of: "Image."))
        let after = elements()
        try #require(after.count == 3)
        #expect(after[0] === before[0])
        #expect(after[1] !== before[1])
        #expect(after[2] === before[2])
        #expect(storage.string == text)
        Self.expectTiles(Self.walkElements(content, length: storage.length), length: storage.length)
    }

    @Test("paragraph content and separator partition the element", arguments: ["\n", "\r\n", "\r", "\u{0085}", "\u{2029}"])
    func paragraphMetadataPartitionsElement(separator: String) throws {
        let text = "First" + separator + separator + "Second"
        let (custom, storage) = Self.makeStorage(text)
        custom.configure(paragraphIndex: ParagraphIndex(text: text as NSString),
                         reflowRanges: [], displayMap: .identity)
        let native = NSTextContentStorage()
        native.textStorage = NSTextStorage(string: text)
        let separatorLength = separator.utf16.count
        let expectedSeparators = [
            NSRange(location: "First".utf16.count, length: separatorLength),
            NSRange(location: "First".utf16.count + separatorLength, length: separatorLength),
            NSRange(location: text.utf16.count, length: 0),
        ]
        for content in [custom as NSTextContentStorage, native] {
            var paragraphs: [NSTextParagraph] = []
            _ = content.enumerateTextElements(from: nil) { element in
                if let paragraph = element as? NSTextParagraph { paragraphs.append(paragraph) }
                return true
            }
            #expect(!paragraphs.isEmpty)
            var actualSeparators: [NSRange] = []
            for paragraph in paragraphs {
                let element = try #require(paragraph.elementRange)
                let body = try #require(paragraph.paragraphContentRange)
                let separator = try #require(paragraph.paragraphSeparatorRange)
                let actualSeparator = NSRange(
                    location: content.offset(from: content.documentRange.location, to: separator.location),
                    length: content.offset(from: separator.location, to: separator.endLocation)
                )
                actualSeparators.append(actualSeparator)
                #expect(content.offset(from: element.location, to: body.location) == 0)
                #expect(content.offset(from: body.endLocation, to: separator.location) == 0)
                #expect(content.offset(from: separator.endLocation, to: element.endLocation) == 0)
            }
            if content === custom { #expect(actualSeparators == expectedSeparators) }
        }
        #expect(storage.string == text)
    }

    @Test("forward enumeration at EOF matches native paragraphs", arguments: ["", "First", "First\n", "First\n\n"])
    func endOfDocumentEnumerationMatchesNative(text: String) {
        let (custom, storage) = Self.makeStorage(text)
        custom.configure(paragraphIndex: ParagraphIndex(text: text as NSString),
                         reflowRanges: [], displayMap: .identity)
        let native = NSTextContentStorage()
        native.textStorage = NSTextStorage(string: text)
        func ranges(_ content: NSTextContentStorage) -> [NSRange] {
            var result: [NSRange] = []
            _ = content.enumerateTextElements(from: content.documentRange.endLocation) { element in
                if let range = element.elementRange {
                    result.append(NSRange(
                        location: content.offset(from: content.documentRange.location, to: range.location),
                        length: content.offset(from: range.location, to: range.endLocation)))
                }
                return true
            }
            return result
        }
        #expect(ranges(custom) == ranges(native))
        #expect(storage.string == text)
    }

    private static let wrapped = """
        Alpha beta gamma delta
        epsilon zeta eta theta
        iota kappa lambda

        A second block that stands on its own.
        """

    @Test("an empty paragraph index leaves layout to super instead of vending {0, 0}")
    func emptyParagraphIndexDoesNotTakeOverLayout() {
        let text = Self.wrapped
        let (content, storage) = Self.makeStorage(text)
        content.configure(paragraphIndex: .empty, reflowRanges: [], displayMap: .identity)

        let ranges = Self.walkElements(content, length: storage.length)
        Self.expectTiles(ranges, length: storage.length)
        #expect(ranges.count == Self.physicalElementCount(of: text))
        #expect(ranges.count > 1)
    }

    @Test("a paragraph index from a shorter revision is refused")
    func staleShorterParagraphIndexIsRefused() {
        let text = Self.wrapped
        let (content, storage) = Self.makeStorage(text)
        let stale = ParagraphIndex(text: "Alpha beta gamma delta\n" as NSString)
        #expect(stale.length < storage.length)
        content.configure(paragraphIndex: stale, reflowRanges: [], displayMap: .identity)

        let ranges = Self.walkElements(content, length: storage.length)
        Self.expectTiles(ranges, length: storage.length)
        #expect(ranges.count == Self.physicalElementCount(of: text))
    }

    @Test("a correct index with no reflow tiles as one element per physical paragraph")
    func physicalParagraphsTile() {
        let text = Self.wrapped
        let (content, storage) = Self.makeStorage(text)
        let index = ParagraphIndex(text: text as NSString)
        content.configure(paragraphIndex: index, reflowRanges: [], displayMap: .identity)

        let ranges = Self.walkElements(content, length: storage.length)
        Self.expectTiles(ranges, length: storage.length)
        let physical = (0..<index.starts.count).map { index.range(at: $0) }
        #expect(ranges == physical)
    }

    @Test("a reflow group straddling paragraph boundaries still tiles")
    func straddlingReflowGroupTiles() {
        let text = Self.wrapped as NSString
        let (content, storage) = Self.makeStorage(text as String)
        let index = ParagraphIndex(text: text)

        let start = text.range(of: "beta").location
        let end = text.range(of: "kappa").upperBound
        let group = NSRange(location: start, length: end - start)
        #expect(index.paragraphRange(containing: group.location).location < group.location)
        #expect(index.paragraphRange(containing: group.upperBound - 1).upperBound > group.upperBound)

        content.configure(paragraphIndex: index, reflowRanges: [group], displayMap: .identity)

        let ranges = Self.walkElements(content, length: storage.length)
        Self.expectTiles(ranges, length: storage.length)
        #expect(ranges.contains(group))
    }

    @Test("a trailing newline leaves a zero-length final paragraph that still tiles")
    func trailingNewlineTiles() {
        let text = (Self.wrapped + "\n") as NSString
        let index = ParagraphIndex(text: text)
        #expect(index.range(at: index.starts.count - 1).length == 0)

        let (plain, plainStorage) = Self.makeStorage(text as String)
        plain.configure(paragraphIndex: index, reflowRanges: [], displayMap: .identity)
        Self.expectTiles(Self.walkElements(plain, length: plainStorage.length), length: plainStorage.length)

        let start = text.range(of: "Alpha").location
        let end = text.range(of: "lambda").upperBound
        let group = NSRange(location: start, length: end - start)
        let (grouped, groupedStorage) = Self.makeStorage(text as String)
        grouped.configure(paragraphIndex: index, reflowRanges: [group], displayMap: .identity)
        let ranges = Self.walkElements(grouped, length: groupedStorage.length)
        Self.expectTiles(ranges, length: groupedStorage.length)
        #expect(ranges.contains(group))
    }

    @Test("reverse enumeration at the document origin yields no final paragraph")
    func reverseEnumerationAtOriginStopsAtOrigin() {
        let text = Self.wrapped
        let (content, storage) = Self.makeStorage(text)
        content.configure(
            paragraphIndex: ParagraphIndex(text: text as NSString),
            reflowRanges: [],
            displayMap: .identity
        )
        var delivered = 0
        let resume = content.enumerateTextElements(
            from: content.documentRange.location,
            options: [.reverse]
        ) { _ in
            delivered += 1
            return true
        }
        #expect(delivered == 0)
        #expect(resume === content.documentRange.location)
        #expect(storage.length > 0)
    }

    private static func makeStorage(_ text: String) -> (MarkdownContentStorage, NSTextStorage) {
        let textStorage = NSTextStorage(string: text)
        let content = MarkdownContentStorage()
        content.textStorage = textStorage
        return (content, textStorage)
    }

    private static func physicalElementCount(of text: String) -> Int {
        let content = NSTextContentStorage()
        let storage = NSTextStorage(string: text)
        content.textStorage = storage
        return walkElements(content, length: storage.length).count
    }

    private static func walkElements(
        _ content: NSTextContentStorage,
        length: Int
    ) -> [NSRange] {
        let origin = content.documentRange.location
        var ranges: [NSRange] = []
        var offset = 0
        var steps = 0

        while offset < length {
            steps += 1
            guard steps <= length + 8 else {
                Issue.record("enumeration never reached the end of the document")
                break
            }
            guard let from = content.location(origin, offsetBy: offset) else {
                Issue.record("no text location at offset \(offset)")
                break
            }

            var delivered: NSRange?
            let resume = content.enumerateTextElements(from: from) { element in
                if let range = element.elementRange {
                    delivered = NSRange(
                        location: content.offset(from: origin, to: range.location),
                        length: content.offset(from: range.location, to: range.endLocation)
                    )
                }
                return false
            }

            guard let range = delivered else {
                Issue.record("no element delivered from offset \(offset)")
                break
            }
            ranges.append(range)

            guard let resume else {
                Issue.record("no resume location returned from offset \(offset)")
                break
            }
            let next = content.offset(from: origin, to: resume)
            guard next > offset else {
                Issue.record("enumeration did not advance past offset \(offset) — this is the launch hang")
                break
            }
            offset = next
        }
        return ranges
    }

    private static func expectTiles(
        _ ranges: [NSRange],
        length: Int,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(!ranges.isEmpty, "no element ranges at all", sourceLocation: sourceLocation)
        var cursor = 0
        for range in ranges {
            #expect(
                range.location == cursor,
                "element \(NSStringFromRange(range)) does not start at \(cursor)",
                sourceLocation: sourceLocation
            )
            cursor = range.upperBound
        }
        #expect(cursor == length, "elements end at \(cursor), document is \(length)", sourceLocation: sourceLocation)
    }
}
