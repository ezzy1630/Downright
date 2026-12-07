import Foundation
import MarkdownCore

/// Find and replace (§9.4).
///
/// Search runs over the **source** text, always.  That is what makes a match
/// inside a hidden marker, a collapsed section, or an elided structural-zoom
/// range findable at all — the view's job is then to reveal whatever contains
/// the hit, which it can only do if the engine reports hits it currently isn't
/// showing.  A search over the rendered text would silently lose them.
struct FindQuery: Equatable, Sendable {
    static let unavailableScope = NSRange(location: 0, length: 0)

    var text: String = ""
    var isRegex: Bool = false
    var caseSensitive: Bool = false
    var wholeWord: Bool = false
    /// Restricts the search, for "in selection" mode.
    var scope: NSRange?

    var isEmpty: Bool { text.isEmpty }

    var withoutScope: FindQuery {
        var query = self
        query.scope = nil
        return query
    }

    func resolvingScope(_ selection: NSRange?) -> FindQuery {
        guard scope != nil else { return self }
        var query = self
        query.scope = selection ?? Self.unavailableScope
        return query
    }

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
    /// Scopes up to this many UTF-16 units search inline on the calling
    /// thread.  Above it the regex runs on a background queue bounded by
    /// `maximumSearchDuration`: `matches(in:query:)` is called
    /// synchronously from `@MainActor` find paths, and a pathological
    /// pattern (catastrophic backtracking) must not be able to wedge the
    /// main thread forever.  The inline path keeps small searches — the
    /// common case, and every regression test — allocation- and hop-free.
    static let inlineSearchLimit = 32_768
    /// Longest a large-scope search may run before it is abandoned and its
    /// partial result reported as timed out instead of exhaustive.
    static let maximumSearchDuration: TimeInterval = 1.0

    /// All matches, ascending.  Returns empty rather than throwing on a
    /// half-typed regex — the user is still typing and an error dialog per
    /// keystroke would be intolerable.
    static func matches(
        in text: String,
        query: FindQuery,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [NSRange] {
        search(in: text, query: query, shouldCancel: shouldCancel)?.results.map(\.range) ?? []
    }

    fileprivate struct SearchResult {
        let text: String
        let regex: NSRegularExpression
        let results: [NSTextCheckingResult]
        /// True when the deadline stopped the search early.  `results` is
        /// then partial: hit highlighting may show what was found, but
        /// Replace All must not act on it as if it were exhaustive.
        var timedOut = false
    }

    fileprivate static let searchQueue = DispatchQueue(
        label: "com.downright.find-search", qos: .userInitiated, attributes: .concurrent)

    fileprivate static func search(
        in text: String,
        query: FindQuery,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> SearchResult? {
        guard let pattern = query.pattern,
              let regex = try? NSRegularExpression(pattern: pattern, options: query.options)
        else { return nil }
        let full = NSRange(location: 0, length: (text as NSString).length)
        let scope = query.scope.map { NSIntersectionRange($0, full) } ?? full
        guard scope.length > 0 else { return nil }
        if scope.length <= inlineSearchLimit {
            return SearchResult(
                text: text,
                regex: regex,
                results: regex.matches(in: text, options: [], range: scope).filter { $0.range.length > 0 }
            )
        }
        return boundedSearch(regex: regex, in: text, scope: scope, shouldCancel: shouldCancel)
    }

    /// Runs the regex off the calling thread, waiting at most
    /// `maximumSearchDuration` (plus a short grace for the worker to notice
    /// the deadline between matches).  On timeout the worker is asked to
    /// stop and whatever it found so far is returned flagged `timedOut`;
    /// a worker stuck inside a single catastrophic match is simply
    /// abandoned — its box is discarded, so no stale result can land.
    fileprivate static func boundedSearch(
        regex: NSRegularExpression,
        in text: String,
        scope: NSRange,
        shouldCancel: @escaping @Sendable () -> Bool
    ) -> SearchResult {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var results: [NSTextCheckingResult] = []
            private var timedOut = false
            private var cancelled = false

            func append(_ result: NSTextCheckingResult) {
                lock.lock(); results.append(result); lock.unlock()
            }
            func markTimedOut() {
                lock.lock(); timedOut = true; lock.unlock()
            }
            func cancel() {
                lock.lock(); cancelled = true; lock.unlock()
            }
            var isCancelled: Bool {
                lock.lock(); defer { lock.unlock() }; return cancelled
            }
            func snapshot() -> (results: [NSTextCheckingResult], timedOut: Bool) {
                lock.lock(); defer { lock.unlock() }
                return (results, timedOut)
            }
        }

        let box = Box()
        let deadline = Date().addingTimeInterval(maximumSearchDuration)
        let finished = DispatchSemaphore(value: 0)
        searchQueue.async {
            var checkedMatches = 0
            regex.enumerateMatches(in: text, options: [], range: scope) { result, _, stop in
                checkedMatches += 1
                if checkedMatches % 256 == 1 {
                    let now = Date()
                    if now > deadline {
                        box.markTimedOut()
                        stop.pointee = true
                        return
                    }
                    if box.isCancelled || shouldCancel() {
                        stop.pointee = true
                        return
                    }
                }
                guard let result, result.range.length > 0 else { return }
                box.append(result)
            }
            finished.signal()
        }
        if finished.wait(timeout: .now() + maximumSearchDuration + 0.25) == .timedOut {
            box.markTimedOut()
            box.cancel()
        }
        let snapshot = box.snapshot()
        return SearchResult(text: text, regex: regex, results: snapshot.results, timedOut: snapshot.timedOut)
    }

    /// Off-main search for callers that can adopt a result later instead of
    /// blocking on it.  The completion always fires on the main queue.
    fileprivate static func searchAsync(
        in text: String,
        query: FindQuery,
        completion: @escaping (SearchResult?) -> Void
    ) {
        searchQueue.async {
            let result = search(in: text, query: query)
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Whether a partially typed regex is currently valid, for the field's
    /// error affordance.
    static func isValid(_ query: FindQuery) -> Bool {
        guard let pattern = query.pattern else { return true }
        return (try? NSRegularExpression(pattern: pattern, options: query.options)) != nil
    }

    /// Expands `$1`-style references when the query is a regex; otherwise the
    /// template is literal, which is what a non-regex user expects of a `$`.
    static func replacement(for match: NSRange, in text: String, query: FindQuery, template: String) -> String {
        guard query.isRegex,
              let search = search(in: text, query: query),
              let result = search.results.first(where: { $0.range == match })
        else { return template }
        // Preserve the original search scope: narrowing it to the matched text
        // changes lookarounds, anchors, and captures that depend on surrounding text.
        return search.regex.replacementString(for: result, in: text, offset: 0, template: template)
    }

    static func replaceAllEdits(in text: String, query: FindQuery, template: String) -> [TextEdit] {
        // A timed-out search found only part of the document; replacing the
        // partial set would silently leave the rest behind.  No edits is
        // the honest answer there.
        guard let search = search(in: text, query: query), !search.timedOut else { return [] }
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

/// Tracks the current match across edits so `⌘G` means "the next one after
/// where I am", not "the next one after the last one I happened to visit".
final class FindSession {
    private(set) var query = FindQuery()
    private(set) var matches: [NSRange] = []
    private(set) var currentIndex: Int?
    /// Monotonic token for asynchronous updates: every new search (and
    /// every cancellation) bumps it, so a slow completion from an older
    /// query is discarded instead of replacing newer results.
    private(set) var generation = 0
    /// True when the last search hit `FindEngine.maximumSearchDuration`;
    /// its matches are partial and the next update retries the search
    /// rather than trusting the cached snapshot.
    private(set) var isSearchTimedOut = false
    private var searchResult: FindEngine.SearchResult?

    var isEmpty: Bool { matches.isEmpty }
    var count: Int { matches.count }

    var statusText: String {
        guard !query.isEmpty else { return "" }
        guard !isSearchTimedOut else { return L10n.tr("Search timed out") }
        guard !matches.isEmpty else { return L10n.tr("No matches") }
        guard let currentIndex else { return L10n.tr("%lld matches", matches.count) }
        return L10n.tr("%lld of %lld", currentIndex + 1, matches.count)
    }

    var currentMatch: NSRange? {
        guard let currentIndex, currentIndex < matches.count else { return nil }
        return matches[currentIndex]
    }

    func update(query: FindQuery, in text: String, caret: Int, preservingCurrentMatch: Bool = false) {
        if preservingCurrentMatch, query == self.query,
           searchResult?.text.utf16.elementsEqual(text.utf16) == true,
           searchResult?.timedOut != true { return }
        generation &+= 1
        self.query = query
        apply(FindEngine.search(in: text, query: query), caret: caret)
    }

    /// Searches off the calling thread and applies the result on the main
    /// queue only if no newer search (or cancellation) has superseded it.
    /// `completion` receives whether this result was the one applied.
    func updateAsync(
        query: FindQuery,
        in text: String,
        caret: Int,
        preservingCurrentMatch: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        if preservingCurrentMatch, query == self.query,
           searchResult?.text.utf16.elementsEqual(text.utf16) == true,
           searchResult?.timedOut != true {
            completion?(true)
            return
        }
        generation &+= 1
        let issuedGeneration = generation
        self.query = query
        isSearchTimedOut = false
        FindEngine.searchAsync(in: text, query: query) { [weak self] result in
            guard let self else { completion?(false); return }
            guard self.generation == issuedGeneration else { completion?(false); return }
            self.apply(result, caret: caret)
            completion?(true)
        }
    }

    /// Invalidates any in-flight asynchronous search; its completion, when
    /// it eventually lands, is discarded as stale.
    func cancelPendingSearch() {
        generation &+= 1
    }

    private func apply(_ result: FindEngine.SearchResult?, caret: Int) {
        searchResult = result
        isSearchTimedOut = result?.timedOut ?? false
        matches = result?.results.map(\.range) ?? []
        currentIndex = matches.firstIndex { $0.location >= caret } ?? (matches.isEmpty ? nil : 0)
    }

    /// Uses the captures from the search that selected this hit, without running
    /// the regex again. Edits may precede the debounced find refresh, so check
    /// the exact UTF-16 snapshot before trusting any cached source range. A
    /// changed snapshot re-derives the hit from the editor's current caret;
    /// a cached match position may no longer identify the same occurrence.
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
        generation &+= 1
        query = FindQuery()
        matches = []
        currentIndex = nil
        searchResult = nil
        isSearchTimedOut = false
    }
}

// MARK: - Cross-file search (§9.4, ⌘⇧F)

/// Searches sibling files and returns enough context to render each hit.
/// Still no index and no vault (§2): it reads the same shallow file list the
/// sidebar already has, on demand.
enum SiblingSearch {
    static let maximumFileBytes = 4 * 1_024 * 1_024
    static let maximumTotalBytes = 32 * 1_024 * 1_024
    struct Hit: Identifiable, Sendable {
        var id: String { "\(url.path):\(range.location)" }
        var url: URL
        var displayName: String
        /// Range within that file's text.
        var range: NSRange
        /// The containing paragraph or heading line, for rendered context.
        var contextRange: NSRange
        var contextText: String
        var headingTitle: String?
        var lineNumber: Int
    }

    static func search(
        _ query: FindQuery,
        in urls: [URL],
        limitPerFile: Int = 20,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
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
            let ranges = FindEngine.matches(in: text, query: query, shouldCancel: shouldCancel)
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
        // A whole code block or table as context is too much; a line is enough.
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
