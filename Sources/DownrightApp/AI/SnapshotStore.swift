import Foundation
import MarkdownCore

final class SnapshotStore: @unchecked Sendable {
    static let shared = SnapshotStore()

    enum SnapshotKind: String, Codable {
        case external
        case local
        case baseline
    }

    struct VersionRecord: Codable, Identifiable, Equatable {
        var id: String { hash }
        var hash: String
        var date: Date
        var byteCount: Int
        var kind: SnapshotKind
        var reviewOnly: Bool? = nil

        static func == (a: VersionRecord, b: VersionRecord) -> Bool {
            a.hash == b.hash && a.date == b.date
        }
    }

    private struct Index: Codable {
        var path: String
        var versions: [VersionRecord]
    }

    enum Content: Equatable {
        case text(String)
        case missing
        case corrupt
    }

    private var storedMaximumAge: TimeInterval = 30 * 24 * 60 * 60
    private var storedMaximumBytes: Int = 500 * 1024 * 1024
    private var storedMaximumBytesPerDocument: Int = 32 * 1024 * 1024
    var maximumAge: TimeInterval {
        get { pendingLock.withLock { storedMaximumAge } }
        set { pendingLock.withLock { storedMaximumAge = newValue } }
    }
    var maximumBytes: Int {
        get { pendingLock.withLock { storedMaximumBytes } }
        set { pendingLock.withLock { storedMaximumBytes = newValue } }
    }
    var maximumBytesPerDocument: Int {
        get { pendingLock.withLock { storedMaximumBytesPerDocument } }
        set { pendingLock.withLock { storedMaximumBytesPerDocument = newValue } }
    }

    struct PruneReport: Equatable {
        var droppedVersions: [String: Int] = [:]
        var freedBytes: Int = 0
    }

    private let queue = DispatchQueue(label: "com.ezzy.downright.history", qos: .utility)
    private let fm = FileManager.default
    private let pendingLock = NSLock()
    private struct DocumentState {
        var newestHash: String?
        var isLoaded: Bool

        init(newestHash: String? = nil, isLoaded: Bool = false) {
            self.newestHash = newestHash
            self.isLoaded = isLoaded
        }
    }

    private var stateByDocument: [String: DocumentState] = [:]
    private var stateOrder: [String] = []
    private let maximumCachedDocuments = 512
    private var lastPrune: Date = .distantPast
    private var evictedVersionsByDocument: [String: Int] = [:]
    private var lastReport = PruneReport()
    private let historyDirectory: URL

    init(historyDirectory: URL = AppPaths.historyDirectory) {
        self.historyDirectory = historyDirectory.standardizedFileURL
        AppPaths.ensure(self.historyDirectory)
        AppPaths.ensure(objectsDirectory)
        AppPaths.ensure(indexDirectory)
    }

    private var objectsDirectory: URL { historyDirectory.appendingPathComponent("objects", isDirectory: true) }
    private var indexDirectory: URL { historyDirectory.appendingPathComponent("index", isDirectory: true) }

    @discardableResult
    func record(_ text: String, for url: URL, kind: SnapshotKind) -> VersionRecord? {
        let hash = Self.hash(text)
        let documentKey = Self.documentKey(for: url)
        pendingLock.lock()
        defer { pendingLock.unlock() }

        var state = stateByDocument[documentKey] ?? DocumentState()
        if !state.isLoaded {
            if case .loaded(let existing) = loadIndexState(for: url) {
                state.newestHash = existing.versions.last?.hash
            }
            state.isLoaded = true
        }
        guard state.newestHash != hash else {
            storeState(state, forKey: documentKey)
            return nil
        }
        state.newestHash = hash
        storeState(state, forKey: documentKey)

        let data = Data(text.utf8)
        let record = VersionRecord(hash: hash, date: Date(), byteCount: data.count, kind: kind)

        queue.async { [self] in
            do {
                try writeObjectIfNeeded(hash: hash, data: data)
                // The object above is safe regardless of index health: while any
                // present-but-undecodable index exists, pruning fails closed and
                // will not treat it as unreferenced. The index itself is only
                // rewritten when it is readable or genuinely absent.
                switch loadIndexState(for: url) {
                case .loaded(var idx):
                    guard idx.versions.last?.hash != hash else { return }
                    idx.versions.append(record)
                    try saveIndex(idx, for: url)
                case .missing:
                    try saveIndex(Index(path: url.path, versions: [record]), for: url)
                case .unreadable(let error):
                    throw error
                }
            } catch {
                // Nothing was recorded, so the same text has to be accepted
                // the next time it is offered.
                pendingLock.withLock {
                    if stateByDocument[documentKey]?.newestHash == hash {
                        stateByDocument[documentKey] = nil
                    }
                }
            }
            pruneIfDue()
        }
        return record
    }

    /// A partially accepted document may never have existed on disk. Retain
    /// one comparison object under the normal history limits, before the
    /// newest real version so it can never become the latest saved version.
    func recordReviewBaseline(_ text: String, hash: String, for url: URL) throws {
        try queue.sync {
            var index: Index
            switch loadIndexState(for: url) {
            case .loaded(let saved): index = saved
            case .unreadable(let error): throw error
            case .missing: throw CocoaError(.fileReadNoSuchFile)
            }
            guard !index.versions.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let data = Data(text.utf8)
            try writeObjectIfNeeded(hash: hash, data: data)
            guard !index.versions.contains(where: { $0.hash == hash }) else { return }
            index.versions.removeAll { $0.reviewOnly == true }
            let record = VersionRecord(
                hash: hash, date: Date(), byteCount: data.count, kind: .baseline, reviewOnly: true
            )
            index.versions.insert(record, at: index.versions.count - 1)
            try saveIndex(index, for: url)
        }
    }

    func versions(for url: URL) -> [VersionRecord] {
        if case .loaded(let index) = loadIndexState(for: url) { return index.versions.filter { $0.reviewOnly != true } }
        return []
    }

    func text(for record: VersionRecord) -> String? {
        text(forHash: record.hash)
    }

    func text(forHash hash: String) -> String? {
        guard case .text(let text) = content(forHash: hash) else { return nil }
        return text
    }

    func content(for record: VersionRecord) -> Content {
        content(forHash: record.hash)
    }

    func content(forHash hash: String) -> Content {
        guard !hash.isEmpty else { return .missing }
        let url = objectURL(for: hash)
        let stored: Data
        switch SavedFile.read(url, decode: { $0 }) {
        case .missing: return .missing
        case .unreadable: return .corrupt
        case .loaded(let data): stored = data
        }

        if let raw = try? (stored as NSData).decompressed(using: .zlib) as Data,
           let text = String(data: raw, encoding: .utf8),
           Self.hash(text) == hash {
            return .text(text)
        }
        if let text = String(data: stored, encoding: .utf8), Self.hash(text) == hash {
            return .text(text)
        }
        return .corrupt
    }

    func waitForPendingWrites() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                continuation.resume()
            }
        }
    }

    func schedulePrune() {
        queue.async { [self] in
            lastPrune = Date()
            _ = prune()
        }
    }

    func pruneOneGenerationForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                _ = prune()
                continuation.resume()
            }
        }
    }

    func totalBytes() -> Int {
        guard let e = fm.enumerator(at: objectsDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in e {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    private func storeState(_ state: DocumentState, forKey key: String) {
        stateByDocument[key] = state
        stateOrder.removeAll { $0 == key }
        stateOrder.append(key)
        while stateOrder.count > maximumCachedDocuments {
            let evicted = stateOrder.removeFirst()
            stateByDocument.removeValue(forKey: evicted)
        }
    }

    private func objectURL(for hash: String) -> URL {
        objectsDirectory
            .appendingPathComponent(String(hash.prefix(2)), isDirectory: true)
            .appendingPathComponent(hash)
    }

    private func writeObjectIfNeeded(hash: String, data: Data) throws {
        let url = objectURL(for: hash)
        guard !fm.fileExists(atPath: url.path) else { return }
        AppPaths.ensure(url.deletingLastPathComponent())
        let payload = (try? (data as NSData).compressed(using: .zlib) as Data) ?? data
        try payload.write(to: url, options: .atomic)
    }

    private func indexURL(for url: URL) -> URL {
        indexDirectory.appendingPathComponent(Self.documentKey(for: url) + ".json")
    }

    private func loadIndexState(for url: URL) -> SavedFile<Index> {
        Self.readIndex(at: indexURL(for: url))
    }

    private static func readIndex(at file: URL) -> SavedFile<Index> {
        SavedFile.read(file) { try JSONDecoder.snapshotDecoder.decode(Index.self, from: $0) }
    }

    private func saveIndex(_ index: Index, for url: URL) throws {
        let data = try JSONEncoder.snapshotEncoder.encode(index)
        try data.write(to: indexURL(for: url), options: .atomic)
    }

    private let pruneInterval: TimeInterval = 30 * 60

    private func pruneIfDue() {
        guard Date().timeIntervalSince(lastPrune) > pruneInterval else { return }
        lastPrune = Date()
        prune()
    }

    @discardableResult
    private func prune() -> PruneReport {
        let limits = pendingLock.withLock {
            (storedMaximumAge, storedMaximumBytes, storedMaximumBytesPerDocument)
        }
        let cutoff = Date().addingTimeInterval(-limits.0)
        var report = PruneReport()
        var referenced = Set<String>()
        var newestHashes = Set<String>()

        guard let indexes = try? fm.contentsOfDirectory(
            at: indexDirectory,
            includingPropertiesForKeys: nil
        ) else {
            recordPrune(report)
            return report
        }
        var hasIncompleteReferenceKnowledge = false
        var liveIndexes: [URL] = []
        for indexFile in indexes where indexFile.pathExtension == "json" {
            let documentKey = indexFile.deletingPathExtension().lastPathComponent
            guard case .loaded(var index) = Self.readIndex(at: indexFile) else {
                hasIncompleteReferenceKnowledge = true
                continue
            }
            let before = index.versions.count

            let newest = index.versions.last
            index.versions.removeAll { $0.date < cutoff && $0.hash != newest?.hash }
            if index.versions.isEmpty, let newest { index.versions = [newest] }

            var total = index.versions.reduce(0) { $0 + $1.byteCount }
            while total > limits.2, index.versions.count > 1 {
                total -= index.versions.removeFirst().byteCount
            }

            let dropped = before - index.versions.count
            if dropped > 0 { report.droppedVersions[documentKey, default: 0] += dropped }

            if dropped > 0, let encoded = try? JSONEncoder.snapshotEncoder.encode(index) {
                try? encoded.write(to: indexFile, options: .atomic)
            }
            liveIndexes.append(indexFile)
            referenced.formUnion(index.versions.map(\.hash))
            if let newest = index.versions.last?.hash {
                newestHashes.insert(newest)
            }
        }

        guard !hasIncompleteReferenceKnowledge else {
            recordPrune(report)
            return report
        }

        var objects = objectInventory()
        for object in objects where !referenced.contains(object.hash) {
            try? fm.removeItem(at: object.url)
            report.freedBytes += object.size
        }

        var live = objects.filter { referenced.contains($0.hash) }
        var total = live.reduce(0) { $0 + $1.size }
        guard total > limits.1 else {
            recordPrune(report)
            return report
        }

        live.sort { $0.date < $1.date }
        var dropped = Set<String>()
        for object in live where total > limits.1 && !newestHashes.contains(object.hash) {
            try? fm.removeItem(at: object.url)
            dropped.insert(object.hash)
            report.freedBytes += object.size
            total -= object.size
        }
        objects = []
        guard !dropped.isEmpty else {
            recordPrune(report)
            return report
        }

        for indexFile in liveIndexes {
            guard case .loaded(var index) = Self.readIndex(at: indexFile) else { continue }
            let documentKey = indexFile.deletingPathExtension().lastPathComponent
            let before = index.versions.count
            index.versions.removeAll { dropped.contains($0.hash) }
            let removed = before - index.versions.count
            guard removed > 0 else { continue }
            report.droppedVersions[documentKey, default: 0] += removed
            if let encoded = try? JSONEncoder.snapshotEncoder.encode(index) {
                try? encoded.write(to: indexFile, options: .atomic)
            }
        }
        recordPrune(report)
        return report
    }

    func objectInventory() -> [(url: URL, size: Int, date: Date, hash: String)] {
        var objects: [(url: URL, size: Int, date: Date, hash: String)] = []
        guard let e = fm.enumerator(
            at: objectsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        ) else { return objects }
        for case let url as URL in e {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  url.lastPathComponent.count == 64,
                  let size = values.fileSize else { continue }
            objects.append((url, size, values.contentModificationDate ?? .distantPast, url.lastPathComponent))
        }
        return objects
    }

    private func recordPrune(_ report: PruneReport) {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        lastReport = report
        for (key, count) in report.droppedVersions {
            evictedVersionsByDocument[key, default: 0] += count
        }
    }

    static func hash(_ text: String) -> String {
        DocumentIO.contentHash(text)
    }

    static func hash(_ data: Data) -> String {
        DocumentIO.contentHash(data)
    }

    static func documentKey(for url: URL) -> String {
        hash(url.resolvingSymlinksInPath().path)
    }
}

extension JSONDecoder {
    static let snapshotDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

extension JSONEncoder {
    static let snapshotEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}
