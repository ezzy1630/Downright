import AppKit
import CryptoKit

/// The implementation gotcha the spec calls out is the whole reason this class
/// exists in this shape: **every agent CLI writes atomically** — write a temp
/// file, then `rename()` it over the target.  The original inode is unlinked,
/// so a vnode watch on the file silently stops firing and the app quietly stops
/// noticing changes.  So we watch the *parent directory* with FSEvents and
/// match on filename, and we re-stat the file after every event rather than
/// trusting any handle we held before it.
///
/// A file on an ordinary local disk costs nothing while nobody writes to it:
/// FSEvents reports every write there, and coming back to the app checks once
/// more.  Network and virtualised filesystems do not report other machines'
/// writes, so files there are also polled.
final class FileWatcher {
    struct Snapshot: Equatable {
        var modified: Date
        var size: Int
        var inode: UInt64
        /// A content signature closes the gap where an editor rewrites a file
        /// in place without changing its size or filesystem timestamp.
        var contentDigest: Data?

        static let missing = Snapshot(
            modified: .distantPast,
            size: -1,
            inode: 0,
            contentDigest: nil
        )

        func withContentDigest(_ digest: Data) -> Snapshot {
            var copy = self
            copy.contentDigest = digest
            return copy
        }
    }

    enum Event {
        case changed
        case removed
        case restored
        case renamed(to: URL)
    }

    private(set) var url: URL
    private let watchesDirectory: Bool
    private let handler: (Event) -> Void
    private let interestingExtensions: Set<String>
    private let queue = DispatchQueue(label: "com.ezzy.downright.filewatcher", qos: .utility)
    private let queueKey = DispatchSpecificKey<Void>()

    private var stream: FSEventStreamRef?
    private var streamContext: StreamContext?
    private var pollTimer: DispatchSourceTimer?
    private var activationObserver: NSObjectProtocol?
    private var lastSnapshot: Snapshot
    private var coalesceWorkItem: DispatchWorkItem?
    private var forceContentDigestOnNextCheck = false
    private var ownWriteInFlight = false
    private var ownWriteWatchdogDeadline = Date.distantPast
    private var settleGraceUntil = Date.distantPast
    private var suppressedSnapshots: [Snapshot] = []
    private var suppressionBaseline: Snapshot?
    private var expectedOwnSnapshot: Snapshot?
    private var ownWriteGeneration: UInt64 = 0
    /// A tentative removal waits out one bounded re-probe before being
    /// delivered. External atomic saves pass through a window where the path
    /// does not exist (unlink, then rename into place); our own writes filter
    /// that transient through suppression state, and an external writer gets
    /// this probe instead of a phantom "the file is gone".
    private var pendingRemovalProbe: DispatchWorkItem?
    private var removalProbeInterval: TimeInterval = 0.35
    private var pollProbeCount: UInt64 = 0
    private let contentDigestPollStride: UInt64 = 4
    private var generation: UInt64 = 0

    /// Weak box so FSEvents callbacks never touch a deallocated watcher after
    /// `stop()` — the stream may still deliver one last burst on its queue.
    private final class StreamContext {
        weak var watcher: FileWatcher?
    }

    private let coalesceInterval: TimeInterval = 0.30
    private let pollInterval: TimeInterval = 1.5
    /// The first event after a quiet spell arrives at once; this only spaces
    /// out the ones behind it, so a build in the same folder wakes the app four
    /// times a second instead of twenty.
    private let streamLatency: CFTimeInterval = 0.25

    init(
        url: URL,
        watchesDirectory: Bool = false,
        fileExtensions: Set<String>? = nil,
        handler: @escaping (Event) -> Void
    ) {
        self.url = url.resolvingSymlinksInPath()
        self.watchesDirectory = watchesDirectory
        self.interestingExtensions = fileExtensions
            ?? Set(DocumentTypes.fileExtensions.map { $0.lowercased() })
        self.handler = handler
        self.lastSnapshot = FileWatcher.snapshot(of: self.url)
        queue.setSpecific(key: queueKey, value: ())
        start()
        guard !watchesDirectory else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.scheduleCheck() }
        }
    }

    deinit {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        stop()
    }

    private func start() {
        startStream()
        if stream == nil || !FileWatcher.reportsEveryWrite(in: watchedDirectory) { startPolling() }
    }

    private var watchedDirectory: URL { watchesDirectory ? url : url.deletingLastPathComponent() }

    /// Whether FSEvents alone is enough in this folder.  Unknown filesystems
    /// answer no, which costs a poll rather than a missed change.
    private static func reportsEveryWrite(in directory: URL) -> Bool {
        var info = statfs()
        guard statfs(directory.path, &info) == 0,
              info.f_flags & UInt32(MNT_LOCAL) != 0
        else { return false }
        let type = withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return type == "apfs" || type == "hfs"
    }

    var isPollingForTesting: Bool { onQueue { pollTimer != nil } }

    func stop() {
        onQueue { stopOnQueue() }
    }

    private func stopOnQueue() {
        generation &+= 1
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        streamContext?.watcher = nil
        streamContext = nil
        pollTimer?.cancel()
        pollTimer = nil
        coalesceWorkItem?.cancel()
        coalesceWorkItem = nil
        pendingRemovalProbe?.cancel()
        pendingRemovalProbe = nil
        forceContentDigestOnNextCheck = false
    }

    func retarget(to newURL: URL) {
        let resolved = newURL.resolvingSymlinksInPath()
        onQueue {
            guard resolved != url else { return }
            stopOnQueue()
            url = resolved
            lastSnapshot = FileWatcher.snapshot(of: resolved)
            pollProbeCount = 0
            start()
        }
    }

    func suppressOwnWrite(for interval: TimeInterval = 0.6) {
        onQueue {
            ownWriteGeneration &+= 1
            suppressionBaseline = lastSnapshot
            expectedOwnSnapshot = nil
            suppressedSnapshots.removeAll(keepingCapacity: true)
            ownWriteInFlight = true
            settleGraceUntil = .distantPast
            let patience = max(5.0, interval * 4)
            ownWriteWatchdogDeadline = Date().addingTimeInterval(patience)
            let writeGeneration = ownWriteGeneration
            queue.asyncAfter(deadline: .now() + patience) { [weak self] in
                guard let self, self.ownWriteInFlight,
                      self.ownWriteGeneration == writeGeneration
                else { return }
                self.check(forceContentDigest: true)
            }
        }
    }

    func acknowledgeOwnWrite(contents: Data? = nil) {
        onQueue {
            let actual = FileWatcher.snapshot(of: url)
            expectedOwnSnapshot = contents.map {
                actual.withContentDigest(FileWatcher.contentDigest(for: $0))
            } ?? actual

            if actual == expectedOwnSnapshot {
                lastSnapshot = actual
            } else if actual != lastSnapshot {
                recordSuppressedSnapshot(actual)
            }
            ownWriteInFlight = false
            settleGraceUntil = Date().addingTimeInterval(0.25)
            // Settle the suppression state once the grace has passed, whether
            // or not a late event from this write ever arrives.
            scheduleCheck()
        }
    }

    func cancelOwnWriteSuppression() {
        onQueue {
            expectedOwnSnapshot = nil
            suppressedSnapshots.removeAll(keepingCapacity: true)
            ownWriteInFlight = false
            settleGraceUntil = .distantPast
            forceContentDigestOnNextCheck = true
            scheduleCheck(forceContentDigest: true)
        }
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    private func startStream() {
        let directory = watchedDirectory.path
        let box = StreamContext()
        box.watcher = self
        streamContext = box
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<StreamContext>.fromOpaque(info).retain()
                return UnsafeRawPointer(info)
            },
            release: { info in
                guard let info else { return }
                Unmanaged<StreamContext>.fromOpaque(info).release()
            },
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let box = Unmanaged<StreamContext>.fromOpaque(info).takeUnretainedValue()
            guard let watcher = box.watcher else { return }
            // Without `kFSEventStreamCreateFlagUseCFTypes`, `eventPaths` is a
            // C array of UTF-8 path pointers. Bridging the raw pointer itself
            // as an NSArray is undefined behaviour and crashes in objc_msgSend.
            let pointers = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            // The system may stop naming files and say only "something under
            // here changed".  The watched path is one of those files.
            let unnamed = UInt32(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagRootChanged
            )
            var paths: [String] = []
            paths.reserveCapacity(count)
            for index in 0..<count {
                if eventFlags[index] & unnamed != 0 { paths.append(watcher.url.path) }
                guard let path = pointers[index] else { continue }
                paths.append(String(cString: path))
            }
            watcher.handleStreamEvents(paths: paths)
        }

        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            [directory] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            streamLatency, flags
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streamContext = nil
            return
        }
        self.stream = stream
    }

    private func handleStreamEvents(paths: [String]) {
        if watchesDirectory {
            let root = url.path.hasSuffix("/") ? url.path : url.path + "/"
            let matches = paths.contains { path in
                guard path == url.path || path.hasPrefix(root) else { return false }
                return isInteresting(path)
            }
            guard matches else { return }
            scheduleDirectoryChange()
            return
        }

        // The name is compared first because a build running in the same
        // folder can report thousands of other files at once.  Case is ignored
        // because the event names the file as it is on disk, and the reader
        // may have opened README.md as readme.md.
        let name = "/" + url.lastPathComponent
        let target = url.standardizedFileURL.path
        let matches = paths.contains { path in
            path.range(of: name, options: [.caseInsensitive, .anchored, .backwards]) != nil
                && URL(fileURLWithPath: path).standardizedFileURL.path
                    .caseInsensitiveCompare(target) == .orderedSame
        }
        guard matches else { return }
        recordCurrentSnapshotIfSuppressed()
        scheduleCheck(forceContentDigest: true)
    }

    private func isInteresting(_ path: String) -> Bool {
        if path == url.path { return true }
        let name = (path as NSString).lastPathComponent
        if name == ".DS_Store" { return false }
        if path.contains("/.git/") || name == ".git" { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty || interestingExtensions.contains(ext)
    }

    private func scheduleDirectoryChange() {
        guard !isSuppressingOwnWrites() else { return }
        coalesceWorkItem?.cancel()
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            DispatchQueue.main.async { [handler] in handler(.changed) }
        }
        coalesceWorkItem = item
        queue.asyncAfter(deadline: .now() + coalesceInterval, execute: item)
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(400))
        timer.setEventHandler { [weak self] in self?.scheduleCheck() }
        timer.resume()
        pollTimer = timer
    }

    private func scheduleCheck(forceContentDigest: Bool = false) {
        if forceContentDigest {
            forceContentDigestOnNextCheck = true
        }
        coalesceWorkItem?.cancel()
        let gen = generation
        let writeGen = ownWriteGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == gen,
                  self.ownWriteGeneration == writeGen
            else { return }
            let shouldForceContentDigest = self.forceContentDigestOnNextCheck
            self.forceContentDigestOnNextCheck = false
            self.check(forceContentDigest: shouldForceContentDigest)
        }
        coalesceWorkItem = item
        queue.asyncAfter(deadline: .now() + coalesceInterval, execute: item)
    }

    /// Production notifications still arrive through FSEvents, or through polling
    /// where FSEvents is not enough; this hook only avoids making race tests depend on scheduler
    func checkNowForTesting() {
        onQueue { check(forceContentDigest: true) }
    }

    func pollNowForTesting() {
        onQueue { check(forceContentDigest: false) }
    }

    func tripSuppressionWatchdogForTesting() {
        onQueue { ownWriteWatchdogDeadline = .distantPast }
    }

    func resolveRemovalProbeForTesting() {
        onQueue { resolveTentativeRemoval() }
    }

    func deliverDirectoryEventForTesting(paths: [String]) {
        onQueue { handleStreamEvents(paths: paths) }
    }

    private func isSuppressingOwnWrites(now: Date = Date()) -> Bool {
        ownWriteInFlight || now < settleGraceUntil
    }

    private func check(forceContentDigest: Bool = false) {
        pollProbeCount &+= 1
        if ownWriteInFlight, Date() >= ownWriteWatchdogDeadline {
            ownWriteInFlight = false
            forceContentDigestOnNextCheck = true
        }
        let metadata = FileWatcher.metadata(of: url) ?? .missing
        let metadataChanged = !FileWatcher.metadataMatches(metadata, lastSnapshot)
        let periodicContentProbe = pollProbeCount % contentDigestPollStride == 0
        guard forceContentDigest
                || metadataChanged
                || periodicContentProbe
                || !suppressedSnapshots.isEmpty
                || expectedOwnSnapshot != nil
        else {
            return
        }

        let now = FileWatcher.snapshot(of: url, includeContentDigest: true)

        if isSuppressingOwnWrites() {
            guard now != lastSnapshot else { return }
            if let expectedOwnSnapshot, now == expectedOwnSnapshot {
                lastSnapshot = now
            } else {
                recordSuppressedSnapshot(now)
            }
            scheduleCheck()
            return
        }

        if !suppressedSnapshots.isEmpty || expectedOwnSnapshot != nil {
            reconcileSuppressedChange(final: now)
            return
        }

        guard now != lastSnapshot else { return }
        let previous = lastSnapshot

        if now.size < 0, previous.size >= 0 {
            if previous.inode != 0,
               let relocated = FileWatcher.locate(previous, in: url.deletingLastPathComponent()) {
                retarget(to: relocated)
                let newURL = url
                deliver(.renamed(to: newURL))
                return
            }
            scheduleRemovalReprobe()
            return
        }

        pendingRemovalProbe?.cancel()
        pendingRemovalProbe = nil
        lastSnapshot = now
        deliver(event(for: now, previous: previous))
    }

    private func scheduleRemovalReprobe() {
        guard pendingRemovalProbe == nil else { return }
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            self.pendingRemovalProbe = nil
            self.resolveTentativeRemoval()
        }
        pendingRemovalProbe = item
        queue.asyncAfter(deadline: .now() + removalProbeInterval, execute: item)
    }

    private func resolveTentativeRemoval() {
        let now = FileWatcher.snapshot(of: url, includeContentDigest: true)
        guard now != lastSnapshot else { return }
        let previous = lastSnapshot
        lastSnapshot = now
        deliver(event(for: now, previous: previous))
    }

    private func reconcileSuppressedChange(final: Snapshot) {
        let previous = suppressionBaseline ?? lastSnapshot
        let expected = expectedOwnSnapshot
        var candidates = suppressedSnapshots.filter {
            $0 != expected && $0 != previous
        }
        if final != previous, final != expected {
            candidates.append(final)
        }
        if final == expected, !candidates.isEmpty,
           candidates.allSatisfy({ $0.size < 0 }) {
            candidates.removeAll(keepingCapacity: true)
        }
        let observedExternal = candidates.last

        suppressionBaseline = nil
        expectedOwnSnapshot = nil
        suppressedSnapshots.removeAll(keepingCapacity: true)
        ownWriteInFlight = false
        settleGraceUntil = .distantPast
        lastSnapshot = final

        if let observedExternal {
            deliver(event(for: observedExternal, previous: previous))
        }
    }

    private func recordSuppressedSnapshot(_ snapshot: Snapshot) {
        guard snapshot != suppressionBaseline,
              !suppressedSnapshots.contains(snapshot)
        else { return }
        suppressedSnapshots.append(snapshot)
    }

    private func recordCurrentSnapshotIfSuppressed() {
        guard isSuppressingOwnWrites() else { return }
        let snapshot = FileWatcher.snapshot(of: url)
        guard snapshot != lastSnapshot else { return }
        if let expectedOwnSnapshot, snapshot == expectedOwnSnapshot {
            lastSnapshot = snapshot
        } else {
            recordSuppressedSnapshot(snapshot)
        }
    }

    private func deliver(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.handler(event) }
    }

    private func event(for now: Snapshot, previous: Snapshot) -> Event {

        if now.size < 0, previous.inode != 0, previous.size >= 0,
           let relocated = FileWatcher.locate(previous, in: url.deletingLastPathComponent()) {
            retarget(to: relocated)
            let newURL = url
            return .renamed(to: newURL)
        }

        let event: Event
        if now.size < 0 {
            event = .removed
        } else if previous.size < 0 {
            event = .restored
        } else {
            event = .changed
        }

        return event
    }

    /// Matched on the *whole* snapshot — inode, size, modification time, and
    /// content digest — not on the inode alone: a rename changes none of these,
    /// while an inode number freed by a genuine deletion can be handed straight
    /// back to an unrelated new file.
    private static func locate(_ wanted: Snapshot, in directory: URL) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        for name in names.prefix(4096) {
            let candidate = directory.appendingPathComponent(name)
            guard let metadata = metadata(of: candidate),
                  metadata.modified == wanted.modified,
                  metadata.size == wanted.size,
                  metadata.inode == wanted.inode
            else { continue }
            if wanted.contentDigest == nil || snapshot(of: candidate) == wanted {
                return candidate
            }
        }
        return nil
    }

    private static func snapshot(of url: URL, includeContentDigest: Bool = true) -> Snapshot {
        for _ in 0..<3 {
            guard let before = metadata(of: url) else { return .missing }
            guard includeContentDigest || before != .missing else { return .missing }
            guard includeContentDigest else { return before }
            // unreadable-ok: the metadata alone still identifies the file.
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                return before
            }
            guard let after = metadata(of: url) else { return .missing }
            guard before == after else { continue }
            return before.withContentDigest(contentDigest(for: data))
        }

        return metadata(of: url) ?? .missing
    }

    private static func metadataMatches(_ lhs: Snapshot, _ rhs: Snapshot) -> Bool {
        lhs.modified == rhs.modified
            && lhs.size == rhs.size
            && lhs.inode == rhs.inode
    }

    private static func metadata(of url: URL) -> Snapshot? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        let seconds = TimeInterval(st.st_mtimespec.tv_sec)
        let nanos = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return Snapshot(
            modified: Date(timeIntervalSince1970: seconds + nanos),
            size: Int(st.st_size),
            inode: UInt64(st.st_ino),
            contentDigest: nil
        )
    }

    private static func contentDigest(for data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

}
