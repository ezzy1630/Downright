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

    @discardableResult
    func pruneOneGenerationForTesting() async -> PruneReport {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: prune()) }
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
        try persist(index, at: indexURL(for: url))
    }

    private func persist(_ index: Index, at file: URL) throws {
        let data = try JSONEncoder.snapshotEncoder.encode(index)
        try data.write(to: file, options: .atomic)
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
        defer { recordPrune(report) }
        guard let files = try? fm.contentsOfDirectory(
            at: indexDirectory, includingPropertiesForKeys: nil
        ) else { return report }
        let indexes = files.filter { $0.pathExtension == "json" }

        // An interrupted prune may leave extra objects for the next pass.
        // It must never leave a persisted reference to a removed object.
        func commit(_ index: Index, at file: URL, previousCount: Int) throws {
            let count = previousCount - index.versions.count
            guard count > 0 else { return }
            try persist(index, at: file)
            let key = file.deletingPathExtension().lastPathComponent
            report.droppedVersions[key, default: 0] += count
        }

        var referenced = Set<String>()
        var newestHashes = Set<String>()
        for file in indexes {
            guard case .loaded(var index) = Self.readIndex(at: file) else { return report }
            let before = index.versions.count
            guard let newest = index.versions.last else { continue }
            index.versions.removeAll { $0.date < cutoff && $0.hash != newest.hash }
            var total = index.versions.reduce(0) { $0 + $1.byteCount }
            var expired = 0
            while total > limits.2, expired + 1 < index.versions.count {
                total -= index.versions[expired].byteCount
                expired += 1
            }
            index.versions.removeFirst(expired)
            do { try commit(index, at: file, previousCount: before) }
            catch { return report }
            referenced.formUnion(index.versions.map(\.hash))
            newestHashes.insert(newest.hash)
        }

        let objects = objectInventory()
        let live = objects.filter { referenced.contains($0.hash) }
        var total = live.reduce(0) { $0 + $1.size }
        if total > limits.1 {
            var dropped = Set<String>()
            for object in live.sorted(by: { $0.date < $1.date }) {
                guard total > limits.1 else { break }
                guard !newestHashes.contains(object.hash) else { continue }
                dropped.insert(object.hash)
                total -= object.size
            }
            // A blob can be shared by several documents. Remove all of
            // its references before deleting it, even for the global cap.
            if !dropped.isEmpty {
                for file in indexes {
                    guard case .loaded(var index) = Self.readIndex(at: file) else { return report }
                    let before = index.versions.count
                    index.versions.removeAll { dropped.contains($0.hash) }
                    do { try commit(index, at: file, previousCount: before) }
                    catch { return report }
                }
                referenced.subtract(dropped)
            }
        }

        for object in objects where !referenced.contains(object.hash) {
            do {
                try fm.removeItem(at: object.url)
                report.freedBytes += object.size
            } catch {
                // The object remains unreferenced; a later pass can retry.
                continue
            }
        }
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
