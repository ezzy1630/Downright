import Foundation


struct MathMatch {
    var range: NSRange
    var contentRange: NSRange
    var isDisplay: Bool
}

enum MathScanner {
    static func matches(in text: NSString, range: NSRange) -> [MathMatch] {
        var out: [MathMatch] = []
        var i = range.location
        let end = range.upperBound

        while i < end {
            let ch = text.character(at: i)
            if ch == 0x5C {
                if let match = escapedDelimiter(text, at: i, end: end) {
                    out.append(match)
                    i = match.range.upperBound
                    continue
                }
                i += 2
                continue
            }
            if ch == 0x24 {
                if let match = dollar(text, at: i, end: end, rangeStart: range.location) {
                    out.append(match)
                    i = match.range.upperBound
                    continue
                }
            }
            i += 1
        }
        return out
    }

    private static func escapedDelimiter(_ text: NSString, at start: Int, end: Int) -> MathMatch? {
        guard let next = text.character(safeAt: start + 1) else { return nil }
        let isDisplay: Bool
        let closer: unichar
        switch next {
        case 0x28: isDisplay = false; closer = 0x29
        case 0x5B: isDisplay = true; closer = 0x5D
        default: return nil
        }
        var i = start + 2
        while i + 1 < end {
            if text.character(at: i) == 0x5C, text.character(at: i + 1) == closer {
                var backslashCount = 0
                var p = i
                while p >= start + 2, text.character(at: p) == 0x5C {
                    backslashCount += 1
                    p -= 1
                }
                if backslashCount % 2 == 1 {
                    let content = NSRange(location: start + 2, length: i - (start + 2))
                    guard content.length > 0 else { return nil }
                    return MathMatch(
                        range: NSRange(location: start, length: i + 2 - start),
                        contentRange: content,
                        isDisplay: isDisplay
                    )
                }
            }
            i += 1
        }
        return nil
    }

    private static func dollar(_ text: NSString, at start: Int, end: Int, rangeStart: Int) -> MathMatch? {
        if start > rangeStart, text.character(at: start - 1) == 0x5C { return nil }

        let isDisplay = text.character(safeAt: start + 1) == 0x24
        let delimiterLength = isDisplay ? 2 : 1
        if let previous = text.character(safeAt: start - 1), isDigit(previous) { return nil }

        var i = start + delimiterLength
        while i < end {
            let ch = text.character(at: i)
            if ch == 0x5C { i += 2; continue }
            if ch == 0x24 {
                if isDisplay {
                    guard text.character(safeAt: i + 1) == 0x24 else { i += 1; continue }
                } else if text.character(safeAt: i + 1) == 0x24 {
                    return nil
                }
                let content = NSRange(location: start + delimiterLength, length: i - start - delimiterLength)
                let closeEnd = i + delimiterLength
                guard isPlausible(text, content: content, closeEnd: closeEnd, isDisplay: isDisplay) else { return nil }
                return MathMatch(
                    range: NSRange(location: start, length: closeEnd - start),
                    contentRange: content,
                    isDisplay: isDisplay
                )
            }
            i += 1
        }
        return nil
    }

    private static func isPlausible(_ text: NSString, content: NSRange, closeEnd: Int, isDisplay: Bool) -> Bool {
        guard content.length > 0 else { return false }
        let body = text.substring(with: content)

        if isDisplay { return !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if body.contains("\n") { return false }
        guard let first = body.first, let last = body.last,
              !first.isWhitespace, !last.isWhitespace else { return false }
        if body.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," }) { return false }
        if let after = text.character(safeAt: closeEnd), isDigit(after) { return false }
        return true
    }

    private static func isDigit(_ ch: unichar) -> Bool { ch >= 0x30 && ch <= 0x39 }

    static func wholeBlock(in text: NSString, range: NSRange) -> MathMatch? {
        var start = range.location
        var end = range.upperBound
        while start < end, isSpace(text.character(at: start)) { start += 1 }
        while end > start, isSpace(text.character(at: end - 1)) { end -= 1 }
        guard end > start else { return nil }
        let trimmed = NSRange(location: start, length: end - start)
        guard let match = matches(in: text, range: trimmed).first,
              match.isDisplay,
              match.range == trimmed
        else { return nil }
        return match
    }

    private static func isSpace(_ ch: unichar) -> Bool {
        ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D
    }
}
