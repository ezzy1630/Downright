import Foundation
import MarkdownCore
import MarkdownRender

struct ScrollAnchor: Codable, Equatable {
    var headingSlug: String
    var headingIndex: Int
    var fractionThroughSection: Double

    static let top = ScrollAnchor(headingSlug: "", headingIndex: 0, fractionThroughSection: 0)
}

struct DocumentState: Codable, Equatable {
    var path: String
    var lastSeenHash: String
    var reviewBaselineHash: String
    var marks: [ChangeTracker.PersistedMark]
    var anchor: ScrollAnchor
    var mode: RenderMode
    var zoomLevel: ZoomLevel
    var foldedHeadings: Set<String>
    var expandedCodeBlocks: Set<Int>
    var collapsedCodeBlocks: Set<Int>
    var lastOpened: Date
    var sidebarVisible: Bool
    var selectionLocation: Int
    var selectionLength: Int
    var splitViewEnabled: Bool

    init(path: String) {
        self.path = path
        self.lastSeenHash = ""
        self.reviewBaselineHash = ""
        self.marks = []
        self.anchor = .top
        self.mode = .live
        self.zoomLevel = .everything
        self.foldedHeadings = []
        self.expandedCodeBlocks = []
        self.collapsedCodeBlocks = []
        self.lastOpened = Date()
        self.sidebarVisible = false
        self.selectionLocation = 0
        self.selectionLength = 0
        self.splitViewEnabled = false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        lastSeenHash = try c.decodeIfPresent(String.self, forKey: .lastSeenHash) ?? ""
        reviewBaselineHash = try c.decodeIfPresent(String.self, forKey: .reviewBaselineHash)
            ?? lastSeenHash
        marks = try c.decodeIfPresent([ChangeTracker.PersistedMark].self, forKey: .marks) ?? []
        anchor = try c.decodeIfPresent(ScrollAnchor.self, forKey: .anchor) ?? .top
        _ = try c.decodeIfPresent(RenderMode.self, forKey: .mode)
        mode = .live
        _ = try c.decodeIfPresent(ZoomLevel.self, forKey: .zoomLevel)
        zoomLevel = .everything
        foldedHeadings = try c.decodeIfPresent(Set<String>.self, forKey: .foldedHeadings) ?? []
        expandedCodeBlocks = try c.decodeIfPresent(Set<Int>.self, forKey: .expandedCodeBlocks) ?? []
        collapsedCodeBlocks = try c.decodeIfPresent(Set<Int>.self, forKey: .collapsedCodeBlocks) ?? []
        lastOpened = try c.decodeIfPresent(Date.self, forKey: .lastOpened) ?? Date()
        sidebarVisible = try c.decodeIfPresent(Bool.self, forKey: .sidebarVisible) ?? false
        selectionLocation = try c.decodeIfPresent(Int.self, forKey: .selectionLocation) ?? 0
        selectionLength = try c.decodeIfPresent(Int.self, forKey: .selectionLength) ?? 0
        splitViewEnabled = try c.decodeIfPresent(Bool.self, forKey: .splitViewEnabled) ?? false
    }
}

struct RecentDocument: Codable, Equatable, Identifiable {
    var id: String { path }
    var path: String
    var displayName: String
    var firstHeading: String
    var lastOpened: Date
    var wordCount: Int
}

final class DocumentStateStore {
    static let shared = DocumentStateStore()

    private let fm = FileManager.default
    private var cache: [String: DocumentState] = [:]
    private var cacheOrder: [String] = []
    private let maximumCachedStates = 256
    private let lock = NSLock()
    private let supportDirectory: URL
    private let stateDirectory: URL

    init(supportDirectory: URL = AppPaths.supportDirectory) {
        self.supportDirectory = supportDirectory.standardizedFileURL
        self.stateDirectory = self.supportDirectory.appendingPathComponent("state", isDirectory: true)
        AppPaths.ensure(self.stateDirectory)
    }


    func state(for url: URL) -> DocumentState {
        let key = SnapshotStore.documentKey(for: url)
        return lock.withLock {
            if let cached = cache[key] {
                touchCacheKey(key)
                return cached
            }

            let fileURL = stateDirectory.appendingPathComponent(key + ".json")
            var state: DocumentState
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder.snapshotDecoder.decode(DocumentState.self, from: data) {
                state = decoded
            } else {
                state = DocumentState(path: url.path)
            }
            state.path = url.path
            storeInCache(state, forKey: key)
            return state
        }
    }

    func save(_ state: DocumentState, for url: URL) {
        let key = SnapshotStore.documentKey(for: url)
        guard let data = try? JSONEncoder.snapshotEncoder.encode(state) else { return }
        let fileURL = stateDirectory.appendingPathComponent(key + ".json")
        lock.withLock {
            storeInCache(state, forKey: key)
            try? data.write(to: fileURL, options: .atomic)
        }
    }


    private var recentsURL: URL { supportDirectory.appendingPathComponent("recents.json") }

    func recents(limit: Int = 30) -> [RecentDocument] {
        guard let data = try? Data(contentsOf: recentsURL),
              let list = try? JSONDecoder.snapshotDecoder.decode([RecentDocument].self, from: data)
        else { return [] }
        var seen = Set<String>()
        let liveDocuments = list.compactMap { recent -> RecentDocument? in
            let canonical = Self.canonicalPath(recent.path)
            guard fm.fileExists(atPath: canonical) else { return nil }
            guard seen.insert(canonical).inserted else { return nil }
            var copy = recent
            copy.path = canonical
            return copy
        }
        return Array(liveDocuments.sorted { $0.lastOpened > $1.lastOpened }.prefix(limit))
    }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func noteOpened(_ url: URL, document: ParsedDocument) {
        let canonical = Self.canonicalPath(url.path)
        var list = recents(limit: 200).filter {
            Self.canonicalPath($0.path) != canonical
        }
        list.insert(
            RecentDocument(
                path: canonical,
                displayName: url.deletingPathExtension().lastPathComponent,
                firstHeading: document.headings.first?.title ?? "",
                lastOpened: Date(),
                wordCount: Metrics.documentWordCount(document)
            ),
            at: 0
        )
        list = Array(list.prefix(60))
        if let data = try? JSONEncoder.snapshotEncoder.encode(list) {
            try? data.write(to: recentsURL, options: .atomic)
        }
    }

    func removeRecent(path: String) {
        let canonical = Self.canonicalPath(path)
        let list = recents(limit: 200).filter { Self.canonicalPath($0.path) != canonical }
        guard let data = try? JSONEncoder.snapshotEncoder.encode(list) else { return }
        try? data.write(to: recentsURL, options: .atomic)
    }

    func clearRecents() {
        try? fm.removeItem(at: recentsURL)
    }

    private func storeInCache(_ state: DocumentState, forKey key: String) {
        cache[key] = state
        touchCacheKey(key)
        while cacheOrder.count > maximumCachedStates {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private func touchCacheKey(_ key: String) {
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
    }
}


enum ScrollAnchoring {
    static func anchor(for offset: Int, in document: ParsedDocument) -> ScrollAnchor {
        guard let firstHeading = document.headings.first, offset >= firstHeading.range.location else {
            let preambleLength = document.headings.first?.range.location ?? document.length
            let fraction = preambleLength > 0 ? min(1.0, max(0.0, Double(offset) / Double(preambleLength))) : 0
            return ScrollAnchor(headingSlug: "", headingIndex: 0, fractionThroughSection: fraction)
        }

        var index = 0
        for (i, heading) in document.headings.enumerated() where heading.range.location <= offset {
            index = i
        }
        let heading = document.headings[index]
        let span = max(1, heading.sectionRange.length)
        let within = min(max(0, offset - heading.sectionRange.location), span)
        return ScrollAnchor(
            headingSlug: heading.slug,
            headingIndex: index,
            fractionThroughSection: Double(within) / Double(span)
        )
    }

    static func offset(for anchor: ScrollAnchor, in document: ParsedDocument) -> Int {
        guard !document.headings.isEmpty else {
            return Int(anchor.fractionThroughSection * Double(document.length))
        }
        guard !anchor.headingSlug.isEmpty else {
            let preambleLength = document.headings.first?.range.location ?? document.length
            return Int(anchor.fractionThroughSection * Double(preambleLength))
        }

        let candidates = document.headings.enumerated().filter { $0.element.slug == anchor.headingSlug }
        let heading: HeadingNode
        if let exact = candidates.first(where: { $0.offset == anchor.headingIndex })?.element {
            heading = exact
        } else if let nearest = candidates.min(by: {
            abs($0.offset - anchor.headingIndex) < abs($1.offset - anchor.headingIndex)
        })?.element {
            heading = nearest
        } else if anchor.headingIndex < document.headings.count {
            heading = document.headings[anchor.headingIndex]
        } else {
            heading = document.headings[document.headings.count - 1]
        }

        let offset = heading.sectionRange.location
            + Int(anchor.fractionThroughSection * Double(heading.sectionRange.length))
        return min(max(0, offset), document.length)
    }
}
