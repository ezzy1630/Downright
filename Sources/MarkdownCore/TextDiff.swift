import Foundation

public enum TextDiff {
    public static func hunks(old: String, new: String) -> [ChangeHunk] {
        if old.utf8.elementsEqual(new.utf8) { return [] }
        let oldNS = old as NSString
        let newNS = new as NSString
        let (oldLines, oldHashes) = indexedLines(of: oldNS)
        let (newLines, newHashes) = indexedLines(of: newNS)

        guard let script = Myers.diff(
            oldHashes, newHashes
        ) else {
            return [ChangeHunk(
                kind: .modified,
                newRange: NSRange(location: 0, length: newNS.length),
                oldRange: NSRange(location: 0, length: oldNS.length),
                wordRanges: []
            )]
        }

        var hunks: [ChangeHunk] = []
        var deleted: [NSRange] = []
        var inserted: [NSRange] = []
        var oldCursor = 0
        var newCursor = 0

        func flush() {
            defer { deleted.removeAll(keepingCapacity: true); inserted.removeAll(keepingCapacity: true) }
            guard !deleted.isEmpty || !inserted.isEmpty else { return }
            let oldRange = deleted.isEmpty
                ? NSRange(location: oldCursor, length: 0)
                : span(deleted)
            let newRange = inserted.isEmpty
                ? NSRange(location: newCursor, length: 0)
                : span(inserted)

            if deleted.isEmpty {
                hunks.append(ChangeHunk(
                    kind: .inserted, newRange: newRange, oldRange: oldRange,
                    wordRanges: insertedWords(in: newNS, span: newRange)
                ))
            } else if inserted.isEmpty {
                hunks.append(ChangeHunk(kind: .deleted, newRange: newRange, oldRange: oldRange))
            } else {
                hunks.append(ChangeHunk(
                    kind: .modified, newRange: newRange, oldRange: oldRange,
                    wordRanges: changedWords(
                        old: oldNS.substring(with: oldRange), oldRange: oldRange,
                        new: newNS.substring(with: newRange), newRange: newRange
                    )
                ))
            }
        }

        for step in script {
            switch step {
            case .equal(let oldIndex, let newIndex):
                flush()
                oldCursor = oldLines[oldIndex].upperBound
                newCursor = newLines[newIndex].upperBound
            case .delete(let index):
                deleted.append(oldLines[index])
                oldCursor = oldLines[index].location
            case .insert(let index):
                inserted.append(newLines[index])
                newCursor = newLines[index].location
            }
        }
        flush()
        return hunks
    }

    /// A non-degenerate range in the new text for a hunk that has no new text.
    ///
    /// A pure deletion's `newRange` is empty by definition — the bytes are
    /// gone — but an empty range is unrenderable: the overlay clamps it away
    /// and the density band comes out zero-height, so "the agent replaced a
    /// section you wanted" is the one change the reader could not see.  Anchor
    /// it on the single character at the join point (the character *after* the
    /// join, or the last character of the document when the deletion ran to the
    /// end) so the UI has a caret position and a row rectangle to work from.
    ///
    /// The removed bytes themselves live in `oldRange` of the old text; the
    /// caller pairs the two to expand the caret into a ghost block.
    public static func anchorRange(for hunk: ChangeHunk, inNewTextOfLength length: Int) -> NSRange {
        if hunk.newRange.length > 0 { return hunk.newRange }
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let location = min(max(0, hunk.newRange.location), length)
        if location < length { return NSRange(location: location, length: 1) }
        return NSRange(location: length - 1, length: 1)
    }

    private static func indexedLines(of text: NSString) -> ([NSRange], [UInt64]) {
        let count = text.length
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: count) { units in
            guard let base = units.baseAddress, count > 0 else { return ([], []) }
            text.getCharacters(base, range: NSRange(location: 0, length: count))
            var lines: [NSRange] = []
            var hashes: [UInt64] = []
            var start = 0
            var index = 0
            var hash = FNV.offsetBasis
            while index < count {
                let unit = base[index]
                hash = FNV.combine(hash, utf16: base + index, count: 1)
                index += 1
                if unit == 0x0D, index < count, base[index] == 0x0A {
                    hash = FNV.combine(hash, utf16: base + index, count: 1)
                    index += 1
                } else if unit != 0x0D, unit != 0x0A {
                    continue
                }
                lines.append(NSRange(location: start, length: index - start))
                hashes.append(hash)
                start = index
                hash = FNV.offsetBasis
            }
            if start < count {
                lines.append(NSRange(location: start, length: count - start))
                hashes.append(hash)
            }
            return (lines, hashes)
        }
    }

    static func lines(of text: NSString) -> [NSRange] {
        var out: [NSRange] = []
        var index = 0
        while index < text.length {
            let end = text.lineEnd(after: index)
            out.append(NSRange(location: index, length: end - index))
            index = end
        }
        return out
    }

    private static func span(_ ranges: [NSRange]) -> NSRange {
        guard let first = ranges.first, let last = ranges.last else {
            return NSRange(location: 0, length: 0)
        }
        return NSRange(location: first.location, length: last.upperBound - first.location)
    }

    static func changedWords(
        old: String, oldRange: NSRange, new: String, newRange: NSRange
    ) -> [NSRange] {
        let oldWords = words(in: old as NSString)
        let newWords = words(in: new as NSString)
        let oldNS = old as NSString
        let newNS = new as NSString

        guard let script = Myers.diff(
            oldWords.map { FNV.hash(oldNS, range: $0) },
            newWords.map { FNV.hash(newNS, range: $0) },
            maxDistance: 2048
        ) else {
            return [newRange]
        }

        var out: [NSRange] = []
        for case .insert(let index) in script {
            let word = newWords[index]
            out.append(NSRange(location: newRange.location + word.location, length: word.length))
        }
        return merge(out)
    }

    static func insertedWords(in text: NSString, span: NSRange) -> [NSRange] {
        guard span.length > 0 else { return [] }
        let body = text.substring(with: span) as NSString
        return merge(words(in: body).map {
            NSRange(location: span.location + $0.location, length: $0.length)
        })
    }

    static func words(in text: NSString) -> [NSRange] {
        var out: [NSRange] = []
        var index = 0
        var start = -1
        while index < text.length {
            let ch = text.character(at: index)
            let isWord = (ch >= 0x30 && ch <= 0x39)
                || (ch >= 0x41 && ch <= 0x5A)
                || (ch >= 0x61 && ch <= 0x7A)
                || ch >= 0x80
                || ch == 0x27 || ch == 0x2D || ch == 0x5F
            if isWord {
                if start < 0 { start = index }
            } else if start >= 0 {
                out.append(NSRange(location: start, length: index - start))
                start = -1
            }
            index += 1
        }
        if start >= 0 { out.append(NSRange(location: start, length: text.length - start)) }
        return out
    }

    private static func merge(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges }
        var out: [NSRange] = [ranges[0]]
        for range in ranges.dropFirst() {
            let last = out[out.count - 1]
            if range.location <= last.upperBound + 1 {
                out[out.count - 1] = last.union(range)
            } else {
                out.append(range)
            }
        }
        return out
    }
}
