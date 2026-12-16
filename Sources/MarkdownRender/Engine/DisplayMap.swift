import Foundation
import MarkdownTextKitBridge

//   * **TextKit offsets** — what TextKit 2 reports back.  When the layout
//     manager resolves a point or a caret inside a substituted paragraph it
//     forms the location as
//     `contentManager.location(element.elementRange.location, offsetBy: i)`
//     where `i` indexes the *substituted* string.  So a TextKit offset is
//     "source offset of the paragraph start, plus the display index inside
//     it".  It is neither a source offset nor a document-wide display offset.

public struct ParagraphIndex: Sendable, Equatable {
    public let starts: [Int]
    public let length: Int

    public init(starts: [Int], length: Int) {
        self.starts = starts.isEmpty ? [0] : starts
        self.length = length
    }

    public static let empty = ParagraphIndex(starts: [0], length: 0)

    public init(text: NSString) {
        let length = text.length
        let capacity = length / 24 + 8
        var required = 0
        var starts = [Int](unsafeUninitializedCapacity: capacity) { buffer, initialized in
            required = DRParagraphStarts(text as CFString, buffer.baseAddress, capacity)
            initialized = Swift.min(required, capacity)
        }
        if required > capacity {
            starts = [Int](unsafeUninitializedCapacity: required) { buffer, initialized in
                initialized = DRParagraphStarts(text as CFString, buffer.baseAddress, required)
            }
        }
        self.init(starts: starts, length: length)
    }

    public func index(containing offset: Int) -> Int {
        if offset <= 0 { return 0 }
        var lo = 0, hi = starts.count - 1, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return best
    }

    public func end(ofParagraphAt index: Int) -> Int {
        index + 1 < starts.count ? starts[index + 1] : length
    }

    public func range(at index: Int) -> NSRange {
        let s = starts[index]
        return NSRange(location: s, length: end(ofParagraphAt: index) - s)
    }

    public func paragraphRange(containing offset: Int) -> NSRange {
        range(at: index(containing: offset))
    }
}

public enum RangeSet {
    public static func normalized(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges.filter { $0.length > 0 } }
        let sorted = ranges.filter { $0.length > 0 }.sorted {
            $0.location == $1.location ? $0.length < $1.length : $0.location < $1.location
        }
        var out: [NSRange] = []
        out.reserveCapacity(sorted.count)
        for r in sorted {
            if var last = out.last, r.location <= last.upperBound {
                if r.upperBound > last.upperBound {
                    last.length = r.upperBound - last.location
                    out[out.count - 1] = last
                }
            } else {
                out.append(r)
            }
        }
        return out
    }

    public static func disjoint(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges.filter { $0.length > 0 } }
        let sorted = ranges.filter { $0.length > 0 }.sorted {
            $0.location == $1.location ? $0.length < $1.length : $0.location < $1.location
        }
        var out: [NSRange] = []
        out.reserveCapacity(sorted.count)
        for r in sorted {
            guard var last = out.last else {
                out.append(r)
                continue
            }
            if r.location < last.upperBound {
                if r.upperBound > last.upperBound {
                    last.length = r.upperBound - last.location
                    out[out.count - 1] = last
                }
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// End of a paragraph's content, i.e. the paragraph range minus its
    /// terminator.
    public static func contentEnd(ofParagraph range: NSRange, text: NSString) -> Int {
        var e = Swift.min(range.upperBound, text.length)
        guard e > range.location else { return range.location }
        let last = text.character(at: e - 1)
        if last == 0x0A || last == 0x0D || last == 0x0085 || last == 0x2028 || last == 0x2029 {
            e -= 1
            if last == 0x0A, e > range.location, text.character(at: e - 1) == 0x0D { e -= 1 }
        }
        return e
    }

    public static func intersecting(_ ranges: [NSRange], _ window: NSRange) -> [NSRange] {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].upperBound <= window.location { lo = mid + 1 } else { hi = mid }
        }
        var out: [NSRange] = []
        for r in ranges[lo...] {
            if r.location >= window.upperBound { break }
            let lo = Swift.max(r.location, window.location)
            let hi = Swift.min(r.upperBound, window.upperBound)
            if hi > lo { out.append(NSRange(location: lo, length: hi - lo)) }
        }
        return out
    }

    /// `ranges` minus `removed`.  Both normalised.
    public static func subtracting(_ removed: [NSRange], from ranges: [NSRange]) -> [NSRange] {
        guard !removed.isEmpty else { return ranges }
        var out: [NSRange] = []
        var next = 0
        for range in ranges {
            var start = range.location
            while next < removed.count, removed[next].upperBound <= start { next += 1 }
            var index = next
            while index < removed.count, removed[index].location < range.upperBound {
                if removed[index].location > start {
                    out.append(NSRange(location: start, length: removed[index].location - start))
                }
                start = Swift.max(start, removed[index].upperBound)
                index += 1
            }
            if start < range.upperBound {
                out.append(NSRange(location: start, length: range.upperBound - start))
            }
        }
        return out
    }

    public static func covers(_ ranges: [NSRange], _ offset: Int) -> Bool {
        var lo = 0, hi = ranges.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = ranges[mid]
            if offset < r.location { hi = mid - 1 }
            else if offset >= r.upperBound { lo = mid + 1 }
            else { return true }
        }
        return false
    }

}

struct SourceEditProjection: Sendable {
    let edit: NSRange
    let invalidatedRange: NSRange
    let delta: Int

    init(edit: NSRange, insertedLength: Int, oldParagraphs: ParagraphIndex) {
        let location = Swift.max(0, Swift.min(edit.location, oldParagraphs.length))
        let end = Swift.max(location, Swift.min(edit.upperBound, oldParagraphs.length))
        self.edit = NSRange(location: location, length: end - location)
        let first = oldParagraphs.index(containing: location)
        let last = oldParagraphs.index(containing: Swift.max(location, end - 1))
        invalidatedRange = NSUnionRange(
            oldParagraphs.range(at: first),
            oldParagraphs.range(at: last)
        )
        delta = insertedLength - edit.length
    }

    func project(_ range: NSRange) -> NSRange? {
        if range.upperBound <= invalidatedRange.location { return range }
        if range.location >= invalidatedRange.upperBound {
            return NSRange(location: range.location + delta, length: range.length)
        }
        return nil
    }

    func projectUnchanged(_ range: NSRange) -> NSRange? {
        if range.upperBound <= edit.location { return range }
        if range.location >= edit.upperBound {
            return NSRange(location: range.location + delta, length: range.length)
        }
        return nil
    }

    func projectContainer(_ range: NSRange, preservingStructure: Bool) -> NSRange? {
        if range.upperBound <= edit.location { return range }
        if range.location >= edit.upperBound {
            return NSRange(location: range.location + delta, length: range.length)
        }
        guard preservingStructure,
              edit.location > range.location,
              edit.upperBound < range.upperBound,
              range.length + delta > 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length + delta)
    }
}

public struct DisplaySubstitution: Equatable {
    private enum Content: Equatable {
        case omitted
        case attributed(NSAttributedString)
        case sourceStyledWordJoiners
    }

    private var content: Content
    public var sourceRange: NSRange
    public var displayLength: Int
    public var replacement: NSAttributedString? {
        get {
            if case .attributed(let string) = content { return string }
            return nil
        }
        set { content = newValue.map(Content.attributed) ?? .omitted }
    }
    public var isHidden: Bool
    public var isHardWrapReflow: Bool
    public var preservesSourceOffsets: Bool

    public init(
        sourceRange: NSRange,
        displayLength: Int,
        replacement: NSAttributedString? = nil,
        isHidden: Bool = false,
        isHardWrapReflow: Bool = false,
        preservesSourceOffsets: Bool = false
    ) {
        self.sourceRange = sourceRange
        self.displayLength = displayLength
        self.content = replacement.map(Content.attributed) ?? .omitted
        self.isHidden = isHidden
        self.isHardWrapReflow = isHardWrapReflow
        self.preservesSourceOffsets = preservesSourceOffsets
    }

    public static func hide(_ range: NSRange) -> DisplaySubstitution {
        DisplaySubstitution(sourceRange: range, displayLength: 0, replacement: nil, isHidden: true)
    }

    static func sourceStyledHidden(_ range: NSRange) -> DisplaySubstitution {
        var substitution = DisplaySubstitution(
            sourceRange: range, displayLength: range.length,
            isHidden: true, preservesSourceOffsets: true)
        substitution.content = .sourceStyledWordJoiners
        return substitution
    }

    fileprivate var hasValidReplacementLength: Bool {
        switch content {
        case .omitted: return displayLength == 0
        case .attributed(let string): return string.length == displayLength
        case .sourceStyledWordJoiners: return displayLength == sourceRange.length
        }
    }

    public func resolvedReplacement(in storage: NSAttributedString) -> NSAttributedString? {
        switch content {
        case .omitted: return nil
        case .attributed(let string): return string
        case .sourceStyledWordJoiners:
            let joiners = String(repeating: "\u{2060}", count: max(0, sourceRange.length))
            let offset = sourceRange.location
            guard offset >= 0, offset < storage.length else {
                return NSAttributedString(string: joiners)
            }
            // Preserve Foundation's own attribute dictionary without a Swift
            // dictionary round trip. Only a requested paragraph pays this cost.
            let styled = NSMutableAttributedString(attributedString:
                storage.attributedSubstring(from: NSRange(location: offset, length: 1)))
            styled.replaceCharacters(in: NSRange(location: 0, length: 1), with: joiners)
            return styled
        }
    }

    public static func replace(_ range: NSRange, with string: NSAttributedString) -> DisplaySubstitution {
        DisplaySubstitution(sourceRange: range, displayLength: string.length, replacement: string)
    }

    public static func replaceHidden(_ range: NSRange, with string: NSAttributedString) -> DisplaySubstitution {
        DisplaySubstitution(
            sourceRange: range,
            displayLength: string.length,
            replacement: string,
            isHidden: true,
            preservesSourceOffsets: true
        )
    }

    public static func replaceHardWrap(_ range: NSRange, with string: NSAttributedString) -> DisplaySubstitution {
        DisplaySubstitution(
            sourceRange: range,
            displayLength: string.length,
            replacement: string,
            isHardWrapReflow: true,
            preservesSourceOffsets: true
        )
    }
}

public struct DisplayMap {
    public let paragraphs: ParagraphIndex
    private let base: [DisplaySubstitution]
    let stylesHiddenMarkersFromSource: Bool
    private let firstInParagraph: [Int]
    private let overrideParagraph: Int?
    private let overrideEntries: [DisplaySubstitution]
    private let normalizedBaseHiddenRanges: [NSRange]

    public static let identity = DisplayMap(paragraphs: .empty, substitutions: [])

    public init(paragraphs: ParagraphIndex, substitutions: [DisplaySubstitution]) {
        self.paragraphs = paragraphs
        self.stylesHiddenMarkersFromSource = false
        if substitutions.isEmpty {
            self.base = []
            self.normalizedBaseHiddenRanges = []
            self.firstInParagraph = []
            self.overrideParagraph = nil
            self.overrideEntries = []
            return
        }

        let ordered = DisplayMap.ordered(substitutions)
        var filtered: [DisplaySubstitution]?
        var acceptedCount = 0
        func reject(at index: Int) {
            if filtered == nil { filtered = Array(ordered[..<index]) }
        }
        var first = [Int](repeating: 0, count: paragraphs.starts.count + 1)
        var seen = [Bool](repeating: false, count: paragraphs.starts.count + 1)
        var paragraph = 0
        var lastEnd = 0

        for (index, sub) in ordered.enumerated() {
            let range = sub.sourceRange
            guard range.length > 0,
                  range.location >= lastEnd,
                  range.upperBound <= paragraphs.length,
                  sub.displayLength >= 0,
                  sub.hasValidReplacementLength else {
                reject(at: index)
                continue
            }
            while paragraph + 1 < paragraphs.starts.count, paragraphs.starts[paragraph + 1] <= range.location {
                paragraph += 1
            }
            guard range.upperBound <= paragraphs.end(ofParagraphAt: paragraph) else {
                reject(at: index)
                continue
            }
            if !seen[paragraph] {
                seen[paragraph] = true
                first[paragraph] = acceptedCount
            }
            filtered?.append(sub)
            acceptedCount += 1
            lastEnd = range.upperBound
        }
        let kept = filtered ?? ordered
        self.base = kept
        self.normalizedBaseHiddenRanges = kept.compactMap { sub in
            sub.isHidden ? sub.sourceRange : nil
        }

        var running = kept.count
        for p in stride(from: paragraphs.starts.count - 1, through: 0, by: -1) {
            if seen[p] { running = first[p] } else { first[p] = running }
        }
        first[paragraphs.starts.count] = kept.count
        self.firstInParagraph = first
        self.overrideParagraph = nil
        self.overrideEntries = []
    }

    private init(
        paragraphs: ParagraphIndex,
        base: [DisplaySubstitution],
        firstInParagraph: [Int],
        overrideParagraph: Int?,
        overrideEntries: [DisplaySubstitution],
        normalizedBaseHiddenRanges: [NSRange],
        stylesHiddenMarkersFromSource: Bool = false
    ) {
        self.stylesHiddenMarkersFromSource = stylesHiddenMarkersFromSource
        self.paragraphs = paragraphs
        self.base = base
        self.firstInParagraph = firstInParagraph
        self.overrideParagraph = overrideParagraph
        self.overrideEntries = overrideEntries
        self.normalizedBaseHiddenRanges = normalizedBaseHiddenRanges
    }

    func stylingHiddenMarkersFromSource() -> DisplayMap {
        DisplayMap(
            paragraphs: paragraphs, base: base, firstInParagraph: firstInParagraph,
            overrideParagraph: overrideParagraph, overrideEntries: overrideEntries,
            normalizedBaseHiddenRanges: normalizedBaseHiddenRanges,
            stylesHiddenMarkersFromSource: true
        )
    }

    func hasSameSubstitutions(as other: DisplayMap) -> Bool {
        if stylesHiddenMarkersFromSource == other.stylesHiddenMarkersFromSource,
           base == other.base {
            return [overrideParagraph, other.overrideParagraph].compactMap { $0 }.allSatisfy { p in
                entries(inParagraphAt: p).elementsEqual(other.entries(inParagraphAt: p))
            }
        }
        return substitutions == other.substitutions
    }

    func projectingStableTopology(
        paragraphs newParagraphs: ParagraphIndex,
        substitutions: [DisplaySubstitution],
        hiddenRanges: [NSRange]
    ) -> DisplayMap {
        guard overrideParagraph == nil,
              newParagraphs.starts.count == paragraphs.starts.count,
              substitutions.count == base.count else {
            return DisplayMap(paragraphs: newParagraphs, substitutions: substitutions)
        }
        return DisplayMap(
            paragraphs: newParagraphs,
            base: Self.ordered(substitutions),
            firstInParagraph: firstInParagraph,
            overrideParagraph: nil,
            overrideEntries: [],
            normalizedBaseHiddenRanges: hiddenRanges
        )
    }

    public func replacingParagraph(containing offset: Int, with entries: [DisplaySubstitution]) -> DisplayMap {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        guard overrideParagraph == nil || overrideParagraph == p else { return self }
        let bounds = paragraphs.range(at: p)
        var previousEnd = bounds.location
        for entry in entries {
            let r = entry.sourceRange
            guard r.length > 0, r.location >= previousEnd, r.upperBound <= bounds.upperBound else { return self }
            previousEnd = r.upperBound
        }
        return DisplayMap(paragraphs: paragraphs, base: base, firstInParagraph: firstInParagraph,
                          overrideParagraph: p, overrideEntries: entries,
                          normalizedBaseHiddenRanges: normalizedBaseHiddenRanges,
                          stylesHiddenMarkersFromSource: stylesHiddenMarkersFromSource)
    }

    public func replacingParagraph(containing offset: Int,
                                   excluding sourceRanges: [NSRange]) -> DisplayMap {
        guard !sourceRanges.isEmpty else { return self }
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        let kept = entries(inParagraphAt: p).filter { entry in
            !sourceRanges.contains { $0 == entry.sourceRange }
        }
        return replacingParagraph(containing: offset, with: Array(kept))
    }

    public func hiddenRanges(inParagraphContaining offset: Int) -> [NSRange] {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        return entries(inParagraphAt: p)
            .filter(\.isHidden)
            .map(\.sourceRange)
    }

    public func substitutions(inParagraphContaining offset: Int) -> [DisplaySubstitution] {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        return Array(entries(inParagraphAt: p))
    }

    public func substitutions(in sourceRange: NSRange) -> [DisplaySubstitution] {
        let lower = Swift.max(0, Swift.min(sourceRange.location, paragraphs.length))
        let upper = Swift.max(lower, Swift.min(sourceRange.upperBound, paragraphs.length))
        guard upper > lower, !base.isEmpty || !overrideEntries.isEmpty else { return [] }

        let first = paragraphs.index(containing: lower)
        let last = paragraphs.index(containing: Swift.max(lower, upper - 1))
        var result: [DisplaySubstitution] = []
        for paragraph in first...last {
            result.append(contentsOf: entries(inParagraphAt: paragraph).filter {
                $0.sourceRange.location < upper && $0.sourceRange.upperBound > lower
            })
        }
        return result
    }

    private static func ordered(_ subs: [DisplaySubstitution]) -> [DisplaySubstitution] {
        var isSorted = true
        for i in 1..<Swift.max(1, subs.count)
        where subs[i - 1].sourceRange.location > subs[i].sourceRange.location {
            isSorted = false
            break
        }
        return isSorted ? subs : subs.sorted { $0.sourceRange.location < $1.sourceRange.location }
    }

    public init(paragraphs: ParagraphIndex, hidden: [NSRange]) {
        self.init(paragraphs: paragraphs, substitutions: hidden.map(DisplaySubstitution.hide))
    }

    public var isIdentity: Bool { base.isEmpty && overrideEntries.isEmpty }

    public var substitutions: [DisplaySubstitution] {
        if overrideParagraph == nil {
            return stylesHiddenMarkersFromSource
                ? base.map { $0.isHidden ? .sourceStyledHidden($0.sourceRange) : $0 }
                : base
        }
        var out: [DisplaySubstitution] = []
        out.reserveCapacity(base.count)
        for p in paragraphs.starts.indices { out.append(contentsOf: entries(inParagraphAt: p)) }
        return out
    }

    internal var hiddenRangesForEditProjection: [NSRange] {
        guard let overrideParagraph else { return normalizedBaseHiddenRanges }

        let overridden = paragraphs.range(at: overrideParagraph)
        var result: [NSRange] = []
        result.reserveCapacity(normalizedBaseHiddenRanges.count)
        for range in normalizedBaseHiddenRanges where range.upperBound <= overridden.location {
            result.append(range)
        }
        result.append(contentsOf: overrideEntries.lazy.compactMap { entry in
            entry.isHidden ? entry.sourceRange : nil
        })
        for range in normalizedBaseHiddenRanges where range.location >= overridden.upperBound {
            result.append(range)
        }
        return result
    }

    internal var baseHiddenRangesForEditProjection: [NSRange] {
        normalizedBaseHiddenRanges
    }

    public var hiddenRanges: [NSRange] {
        hiddenRangesForEditProjection
    }

    private func entries(inParagraphAt p: Int) -> LazyMapCollection<ArraySlice<DisplaySubstitution>, DisplaySubstitution> {
        let entries: ArraySlice<DisplaySubstitution>
        if p == overrideParagraph {
            entries = overrideEntries[...]
        } else if base.isEmpty {
            entries = base[...]
        } else {
            let start = firstInParagraph[p]
            let end = paragraphs.end(ofParagraphAt: p)
            var i = start
            while i < base.count, base[i].sourceRange.location < end { i += 1 }
            entries = base[start..<i]
        }
        let sourceStyled = stylesHiddenMarkersFromSource
        return entries.lazy.map {
            sourceStyled && $0.isHidden ? .sourceStyledHidden($0.sourceRange) : $0
        }
    }

    public func textKitOffset(forSource source: Int) -> Int {
        let s = clampSource(source)
        if base.isEmpty, overrideParagraph == nil { return s }
        let p = paragraphs.index(containing: s)
        var cursor = paragraphs.starts[p]
        var display = 0
        for sub in entries(inParagraphAt: p) {
            guard sub.sourceRange.location < s else { break }
            display += sub.sourceRange.location - cursor
            if s >= sub.sourceRange.upperBound {
                display += sub.displayLength
                cursor = sub.sourceRange.upperBound
            } else {
                if sub.preservesSourceOffsets {
                    return paragraphs.starts[p] + display + (s - sub.sourceRange.location)
                }
                return paragraphs.starts[p] + display
            }
        }
        return paragraphs.starts[p] + display + (s - cursor)
    }

    /// NSTextInputClient can edit the storage directly. Until our paragraph
    /// ranges tile that storage again, MarkdownContentStorage uses native text.
    /// Mapping a newly committed candidate against the old EOF clips the caret.
    func forNativeSelection(sourceLength: Int) -> DisplayMap {
        guard sourceLength != paragraphs.length else { return self }
        return DisplayMap(paragraphs: ParagraphIndex(starts: [0], length: sourceLength), substitutions: [])
    }

    public func textKitRange(forSource range: NSRange) -> NSRange {
        let a = textKitOffset(forSource: range.location)
        let b = textKitOffset(forSource: range.upperBound)
        return NSRange(location: a, length: Swift.max(0, b - a))
    }

    /// One boundary is worth stating: `textKitEnd(ofParagraphAt: p)` and the
    /// start of paragraph `p + 1` are the same document position with two
    /// spellings, and both resolve to the same source offset here.
    /// `textKitOffset(forSource:)` always produces the second spelling, which
    /// is also the one TextKit produces — a caret past a paragraph's
    /// terminator belongs to the following element.  So the round trip
    /// source → TextKit → source is exact everywhere, and TextKit → source →
    /// TextKit is exact for every offset TextKit can actually report.
    public func sourceOffset(forTextKit textKit: Int) -> Int {
        let t = clampSource(textKit)
        let p = paragraphs.index(containing: t)
        let paragraphEnd = paragraphs.end(ofParagraphAt: p)
        var cursor = paragraphs.starts[p]
        var remaining = t - cursor
        for sub in entries(inParagraphAt: p) {
            let visible = sub.sourceRange.location - cursor
            if remaining < visible { return cursor + remaining }
            remaining -= visible
            if remaining < sub.displayLength {
                if sub.isHidden { return sub.sourceRange.upperBound }
                return sub.preservesSourceOffsets
                    ? sub.sourceRange.location + remaining
                    : sub.sourceRange.location
            }
            remaining -= sub.displayLength
            cursor = sub.sourceRange.upperBound
        }
        var result = Swift.min(cursor + remaining, paragraphEnd)
        while let next = substitutionStarting(at: result), next.isHidden {
            result = next.sourceRange.upperBound
        }
        return result
    }

    public func sourceUpperBound(forTextKit textKit: Int) -> Int {
        let t = clampSource(textKit)
        let p = paragraphs.index(containing: t)
        let paragraphEnd = paragraphs.end(ofParagraphAt: p)
        var cursor = paragraphs.starts[p]
        var remaining = t - cursor
        for sub in entries(inParagraphAt: p) {
            let visible = sub.sourceRange.location - cursor
            if remaining <= visible { return cursor + remaining }
            remaining -= visible
            if remaining <= sub.displayLength {
                if sub.isHidden { return sub.sourceRange.location }
                return sub.preservesSourceOffsets
                    ? sub.sourceRange.location + remaining
                    : sub.sourceRange.upperBound
            }
            remaining -= sub.displayLength
            cursor = sub.sourceRange.upperBound
        }
        return Swift.min(cursor + remaining, paragraphEnd)
    }

    public func sourceRange(forTextKit range: NSRange) -> NSRange {
        let a = sourceOffset(forTextKit: range.location)
        guard range.length > 0 else { return NSRange(location: a, length: 0) }
        let b = sourceUpperBound(forTextKit: range.upperBound)
        return NSRange(location: a, length: Swift.max(0, b - a))
    }

    public func isCanonical(_ source: Int) -> Bool {
        let s = clampSource(source)
        return sourceOffset(forTextKit: textKitOffset(forSource: s)) == s
    }

    public func substitutionEnding(at offset: Int) -> DisplaySubstitution? {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        for sub in entries(inParagraphAt: p) where sub.sourceRange.upperBound == offset { return sub }
        guard p > 0 else { return nil }
        for sub in entries(inParagraphAt: p - 1) where sub.sourceRange.upperBound == offset { return sub }
        return nil
    }

    public func substitutionStarting(at offset: Int) -> DisplaySubstitution? {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        for sub in entries(inParagraphAt: p) where sub.sourceRange.location == offset { return sub }
        return nil
    }

    /// Not `textKitOffset(forSource: paragraphEnd)`: that source offset is the
    /// *next* paragraph's start and therefore resolves in the next paragraph's
    /// coordinates.  A paragraph break has two TextKit spellings — end of the
    /// previous element and start of the next — and TextKit itself always uses
    /// the second, which is why `textKitOffset(forSource:)` produces it too.
    public func textKitEnd(ofParagraphAt p: Int) -> Int {
        let range = paragraphs.range(at: p)
        var removed = 0
        for sub in entries(inParagraphAt: p) {
            removed += sub.sourceRange.length - sub.displayLength
        }
        return range.location + max(0, range.length - removed)
    }

    private func clampSource(_ offset: Int) -> Int {
        Swift.max(0, Swift.min(offset, paragraphs.length))
    }

    public func displayString(
        forParagraphAt paragraphRange: NSRange,
        in storage: NSAttributedString,
        includingHardWrapReflow: Bool = true
    ) -> NSAttributedString? {
        let p = paragraphs.index(containing: paragraphRange.location)
        let local = entries(inParagraphAt: p).filter {
            includingHardWrapReflow || !$0.isHardWrapReflow
        }
        guard !local.isEmpty else { return nil }

        return displayString(forSourceRange: paragraphRange, applying: local, in: storage)
    }

    public func displayString(
        forSourceRange sourceRange: NSRange,
        in storage: NSAttributedString
    ) -> NSAttributedString? {
        let local = substitutions(in: sourceRange)
        guard !local.isEmpty else { return nil }

        return displayString(forSourceRange: sourceRange, applying: local, in: storage)
    }

    private func displayString(
        forSourceRange sourceRange: NSRange,
        applying substitutions: some Sequence<DisplaySubstitution>,
        in storage: NSAttributedString
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var cursor = sourceRange.location
        for substitution in substitutions {
            guard substitution.sourceRange.location >= cursor,
                  substitution.sourceRange.upperBound <= sourceRange.upperBound else { continue }
            if substitution.sourceRange.location > cursor {
                out.append(storage.attributedSubstring(from: NSRange(
                    location: cursor,
                    length: substitution.sourceRange.location - cursor
                )))
            }
            if let replacement = substitution.resolvedReplacement(in: storage) {
                out.append(replacement)
            }
            cursor = substitution.sourceRange.upperBound
        }
        if cursor < sourceRange.upperBound {
            out.append(storage.attributedSubstring(from: NSRange(
                location: cursor,
                length: sourceRange.upperBound - cursor
            )))
        }
        return out
    }
}
