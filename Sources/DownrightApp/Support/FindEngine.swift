import Foundation
import MarkdownCore

struct FindQuery: Equatable, Sendable {
    var text: String = ""
    var isRegex: Bool = false
    var caseSensitive: Bool = false
    var wholeWord: Bool = false
    var scope: NSRange?

    var isEmpty: Bool { text.isEmpty }

    fileprivate var pattern: String? {
        guard !text.isEmpty else { return nil }
        let escaped = isRegex ? text : NSRegularExpression.escapedPattern(for: text)
        return wholeWord ? "\\b(?:\(escaped))\\b" : escaped
    }

    fileprivate var options: NSRegularExpression.Options {
        caseSensitive ? [] : [.caseInsensitive]
    }
}

enum FindEngine {
    static func matches(in text: String, query: FindQuery) -> [NSRange] {
        search(in: text, query: query)?.results.map(\.range) ?? []
    }

    fileprivate struct SearchResult {
        let text: String
        let regex: NSRegularExpression
        let results: [NSTextCheckingResult]
    }

    fileprivate static func search(in text: String, query: FindQuery) -> SearchResult? {
        guard let pattern = query.pattern,
              let regex = try? NSRegularExpression(pattern: pattern, options: query.options)
        else { return nil }
        let full = NSRange(location: 0, length: (text as NSString).length)
        let scope = query.scope.map { NSIntersectionRange($0, full) } ?? full
        guard scope.length > 0 else { return nil }
        return SearchResult(
            text: text,
            regex: regex,
            results: regex.matches(in: text, options: [], range: scope).filter { $0.range.length > 0 }
        )
    }

    static func isValid(_ query: FindQuery) -> Bool {
        guard let pattern = query.pattern else { return true }
        return (try? NSRegularExpression(pattern: pattern, options: query.options)) != nil
    }

    static func replacement(for match: NSRange, in text: String, query: FindQuery, template: String) -> String {
        guard query.isRegex,
              let search = search(in: text, query: query),
              let result = search.results.first(where: { $0.range == match })
        else { return template }
        return search.regex.replacementString(for: result, in: text, offset: 0, template: template)
    }

    static func replaceAllEdits(in text: String, query: FindQuery, template: String) -> [TextEdit] {
        guard let search = search(in: text, query: query) else { return [] }
        return search.results.map { result in
            TextEdit(
                range: result.range,
                replacement: query.isRegex
                    ? search.regex.replacementString(for: result, in: text, offset: 0, template: template)
                    : template,
                summary: "Replace"
            )
        }
    }
}

final class FindSession {
    private(set) var query = FindQuery()
    private(set) var matches: [NSRange] = []
    private(set) var currentIndex: Int?
    private var searchResult: FindEngine.SearchResult?

    var isEmpty: Bool { matches.isEmpty }
    var count: Int { matches.count }

    var statusText: String {
        guard !query.isEmpty else { return "" }
        guard !matches.isEmpty else { return "No matches" }
        guard let currentIndex else { return "\(matches.count) matches" }
        return "\(currentIndex + 1) of \(matches.count)"
    }

    var currentMatch: NSRange? {
        guard let currentIndex, currentIndex < matches.count else { return nil }
        return matches[currentIndex]
    }

    func update(query: FindQuery, in text: String, caret: Int, preservingCurrentMatch: Bool = false) {
        if preservingCurrentMatch, query == self.query,
           searchResult?.text.utf16.elementsEqual(text.utf16) == true { return }
        self.query = query
        searchResult = FindEngine.search(in: text, query: query)
        matches = searchResult?.results.map(\.range) ?? []
        currentIndex = matches.firstIndex { $0.location >= caret } ?? (matches.isEmpty ? nil : 0)
    }

    func replacementEdit(in text: String, template: String, caret: Int) -> TextEdit? {
        if searchResult?.text.utf16.elementsEqual(text.utf16) != true {
            update(query: query, in: text, caret: caret)
        }
        guard let searchResult, let currentIndex,
              searchResult.results.indices.contains(currentIndex) else { return nil }
        let result = searchResult.results[currentIndex]
        let replacement = query.isRegex
            ? searchResult.regex.replacementString(for: result, in: searchResult.text, offset: 0, template: template)
            : template
        return TextEdit(range: result.range, replacement: replacement, summary: "Replace")
    }

    @discardableResult
    func advance(forward: Bool) -> NSRange? {
        guard !matches.isEmpty else { return nil }
        let index = currentIndex ?? (forward ? -1 : 0)
        let next = forward
            ? (index + 1) % matches.count
            : (index - 1 + matches.count) % matches.count
        currentIndex = next
        return matches[next]
    }

    func clear() {
        query = FindQuery()
        matches = []
        currentIndex = nil
        searchResult = nil
    }
}


enum SiblingSearch {
    static let maximumFileBytes = 4 * 1_024 * 1_024
    static let maximumTotalBytes = 32 * 1_024 * 1_024
    struct Hit: Identifiable, Sendable {
        var id: String { "\(url.path):\(range.location)" }
        var url: URL
        var displayName: String
        var range: NSRange
        var contextRange: NSRange
        var contextText: String
        var headingTitle: String?
        var lineNumber: Int
    }

    static func search(
        _ query: FindQuery,
        in urls: [URL],
        limitPerFile: Int = 20,
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Hit] {
        var hits: [Hit] = []
        var bytesRead = 0
        for url in urls {
            guard !shouldCancel() else { return hits }
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size >= 0,
                  size <= maximumFileBytes,
                  bytesRead + size <= maximumTotalBytes
            else { continue }
            bytesRead += size
            guard let (text, _) = try? DocumentIO.read(contentsOf: url) else { continue }
            guard !shouldCancel() else { return hits }
            let ranges = FindEngine.matches(in: text, query: query)
            guard !ranges.isEmpty else { continue }
            guard !shouldCancel() else { return hits }

            let document = MarkdownParser.parse(text, options: .structureOnly)
            for range in ranges.prefix(limitPerFile) {
                guard !shouldCancel() else { return hits }
                let context = contextRange(for: range, in: document)
                hits.append(Hit(
                    url: url,
                    displayName: url.deletingPathExtension().lastPathComponent,
                    range: range,
                    contextRange: context,
                    contextText: document.substring(context),
                    headingTitle: enclosingHeading(for: range, in: document)?.title,
                    lineNumber: document.line(at: range.location)
                ))
            }
        }
        return hits
    }

    private static func contextRange(for range: NSRange, in document: ParsedDocument) -> NSRange {
        guard let block = document.root.block(at: range.location) else {
            return document.range(ofLine: document.line(at: range.location))
        }
        switch block.content {
        case .paragraph, .heading:
            return block.range
        default:
            return document.range(ofLine: document.line(at: range.location))
        }
    }

    private static func enclosingHeading(for range: NSRange, in document: ParsedDocument) -> HeadingNode? {
        document.headings.last { $0.range.location <= range.location }
    }
}
