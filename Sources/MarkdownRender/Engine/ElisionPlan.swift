import Foundation
import MarkdownCore

public struct ElisionPlan: Sendable {
    public var elidedRanges: [NSRange]
    public var forcedVisibleRanges: [NSRange]

    public static let none = ElisionPlan(elidedRanges: [], forcedVisibleRanges: [])

    public init(elidedRanges: [NSRange], forcedVisibleRanges: [NSRange]) {
        self.elidedRanges = elidedRanges
        self.forcedVisibleRanges = forcedVisibleRanges
    }

    public var isIdentity: Bool { elidedRanges.isEmpty }

    public func isElided(_ offset: Int) -> Bool { RangeSet.covers(elidedRanges, offset) }

    public func range(containing offset: Int) -> NSRange? {
        elidedRanges.first { $0.contains(offset: offset) }
    }

    public static func make(
        document: ParsedDocument,
        zoom: ZoomLevel,
        foldedHeadingSlugs: Set<String>,
        searchHits: [NSRange],
        caret: Int?,
        selections: [NSRange]
    ) -> ElisionPlan {
        var candidates: [NSRange] = []

        if zoom != .everything {
            candidates.append(contentsOf: StructuralZoom.plan(document, level: zoom).elidedRanges)
        }
        if !foldedHeadingSlugs.isEmpty {
            for heading in document.headings where foldedHeadingSlugs.contains(heading.slug) {
                let body = bodyRange(of: heading)
                if body.length > 0 { candidates.append(body) }
            }
        }
        candidates = RangeSet.normalized(candidates)
        guard !candidates.isEmpty else { return .none }

        var probes = searchHits
        if let caret { probes.append(NSRange(location: caret, length: 0)) }
        probes.append(contentsOf: selections)
        guard !probes.isEmpty else {
            return ElisionPlan(elidedRanges: candidates, forcedVisibleRanges: [])
        }

        var kept: [NSRange] = []
        var forced: [NSRange] = []
        for candidate in candidates {
            if probes.contains(where: { probeTouches($0, candidate) }) { forced.append(candidate) }
            else { kept.append(candidate) }
        }
        return ElisionPlan(elidedRanges: kept, forcedVisibleRanges: forced)
    }

    public static func bodyRange(of heading: HeadingNode) -> NSRange {
        let start = Swift.max(heading.range.upperBound, heading.sectionRange.location)
        let end = heading.sectionRange.upperBound
        return NSRange(location: start, length: Swift.max(0, end - start))
    }

    private static func probeTouches(_ probe: NSRange, _ candidate: NSRange) -> Bool {
        if probe.length == 0 { return candidate.contains(offset: probe.location) }
        return probe.location < candidate.upperBound && candidate.location < probe.upperBound
    }
}
