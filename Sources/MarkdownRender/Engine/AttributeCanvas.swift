import AppKit
import MarkdownTextKitBridge

/// One immutable set of attributes, compared by identity.
///
/// A document is a few dozen distinct sets repeated thousands of times, so the
/// work of turning one into the dictionary Foundation stores is done once.
final class AttributeSet {
    let values: [NSAttributedString.Key: Any]
    /// Whether the same instance is applied again and again.
    let isShared: Bool
    private(set) lazy var uniqued: NSObject = uniqueAttributes(values)
    /// Without what Source mode's own typography replaces.
    private(set) lazy var withoutTypography: AttributeSet = {
        let typography: [NSAttributedString.Key] = [.font, .paragraphStyle, .ligature]
        guard typography.contains(where: { values[$0] != nil }) else { return self }
        return AttributeSet(values.filter { !typography.contains($0.key) }, isShared: isShared)
    }()

    init(_ values: [NSAttributedString.Key: Any], isShared: Bool = false) {
        self.values = values
        self.isShared = isShared
    }
}

/// Attributes over a stretch of text, assembled before they reach storage.
///
/// Layering them in an `NSMutableAttributedString` builds and hashes a merged
/// dictionary for every operation on every run.
struct AttributeCanvas {
    struct Run {
        var start: Int
        var set: AttributeSet
    }

    private struct Merge: Hashable {
        let base: AttributeSet
        let added: AttributeSet

        static func == (a: Merge, b: Merge) -> Bool { a.base === b.base && a.added === b.added }
        func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(base))
            hasher.combine(ObjectIdentifier(added))
        }
    }

    /// Ascending, the first at zero, none empty.
    private(set) var runs: [Run]
    private var length: Int
    private var merges: [Merge: AttributeSet] = [:]

    init(length: Int, base: AttributeSet) {
        self.length = length
        runs = length > 0 ? [Run(start: 0, set: base)] : []
    }

    /// Starts over for another stretch, keeping the merges already worked out.
    mutating func reset(length: Int, base: AttributeSet) {
        self.length = length
        runs.removeAll(keepingCapacity: true)
        if length > 0 { runs.append(Run(start: 0, set: base)) }
        if merges.count > 4096 { merges.removeAll(keepingCapacity: true) }
    }

    /// Layers `set` over `range`, which must lie inside the canvas.
    mutating func add(_ set: AttributeSet, to range: NSRange) {
        guard range.length > 0 else { return }
        let first = split(at: range.location)
        let last = split(at: range.upperBound)
        for index in first..<last { runs[index].set = merged(runs[index].set, set) }
    }

    func attributes(at offset: Int) -> [NSAttributedString.Key: Any] {
        guard offset >= 0, offset < length else { return [:] }
        return runs[index(containing: offset)].set.values
    }

    func forEachRun(_ body: (NSRange, AttributeSet) -> Void) {
        var index = 0
        while index < runs.count {
            var next = index + 1
            while next < runs.count, runs[next].set === runs[index].set { next += 1 }
            let end = next < runs.count ? runs[next].start : length
            body(NSRange(location: runs[index].start, length: end - runs[index].start), runs[index].set)
            index = next
        }
    }

    /// Replaces the attributes `storage` has from `location`, ascending.
    func write(to storage: NSMutableAttributedString, at location: Int) {
        forEachRun { range, set in
            setAttributes(set.uniqued, of: storage,
                          range: NSRange(location: location + range.location, length: range.length))
        }
    }

    private func index(containing offset: Int) -> Int {
        var lower = 0
        var upper = runs.count
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if runs[middle].start <= offset { lower = middle } else { upper = middle }
        }
        return lower
    }

    /// The index of the run that starts at `offset`, making one if needed.
    private mutating func split(at offset: Int) -> Int {
        guard offset < length else { return runs.count }
        let found = index(containing: offset)
        guard runs[found].start != offset else { return found }
        runs.insert(Run(start: offset, set: runs[found].set), at: found + 1)
        return found + 1
    }

    private mutating func merged(_ base: AttributeSet, _ added: AttributeSet) -> AttributeSet {
        guard base !== added else { return base }
        guard added.isShared else {
            return AttributeSet(base.values.merging(added.values) { _, new in new })
        }
        let key = Merge(base: base, added: added)
        if let known = merges[key] { return known }
        let result = AttributeSet(base.values.merging(added.values) { _, new in new }, isShared: base.isShared)
        merges[key] = result
        return result
    }
}
