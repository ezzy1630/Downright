import Foundation


enum PathTokenScanner {
    static let knownExtensions: Set<String> = [
        "ts", "tsx", "js", "jsx", "mjs", "cjs", "swift", "py", "rb", "go", "rs", "java", "kt", "kts",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "cs", "php", "pl", "lua", "r", "scala", "clj", "ex",
        "sh", "bash", "zsh", "fish", "ps1", "bat",
        "json", "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "lock", "properties",
        "md", "mdx", "mdc", "markdown", "rst", "txt", "adoc",
        "html", "htm", "css", "scss", "sass", "less", "vue", "svelte", "astro",
        "sql", "graphql", "gql", "proto", "xml", "plist", "entitlements", "pbxproj", "xcconfig",
        "gradle", "cmake", "mk", "dockerfile", "gitignore", "npmrc", "editorconfig",
        "png", "jpg", "jpeg", "gif", "svg", "webp", "pdf", "csv", "tsv",
    ]

    struct Match {
        var range: NSRange
        var token: PathToken
    }

    static func matches(in text: NSString, range: NSRange) -> [Match] {
        var out: [Match] = []
        var i = range.location
        let end = range.upperBound
        while i < end {
            guard isTokenCharacter(text.character(at: i)) else { i += 1; continue }
            if i > range.location, isTokenCharacter(text.character(at: i - 1)) { i += 1; continue }

            var j = i
            var hasPathPunctuation = false
            while j < end {
                let unit = text.character(at: j)
                guard isTokenCharacter(unit) else { break }
                hasPathPunctuation = hasPathPunctuation || unit == 0x2E || unit == 0x2F
                j += 1
            }
            let raw = NSRange(location: i, length: j - i)
            if hasPathPunctuation, let match = evaluate(text, raw: raw, relaxed: false) { out.append(match) }
            i = j
        }
        return out
    }

    static func codeSpanMatch(in text: NSString, range: NSRange) -> Match? {
        evaluate(text, raw: range, relaxed: true)
    }

    private static func evaluate(_ text: NSString, raw: NSRange, relaxed: Bool) -> Match? {
        var range = raw
        while range.length > 0, isTrailingPunctuation(text.character(at: range.upperBound - 1)) {
            range.length -= 1
        }
        guard range.length > 1 else { return nil }

        let (pathRange, line, column) = stripLocationSuffix(text, range: range)
        guard pathRange.length > 0, !isURL(text, range: pathRange) else { return nil }
        guard isPathShaped(text, range: pathRange, relaxed: relaxed) else { return nil }

        let body = text.substring(with: pathRange)
        return Match(range: range, token: PathToken(rawPath: body, line: line, column: column))
    }

    private static func stripLocationSuffix(
        _ text: NSString, range: NSRange
    ) -> (pathRange: NSRange, line: Int?, column: Int?) {
        let start = range.location
        let end = range.upperBound
        var segStart = end - 1
        while segStart >= start, isDigit(text.character(at: segStart)) { segStart -= 1 }
        guard segStart >= start, text.character(at: segStart) == 0x3A,
              let line = parseDigits(text, from: segStart + 1, to: end), line > 0
        else { return (range, nil, nil) }

        var colStart = segStart - 1
        while colStart >= start, isDigit(text.character(at: colStart)) { colStart -= 1 }
        if colStart >= start, text.character(at: colStart) == 0x3A,
           let column = parseDigits(text, from: colStart + 1, to: segStart), column > 0 {
            return (NSRange(location: start, length: colStart - start), line, column)
        }
        return (NSRange(location: start, length: segStart - start), line, nil)
    }

    private static func isPathShaped(_ text: NSString, range: NSRange, relaxed: Bool) -> Bool {
        let start = range.location
        let end = range.upperBound
        let length = range.length
        if length >= 2, text.character(at: start) == 0x2F, text.character(at: start + 1) == 0x2F {
            return false
        }

        var slashes = 0
        var lastDot = -1
        var index = start
        while index < end {
            let c = text.character(at: index)
            if c == 0x2F {
                slashes += 1
                lastDot = -1
            } else if c == 0x2E {
                lastDot = index
            }
            index += 1
        }
        var hasExtension = false
        if lastDot > start, lastDot + 1 < end, let ext = extensionAfter(text, dot: lastDot, end: end) {
            hasExtension = knownExtensions.contains(ext)
        }

        if relaxed { return slashes > 0 || hasExtension }
        if hasExtension { return true }
        guard slashes > 0 else { return false }
        if isAnchored(text, start: start, end: end) { return true }
        if slashes >= 2 { return true }
        return segmentContainsDot(text, start: start, end: end)
    }

    private static func extensionAfter(_ text: NSString, dot: Int, end: Int) -> String? {
        var out = ""
        for index in (dot + 1)..<end {
            let c = text.character(at: index)
            if c == 0x2F { return nil }
            guard let scalar = UnicodeScalar(asciiLower(c)) else { continue }
            out.append(Character(scalar))
        }
        return out.isEmpty ? nil : out
    }

    private static func isAnchored(_ text: NSString, start: Int, end: Int) -> Bool {
        guard start < end else { return false }
        switch text.character(at: start) {
        case 0x2E:
            if start + 1 < end, text.character(at: start + 1) == 0x2F { return true }
            if start + 2 < end, text.character(at: start + 1) == 0x2E, text.character(at: start + 2) == 0x2F {
                return true
            }
            return false
        case 0x2F:
            return true
        case 0x7E:
            return start + 1 < end && text.character(at: start + 1) == 0x2F
        default:
            return false
        }
    }

    private static func segmentContainsDot(_ text: NSString, start: Int, end: Int) -> Bool {
        var segmentStart = start
        var index = start
        while index <= end {
            if index == end || text.character(at: index) == 0x2F {
                for probe in segmentStart..<index where text.character(at: probe) == 0x2E {
                    return true
                }
                segmentStart = index + 1
            }
            index += 1
        }
        return false
    }

    private static func isURL(_ text: NSString, range: NSRange) -> Bool {
        let start = range.location
        let end = range.upperBound
        for index in start..<max(start, end - 2) where text.character(at: index) == 0x3A {
            if text.character(at: index + 1) == 0x2F, text.character(at: index + 2) == 0x2F {
                return true
            }
        }
        if end - start >= 4, asciiLower(text.character(at: start)) == 0x77 {
            var matches = true
            for (offset, expected) in [UInt16(0x77), 0x77, 0x77, 0x2E].enumerated() {
                if asciiLower(text.character(at: start + offset)) != expected { matches = false; break }
            }
            if matches { return true }
        }
        for colon in start..<end where text.character(at: colon) == 0x3A {
            if colon - start > 1 {
                var allLetters = true
                for index in start..<colon where !isASCIILetter(text.character(at: index)) {
                    allLetters = false
                    break
                }
                if allLetters { return true }
            }
            break
        }
        return false
    }

    private static func parseDigits(_ text: NSString, from start: Int, to end: Int) -> Int? {
        var value = 0
        for index in start..<end {
            let digit = Int(text.character(at: index)) - 0x30
            if value > (Int.max - digit) / 10 { return nil }
            value = value * 10 + digit
        }
        return value
    }

    @inline(__always) private static func isDigit(_ ch: unichar) -> Bool { ch >= 0x30 && ch <= 0x39 }
    @inline(__always) private static func isASCIILetter(_ ch: unichar) -> Bool {
        (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A)
    }
    @inline(__always) private static func asciiLower(_ ch: unichar) -> unichar {
        ch >= 0x41 && ch <= 0x5A ? ch + 0x20 : ch
    }

    private static func isTokenCharacter(_ ch: unichar) -> Bool {
        switch ch {
        case 0x2F, 0x2E, 0x2D, 0x5F, 0x7E, 0x40, 0x3A, 0x2B: return true
        default:
            return (ch >= 0x30 && ch <= 0x39) || (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A)
        }
    }

    private static func isTrailingPunctuation(_ ch: unichar) -> Bool {
        switch ch {
        case 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x2D: return true
        default: return false
        }
    }
}
