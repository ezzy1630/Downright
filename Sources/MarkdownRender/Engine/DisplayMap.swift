import Foundation
import MarkdownTextKitBridge

// The single highest-risk piece of arithmetic in the app (§6.1).
//
// §3.1 forbids ever mutating characters, so hiding a marker cannot mean
// deleting it. It means handing TextKit 2 a *different attributed string* for
// the paragraph that contains it. The physical fallback uses
// `NSTextContentStorageDelegate.textContentStorage(_:textParagraphWith:)`,
// while grouped prose uses `MarkdownContentStorage` to vend source-length
// elements. Both keep the backing source untouched and coordinate-safe.
//
// Substitution creates two coordinate spaces that must never be confused:
//
//   * **Source offsets** — UTF-16 offsets into `NSTextStorage`.  The only
//     truth.  Every public API in this package speaks source offsets.
//
//   * **TextKit offsets** — what TextKit 2 reports back.  When the layout
//     manager resolves a point or a caret inside a substituted paragraph it
//     forms the location as
//     `contentManager.location(element.elementRange.location, offsetBy: i)`
//     where `i` indexes the *substituted* string.  So a TextKit offset is
//     "source offset of the paragraph start, plus the display index inside
//     it".  It is neither a source offset nor a document-wide display offset.
//
// Two consequences worth stating out loud, because both are easy to get wrong:
//
//   1. The TextKit space is **not contiguous**.  Paragraph `n`'s TextKit
//      offsets stop short of paragraph `n+1`'s start by exactly the number of
//      characters paragraph `n` lost.  Never do length arithmetic in the
//      TextKit space — convert both endpoints of a range independently.
//
//   2. The map is monotonic non-decreasing in both directions, which is what
//      keeps selection order and hit testing stable.

// MARK: - Paragraph index

/// Start offsets of every paragraph of the source text, where "paragraph"
/// means what `NSTextContentStorage` means by it: a run terminated by `\n`,
/// `\r`, `\r\n`, U+0085, U+2028, or U+2029, with the terminator belonging to
/// the paragraph it ends.
public struct ParagraphIndex: Sendable, Equatable {
    /// Ascending, always begins with 0.
    public let starts: [Int]
    /// UTF-16 length of the text this index was built from.
    public let length: Int

    public init(starts: [Int], length: Int) {
        self.starts = starts.isEmpty ? [0] : starts
        self.length = length
    }

    public static let empty = ParagraphIndex(starts: [0], length: 0)

    /// The bridge scans CF's native buffer and writes compact source offsets.
    /// Most documents fit the estimate in one pass; dense newline input gets
    /// one exact-sized retry, without retaining a character-sized index array.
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

    /// Index of the paragraph containing `offset`, clamped into range.
    public func index(containing offset: Int) -> Int {
        if offset <= 0 { return 0 }
        var lo = 0, hi = starts.count - 1, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return best
    }

    public func start(containing offset: Int) -> Int { starts[index(containing: offset)] }

    public func end(ofParagraphAt index: Int) -> Int {
        index + 1 < starts.count ? starts[index + 1] : length
    }

    public func range(at index: Int) -> NSRange {
        let s = starts[index]
        return NSRange(location: s, length: end(ofParagraphAt: index) - s)
    }

    /// Range of the paragraph containing `offset`.
    public func paragraphRange(containing offset: Int) -> NSRange {
        range(at: index(containing: offset))
    }
}

// MARK: - Range normalisation

public enum RangeSet {
    /// Ascending, non-overlapping, zero-length ranges dropped.  Every hidden
    /// and elided range list in this package passes through here so downstream
    /// code can assume the invariant instead of re-checking it.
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

    /// End of a paragraph's content, i.e. the paragraph range minus its
    /// terminator.
    /// Sorted and non-overlapping, but *adjacent* ranges stay separate.
    ///
    /// `normalized` fuses `[0,3)` with `[3,5)`, which is right for a set of
    /// regions and wrong for a set of *markers*.  A caret reveal names the
    /// marker it is un-hiding by its exact range, so fusing a list item's `3. `
    /// with the `**` beside it made the opening marker unrevealable while its
    /// closing twin revealed normally: one asterisk pair, two different
    /// answers, and a stray `**` left in the middle of rendered prose.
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
            // A true overlap is ambiguous and still fuses; touching at a
            // boundary is two markers standing next to each other.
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

    /// Sub-ranges of `ranges` that intersect `window`, clipped to it.
    /// `ranges` must be normalised.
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

    /// True when a normalised `ranges` covers `offset`
    /// (`location <= offset < upperBound`).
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

/// Immutable coordinate policy for the interval between a source edit and its
/// asynchronous parse commit. Ranges outside the touched physical paragraphs
/// remain valid; later ranges move by the edit delta; touched ranges expire.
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

    /// Projects a coordinate-stable substitution. Only a substitution whose
    /// own source bytes were edited expires; siblings in the same paragraph
    /// remain safe and must not flash back to literal Markdown.
    func projectUnchanged(_ range: NSRange) -> NSRange? {
        if range.upperBound <= edit.location { return range }
        if range.location >= edit.upperBound {
            return NSRange(location: range.location + delta, length: range.length)
        }
        return nil
    }

    /// Projects a grouped layout range through an ordinary character edit.
    /// Adding or removing a paragraph separator changes element topology, so
    /// callers must opt out and use the conservative paragraph invalidation.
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

// MARK: - Substitutions

/// One source range replaced in the display string.
///
/// A zero display length is the ordinary hidden-marker representation (§6.1).
/// A positive length is an inline object — today inline math, which becomes a
/// single attachment character carrying the typeset image (§11.3), or a
/// same-length hard-wrap/hidden replacement used by grouped TextKit elements.
/// All are the same operation on the same map, which is why they cannot
/// disagree about caret arithmetic.
public struct DisplaySubstitution: Equatable {
    private enum Content: Equatable {
        case omitted
        case attributed(NSAttributedString)
        case sourceStyledWordJoiners
    }

    private var content: Content
    public var sourceRange: NSRange
    public var displayLength: Int
    /// An eagerly supplied replacement. Source-styled hidden markers keep only
    /// a range descriptor; use `resolvedReplacement(in:)` to render an entry.
    public var replacement: NSAttributedString? {
        get {
            if case .attributed(let string) = content { return string }
            return nil
        }
        set { content = newValue.map(Content.attributed) ?? .omitted }
    }
    /// True when the source is semantically hidden, even if a grouped TextKit
    /// element has to carry a same-length replacement for coordinate safety.
    public var isHidden: Bool
    /// True only for a soft Markdown break replaced inside a grouped element.
    /// Physical paragraph fallback must retain that element's separator.
    public var isHardWrapReflow: Bool
    /// True when every display position in the replacement has the same
    /// source position. This is required for same-length zero-width content;
    /// inline objects still intentionally collapse to their leading edge.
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

    /// A source-length layout placeholder whose attributes are read only when
    /// TextKit requests its paragraph. An offscreen marker retains no string,
    /// attribute dictionary, or copy of the document's storage.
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

    /// Resolves display text against the current source attributes. The map is
    /// projected across edits before layout, so shifted markers read their new
    /// source offset rather than retaining a stale attributed-string payload.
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

    /// Builds an expanding substitution. Invariant every consumer of
    /// `sourceOffset(forTextKit:)` silently relies on: `displayLength` must
    /// never exceed `sourceRange.length`. The TextKit→source router treats a
    /// TextKit offset as a source offset inside the substitution's paragraph,
    /// which is only sound while display space stays numerically ≤ source
    /// space. Every current producer uses `hide`, same-length
    /// `replaceHidden`, or single-glyph math attachments; if you ever need a
    /// true expansion, the router has to grow real per-substitution mapping
    /// first.
    public static func replace(_ range: NSRange, with string: NSAttributedString) -> DisplaySubstitution {
        DisplaySubstitution(sourceRange: range, displayLength: string.length, replacement: string)
    }

    /// Same-length hidden content used by grouped hard-wrap elements. It
    /// keeps the backing range and the attributed string in lockstep while
    /// retaining the semantic hidden-range bookkeeping used by editing and
    /// accessibility.
    public static func replaceHidden(_ range: NSRange, with string: NSAttributedString) -> DisplaySubstitution {
        DisplaySubstitution(
            sourceRange: range,
            displayLength: string.length,
            replacement: string,
            isHidden: true,
            preservesSourceOffsets: true
        )
    }

    /// Same-length display-only space used for an intra-block soft break.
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

// MARK: - Display map

/// Source ⇄ TextKit offset conversion for a given set of substitutions.
///
/// Immutable and cheap to rebuild: the only mutable inputs are the paragraph
/// index (rebuilt on a text change) and the substitutions (rebuilt on a caret
/// move or a mode change).
public struct DisplayMap {
    public let paragraphs: ParagraphIndex
    /// Ascending, non-overlapping, never crossing a paragraph boundary and
    /// never covering a paragraph terminator.
    private let base: [DisplaySubstitution]
    /// Layout can share logical marker ranges and style each requested entry.
    /// It does not need a second document-wide array of hidden descriptors.
    let stylesHiddenMarkersFromSource: Bool
    /// Index into `base` of the first entry in each paragraph, so a conversion
    /// only ever touches its own paragraph's entries.
    private let firstInParagraph: [Int]
    /// One paragraph whose entries replace the base's (§6.1c).
    ///
    /// A caret move changes the substitutions of exactly one paragraph, and a
    /// 5k-line document carries tens of thousands of them.  Rebuilding the
    /// whole set to reveal two asterisks costs milliseconds the keystroke
    /// budget does not have (§12), so a reveal is expressed as an override on
    /// top of the document's collapsed map instead.
    private let overrideParagraph: Int?
    private let overrideEntries: [DisplaySubstitution]
    /// Hidden ranges from `base`, cached while the map is built. Edit
    /// projection must not materialize all effective substitutions when a
    /// transient paragraph override is active.
    private let normalizedBaseHiddenRanges: [NSRange]

    public static let identity = DisplayMap(paragraphs: .empty, substitutions: [])

    /// Sanitisation and the paragraph index are built in one merge pass over
    /// two already-ordered sequences.  A caret move rebuilds this map, so it is
    /// on the keystroke path (§12) and a per-entry binary search over a
    /// document with thousands of markers is a cost worth not paying.
    public init(paragraphs: ParagraphIndex, substitutions: [DisplaySubstitution]) {
        self.paragraphs = paragraphs
        self.stylesHiddenMarkersFromSource = false
        // Source presentation has no substitutions. Its identity map needs
        // neither a per-paragraph lookup array nor a pass over every line.
        if substitutions.isEmpty {
            self.base = []
            self.normalizedBaseHiddenRanges = []
            self.firstInParagraph = []
            self.overrideParagraph = nil
            self.overrideEntries = []
            return
        }

        let ordered = DisplayMap.ordered(substitutions)
        // Valid ordered maps can retain the caller's immutable array. Allocate
        // a compacted copy only when an entry actually needs rejecting.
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
            // Reject a substitution that would cross a paragraph separator.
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

        // Paragraphs with nothing of their own point at the next paragraph's
        // first entry, so `entries(inParagraphAt:)` is defined everywhere.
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

    /// A source-length layout view over this map's immutable range storage.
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
            // Bases are shared across a caret move. Only the overridden
            // paragraphs can differ; comparing global arrays would allocate a
            // complete layout map just to decide whether to invalidate it.
            return [overrideParagraph, other.overrideParagraph].compactMap { $0 }.allSatisfy { p in
                entries(inParagraphAt: p).elementsEqual(other.entries(inParagraphAt: p))
            }
        }
        return substitutions == other.substitutions
    }

    /// Projects an ordinary character edit without rebuilding the paragraph
    /// lookup table. When paragraph topology and substitution cardinality are
    /// unchanged, every entry keeps the same paragraph slot; only source
    /// offsets move. Structural edits fall back to the validating initializer.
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

    /// A map identical to this one except that the entries of the paragraph
    /// containing `offset` are replaced.  O(entries in that paragraph).
    ///
    /// `entries` must be ascending, non-overlapping, and wholly inside that
    /// paragraph's content; anything else is refused and the receiver is
    /// returned unchanged, because a silently mangled map is the one failure
    /// this type exists to prevent.  Only one paragraph may be overridden at a
    /// time — callers derive from the document's collapsed map, never from
    /// another override.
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

    /// A paragraph-local reveal.  The base map already partitions its entries
    /// by paragraph, so dropping a handful of marker substitutions never
    /// needs to scan the document-wide hidden set.
    public func replacingParagraph(containing offset: Int,
                                   excluding sourceRanges: [NSRange]) -> DisplayMap {
        guard !sourceRanges.isEmpty else { return self }
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        let kept = entries(inParagraphAt: p).filter { entry in
            !sourceRanges.contains { $0 == entry.sourceRange }
        }
        return replacingParagraph(containing: offset, with: Array(kept))
    }

    /// Hidden substitutions in one paragraph.  This is the companion to the
    /// paragraph override and keeps caret moves off the global range list.
    public func hiddenRanges(inParagraphContaining offset: Int) -> [NSRange] {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        return entries(inParagraphAt: p)
            .filter(\.isHidden)
            .map(\.sourceRange)
    }

    /// All substitutions in one physical paragraph. Used when a transient
    /// composition/reveal must alter hidden markers without dropping the
    /// same-length hard-wrap replacements that keep a grouped element safe.
    public func substitutions(inParagraphContaining offset: Int) -> [DisplaySubstitution] {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        return Array(entries(inParagraphAt: p))
    }

    /// Substitutions intersecting a source range, preserving map order. This
    /// is used by grouped TextKit elements, which can span several physical
    /// source paragraphs while still speaking source coordinates.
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

    /// Already-ordered input skips the sort after one linear check.
    private static func ordered(_ subs: [DisplaySubstitution]) -> [DisplaySubstitution] {
        var isSorted = true
        for i in 1..<Swift.max(1, subs.count)
        where subs[i - 1].sourceRange.location > subs[i].sourceRange.location {
            isSorted = false
            break
        }
        return isSorted ? subs : subs.sorted { $0.sourceRange.location < $1.sourceRange.location }
    }

    /// Convenience for the common case of pure marker hiding.
    public init(paragraphs: ParagraphIndex, hidden: [NSRange]) {
        self.init(paragraphs: paragraphs, substitutions: hidden.map(DisplaySubstitution.hide))
    }

    public var isIdentity: Bool { base.isEmpty && overrideEntries.isEmpty }

    /// Every substitution in document order.  Rebuilt on demand; nothing on
    /// the keystroke path reads it.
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

    /// Effective hidden ranges for edit projection. The base set is cached;
    /// when a transient paragraph override exists, only that paragraph is
    /// replaced in the cached sequence.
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

    /// The cached base set is already normalized and does not include a
    /// transient caret override. Source edits replace the affected paragraph
    /// with identity presentation, so this is the only set needed for the
    /// projection hot path.
    internal var baseHiddenRangesForEditProjection: [NSRange] {
        normalizedBaseHiddenRanges
    }

    /// Ranges omitted entirely — what `drHidden` marks.
    public var hiddenRanges: [NSRange] {
        hiddenRangesForEditProjection
    }

    /// The entries in force for a paragraph: its override if it has one, its
    /// slice of the base otherwise.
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

    // MARK: Source → TextKit

    /// Total function.  Source offsets strictly inside a substitution collapse
    /// onto the TextKit offset of that substitution's start.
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

    /// Endpoints are converted independently: lengths are meaningless in the
    /// TextKit space (see the file header).
    public func textKitRange(forSource range: NSRange) -> NSRange {
        let a = textKitOffset(forSource: range.location)
        let b = textKitOffset(forSource: range.upperBound)
        return NSRange(location: a, length: Swift.max(0, b - a))
    }

    // MARK: TextKit → Source

    /// Exact right inverse of `textKitOffset(forSource:)`:
    /// `textKitOffset(forSource: sourceOffset(forTextKit: t)) == t` for every
    /// reachable `t`.
    ///
    /// Where several source offsets share a TextKit offset, a *hidden* run
    /// resolves to the offset after it.  That choice is what makes typing at
    /// the visible start of `**bold**` extend the emphasis rather than land
    /// outside it, and typing at its visible end land outside rather than
    /// inside — the behaviour §6.1b asks for.  A positive-length replacement
    /// instead resolves to its start, so a caret before an inline object is
    /// before the object's source, not inside it.
    ///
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
                // Hidden runs may carry same-length joiners for layout safety.
                // Resolve past them so typing never lands inside a marker the
                // user cannot see (§6.1b).
                if sub.isHidden { return sub.sourceRange.upperBound }
                return sub.preservesSourceOffsets
                    ? sub.sourceRange.location + remaining
                    : sub.sourceRange.location
            }
            remaining -= sub.displayLength
            cursor = sub.sourceRange.upperBound
        }
        // Landing exactly on a paragraph break puts us at the start of the next
        // paragraph, which may itself open with a hidden run — a heading's `# `
        // or a list item's `- [ ] `.  Resolve forward past it so the two
        // spellings of the break agree, and so a caret at the visible start of
        // such a line sits after its marker rather than on it (§6.1a).
        var result = Swift.min(cursor + remaining, paragraphEnd)
        while let next = substitutionStarting(at: result), next.isHidden {
            result = next.sourceRange.upperBound
        }
        return result
    }

    /// Mirror of `sourceOffset(forTextKit:)` for the *end* of a range.
    ///
    /// A caret resolves forward, past a hidden run, so typing at the visible
    /// start of `**bold**` extends the emphasis.  A selection's end has to
    /// resolve the other way, or selecting the visible word `bold` would yield
    /// the source `bold**` and ⌘C would paste a stray marker pair (§3.1, §9.5).
    public func sourceUpperBound(forTextKit textKit: Int) -> Int {
        let t = clampSource(textKit)
        let p = paragraphs.index(containing: t)
        let paragraphEnd = paragraphs.end(ofParagraphAt: p)
        var cursor = paragraphs.starts[p]
        var remaining = t - cursor
        for sub in entries(inParagraphAt: p) {
            let visible = sub.sourceRange.location - cursor
            // `<=` rather than `<`: stop *before* the run instead of after it.
            if remaining <= visible { return cursor + remaining }
            remaining -= visible
            if remaining <= sub.displayLength {
                // Selection ends stop *before* a hidden run, including layout
                // fillers, so ⌘C never picks up invisible marker characters.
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

    /// The location resolves forward and the upper bound backward, so a
    /// selection covers exactly the source the user can see.
    public func sourceRange(forTextKit range: NSRange) -> NSRange {
        let a = sourceOffset(forTextKit: range.location)
        guard range.length > 0 else { return NSRange(location: a, length: 0) }
        let b = sourceUpperBound(forTextKit: range.upperBound)
        return NSRange(location: a, length: Swift.max(0, b - a))
    }

    /// A source offset is *canonical* when it survives a source → TextKit →
    /// source round trip.  Non-canonical offsets are exactly those a caret can
    /// never occupy while the current substitutions are in force.
    public func isCanonical(_ source: Int) -> Bool {
        let s = clampSource(source)
        return sourceOffset(forTextKit: textKitOffset(forSource: s)) == s
    }

    /// Substitution whose source range ends exactly at `offset`, if any.
    /// Paragraph-local, so it stays cheap with an override in force.
    public func substitutionEnding(at offset: Int) -> DisplaySubstitution? {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        for sub in entries(inParagraphAt: p) where sub.sourceRange.upperBound == offset { return sub }
        // A run ending at a paragraph's first offset belongs to the previous one.
        guard p > 0 else { return nil }
        for sub in entries(inParagraphAt: p - 1) where sub.sourceRange.upperBound == offset { return sub }
        return nil
    }

    /// Substitution whose source range starts exactly at `offset`, if any.
    public func substitutionStarting(at offset: Int) -> DisplaySubstitution? {
        let p = paragraphs.index(containing: Swift.max(0, Swift.min(offset, paragraphs.length)))
        for sub in entries(inParagraphAt: p) where sub.sourceRange.location == offset { return sub }
        return nil
    }

    /// One past the last TextKit offset belonging to the paragraph at `p`.
    ///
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

    // MARK: Display strings

    /// The substituted attributed string for a paragraph, or `nil` when the
    /// paragraph is untouched and TextKit should use the storage as-is.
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

        let out = NSMutableAttributedString()
        var cursor = paragraphRange.location
        for sub in local {
            guard sub.sourceRange.location >= cursor,
                  sub.sourceRange.upperBound <= paragraphRange.upperBound else { continue }
            if sub.sourceRange.location > cursor {
                out.append(storage.attributedSubstring(
                    from: NSRange(location: cursor, length: sub.sourceRange.location - cursor)))
            }
            if let replacement = sub.resolvedReplacement(in: storage) { out.append(replacement) }
            cursor = sub.sourceRange.upperBound
        }
        if cursor < paragraphRange.upperBound {
            out.append(storage.attributedSubstring(
                from: NSRange(location: cursor, length: paragraphRange.upperBound - cursor)))
        }
        return out
    }

    /// The grouped-element counterpart to `displayString(forParagraphAt:)`.
    /// Unlike the paragraph-local API, this can span multiple source newline
    /// runs without changing the source/display coordinate contract.
    public func displayString(
        forSourceRange sourceRange: NSRange,
        in storage: NSAttributedString
    ) -> NSAttributedString? {
        let local = substitutions(in: sourceRange)
        guard !local.isEmpty else { return nil }

        let out = NSMutableAttributedString()
        var cursor = sourceRange.location
        for substitution in local {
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
