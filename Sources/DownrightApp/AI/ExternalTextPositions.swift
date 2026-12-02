import Foundation
import MarkdownCore

struct ExternalTextPositions {
    let before: NSString
    let after: NSString
    let hunks: [ChangeHunk]

    func range(_ range: NSRange) -> NSRange {
        let start = offset(range.location)
        guard range.length > 0 else { return NSRange(location: start, length: 0) }
        let end = offset(range.upperBound, trailingEdge: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    func offset(_ offset: Int, trailingEdge: Bool = false) -> Int {
        var shift = 0
        for hunk in hunks {
            let old = hunk.oldRange
            let new = hunk.newRange
            if offset < old.location || (offset == old.location && trailingEdge) { break }
            if offset < old.upperBound {
                return offsetInsideChange(offset, old: old, new: new)
            }
            shift = new.upperBound - old.upperBound
        }
        return min(max(0, offset + shift), after.length)
    }

    private func offsetInsideChange(_ offset: Int, old: NSRange, new: NSRange) -> Int {
        let leading = offset - old.location
        let trailing = old.upperBound - offset
        if leading > 0, leading <= new.length,
           equalUnits(at: old.location, and: new.location, length: leading) {
            return new.location + leading
        }
        if trailing <= new.length,
           equalUnits(at: offset, and: new.upperBound - trailing, length: trailing) {
            return new.upperBound - trailing
        }
        // A complete section can be moved by an external writer. Recover an
        // unchanged unique line even when the diff represents it as a deletion.
        let line = before.lineRange(for: NSRange(location: offset, length: 0))
        let text = before.substring(with: line)
        if line.length > 1 {
            let first = after.range(of: text, options: .literal)
            if first.location != NSNotFound,
               after.lineRange(for: NSRange(location: first.location, length: 0)) == first,
               first == after.range(of: text, options: [.literal, .backwards]),
               before.range(of: text, options: .literal) == line,
               before.range(of: text, options: [.literal, .backwards]) == line {
                return first.location + offset - line.location
            }
        }
        return new.location + min(leading, new.length)
    }

    private func equalUnits(at old: Int, and new: Int, length: Int) -> Bool {
        for i in 0..<length where before.character(at: old + i) != after.character(at: new + i) {
            return false
        }
        return true
    }
}
