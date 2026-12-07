import Foundation

/// Boundary names for `WorkspaceSidebarView`, which is outside this lane's
/// ownership and still spells the query/result types the workspace way.
/// The one query core is `FindQuery`; the one result core is `SearchHit`.
public typealias WorkspaceSearchQuery = FindQuery
public typealias WorkspaceSearchResult = SearchHit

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

/// Workspace search over an index snapshot.  This is only the snapshot
/// adapter: it turns entries into `MultiFileSearch.Source`s (indexed
/// headings, text re-read within the indexed byte bound because the index
/// stores no text) and lets the shared core do the searching.
enum WorkspaceSearch {
    static func search(
        _ query: FindQuery,
        in snapshot: WorkspaceIndexSnapshot,
        limitPerFile: Int = 100,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [SearchHit] {
        MultiFileSearch.search(
            query,
            sources: snapshot.entries.map(source),
            limits: .workspace(limitPerFile: limitPerFile),
            context: .line,
            shouldCancel: shouldCancel
        ).hits
    }

    static func source(for entry: WorkspaceIndexEntry) -> MultiFileSearch.Source {
        MultiFileSearch.Source(
            url: entry.url,
            fileID: entry.id,
            relativePath: entry.relativePath,
            displayName: entry.url.deletingPathExtension().lastPathComponent,
            byteCount: entry.byteCount,
            indexedHeadings: entry.headings,
            loadText: {
                if !entry.text.isEmpty { return entry.text }
                return WorkspaceIndex.readFile(entry.url, maximumBytes: entry.byteCount)?.text
            }
        )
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
            let query = FindQuery(text: stem, wholeWord: true)
            for sourceEntry in snapshot.entries {
                for target in targets where sourceEntry.id != target.id
                    && !linkedPairs.contains("\(sourceEntry.id)->\(target.id)") {
                    for hit in search(query, in: WorkspaceIndexSnapshot(
                        rootURL: snapshot.rootURL, revision: snapshot.revision, entries: [sourceEntry]
                    ), limitPerFile: 20) {
                        result[target.id, default: []].append(WorkspaceSearchMention(
                            fileID: sourceEntry.id, range: hit.range, target: stem
                        ))
                    }
                }
            }
        }
        return result
    }
}
