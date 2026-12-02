import Foundation

public struct WorkspaceSearchQuery: Sendable, Equatable {
    public var text: String
    public var isRegex: Bool
    public var caseSensitive: Bool
    public var wholeWord: Bool

    public init(text: String, isRegex: Bool = false, caseSensitive: Bool = false, wholeWord: Bool = false) {
        self.text = text
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
    }

    var pattern: String? {
        guard !text.isEmpty else { return nil }
        let escaped = isRegex ? text : NSRegularExpression.escapedPattern(for: text)
        return wholeWord ? "\\b\(escaped)\\b" : escaped
    }
}

public struct WorkspaceSearchResult: Sendable, Hashable, Identifiable {
    public var id: String { "\(fileID):\(range.location):\(range.length)" }
    public let fileID: String
    public let url: URL
    public let relativePath: String
    public let range: NSRange
    public let contextRange: NSRange
    public let contextText: String
    public let line: Int
    public let heading: String?

    public init(
        fileID: String,
        url: URL,
        relativePath: String,
        range: NSRange,
        contextRange: NSRange,
        contextText: String,
        line: Int,
        heading: String?
    ) {
        self.fileID = fileID
        self.url = url
        self.relativePath = relativePath
        self.range = range
        self.contextRange = contextRange
        self.contextText = contextText
        self.line = line
        self.heading = heading
    }
}

public struct WorkspaceSearchMention: Sendable, Hashable, Identifiable {
    public var id: String { "\(fileID):\(range.location):\(target)" }
    public let fileID: String
    public let range: NSRange
    public let target: String

    public init(fileID: String, range: NSRange, target: String) {
        self.fileID = fileID
        self.range = range
        self.target = target
    }
}

enum WorkspaceSearch {
    static func search(
        _ query: WorkspaceSearchQuery,
        in snapshot: WorkspaceIndexSnapshot,
        limitPerFile: Int = 100
    ) -> [WorkspaceSearchResult] {
        guard let pattern = query.pattern,
              let regex = try? NSRegularExpression(
                pattern: pattern,
                options: query.caseSensitive ? [] : [.caseInsensitive]
              ) else { return [] }
        return snapshot.entries.flatMap { entry -> [WorkspaceSearchResult] in
            guard let text = resolvedText(for: entry), !text.isEmpty else { return [] }
            let ns = text as NSString
            let lineStarts = lineStartOffsets(in: ns)
            let full = NSRange(location: 0, length: ns.length)
            return Array(regex.matches(in: text, options: [], range: full)
                .prefix(limitPerFile)
                .map { match in
                    let line = lineNumber(at: match.range.location, starts: lineStarts)
                    let context = rangeOfLine(line, starts: lineStarts, in: ns)
                    let heading = entry.headings.last { $0.range.location <= match.range.location }?.title
                    return WorkspaceSearchResult(
                        fileID: entry.id, url: entry.url, relativePath: entry.relativePath,
                        range: match.range, contextRange: context,
                        contextText: ns.substring(with: context),
                        line: line, heading: heading
                    )
                })
        }
    }

    static func isValid(_ query: WorkspaceSearchQuery) -> Bool {
        guard let pattern = query.pattern else { return true }
        return (try? NSRegularExpression(pattern: pattern, options: query.caseSensitive ? [] : [.caseInsensitive])) != nil
    }

    static func unlinkedMentions(
        snapshot: WorkspaceIndexSnapshot,
        graph: WorkspaceLinkGraph?
    ) -> [String: [WorkspaceSearchMention]] {
        let linkedPairs = Set((graph?.outgoing ?? [:]).flatMap { source, links in
            links.compactMap { link in link.targetFile.map { "\(source)->\($0)" } }
        })
        var result: [String: [WorkspaceSearchMention]] = [:]
        // Stem → files inverted index so mentions stay O(files · hits), not O(files²).
        var stemToTargets: [String: [WorkspaceIndexEntry]] = [:]
        for target in snapshot.entries {
            let stem = URL(fileURLWithPath: target.relativePath).deletingPathExtension().lastPathComponent
            guard stem.count > 1 else { continue }
            stemToTargets[stem, default: []].append(target)
        }
        for (stem, targets) in stemToTargets {
            let query = WorkspaceSearchQuery(text: stem, wholeWord: true)
            for source in snapshot.entries {
                for target in targets where source.id != target.id
                    && !linkedPairs.contains("\(source.id)->\(target.id)") {
                    for hit in search(query, in: WorkspaceIndexSnapshot(
                        rootURL: snapshot.rootURL, revision: snapshot.revision, entries: [source]
                    ), limitPerFile: 20) {
                        result[target.id, default: []].append(WorkspaceSearchMention(
                            fileID: source.id, range: hit.range, target: stem
                        ))
                    }
                }
            }
        }
        return result
    }

    private static func resolvedText(for entry: WorkspaceIndexEntry) -> String? {
        if !entry.text.isEmpty { return entry.text }
        return WorkspaceIndex.readFile(entry.url, maximumBytes: entry.byteCount)?.text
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

/// Async search coordinator.  A new query cancels the old one and only the
/// latest revision may call `onUpdate`.
@MainActor
final class WorkspaceSearchSession {
    var onUpdate: (([WorkspaceSearchResult]) -> Void)?
    private var task: Task<Void, Never>?
    private var revision = 0

    deinit { task?.cancel() }

    func start(query: WorkspaceSearchQuery, snapshot: WorkspaceIndexSnapshot) {
        revision += 1
        let currentRevision = revision
        task?.cancel()
        task = Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                WorkspaceSearch.search(query, in: snapshot)
            }.value
            guard !Task.isCancelled else { return }
            guard let self, self.revision == currentRevision else { return }
            self.onUpdate?(results)
        }
    }

    func cancel() {
        revision += 1
        task?.cancel()
        task = nil
    }
}
