import Foundation
import MarkdownCore

/// Find and replace (§9.4).
///
/// Search runs over the **source** text, always.  That is what makes a match
/// inside a hidden marker, a collapsed section, or an elided structural-zoom
/// range findable at all — the view's job is then to reveal whatever contains
/// the hit, which it can only do if the engine reports hits it currently isn't
/// showing.  A search over the rendered text would silently lose them.
public struct FindQuery: Equatable, Sendable {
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
    /// partial result reported as timed out instead of exhaustive. A var
    /// only so the serialized sibling-search suite can shorten it to
    /// exercise the timeout paths without a pathological pattern; nothing
    /// in production mutates it.
    static var maximumSearchDuration: TimeInterval = 1.0

    /// All matches, ascending.  Returns empty rather than throwing on a
    /// half-typed regex — the user is still typing and an error dialog per
    /// keystroke would be intolerable.
    static func matches(
        in text: String,
        query: FindQuery,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [NSRange] {
        outcomeMatches(in: text, query: query, shouldCancel: shouldCancel).ranges
    }

    /// Matches plus whether the bounded search stopped at the deadline and
    /// `ranges` is therefore partial. Callers that would present the ranges
    /// as exhaustive (multi-file search) must not discard this flag.
    static func outcomeMatches(
        in text: String,
        query: FindQuery,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> (ranges: [NSRange], timedOut: Bool) {
        let result = search(in: text, query: query, shouldCancel: shouldCancel)
        return (result?.results.map(\.range) ?? [], result?.timedOut ?? false)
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
    /// `shouldCancel` is threaded into the bounded search, which checks it
    /// between matches, so a superseded search stops instead of running to
    /// its deadline; the inline path is a single call it cannot interrupt,
    /// but that path is bounded by `inlineSearchLimit`.
    fileprivate static func searchAsync(
        in text: String,
        query: FindQuery,
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        completion: @escaping (SearchResult?) -> Void
    ) {
        searchQueue.async {
            let result = search(in: text, query: query, shouldCancel: shouldCancel)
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

    /// Outcome of a Replace All pass. A timed-out search found only part of
    /// the document, so its partial set must never act as exhaustive — and
    /// it must not look like "no matches" either, or the UI reports a
    /// successful "Replaced 0" for a search that never finished.
    enum ReplaceAllOutcome {
        case edits([TextEdit])
        case timedOut
    }

    static func replaceAllOutcome(in text: String, query: FindQuery, template: String) -> ReplaceAllOutcome {
        guard let search = search(in: text, query: query) else { return .edits([]) }
        guard !search.timedOut else { return .timedOut }
        return .edits(search.results.map { result in
            TextEdit(
                range: result.range,
                replacement: query.isRegex
                    ? search.regex.replacementString(for: result, in: text, offset: 0, template: template)
                    : template,
                summary: "Replace"
            )
        })
    }

    static func replaceAllEdits(in text: String, query: FindQuery, template: String) -> [TextEdit] {
        switch replaceAllOutcome(in: text, query: query, template: template) {
        case .edits(let edits): return edits
        case .timedOut: return []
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
    /// Cancellation for the in-flight async search, if any. Superseding or
    /// cancelling a search cancels this token so the bounded regex stops at
    /// its next match check instead of running to the deadline; the
    /// generation guard still decides whether a result may be applied.
    private var pendingSearchToken: SiblingSearchCancellationToken?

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
           searchResult?.timedOut != true {
            retirePendingSearch()
            return
        }
        retirePendingSearch()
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
            retirePendingSearch()
            completion?(true)
            return
        }
        retirePendingSearch()
        let issuedGeneration = generation
        let token = SiblingSearchCancellationToken()
        pendingSearchToken = token
        self.query = query
        isSearchTimedOut = false
        // The new query is already observable (callers read it to stage and
        // publish sibling results), so the previous query's cached result
        // must not remain observable beside it: single Replace trusts
        // `searchResult` whenever its text still matches, which would reuse
        // the old query's match ranges. Clearing here keeps the invariant
        // that query, matches, and searchResult always describe the same
        // search; readers that need a result re-search synchronously.
        searchResult = nil
        matches = []
        currentIndex = nil
        FindEngine.searchAsync(
            in: text, query: query, shouldCancel: { token.isCancelled }
        ) { [weak self] result in
            guard let self else { completion?(false); return }
            guard self.generation == issuedGeneration, !token.isCancelled else {
                completion?(false)
                return
            }
            if self.pendingSearchToken === token { self.pendingSearchToken = nil }
            self.apply(result, caret: caret)
            completion?(true)
        }
    }

    /// Invalidates any in-flight asynchronous search; its completion, when
    /// it eventually lands, is discarded as stale.
    func cancelPendingSearch() {
        retirePendingSearch()
    }

    /// Stops the in-flight async search's background work and bumps the
    /// generation so its completion is discarded even if a partial result
    /// comes back. Every path that supersedes a search — a newer update,
    /// a cache hit that makes the pending snapshot irrelevant, an explicit
    /// cancellation — goes through here so token and generation never drift.
    private func retirePendingSearch() {
        pendingSearchToken?.cancel()
        pendingSearchToken = nil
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
        retirePendingSearch()
        query = FindQuery()
        matches = []
        currentIndex = nil
        searchResult = nil
        isSearchTimedOut = false
    }
}

// MARK: - Cross-file search (§9.4, ⌘⇧F)

/// One hit from a multi-file search, carrying enough context to render it in
/// either the sibling-results panel or the workspace sidebar.
public struct SearchHit: Sendable, Hashable, Identifiable {
    public var id: String { "\(fileID):\(range.location):\(range.length)" }
    public let fileID: String
    public let url: URL
    public let relativePath: String
    public let displayName: String
    /// Range within that file's text.
    public let range: NSRange
    /// The containing paragraph/heading (sibling search) or line (workspace
    /// search), for rendered context.
    public let contextRange: NSRange
    public let contextText: String
    public let line: Int
    public let heading: String?
}

/// The one multi-file search.  Both cross-file surfaces build `Source`s —
/// sibling files read on demand with byte caps, workspace entries carry
/// indexed headings and re-read within their indexed bound — and this core
/// owns matching, cap accounting, cancellation, and context derivation, so
/// the surfaces cannot drift apart again.  Still no vault (§2): sources are
/// exactly the files the caller already has.
enum MultiFileSearch {
    struct Limits: Sendable {
        var maximumFileBytes: Int64
        var maximumTotalBytes: Int64
        var limitPerFile: Int

        /// Sibling search (§9.4): shallow, on-demand reads of nearby files.
        static let sibling = Limits(
            maximumFileBytes: 4 * 1_024 * 1_024,
            maximumTotalBytes: 32 * 1_024 * 1_024,
            limitPerFile: 20
        )

        /// Workspace search: the index already enforced its own file and
        /// total bounds at scan time (10 MB / 100 MB by default), so the
        /// search itself is unbounded apart from the per-file hit cap.
        static func workspace(limitPerFile: Int = 100) -> Limits {
            Limits(
                maximumFileBytes: Int64.max,
                maximumTotalBytes: Int64.max,
                limitPerFile: limitPerFile
            )
        }
    }

    enum ContextStyle: Sendable {
        /// Paragraph/heading block context from a fresh parse, falling back
        /// to the containing line (the sibling-results panel).
        case blockOrLine
        /// Containing-line context from line-start offsets, with headings
        /// supplied by the caller's indexed entry (the workspace sidebar).
        case line
    }

    struct Source: Sendable {
        let url: URL
        let fileID: String
        let relativePath: String
        let displayName: String
        /// Expected size for cap accounting: `nil` (unknown) or negative
        /// skips the source, as does a size over either cap.  The size counts
        /// toward the total before the text is loaded, even if loading then
        /// fails — the previous sibling behavior.
        let byteCount: Int64?
        /// Headings from an index, used by `.line` context; `nil` derives
        /// headings from the parsed text instead.
        let indexedHeadings: [WorkspaceHeading]?
        let loadText: @Sendable () -> String?
    }

    /// A scan whose per-file bounded search hit the deadline is partial:
    /// that file contributes no hits at all, rather than the prefix found
    /// before the deadline presented as its complete match set. Other files
    /// are still searched, and `timedOutFileCount` says the scan is not
    /// exhaustive — the outcome travels through this core (both the sibling
    /// runner and `MultiFileSearchSession` unwrap `hits`) so neither
    /// surface can publish partial per-file matches as complete.
    struct SearchOutcome: Sendable {
        let hits: [SearchHit]
        let timedOutFileCount: Int

        var isPartial: Bool { timedOutFileCount > 0 }
    }

    static func search(
        _ query: FindQuery,
        sources: [Source],
        limits: Limits,
        context: ContextStyle,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> SearchOutcome {
        var hits: [SearchHit] = []
        var timedOutFileCount = 0
        var bytesRead: Int64 = 0
        for source in sources {
            guard !shouldCancel() else { return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount) }
            guard let byteCount = source.byteCount,
                  byteCount >= 0,
                  byteCount <= limits.maximumFileBytes,
                  byteCount <= limits.maximumTotalBytes - bytesRead
            else { continue }
            bytesRead += byteCount
            guard let text = source.loadText(), !text.isEmpty else { continue }
            guard !shouldCancel() else { return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount) }
            let outcome = FindEngine.outcomeMatches(in: text, query: query, shouldCancel: shouldCancel)
            if outcome.timedOut {
                timedOutFileCount += 1
                continue
            }
            let ranges = outcome.ranges
            guard !ranges.isEmpty else { continue }
            guard !shouldCancel() else { return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount) }

            switch context {
            case .blockOrLine:
                let document = MarkdownParser.parse(text, options: .structureOnly)
                for range in ranges.prefix(limits.limitPerFile) {
                    guard !shouldCancel() else { return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount) }
                    let contextRange = blockContextRange(for: range, in: document)
                    hits.append(SearchHit(
                        fileID: source.fileID,
                        url: source.url,
                        relativePath: source.relativePath,
                        displayName: source.displayName,
                        range: range,
                        contextRange: contextRange,
                        contextText: document.substring(contextRange),
                        line: document.line(at: range.location),
                        heading: enclosingHeading(for: range, in: document)?.title
                    ))
                }
            case .line:
                let nsText = text as NSString
                let lineStarts = lineStartOffsets(in: nsText)
                for range in ranges.prefix(limits.limitPerFile) {
                    guard !shouldCancel() else { return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount) }
                    let line = lineNumber(at: range.location, starts: lineStarts)
                    let contextRange = rangeOfLine(line, starts: lineStarts, in: nsText)
                    hits.append(SearchHit(
                        fileID: source.fileID,
                        url: source.url,
                        relativePath: source.relativePath,
                        displayName: source.displayName,
                        range: range,
                        contextRange: contextRange,
                        contextText: nsText.substring(with: contextRange),
                        line: line,
                        heading: source.indexedHeadings?.last { $0.range.location <= range.location }?.title
                    ))
                }
            }
        }
        return SearchOutcome(hits: hits, timedOutFileCount: timedOutFileCount)
    }

    /// A sibling file: size from the filesystem for cap accounting, text
    /// decoded with the editor's decoder on demand.
    static func siblingSource(for url: URL) -> Source {
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return Source(
            url: url,
            fileID: url.standardizedFileURL.path,
            relativePath: url.lastPathComponent,
            displayName: url.deletingPathExtension().lastPathComponent,
            byteCount: size.map(Int64.init),
            indexedHeadings: nil,
            loadText: {
                guard let result = try? DocumentIO.read(contentsOf: url) else { return nil }
                return result.text
            }
        )
    }

    private static func blockContextRange(for range: NSRange, in document: ParsedDocument) -> NSRange {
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

    private static func lineStartOffsets(in text: NSString) -> [Int] {
        var starts = [0]
        let length = text.length
        for index in 0..<length {
            switch text.character(at: index) {
            case 0x0D where index + 1 < length && text.character(at: index + 1) == 0x0A:
                continue
            case 0x0A, 0x0D:
                starts.append(index + 1)
            default:
                break
            }
        }
        return starts
    }

    private static func lineNumber(at offset: Int, starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if starts[mid] <= offset {
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return max(1, high + 1)
    }

    private static func rangeOfLine(_ line: Int, starts: [Int], in text: NSString) -> NSRange {
        let index = line - 1
        let start = starts[index]
        var end = index + 1 < starts.count ? starts[index + 1] : text.length
        while end > start {
            let unit = text.character(at: end - 1)
            guard unit == 0x0A || unit == 0x0D else { break }
            end -= 1
        }
        return NSRange(location: start, length: end - start)
    }
}

/// Async multi-file search coordinator: a new search cancels the old one
/// and only the latest generation may call `onUpdate`.  Both the workspace
/// sidebar and the sibling panel run through this session; callers keep only
/// their presentation adapters (the sibling panel's immediate staging and
/// scanner/query publish guards live in the window controller).
@MainActor
final class MultiFileSearchSession {
    var onUpdate: (([SearchHit]) -> Void)?

    /// Test seam replacing the whole search; generation and cancellation
    /// handling stay here.  `nil` (production) runs `MultiFileSearch.search`
    /// with the limits and context passed to `start`.
    var searchOverride: (@Sendable (FindQuery, [MultiFileSearch.Source], @escaping @Sendable () -> Bool) -> [SearchHit])?

    private var task: Task<Void, Never>?
    private var cancellationToken = SiblingSearchCancellationToken()
    private var generation = 0

    deinit { task?.cancel() }

    func start(
        query: FindQuery,
        sources: [MultiFileSearch.Source],
        limits: MultiFileSearch.Limits,
        context: MultiFileSearch.ContextStyle
    ) {
        generation &+= 1
        let issuedGeneration = generation
        task?.cancel()
        // The detached search reads only its token, never the Task, so
        // cancelling the task alone leaves it loading and matching files
        // until it finishes. Cancel its token before replacing it.
        cancellationToken.cancel()
        let token = SiblingSearchCancellationToken()
        cancellationToken = token
        let search: @Sendable (FindQuery, [MultiFileSearch.Source], @escaping @Sendable () -> Bool) -> [SearchHit] =
            searchOverride ?? { searchQuery, searchSources, shouldCancel in
                MultiFileSearch.search(
                    searchQuery, sources: searchSources, limits: limits, context: context,
                    shouldCancel: shouldCancel
                ).hits
            }
        task = Task { [weak self] in
            let hits = await Task.detached(priority: .userInitiated) {
                search(query, sources) { token.isCancelled }
            }.value
            guard !Task.isCancelled else { return }
            guard let self, self.generation == issuedGeneration else { return }
            // Timed-out files already contribute no hits in the core; the
            // session signature stays hits-only for the workspace panel.
            self.onUpdate?(hits)
        }
    }

    func cancel() {
        generation &+= 1
        cancellationToken.cancel()
        task?.cancel()
        task = nil
    }

    /// Lets tests wait until the in-flight task's completion (or discard) ran.
    func waitForIdleForTesting() async {
        guard let task else { return }
        await task.value
    }
}
