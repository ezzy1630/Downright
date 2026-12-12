import AppKit
import Foundation
import MarkdownCore
import MarkdownRender

/// How a save request is allowed to behave when the on-disk version is newer.
enum SaveIntent {
    /// Refuses to overwrite an unacknowledged external change and surfaces the
    /// conflict instead of deciding silently.  Used by every implicit save
    /// path: occlusion autosave, quit, checkbox toggle, and the close alert.
    case normal
    /// Overwrite the external version shown in the conflict bar.
    case keepMine
    /// Creates the missing path or replaces the undecodable bytes shown in
    /// the explicit recovery sheet. A nil expectation means the path was absent.
    case recreateFile(url: URL, expected: Data?)
}

enum SaveError: Error, LocalizedError {
    /// The save was refused because writing the buffer would clobber a newer
    /// on-disk version whose conflict had not been resolved.  The conflict has
    /// already been surfaced via `onExternalEvent`.
    case blockedByExternalConflict
    /// The document disappeared after it was opened. A normal save must not
    /// silently bring it back.
    case fileMissing(URL)
    /// Reading or decoding failed. Only successfully inspected bytes can be
    /// approved for replacement.
    case fileUnreadable(URL, underlying: Error, inspectedData: Data?)
    case recoveryTargetChanged

    var recreationIntent: SaveIntent? {
        switch self {
        case .fileMissing(let url):
            return .recreateFile(url: url, expected: nil)
        case .fileUnreadable(let url, _, .some(let data)):
            return .recreateFile(url: url, expected: data)
        default:
            return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .blockedByExternalConflict:
            return "The file changed on disk. Review the conflict before saving."
        case .fileMissing:
            return "The original file is missing. Choose Save a Copy or explicitly recreate it."
        case .fileUnreadable(_, let error, _):
            return "The original file could not be read: \(error.localizedDescription)"
        case .recoveryTargetChanged:
            return "The original file changed after the recovery prompt opened."
        }
    }
}

/// Owns the command boundary AppKit otherwise keeps private.  Storage delegate
/// callbacks arrive after the text system has already started moving the
/// selection, which is too late to remember the reader's camera.
@MainActor
final class MarkdownUndoManager: UndoManager {
    var onWillApplyUndoRedo: (() -> Void)?
    var onDidApplyUndoRedo: (() -> Void)?
    private(set) var isApplyingUndoRedo = false

    override func undo() {
        guard canUndo else { return }
        onWillApplyUndoRedo?()
        isApplyingUndoRedo = true
        defer {
            isApplyingUndoRedo = false
            onDidApplyUndoRedo?()
        }
        super.undo()
    }

    override func redo() {
        guard canRedo else { return }
        onWillApplyUndoRedo?()
        isApplyingUndoRedo = true
        defer {
            isApplyingUndoRedo = false
            onDidApplyUndoRedo?()
        }
        super.redo()
    }
}

/// The document: raw text, the tree over it, and everything that watches it.
///
/// §3.1 is enforced here and nowhere else needs to worry about it — the
/// `NSTextStorage` holds the file's exact characters at all times, and every
/// mutation goes through `replace(_:with:actionName:)`, which is a plain text
/// replacement with plain text undo.  There is no document model to
/// re-serialise, so there is nothing that can normalise a file behind the
/// user's back.
@MainActor
final class MarkdownDocument: NSObject {
    /// The save boundary's complete view of the backing path. Read failures
    /// are data, not an absence of evidence: only `.unchanged` permits an
    /// implicit write.
    enum DiskState {
        case unchanged(text: String, data: Data, fidelity: ByteFidelity)
        case changed(text: String, data: Data, fidelity: ByteFidelity)
        case missing
        case unreadable(Error, inspectedData: Data?)
    }

    /// One explicit state vocabulary for native chrome and accessibility.
    /// Provenance is intentionally a short action label rather than a second
    /// state machine; it is useful in a tooltip without cluttering the toolbar.
    struct PresentationState: Equatable {
        enum Phase: Equatable {
            case neutral
            case edited
            case saving
            case saved
            case changedOnDisk
            case conflict
            case saveFailed
        }

        var phase: Phase
        var provenance: String?
        var detail: String?
        var externalReadFailure: String? = nil

        static let neutral = PresentationState(phase: .neutral, provenance: nil, detail: nil)
    }
    /// What an external write did while the buffer was dirty (§8.1).
    struct Conflict {
        let comparedText: String
        var incomingText: String
        var hunks: [ChangeHunk]
        var changedBlockCount: Int
        var incomingFidelity: ByteFidelity? = nil
        var incomingByteHash: String? = nil
        var createdByUndo = false
    }

    enum ExternalEvent {
        /// Applied in place; scroll position preserved by the delegate.
        case applied(hunks: [ChangeHunk])
        /// Buffer was dirty — never clobber.  Ask the user.
        case conflict(Conflict)
        case conflictResolved
        case fileRemoved
        case fileRestored
    }

    /// What the app can say about changes made since the reader last reviewed
    /// this document (§8.2).
    ///
    /// The third case is the point: the bytes moved, the previous text has been
    /// pruned, and the honest answer is "this changed since you last read it,
    /// but I can no longer show you what" — not silence.
    enum UnreadChanges: Equatable {
        case none
        case marked(count: Int)
        case previousVersionUnavailable(reason: Unavailable)

        /// Why the previous text cannot be shown.  Worth distinguishing: one is
        /// a normal consequence of the retention settings, the other is damage.
        enum Unavailable: Equatable {
            /// Dropped by the age or size cap.
            case pruned
            /// The object is there but does not decompress or does not hash
            /// back to its own name.
            case corrupt
        }
    }

    // MARK: - State

    let storage = NSTextStorage()
    private(set) var url: URL?
    private(set) var fidelity: ByteFidelity = .default
    /// The newest finished parse. Typing parses off-main, so this lags
    /// `storage` while one is in flight: draw from it, but never take a range
    /// to edit, copy or jump to. `currentParse()` is for that.
    private(set) var lastParse: ParsedDocument = .empty
    @available(*, unavailable, message: "Use currentParse() for anything you edit, copy, export or jump to. Use lastParse only to draw or to validate a menu: it lags typing.")
    var parsed: ParsedDocument { fatalError() }
    private(set) var isDirty = false
    /// Hash of what is currently on disk, as far as we know.
    private(set) var diskHash: String = ""
    /// Raw-byte generation token for save compare-and-swap. `diskHash` is a
    /// text/review identity and deliberately cannot distinguish BOM or CRLF.
    private var diskByteHash: String = ""
    /// Last text generation successfully read from or committed to disk.
    /// Recovery discard returns here rather than leaving discarded edits in a
    /// buffer that a later keystroke could accidentally make savable again.
    private var lastCommittedLength = 0
    private var lastCommittedText: String = "" {
        didSet { lastCommittedLength = lastCommittedText.utf16.count }
    }
    /// An external write the buffer has not yet been reconciled with.  Non-nil
    /// while a conflict bar is showing — and, critically, stays non-nil even if
    /// that bar is dismissed — so an implicit save never silently writes the
    /// buffer over the newer on-disk version.
    private(set) var pendingConflict: Conflict?
    private(set) var presentationState: PresentationState = .neutral

    /// The document as the reader last **finished reviewing** it.
    ///
    /// Every incoming external write is diffed against this, never against the
    /// live buffer.  Diffing against the buffer meant that after an agent wrote
    /// five times in three seconds the marks described write 5 against write 4
    /// and everything writes 1–4 did had vanished.  Only a user action moves
    /// this baseline forward — see `advanceReviewBaseline(to:)`.
    private(set) var reviewBaselineText: String = ""
    private(set) var reviewBaselineHash: String = ""
    /// What can be said about changes since that baseline, including the
    /// degraded case where the previous text is no longer in the store.
    private(set) var unreadChanges: UnreadChanges = .none

    let changes = ChangeTracker()
    private var reviewGeneration: UUID?
    private var reviewSource: String?
    private var reviewHunks: [ChangeHunk] = []
    private var refreshReviewAfterUndo = false
    var state: DocumentState
    let undoManager = MarkdownUndoManager()
    private var undoRedoEditedRanges: [NSRange] = []
    private var undoRedoShiftStart: Int?
    private var isReplacingSource = false

    /// Fires after every reparse with the set of blocks needing re-decoration.
    var onReparse: ((ParsedDocument, DirtySet) -> Void)?
    /// Fires before a command mutates the shared storage. Text views use this
    /// boundary to capture their source camera before AppKit can relayout it.
    var onWillApplyEdits: (([TextEdit]) -> Void)?
    /// Fired on the main actor when an async reparse becomes pending or
    /// drains.  Drives the toolbar activity cue for sustained work — a parse
    /// that runs past a second should not be silent.
    var onParseActivity: ((Bool) -> Void)?
    var onExternalEvent: ((ExternalEvent) -> Void)?
    /// Deterministic filesystem-race seam. Production never assigns it.
    var beforeSaveCommitForTesting: (() -> Void)?
    /// Observes the real background read before its result reaches the main actor.
    var onExternalSnapshotReadForTesting: (@MainActor @Sendable () -> Void)?
    var onDirtyChanged: ((Bool) -> Void)?
    /// Actual local source edits, including edits while the buffer is already dirty.
    var onSourceEdit: (() -> Void)?
    var onPresentationStateChanged: ((PresentationState) -> Void)?
    /// Undo and redo mutate storage outside `MarkdownTextView`'s source-edit
    /// path. The owner uses this boundary to lock every visible viewport before
    /// the synchronous reparse changes layout.
    var onWillApplyUndoRedo: (() -> Void)? {
        didSet { undoManager.onWillApplyUndoRedo = onWillApplyUndoRedo }
    }
    /// Called when a save reaches the disk boundary and fails.  The buffer and
    /// dirty state remain untouched so the controller can offer recovery.
    var onSaveFailure: ((Error) -> Void)?
    var currentTopOffsetProvider: (() -> Int)?
    /// Capture each pane before shared storage changes, then install its new
    /// source coordinates before the next input event can use the old ones.
    var prepareForExternalReplacement: ((ExternalTextPositions) -> () -> Void)?
    /// True while a burst of external writes is still landing, false once the
    /// document has settled.  Drives a "receiving changes" cue rather than five
    /// separate "1 new change" banners.
    var onExternalWriteActivity: ((Bool) -> Void)?
    /// The watched file was renamed or moved.  Separate from `onExternalEvent`
    /// on purpose: this is an identity change, not content to reconcile, and
    /// the owner has different work to do (title, represented URL, path
    /// resolution, sibling scan).
    var onFileRenamed: ((URL) -> Void)?

    private var watcher: FileWatcher?
    /// Trailing quiet-period debounce for external writes.  See
    /// `handleExternalWrite()`.
    private var pendingExternalWrite: DispatchWorkItem?
    /// Invalidates background read/diff work when a newer filesystem event
    /// lands before the prepared snapshot reaches the main actor.
    private var externalPreparationGeneration: UInt64 = 0
    private var isAbsorbingBurst = false
    private var reparseScheduled = false
    private var isApplyingExternalChange = false
    /// NSTextStorage delivers its delegate callback on a later main-actor
    /// turn. Keep the resulting source text with each callback token so a
    /// local edit that lands before the callback cannot spend the token meant
    /// for the external transaction. This also lets a converged synchronous
    /// undo/redo consume its own callback instead of leaving a stale token
    /// behind for the next real edit.
    private var ignoredExternalStorageCallbackTexts: [String] = []
    /// Upper bound on unconsumed suppression tokens. Each one holds a
    /// whole-document string; the bound keeps a run of unmatched callbacks
    /// from accumulating unbounded state and keeps the exact-match scan in
    /// `handleTextStorageEdit` cheap.
    private static let maximumIgnoredExternalCallbackTexts = 8
    private var isApplyingBatch = false
    private var suppressReparse = false
    private let parseCoordinator: MarkdownParseCoordinator
    private let snapshotStore: SnapshotStore
    private let documentStateStore: DocumentStateStore
    private var parseTask: Task<Void, Never>?
    private var parseControlTask: Task<Void, Never>?
    private(set) var revision = MarkdownParseRevision.zero
    /// Most recent full snapshot, from opening or the asynchronous edit lane.
    /// Diagnostics compare it with the current source revision for convergence.
    private(set) var lastCompletedParseRevision: MarkdownParseRevision?
    private var isClosed = false
    private var preferencesObservation: NSObjectProtocol?
    private var savedStateWorkItem: DispatchWorkItem?
    /// Source ranges actually mutated by an external reconciliation. Existing
    /// attributed runs move with an incremental NSTextStorage edit, so AST
    /// identity churn from shifted offsets must not force a document-wide
    /// redecorate.
    private var nextExternalDirtyOverride: DirtySet?

    // MARK: - Init

    override convenience init() {
        self.init(parseWorker: MarkdownParseWorker())
    }

    init(
        parseWorker: MarkdownParseWorker,
        snapshotStore: SnapshotStore = .shared,
        documentStateStore: DocumentStateStore = .shared
    ) {
        self.parseCoordinator = MarkdownParseCoordinator(worker: parseWorker)
        self.snapshotStore = snapshotStore
        self.documentStateStore = documentStateStore
        self.state = DocumentState(path: "")
        super.init()
        parseCoordinator.onBusyChange = { [weak self] busy in
            Task { @MainActor in self?.onParseActivity?(busy) }
        }
        storage.delegate = self
        undoManager.groupsByEvent = false
        // External rewrites can register whole-document undo payloads for as
        // long as a window remains open. Bound the stack like a conventional
        // editor so a busy file cannot grow memory without limit.
        undoManager.levelsOfUndo = 200
        undoManager.onDidApplyUndoRedo = { [weak self] in
            self?.finishUndoRedo()
        }
        // Clearing marks *is* finishing a review, wherever the call comes from,
        // so the baseline moves with it and the next agent write is measured
        // from what the user just signed off on.
        changes.onReviewed = { [weak self] in
            guard let self else { return }
            self.advanceReviewBaseline(to: self.storage.string)
        }
        preferencesObservation = NotificationCenter.default.addObserver(
            forName: Preferences.didChange,
            object: Preferences.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.preferencesDidChange() }
        }
    }

    deinit {
        if let preferencesObservation {
            NotificationCenter.default.removeObserver(preferencesObservation)
        }
        parseTask?.cancel()
        savedStateWorkItem?.cancel()
        let coordinator = parseCoordinator
        Task { await coordinator.shutdown() }
    }

    var text: String { storage.string }
    var displayName: String {
        url?.deletingPathExtension().lastPathComponent ?? "Untitled"
    }

    // MARK: - Opening and saving

    func open(_ fileURL: URL, linkData: Data? = nil) throws {
        // Canonicalise once, up front.  A `.atomic` write renames a new file
        // over the destination, which would *replace a symlink with a regular
        // file* while the link's target kept its stale content.  Resolving here
        // makes the identity, the watcher, and the write path agree, so saving
        // a file opened through a symlink edits the target it points at rather
        // than clobbering the link itself (§8.1).
        let canonical = linkData == nil ? fileURL.resolvingSymlinksInPath() : fileURL
        // Read before touching any state: a file that vanishes between the
        // link-follow and the read must leave the document exactly as the
        // caller's `close()` left it, not half-torn-down.
        let snapshot: (text: String, fidelity: ByteFidelity, data: Data)
        if let linkData {
            let decoded = try DocumentIO.decodeSnapshot(linkData, sourceURL: canonical)
            snapshot = (decoded.text, decoded.fidelity, linkData)
        } else {
            snapshot = try DocumentIO.readSnapshot(contentsOf: canonical)
        }
        let (text, fidelity) = (snapshot.text, snapshot.fidelity)

        isClosed = false
        enqueueParseControl { await $0.resume() }
        cancelParseWork()
        cancelPendingExternalWrite()
        // In-place hops reuse this document; change marks from the previous
        // file must not decorate the next one.  `reset`, not `clear`: dropping
        // a document is not the user reviewing it.
        invalidateReview()
        changes.reset()
        self.url = canonical
        self.fidelity = fidelity
        self.state = documentStateStore.state(for: canonical)

        suppressReparse = true
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        suppressReparse = false

        diskHash = DocumentIO.contentHash(text)
        diskByteHash = DocumentIO.contentHash(snapshot.data)
        lastCommittedText = text
        pendingConflict = nil
        isDirty = false
        lastCompletedParseRevision = nil
        updatePresentationState(.neutral)

        // Both passes used the full CommonMark parse. Building a structure
        // tree here and a full tree immediately afterward duplicated the AST,
        // decoration, and maps during the highest-memory part of an open.
        // Publish full semantics once; subsequent typing still parses off-main.
        let document = MarkdownParser.parse(text)
        lastParse = document
        lastCompletedParseRevision = revision

        snapshotStore.record(text, for: canonical, kind: .baseline)
        documentStateStore.noteOpened(canonical, document: document)

        restoreReviewState(currentText: text)

        startWatching(canonical)
    }

    // MARK: - Review baseline (§8.1, §8.2)

    /// Rebuilds the unread-changes picture on open.
    ///
    /// Three independent questions, answered in order, because the old code
    /// collapsed them into one `guard` and answered "nothing changed" whenever
    /// any of them failed:
    ///
    /// 1. **Did the bytes move since the reader last reviewed?**  A hash
    ///    comparison, made without touching the object store, so a pruned
    ///    object can never be mistaken for an unchanged file.
    /// 2. **Can the previous text still be shown?**  If not, say so
    ///    (`previousVersionUnavailable`) instead of showing nothing at all.
    /// 3. **What did the reader already work through?**  Persisted marks carry
    ///    the visited flags back, so reopening a document does not silently
    ///    count twelve unreviewed changes as read.
    private func restoreReviewState(currentText: String) {
        let storedBaseline = state.reviewBaselineHash.isEmpty
            ? state.lastSeenHash
            : state.reviewBaselineHash

        guard !storedBaseline.isEmpty, storedBaseline != diskHash else {
            // Nothing outstanding: the file is exactly as the reader left it.
            adoptBaseline(text: currentText, hash: diskHash)
            changes.reset()
            unreadChanges = .none
            return
        }

        let stored = snapshotStore.content(forHash: storedBaseline)
        guard case .text(let previous) = stored else {
            // The file moved and the old text is gone.  Keep the baseline hash
            // so a later write is still measured from the right place, and let
            // the owner say what happened.
            reviewBaselineText = ""
            reviewBaselineHash = storedBaseline
            changes.reset()
            unreadChanges = .previousVersionUnavailable(reason: stored == .corrupt ? .corrupt : .pruned)
            return
        }

        adoptBaseline(text: previous, hash: storedBaseline)
        let hunks = TextDiff.hunks(old: previous, new: currentText)
        guard !hunks.isEmpty else {
            changes.reset()
            unreadChanges = .none
            return
        }
        installReview(hunks, source: currentText, baseline: previous)
        // Re-anchor the persisted set over the freshly computed one so review
        // progress survives reopening. Legacy marks lack a source hash, so
        // only restore their progress when the full disk generation matches.
        changes.merge(persisted: state.marks, allowLegacy: state.lastSeenHash == diskHash)
        unreadChanges = .marked(count: changes.count)
    }

    private func adoptBaseline(text: String, hash: String) {
        invalidateReview()
        reviewBaselineText = text
        reviewBaselineHash = hash
    }

    /// Moves the review baseline forward.  **Only user actions call this**:
    /// finishing a review, keeping their own version in a conflict, restoring a
    /// historical version, or opening a document that has nothing outstanding.
    /// An incoming write must never advance it — that is the bug this whole
    /// mechanism exists to prevent.
    func advanceReviewBaseline(to text: String) {
        adoptBaseline(text: text, hash: SnapshotStore.hash(text))
        unreadChanges = .none
        state.reviewBaselineHash = reviewBaselineHash
        state.marks = []
    }

    /// The explicit "I have read these" action.  Equivalent to `changes.clear()`
    /// — which routes here through `ChangeTracker.onReviewed` — but named so a
    /// call site reads as intent rather than as cleanup.
    func markChangesReviewed() {
        changes.clear()
        if !isDirty, pendingConflict == nil { publishPresentationState(.neutral) }
    }

    /// Adopts text with no backing file — used by `Compare` windows and by the
    /// version timeline's preview pane.
    func adopt(text: String, displayURL: URL?) {
        isClosed = false
        enqueueParseControl { await $0.resume() }
        cancelParseWork()
        self.url = displayURL
        lastCommittedText = text
        suppressReparse = true
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        suppressReparse = false
        reparseSynchronously(notifying: true, wholesale: true)
        isDirty = false
        updatePresentationState(.neutral)
    }

    func save(intent: SaveIntent = .normal) throws {
        // A closed document has no owner left to consent to a write.  Stragglers
        // (queued autosave work, occlusion events during teardown) must neither
        // touch the file nor raise a failure alert for a window that is gone.
        guard !isClosed else { return }
        guard let url else {
            let error = CocoaError(.fileNoSuchFile)
            publishSaveFailure(error)
            throw error
        }
        let text = storage.string

        // §8.1: a save that would overwrite a newer-on-disk version must not
        // happen silently.  Every implicit save path (occlusion autosave, quit,
        // checkbox toggle, close alert) funnels through here, and none of them
        // may make the keep-mine call for the user.  Surface any unresolved
        // conflict — or one detected right now — and refuse to write.
        var expectedDiskData: Data?
        switch intent {
        case .normal, .keepMine:
            if case .normal = intent, let conflict = pendingConflict {
                throw presentBlockingConflict(conflict)
            }
            let diskText: String
            let diskData: Data
            let diskFidelity: ByteFidelity
            let requiresApproval: Bool
            switch inspectDiskState() {
            case .unchanged(let text, let data, let fidelity):
                diskText = text
                diskData = data
                diskFidelity = fidelity
                requiresApproval = pendingConflict != nil && !text.utf16.elementsEqual(storage.string.utf16)
            case .changed(let text, let data, let fidelity):
                diskText = text
                diskData = data
                diskFidelity = fidelity
                requiresApproval = true
            case .missing:
                let error = SaveError.fileMissing(url)
                publishSaveFailure(error)
                throw error
            case .unreadable(let underlying, let inspectedData):
                let error = SaveError.fileUnreadable(url, underlying: underlying, inspectedData: inspectedData)
                publishSaveFailure(error)
                throw error
            }
            if requiresApproval {
                guard case .keepMine = intent,
                      let approved = pendingConflict,
                      approved.incomingText.utf16.elementsEqual(diskText.utf16) else {
                    throw presentBlockingConflict(makeConflict(text: diskText, data: diskData, fidelity: diskFidelity))
                }
            }
            expectedDiskData = diskData
            fidelity = diskFidelity
        case .recreateFile(let approvedURL, let expected):
            guard url == approvedURL else {
                let error = SaveError.recoveryTargetChanged
                publishSaveFailure(error)
                throw error
            }
            expectedDiskData = expected
        }

        publishPresentationState(PresentationState(
            phase: .saving, provenance: presentationState.provenance, detail: nil
        ))
        let encoded: Data
        do {
            encoded = try DocumentIO.encodedData(text, fidelity: fidelity)
        } catch {
            publishSaveFailure(error)
            throw error
        }
        watcher?.suppressOwnWrite()
        do {
            if case .recreateFile = intent, let expectedDiskData,
               try Data(contentsOf: url) != expectedDiskData {
                throw SaveError.recoveryTargetChanged
            }
            beforeSaveCommitForTesting?()
            if let expectedDiskData {
                try DocumentIO.replaceExistingAtomically(
                    with: encoded, at: url, expected: expectedDiskData
                )
            } else {
                try DocumentIO.createAtomically(with: encoded, at: url)
            }
        } catch {
            watcher?.cancelOwnWriteSuppression()
            if let ioError = error as? DocumentIOError,
               case .targetChanged(_, let generations) = ioError {
                for data in generations {
                    if let decoded = try? DocumentIO.decodeSnapshot(data, sourceURL: url) {
                        snapshotStore.record(decoded.text, for: url, kind: .external)
                    }
                }
            }
            switch inspectDiskState() {
            case .changed(let incoming, let data, let freshFidelity):
                throw presentBlockingConflict(makeConflict(text: incoming, data: data, fidelity: freshFidelity))
            case .missing:
                let missing = SaveError.fileMissing(url)
                publishSaveFailure(missing)
                throw missing
            case .unreadable(let underlying, let inspectedData):
                let unreadable = SaveError.fileUnreadable(url, underlying: underlying, inspectedData: inspectedData)
                publishSaveFailure(unreadable)
                throw unreadable
            case .unchanged:
                break
            }
            publishSaveFailure(error)
            throw error
        }
        watcher?.acknowledgeOwnWrite(contents: encoded)

        diskHash = DocumentIO.contentHash(text)
        diskByteHash = DocumentIO.contentHash(encoded)
        lastCommittedText = text
        pendingConflict = nil
        // The buffer can be identical before and after a save. Retire work
        // that read the previous disk generation before it can apply as clean.
        cancelPendingExternalWrite()
        snapshotStore.record(text, for: url, kind: .local)
        setDirty(false)
        persistState()
        publishSavedState()
    }

    /// Re-reads the path at the write boundary. Missing and unreadable are
    /// distinct fail-closed states, never collapsed into "no change".
    func inspectDiskState() -> DiskState {
        guard let url else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            return .unreadable(error, inspectedData: nil)
        }
        let snapshot: (text: String, fidelity: ByteFidelity)
        do {
            snapshot = try DocumentIO.decodeSnapshot(data, sourceURL: url)
        } catch {
            return .unreadable(error, inspectedData: data)
        }
        let incoming = snapshot.text
        let incomingHash = SnapshotStore.hash(incoming)
        let incomingByteHash = DocumentIO.contentHash(data)
        guard incomingByteHash != diskByteHash else {
            return .unchanged(text: incoming, data: data, fidelity: snapshot.fidelity)
        }
        // The decoded generation is still the one we opened; only its byte
        // representation changed externally. Adopt those facts even when the
        // buffer has local edits, so the edit is saved using the latest BOM,
        // encoding, and line endings rather than silently reverting them.
        if incomingHash == diskHash {
            diskByteHash = incomingByteHash
            fidelity = snapshot.fidelity
            return .unchanged(text: incoming, data: data, fidelity: snapshot.fidelity)
        }
        // If the disk already holds the buffer's text, writing won't clobber
        // a different edit. Keep the encoding of the file we just inspected.
        guard incomingHash != SnapshotStore.hash(storage.string) else {
            diskHash = incomingHash
            diskByteHash = incomingByteHash
            fidelity = snapshot.fidelity
            return .unchanged(text: incoming, data: data, fidelity: snapshot.fidelity)
        }
        return .changed(
            text: incoming,
            data: data,
            fidelity: snapshot.fidelity
        )
    }

    /// True when `a` and `b` differ only by the presence of a single trailing
    /// newline (LF, CRLF or lone CR are all counted).  Used to treat the final
    /// newline as byte-fidelity when reconciling a dirty buffer, so an external
    /// absorb never reverts the user's trailing-newline edit. Clean buffers
    /// still adopt the exact incoming text.
    private func finalNewlineDifferenceOnly(_ a: String, _ b: String) -> Bool {
        Self.finalNewlineDifferenceOnlyValue(a, b)
    }

    nonisolated private static func finalNewlineDifferenceOnlyValue(
        _ a: String,
        _ b: String
    ) -> Bool {
        func strippedNewline(_ s: String) -> String {
            // CRLF is one Swift Character, even though it has two UTF-16 units.
            if s.hasSuffix("\r\n") { return String(s.dropLast()) }
            if s.hasSuffix("\n") || s.hasSuffix("\r") { return String(s.dropLast()) }
            return s
        }
        return strippedNewline(a).utf16.elementsEqual(strippedNewline(b).utf16)
    }

    private func makeConflict(text: String, data: Data, fidelity: ByteFidelity) -> Conflict {
        let current = storage.string
        let hunks = TextDiff.hunks(old: current, new: text)
        return Conflict(
            comparedText: current, incomingText: text, hunks: hunks, changedBlockCount: hunks.count,
            incomingFidelity: fidelity, incomingByteHash: DocumentIO.contentHash(data)
        )
    }

    /// Records the external snapshot, marks the conflict pending, publishes the
    /// conflict event, and returns the blocking error that cancels the save.
    /// The event (conflict bar) is the only surface — no `onSaveFailure` alert,
    /// because a refused save here is a deliberate, visible outcome.
    private func presentBlockingConflict(_ conflict: Conflict) -> SaveError {
        pendingConflict = conflict
        diskHash = DocumentIO.contentHash(conflict.incomingText)
        if let byteHash = conflict.incomingByteHash { diskByteHash = byteHash }
        if let url { snapshotStore.record(conflict.incomingText, for: url, kind: .external) }
        publishPresentationState(PresentationState(
            phase: .conflict,
            provenance: presentationState.provenance,
            detail: "Changed on disk"
        ))
        onExternalEvent?(.conflict(conflict))
        return .blockedByExternalConflict
    }

    @discardableResult
    func saveIfNeeded(intent: SaveIntent = .normal) -> Result<Void, Error> {
        // Same lifetime rule as save(): after close() the document is inert.
        // Reporting success here keeps straggler implicit saves silent instead
        // of surfacing errors for a window that no longer exists.
        guard !isClosed else { return .success(()) }
        guard isDirty else { return .success(()) }
        guard url != nil else {
            let error = CocoaError(.fileNoSuchFile)
            onSaveFailure?(error)
            return .failure(error)
        }
        do {
            try save(intent: intent)
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Explicit recovery action. No implicit path may call this.
    func recreateMissingFile(authorizedBy error: Error) -> Result<Void, Error> {
        guard let intent = (error as? SaveError)?.recreationIntent else { return .failure(error) }
        return Result { try save(intent: intent) }
    }

    /// Drops local edits and their undo history without writing to disk.
    func discardUnsavedChanges() {
        let replacement: String
        // unreadable-ok: the last text we read or saved stands in, and nothing is written.
        if let url, let snapshot = try? DocumentIO.readSnapshot(contentsOf: url) {
            replacement = snapshot.text
            fidelity = snapshot.fidelity
            diskHash = DocumentIO.contentHash(snapshot.text)
            diskByteHash = DocumentIO.contentHash(snapshot.data)
            lastCommittedText = snapshot.text
            publishExternalReadFailure(nil)
        } else {
            replacement = lastCommittedText
        }
        if !storage.string.utf16.elementsEqual(replacement.utf16) {
            let hunks = TextDiff.hunks(old: storage.string, new: replacement)
            suppressReparse = true
            replaceStorageText(with: replacement, hunks: hunks)
            suppressReparse = false
        }
        undoManager.removeAllActions()
        reparseSynchronously(notifying: true, wholesale: true)
        pendingConflict = nil
        cancelPendingExternalWrite()
        setDirty(false)
        publishPresentationState(.neutral)
    }

    func close() {
        isClosed = true
        savedStateWorkItem?.cancel()
        cancelParseWork()
        cancelPendingExternalWrite()
        // Persist *before* discarding: closing a window is not a review, and the
        // twelve marks the reader had not looked at yet must come back.
        persistState()
        // Discard change marks owned by a torn-down document so they cannot
        // leak across to the next file opened in the same window.
        invalidateReview()
        changes.reset()
        // Undo registrations target `self`, so every entry retains the whole
        // document (storage, parsed tree, watcher reference). A closed
        // document can never serve another undo, and without this the stack
        // keeps it — and everything it holds — un-deallocable.
        undoManager.removeAllActions()
        enqueueParseControl { await $0.suspend() }
        watcher?.stop()
        watcher = nil
    }

    private func persistState() {
        guard let url else { return }
        var state = self.state
        // `lastSeenHash` is disk bookkeeping and moves with every absorbed
        // write.  `reviewBaselineHash` is the reader's place in the review and
        // moves only when they say so — the two must never be conflated.
        state.lastSeenHash = diskHash
        state.reviewBaselineHash = reviewBaselineHash
        state.marks = changes.persistedMarks
        if let top = currentTopOffsetProvider?() {
            state.anchor = ScrollAnchoring.anchor(for: top, in: lastParse)
        }
        state.lastOpened = Date()
        self.state = state
        documentStateStore.save(state, for: url)
    }

    /// Restores the reader's place from persisted state (§8.2).
    func restoredOffset() -> Int {
        ScrollAnchoring.offset(for: state.anchor, in: lastParse)
    }

    /// Keep reference-valued fragment metadata aligned with the storage while
    /// the parser works on its immutable snapshot.  Mirrors the projection in
    /// MarkdownTextView's editing funnel so document-level mutations (commands,
    /// undo/redo, external absorption) cannot leave payloads pointing at
    /// pre-edit offsets.
    private func projectFragmentPayloads(across range: NSRange, insertedLength: Int) {
        var seen = Set<ObjectIdentifier>()
        let location = max(0, min(range.location, storage.length))
        let start = (storage.string as NSString).paragraphRange(for: NSRange(location: location, length: 0)).location
        storage.enumerateAttribute(
            .drFragment,
            in: NSRange(location: start, length: storage.length - start)
        ) { value, _, _ in
            guard let payload = value as? FragmentPayload else { return }
            let identity = ObjectIdentifier(payload)
            guard seen.insert(identity).inserted else { return }
            payload.projectSourceRanges(across: range, insertedLength: insertedLength)
        }
    }

    // MARK: - Editing
    //
    // Every mutation funnels through here so undo, dirty tracking, and change
    // mark adjustment are impossible to forget at a call site.

    @discardableResult
    func replace(_ range: NSRange, with replacement: String, actionName: String?) -> Bool {
        guard range.location >= 0, range.upperBound <= storage.length else { return false }
        let previous = (storage.string as NSString).substring(with: range)
        guard !previous.utf16.elementsEqual(replacement.utf16) else { return false }

        if !isApplyingBatch && !undoManager.isApplyingUndoRedo {
            onWillApplyEdits?([
                TextEdit(
                    range: range,
                    replacement: replacement,
                    summary: actionName ?? "Edit"
                )
            ])
        }

        let newRange = NSRange(location: range.location, length: (replacement as NSString).length)
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated {
                doc.replace(newRange, with: previous, actionName: actionName)
            }
        }
        if let actionName { undoManager.setActionName(actionName) }
        undoManager.endUndoGrouping()

        // Attribute runs move with the storage edit, but the fragment payload
        // objects riding on them are reference values whose ranges do not.
        // Project them across this edit exactly as MarkdownTextView does for
        // its own editing funnel; otherwise every unchanged block below an
        // insertion keeps pointing at pre-edit offsets until some later edit
        // happens to redecorate it (stale code-block copies, image loads
        // invalidating the wrong range).
        projectFragmentPayloads(across: range, insertedLength: (replacement as NSString).length)
        isReplacingSource = true
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: replacement)
        storage.endEditing()
        isReplacingSource = false

        let delta = (replacement as NSString).length - range.length
        changes.adjust(forEditIn: range, delta: delta)
        if !isApplyingExternalChange {
            noteSourceEdit(undoManager.isApplyingUndoRedo ? "Undo" : (actionName ?? "Edit"))
        }
        return true
    }

    /// Applies structural-command edits as one explicit transaction.
    ///
    /// When `tidyRules` is given, the transaction follows the documented
    /// sequence — apply edit, reparse, plan tidy rules, apply tidy edit — all
    /// inside the *same* undo group, so ⌘Z undoes the command and its
    /// automatic repair together (§6.4: indenting renumbers ordered lists).
    func apply(_ edits: [TextEdit], actionName: String, tidyRules: Set<TidyRule>? = nil) {
        guard !edits.isEmpty else { return }
        // Back to front so earlier offsets stay valid, matching
        // `[TextEdit].applied(to:)`.  This acceptance pass is the validating
        // path every deferred edit (Tidy plans, health fixes) travels:
        // bounds first, then any captured `expectedOriginal` must still
        // match the live text at the range, so a stale edit is refused here
        // instead of landing in whatever now occupies the range.  Checking
        // against the start-of-batch text is sound because edits land back
        // to front and cannot disturb a range below them.
        let ordered = edits.sorted { $0.range.location > $1.range.location }
        let liveText = storage.string as NSString
        var accepted: [TextEdit] = []
        var lastStart = Int.max
        for edit in ordered {
            guard edit.range.location >= 0, edit.range.upperBound <= storage.length else { continue }
            if let expectedOriginal = edit.expectedOriginal,
               !liveText.substring(with: edit.range).utf16.elementsEqual(expectedOriginal.utf16) {
                continue
            }
            guard edit.range.upperBound <= lastStart else { continue }
            accepted.append(edit)
            lastStart = edit.range.location
        }
        guard !accepted.isEmpty else { return }

        noteMutation(actionName)
        onWillApplyEdits?(accepted)
        isApplyingBatch = true
        defer { isApplyingBatch = false }
        undoManager.beginUndoGrouping()
        for edit in accepted {
            replace(edit.range, with: edit.replacement, actionName: nil)
        }
        if let tidyRules, !tidyRules.isEmpty {
            // Reparse silently mid-batch: the plan must see the tree as the
            // landed edits shape it, and the trailing `reparseNow()` below
            // remains the single notification point.
            reparseSynchronously(notifying: false, wholesale: false)
            // The plan was just taken from this parse of the live storage,
            // so its expected text matches by construction; check anyway so
            // this loop honours the same refusal rule as the acceptance
            // pass above (back-to-front landing keeps lower ranges intact).
            let tidyLiveText = storage.string as NSString
            var tidyLastStart = Int.max
            for edit in TidyDocument.plan(lastParse, rules: tidyRules)
                .sorted(by: { $0.range.location > $1.range.location }) {
                guard edit.range.location >= 0,
                      edit.range.upperBound <= tidyLastStart,
                      edit.range.upperBound <= storage.length
                else { continue }
                if let expectedOriginal = edit.expectedOriginal,
                   !tidyLiveText.substring(with: edit.range).utf16.elementsEqual(expectedOriginal.utf16) {
                    continue
                }
                tidyLastStart = edit.range.location
                replace(edit.range, with: edit.replacement, actionName: nil)
            }
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
        // Structural commands are explicit transactions. Converge their tree
        // before returning so the renderer never spends an event-loop turn in
        // raw Markdown after the command has already completed.
        reparseNow()
    }

    /// Persist a standalone toggle immediately (§7.1, §8.5). An already-dirty
    /// buffer keeps its normal save policy for this edit and the others.
    func toggleTask(atMarkOffset offset: Int) {
        guard let edit = Restructure.toggleTask(currentParse(), atMarkOffset: offset) else { return }
        let shouldSaveImmediately = url != nil && !isDirty
        apply([edit], actionName: "Toggle Task")
        if shouldSaveImmediately { _ = saveIfNeeded() }
    }

    private func setDirty(_ value: Bool) {
        guard isDirty != value else { return }
        isDirty = value
        onDirtyChanged?(value)
        if value, presentationState.phase != .conflict {
            publishPresentationState(PresentationState(
                phase: .edited,
                provenance: presentationState.provenance ?? "Edit",
                detail: nil
            ))
        }
    }

    private func refreshDirtyState() {
        // Most keystrokes change length, so only a possible return to the
        // saved generation needs an exact comparison. Unicode normalization
        // is source data: Swift's canonically equivalent String equality is
        // too permissive for deciding whether a document needs saving.
        let matchesSaved = storage.length == lastCommittedLength
            && storage.string.utf16.elementsEqual(lastCommittedText.utf16)
        setDirty(!matchesSaved)
        if matchesSaved, pendingConflict == nil, presentationState.phase == .edited {
            publishPresentationState(.neutral)
        }
    }

    func noteSourceEdit(_ provenance: String) {
        refreshDirtyState()
        noteMutation(provenance)
        onSourceEdit?()
    }

    /// Records the human-scale action that most recently changed source. This
    /// is deliberately callable from view/controller seams (Paste, Replace,
    /// panel actions) while parser and layout callbacks have no access to it.
    func noteMutation(_ provenance: String) {
        let value = provenance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        publishPresentationState(PresentationState(
            phase: pendingConflict != nil ? .conflict : (isDirty ? .edited : presentationState.phase),
            provenance: value,
            detail: presentationState.detail
        ))
    }

    private func publishPresentationState(_ state: PresentationState) {
        var state = state
        state.externalReadFailure = presentationState.externalReadFailure
        updatePresentationState(state)
    }

    private func publishExternalReadFailure(_ error: Error?) {
        let failure = error?.localizedDescription
        guard failure != presentationState.externalReadFailure else { return }
        var state = presentationState
        state.externalReadFailure = failure
        updatePresentationState(state)
    }

    private func publishFileMissing() {
        updatePresentationState(PresentationState(
            phase: .changedOnDisk, provenance: presentationState.provenance, detail: "File missing"
        ))
    }

    private func updatePresentationState(_ state: PresentationState) {
        savedStateWorkItem?.cancel()
        savedStateWorkItem = nil
        guard state != presentationState else { return }
        presentationState = state
        onPresentationStateChanged?(state)
    }

    private func publishSaveFailure(_ error: Error) {
        publishPresentationState(PresentationState(
            phase: .saveFailed,
            provenance: presentationState.provenance,
            detail: error.localizedDescription
        ))
        onSaveFailure?(error)
    }

    private func publishSavedState() {
        let provenance = presentationState.provenance
        updatePresentationState(PresentationState(
            phase: .saved, provenance: provenance, detail: nil
        ))
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isDirty, self.pendingConflict == nil else { return }
                self.publishPresentationState(.neutral)
            }
        }
        savedStateWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25, execute: item)
    }

    // MARK: - Parsing (§3.5)

    /// Coalesced to the end of the runloop turn: a burst of keystrokes or a
    /// multi-edit command reparses once, not once per character.
    private func scheduleReparse() {
        guard !reparseScheduled, !suppressReparse else { return }
        reparseScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.flushScheduledReparse() }
        }
    }

    /// Starts the coalesced worker snapshot.  Kept as a small seam so tests
    /// can flush scheduled work without depending on wall-clock run-loop time.
    func flushScheduledReparse() {
        guard reparseScheduled else { return }
        reparseScheduled = false
        startAsyncReparse()
    }

    func reparseNow(wholesale: Bool = false) {
        reparseScheduled = false
        reparseSynchronously(notifying: true, wholesale: wholesale)
    }

    private func finishUndoRedo() {
        refreshDirtyState()
        if refreshReviewAfterUndo {
            refreshReviewAfterUndo = false
            rebuildReview()
        }
        guard !undoRedoEditedRanges.isEmpty || !lastParse.text.utf16.elementsEqual(storage.string.utf16) else { return }
        // A grouped undo/redo can invoke several inverse closures. Keep the
        // renderer suspended for the whole transaction, then publish exactly
        // one parsed/display-map repair after AppKit has finished mutating the
        // shared storage.
        reparseNow()
    }

    /// The parse of exactly what is in `storage` now. Commands must never plan
    /// an edit, copy or jump from an older async parse.
    func currentParse() -> ParsedDocument {
        ensureParsedCurrent()
        return lastParse
    }

    /// Converges without reading the tree, for a command whose next step reads
    /// the screen or calls something that reads it.
    func ensureParsedCurrent() {
        guard !lastParse.text.utf16.elementsEqual(storage.string.utf16) else { return }
        reparseNow()
    }

    private func reparseSynchronously(notifying: Bool, wholesale: Bool) {
        // Undo can publish several snapshots in one native event turn. Drain
        // presentation/layout temporaries after each committed snapshot.
        autoreleasepool {
            cancelParseWork()
            let fresh = MarkdownParser.parse(storage.string)
            // Finish the comparison before replacing the model, so the caller
            // does not pin the old tree throughout fresh decoration/layout.
            var dirty: DirtySet? = notifying
                ? (wholesale ? .wholesale : ASTDiff.dirtySet(old: lastParse, new: fresh))
                : nil
            if notifying, !undoRedoEditedRanges.isEmpty {
                if dirty?.isWholesale == false, storage.length > 0 {
                    dirty?.ranges += undoRedoEditedRanges.map { edited in
                        let start = min(edited.location, storage.length - 1)
                        let end = min(storage.length, max(start + 1, edited.upperBound))
                        return NSRange(location: start, length: end - start)
                    }
                    dirty?.shiftedLayoutStart = undoRedoShiftStart
                }
                undoRedoEditedRanges.removeAll(keepingCapacity: true)
                undoRedoShiftStart = nil
            }
            lastParse = fresh
            lastCompletedParseRevision = revision
            if let dirty { onReparse?(fresh, dirty) }
        }
    }

    private func startAsyncReparse() {
        guard !suppressReparse, !isClosed else { return }
        let text = storage.string
        let previous = lastParse
        let parseRevision = revision
        let coordinator = parseCoordinator
        enqueueParseControl { await $0.submit(MarkdownParseRequest(
            text: text, previous: previous, revision: parseRevision
        )) }

        guard parseTask == nil else { return }
        parseTask = Task.detached(priority: .userInitiated) { [weak self, coordinator] in
            while let result = await coordinator.nextResult() {
                guard !Task.isCancelled else { return }
                await self?.applyAsyncParse(result)
            }
        }
    }

    /// External replacement must not wait behind an obsolete, non-cancellable
    /// initial parse. Run this one snapshot concurrently and rely on the same
    /// immutable revision/text checks used by the serial typing lane.
    private func startPriorityAsyncReparse() {
        guard !suppressReparse, !isClosed else { return }
        let request = MarkdownParseRequest(
            text: storage.string,
            previous: lastParse,
            revision: revision
        )
        let coordinator = parseCoordinator
        Task.detached(priority: .userInitiated) { [weak self, coordinator] in
            let result = await coordinator.runImmediately(request)
            await self?.applyAsyncParse(result)
        }
    }

    private func applyAsyncParse(_ result: MarkdownParseResult) {
        autoreleasepool { commitAsyncParse(result) }
    }

    private func commitAsyncParse(_ result: MarkdownParseResult) {
        guard !isClosed,
              result.revision == revision,
              result.text == storage.string,
              result.document.text == result.text else { return }
        lastParse = result.document
        lastCompletedParseRevision = result.revision
        let dirty = nextExternalDirtyOverride ?? result.dirty
        nextExternalDirtyOverride = nil
        onReparse?(result.document, dirty)
    }

    private func cancelParseWork() {
        reparseScheduled = false
        revision = revision.advanced()
        enqueueParseControl { await $0.discardPending() }
    }

    private func invalidateParseWorkForEdit() {
        revision = revision.advanced()
    }

    /// Serializes lifecycle and submit messages sent from the main actor.
    /// Separate unstructured tasks have no ordering contract; this chain makes
    /// close → reopen → submit explicit and prevents a valid snapshot from
    /// reaching a coordinator that is still suspended.
#if DEBUG
    /// Acknowledges queued control messages without waiting for a held parse.
    func waitForEnqueuedParseRequestsForTesting() async {
        await parseControlTask?.value
    }
#endif

    private func enqueueParseControl(
        _ operation: @escaping @Sendable (MarkdownParseCoordinator) async -> Void
    ) {
        let previous = parseControlTask
        let coordinator = parseCoordinator
        parseControlTask = Task {
            _ = await previous?.value
            await operation(coordinator)
        }
    }

    // MARK: - External changes (§8.1)

    private func startWatching(_ fileURL: URL) {
        guard Preferences.shared.values.watchFiles else {
            watcher?.stop()
            watcher = nil
            return
        }
        watcher?.stop()
        watcher = FileWatcher(url: fileURL) { [weak self] event in
            MainActor.assumeIsolated { self?.handleWatchEvent(event) }
        }
    }

    private func preferencesDidChange() {
        guard let url else { return }
        guard !isClosed, Preferences.shared.values.watchFiles else {
            watcher?.stop()
            watcher = nil
            return
        }
        startWatching(url)
    }

    private func cancelPendingExternalWrite() {
        externalPreparationGeneration &+= 1
        pendingExternalWrite?.cancel()
        pendingExternalWrite = nil
        endBurstIfNeeded()
    }

    private func endBurstIfNeeded() {
        guard isAbsorbingBurst else { return }
        isAbsorbingBurst = false
        onExternalWriteActivity?(false)
    }

    func handleWatchEvent(_ event: FileWatcher.Event) {
        // `FileWatcher` dispatches to the main queue; a block already in
        // flight when `close()` ran cannot be retracted, and `stop()` only
        // cancels work that has not started.  A late event on a closed
        // document would schedule a fresh absorb and fire external-change UI
        // on a window that is going away — the same guard `startAsyncReparse`
        // and `preferencesDidChange` already apply.
        guard !isClosed else { return }
        switch event {
        case .removed:
            cancelPendingExternalWrite()
            publishFileMissing()
            onExternalEvent?(.fileRemoved)
        case .restored:
            onExternalEvent?(.fileRestored)
            handleExternalWrite()
        case .changed:
            handleExternalWrite()
        case .renamed(let newURL):
            adoptRenamedFile(newURL)
            if isAbsorbingBurst || presentationState.externalReadFailure != nil {
                handleExternalWrite()
            }
        }
    }

    /// The file was renamed under us and the watcher re-attached.  Move the
    /// document's identity with it so reading position, history, and the
    /// window's own idea of what it is showing all keep pointing at one file.
    private func adoptRenamedFile(_ newURL: URL) {
        guard url != nil else { return }
        let canonical = newURL.resolvingSymlinksInPath()
        guard canonical != url else { return }
        url = canonical
        state.path = canonical.path
        documentStateStore.save(state, for: canonical)
        // Seed the new key's history with what we are holding, so the timeline
        // does not start empty at the new name.
        snapshotStore.record(storage.string, for: canonical, kind: .baseline)
        onFileRenamed?(canonical)
    }

    /// Trailing quiet-period debounce.
    ///
    /// `FileWatcher` already coalesces at 300 ms, but an agent that writes a
    /// file five times over three seconds clears that window between writes, so
    /// each one arrived as its own full-buffer replace, synchronous reparse and
    /// scroll restore — the document visibly rebuilding five times while the
    /// reader was mid-sentence.  Hold off until nothing has landed for 250 ms
    /// and absorb once.  Nothing is buffered: the flush re-reads the file, so
    /// it always applies the newest bytes rather than a stale copy.
    ///
    /// Internal rather than private so tests can drive an agent's write burst
    /// without racing a real filesystem watcher.
    func handleExternalWrite() {
        externalPreparationGeneration &+= 1
        pendingExternalWrite?.cancel()
        if !isAbsorbingBurst {
            isAbsorbingBurst = true
            onExternalWriteActivity?(true)
        }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { _ = self?.absorbExternalWrite() }
        }
        pendingExternalWrite = item
        DispatchQueue.main.asyncAfter(deadline: .now() + externalWriteQuietPeriod, execute: item)
    }

    private let externalWriteQuietPeriod: TimeInterval = 0.25

    /// Starts any external write waiting on the quiet period. Callers can await
    /// the task to observe delivery of the prepared snapshot to the main actor.
    @discardableResult
    func flushPendingExternalWrite() -> Task<Void, Never>? {
        guard pendingExternalWrite != nil else { return nil }
        pendingExternalWrite?.cancel()
        pendingExternalWrite = nil
        return absorbExternalWrite()
    }

    private struct PreparedExternalWrite: @unchecked Sendable {
        let url: URL
        var capturedText: String
        let baseline: String
        let incoming: String
        let fidelity: ByteFidelity
        let incomingHash: String
        let incomingByteHash: String
        var baselineHunks: [ChangeHunk]
        var applicationHunks: [ChangeHunk]
    }

    private func absorbExternalWrite() -> Task<Void, Never>? {
        pendingExternalWrite = nil
        guard let url else {
            endBurstIfNeeded()
            return nil
        }
        let generation = externalPreparationGeneration
        let capturedText = storage.string
        let knownDiskHash = diskHash
        let baseline = effectiveBaselineText(fallback: capturedText)
        let snapshotStore = snapshotStore
        let onSnapshotRead = onExternalSnapshotReadForTesting

        // File I/O, history reservation, and the two Myers diffs are pure or
        // internally synchronized. Keeping them off the main actor is what
        // lets a reader continue scrolling while a large agent rewrite lands.
        return Task.detached(priority: .userInitiated) { [weak self] in
            let snapshot: (text: String, fidelity: ByteFidelity, data: Data)
            do {
                snapshot = try DocumentIO.readSnapshot(contentsOf: url)
            } catch {
                await self?.finishExternalReadFailure(error, at: url, generation: generation)
                return
            }
            await onSnapshotRead?()
            let incoming = snapshot.text
            let freshFidelity = snapshot.fidelity
            let incomingHash = SnapshotStore.hash(incoming)
            let incomingByteHash = DocumentIO.contentHash(snapshot.data)
            let currentHash = SnapshotStore.hash(capturedText)
            if incomingHash != currentHash || incomingHash != knownDiskHash {
                snapshotStore.record(incoming, for: url, kind: .external)
            }
            let baselineHunks = incomingHash == currentHash
                ? [] : TextDiff.hunks(old: baseline, new: incoming)
            let applicationHunks = incomingHash == currentHash
                ? [] : TextDiff.hunks(old: capturedText, new: incoming)
            let prepared = PreparedExternalWrite(
                url: url,
                capturedText: capturedText,
                baseline: baseline,
                incoming: incoming,
                fidelity: freshFidelity,
                incomingHash: incomingHash,
                incomingByteHash: incomingByteHash,
                baselineHunks: baselineHunks,
                applicationHunks: applicationHunks
            )
            await self?.finishExternalPreparation(generation: generation, prepared: prepared)
        }
    }

    private func finishExternalReadFailure(_ error: Error, at url: URL, generation: UInt64) {
        guard !isClosed, self.url == url, generation == externalPreparationGeneration else { return }
        defer { endBurstIfNeeded() }
        if let error = error as? CocoaError,
           error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        publishExternalReadFailure(error)
    }

    private func finishExternalPreparation(generation: UInt64, prepared: PreparedExternalWrite) {
        guard !isClosed, url == prepared.url, generation == externalPreparationGeneration else { return }
        if !prepared.baseline.utf16.elementsEqual(effectiveBaselineText(fallback: prepared.capturedText).utf16) {
            handleExternalWrite()
            return
        }
        if reconcileMatchingExternalText(prepared) {
            publishExternalReadFailure(nil)
            endBurstIfNeeded()
            return
        }

        // Restoring read access can report the same saved generation again.
        if isDirty, pendingConflict == nil,
           prepared.incoming.utf16.elementsEqual(lastCommittedText.utf16) {
            adoptExternalDiskVersion(prepared)
            if presentationState.detail == "File missing" {
                publishPresentationState(PresentationState(
                    phase: .edited, provenance: presentationState.provenance, detail: nil
                ))
            }
            publishExternalReadFailure(nil)
            endBurstIfNeeded()
            return
        }

        // The captured buffer moved while the background diff ran. Recompute
        // against the current source, which may now be dirty or clean.
        guard storage.string.utf16.elementsEqual(prepared.capturedText.utf16) else {
            let current = storage.string
            Task.detached(priority: .userInitiated) { [weak self] in
                let hunks = TextDiff.hunks(old: current, new: prepared.incoming)
                // Skipped earlier if the buffer matched the file back then.
                var prepared = prepared
                prepared.baselineHunks = TextDiff.hunks(old: prepared.baseline, new: prepared.incoming)
                await self?.finishPreparedConflict(generation: generation, prepared: prepared, comparedText: current, hunks: hunks)
            }
            return
        }

        defer {
            publishExternalReadFailure(nil)
            endBurstIfNeeded()
        }
        if isDirty, pendingConflict == nil, finalNewlineDifferenceOnly(prepared.capturedText, prepared.incoming) {
            adoptExternalDiskVersion(prepared)
            refreshDirtyState()
            return
        }

        diskHash = prepared.incomingHash
        diskByteHash = prepared.incomingByteHash
        if isDirty || pendingConflict != nil {
            presentPreparedConflict(
                comparedText: prepared.capturedText, incoming: prepared.incoming, hunks: prepared.applicationHunks,
                fidelity: prepared.fidelity, byteHash: prepared.incomingByteHash
            )
            return
        }

        adoptExternalDiskVersion(prepared)
        applyExternalText(
            prepared.incoming,
            hunks: prepared.baselineHunks,
            baseline: prepared.baseline,
            applicationHunks: prepared.applicationHunks
        )
        unreadChanges = changes.isEmpty ? .none : .marked(count: changes.count)
        let hunks = prepared.baselineHunks
        publishPresentationState(PresentationState(
            phase: .changedOnDisk,
            provenance: nil,
            detail: hunks.isEmpty ? nil : "\(hunks.count) changed block\(hunks.count == 1 ? "" : "s")"
        ))
        onExternalEvent?(.applied(hunks: hunks))
    }

    private func finishPreparedConflict(
        generation: UInt64,
        prepared: PreparedExternalWrite,
        comparedText: String, hunks: [ChangeHunk]
    ) {
        guard !isClosed, url == prepared.url, generation == externalPreparationGeneration else { return }
        if !isDirty, pendingConflict == nil {
            var refreshed = prepared
            refreshed.capturedText = comparedText
            refreshed.applicationHunks = hunks
            finishExternalPreparation(generation: generation, prepared: refreshed)
            return
        }
        defer {
            publishExternalReadFailure(nil)
            endBurstIfNeeded()
        }
        guard !reconcileMatchingExternalText(prepared) else { return }
        diskHash = prepared.incomingHash
        diskByteHash = prepared.incomingByteHash
        presentPreparedConflict(
            comparedText: comparedText, incoming: prepared.incoming, hunks: hunks,
            fidelity: prepared.fidelity, byteHash: prepared.incomingByteHash
        )
    }

    private func reconcileMatchingExternalText(_ prepared: PreparedExternalWrite) -> Bool {
        guard storage.string.utf16.elementsEqual(prepared.incoming.utf16) else { return false }
        adoptExternalDiskVersion(prepared)
        let resolvedConflict = pendingConflict != nil
        pendingConflict = nil
        setDirty(false)
        publishPresentationState(.neutral)
        if resolvedConflict { onExternalEvent?(.conflictResolved) }
        return true
    }

    private func adoptExternalDiskVersion(_ prepared: PreparedExternalWrite) {
        diskHash = prepared.incomingHash
        diskByteHash = prepared.incomingByteHash
        fidelity = prepared.fidelity
        lastCommittedText = prepared.incoming
    }

    private func presentPreparedConflict(
        comparedText: String, incoming: String, hunks: [ChangeHunk], fidelity: ByteFidelity, byteHash: String
    ) {
        let conflict = Conflict(
            comparedText: comparedText, incomingText: incoming, hunks: hunks, changedBlockCount: hunks.count,
            incomingFidelity: fidelity, incomingByteHash: byteHash
        )
        pendingConflict = conflict
        publishPresentationState(PresentationState(
            phase: .conflict,
            provenance: presentationState.provenance,
            detail: "Changed on disk"
        ))
        onExternalEvent?(.conflict(conflict))
    }

    /// The text to diff an incoming write against.  Falls back to the buffer
    /// when the baseline text is unavailable (pruned history), which degrades
    /// to the old behaviour rather than to no marks at all.
    private func effectiveBaselineText(fallback: String) -> String {
        if reviewBaselineText.isEmpty && reviewBaselineHash != SnapshotStore.hash("") { return fallback }
        return reviewBaselineText
    }

    /// Each pane projects its own selection and reading position through the buffer edit.
    func applyExternalText(
        _ incoming: String,
        hunks: [ChangeHunk],
        baseline: String? = nil,
        applicationHunks preparedApplicationHunks: [ChangeHunk]? = nil
    ) {
        // Adopting the on-disk version resolves any outstanding conflict.
        pendingConflict = nil
        lastCommittedText = incoming
        let previousText = storage.string

        // External replacement is a new immutable source generation just like
        // a local character edit. Without advancing here, an initial/open parse
        // still in flight can share the same revision and cause the coordinator
        // to reject this newer snapshot as a duplicate.
        invalidateParseWorkForEdit()
        let applicationHunks = preparedApplicationHunks ?? (
            (baseline ?? previousText).utf16.elementsEqual(previousText.utf16)
                ? hunks
                : TextDiff.hunks(old: previousText, new: incoming)
        )
        adoptExternalBuffer(incoming, hunks: applicationHunks)
        setDirty(false)

        installReview(hunks, source: incoming, baseline: baseline ?? previousText)
        nextExternalDirtyOverride = DirtySet(
            ranges: applicationHunks.map {
                TextDiff.anchorRange(for: $0, inNewTextOfLength: (incoming as NSString).length)
            },
            isWholesale: false
        )
        startPriorityAsyncReparse()
    }

    /// Puts the buffer's whole contents behind an external write, with an undo
    /// that says what it is doing.
    ///
    /// ⌘Z reverting an agent's rewrite is the fastest possible answer to "no,
    /// put it back" and must keep working.  What it must *not* do is quietly
    /// leave a dirty buffer while `diskHash` still holds the agent's content —
    /// the next save then failed with a conflict the user could not connect to
    /// anything they had done.  So the undo restores the text *and* surfaces
    /// the disagreement it just created, through the same conflict bar that any
    /// other buffer-versus-disk disagreement uses.
    private func adoptExternalBuffer(_ incoming: String, hunks: [ChangeHunk]? = nil) {
        let previous = storage.string

        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                document.revertExternalBuffer(to: previous)
            }
        }
        undoManager.setActionName("External Change")
        undoManager.endUndoGrouping()

        isApplyingExternalChange = true
        // Bounded: a token whose callback never arrives (a racing local edit
        // changed the post-edit text before delivery) must not retain a
        // whole-document copy forever, and the oldest entries are precisely
        // the ones whose transactions are already over.
        ignoredExternalStorageCallbackTexts.append(incoming)
        if ignoredExternalStorageCallbackTexts.count > Self.maximumIgnoredExternalCallbackTexts {
            ignoredExternalStorageCallbackTexts.removeFirst()
        }
        replaceStorageText(with: incoming, hunks: hunks)
        isApplyingExternalChange = false
    }

    private func replaceStorageText(with incoming: String, hunks: [ChangeHunk]?) {
        // Capture both panes while their fragments still belong to the current text.
        // Grouped redo has its own viewport restoration and supplies no hunks.
        let restore = hunks.flatMap { hunks in
            prepareForExternalReplacement?(ExternalTextPositions(
                before: storage.string as NSString, after: incoming as NSString, hunks: hunks
            ))
        }
        storage.beginEditing()
        if let hunks, !hunks.isEmpty {
            let incomingText = incoming as NSString
            for hunk in hunks.sorted(by: { $0.oldRange.location > $1.oldRange.location }) {
                guard hunk.oldRange.location >= 0,
                      hunk.oldRange.upperBound <= storage.length,
                      hunk.newRange.location >= 0,
                      hunk.newRange.upperBound <= incomingText.length else { continue }
                // Same reference-payload rule as replace(): hunk edits shift
                // the runs below them without moving payload ranges.
                projectFragmentPayloads(
                    across: hunk.oldRange,
                    insertedLength: incomingText.substring(with: hunk.newRange).utf16.count
                )
                storage.replaceCharacters(
                    in: hunk.oldRange,
                    with: incomingText.substring(with: hunk.newRange)
                )
            }
            // Diff hunks are an optimisation, never a source of truth. If a
            // capped/fallback diff cannot express the exact transformation,
            // repair to the byte-faithful incoming text before publishing.
            if !storage.string.utf16.elementsEqual(incoming.utf16) {
                storage.replaceCharacters(
                    in: NSRange(location: 0, length: storage.length),
                    with: incoming
                )
            }
        } else {
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: incoming)
        }
        storage.endEditing()
        restore?()
    }

    /// Undo and redo change the buffer. The version on disk can have moved
    /// since the external change was first applied.
    private func revertExternalBuffer(to previous: String) {
        invalidateParseWorkForEdit()
        adoptExternalBuffer(previous)
        reparseNow()
        changes.reset()
        unreadChanges = .none
        refreshDirtyState()

        if let conflict = pendingConflict, !conflict.createdByUndo {
            return
        }
        // With no file there is nothing on disk to conflict with.
        if let url, !FileManager.default.fileExists(atPath: url.path) {
            if !isDirty { pendingConflict = nil }
            publishFileMissing()
            return
        }
        guard isDirty else {
            if pendingConflict != nil {
                pendingConflict = nil
                publishPresentationState(.neutral)
                onExternalEvent?(.conflictResolved)
            }
            return
        }
        let hunks = TextDiff.hunks(old: previous, new: lastCommittedText)
        let conflict = Conflict(
            comparedText: previous, incomingText: lastCommittedText, hunks: hunks, changedBlockCount: hunks.count,
            incomingFidelity: fidelity, incomingByteHash: diskByteHash, createdByUndo: true
        )
        pendingConflict = conflict
        publishPresentationState(PresentationState(
            phase: .conflict, provenance: presentationState.provenance, detail: "Changed on disk"
        ))
        onExternalEvent?(.conflict(conflict))
    }

    /// Conflict resolution: take the version on disk, dropping local edits.
    @discardableResult
    func resolveConflictTakingTheirs(_ conflict: Conflict) -> Bool {
        guard let url else { return false }
        var accepted = conflict
        do {
            let current = try DocumentIO.readSnapshot(contentsOf: url)
            let byteHash = DocumentIO.contentHash(current.data)
            guard current.text.utf16.elementsEqual(conflict.incomingText.utf16) else {
                cancelPendingExternalWrite()
                publishExternalReadFailure(nil)
                _ = presentBlockingConflict(makeConflict(text: current.text, data: current.data, fidelity: current.fidelity))
                return false
            }
            accepted.incomingFidelity = current.fidelity
            accepted.incomingByteHash = byteHash
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // The user can still choose the captured readable version before
            // the removal event arrives. It becomes the recovery baseline.
            guard presentationState.externalReadFailure == nil else { return false }
        } catch {
            publishExternalReadFailure(error)
            return false
        }
        cancelPendingExternalWrite()
        if let incomingFidelity = accepted.incomingFidelity { fidelity = incomingFidelity }
        diskHash = DocumentIO.contentHash(accepted.incomingText)
        if let incomingByteHash = accepted.incomingByteHash { diskByteHash = incomingByteHash }
        applyExternalText(accepted.incomingText, hunks: accepted.hunks, baseline: accepted.comparedText)
        publishExternalReadFailure(nil)
        publishPresentationState(.neutral)
        return true
    }

    /// Conflict resolution: keep the buffer and write it over the file.
    @discardableResult
    func resolveConflictKeepingMine() -> Result<Void, Error> {
        let result = pendingConflict == nil
            ? saveIfNeeded(intent: .keepMine) : Result { try save(intent: .keepMine) }
        if case .success = result {
            pendingConflict = nil
            changes.clear()
        }
        return result
    }

    // MARK: - Time travel (§8.3)

    func versions() -> [SnapshotStore.VersionRecord] {
        guard let url else { return [] }
        return snapshotStore.versions(for: url)
    }

    /// Whether a historical version can still be shown, so the timeline can
    /// distinguish "pruned" from "damaged" instead of showing an empty pane.
    func content(of version: SnapshotStore.VersionRecord) -> SnapshotStore.Content {
        snapshotStore.content(for: version)
    }

    /// Restores a historical version into the buffer as a normal, undoable edit.
    /// Choosing a version is a review decision, so the baseline moves with it:
    /// the next agent write is measured against what the user just chose.
    @discardableResult
    func restore(version: SnapshotStore.VersionRecord) -> Bool {
        guard case .text(let text) = snapshotStore.content(for: version) else { return false }
        let previous = storage.string
        let hunks = TextDiff.hunks(old: previous, new: text)
        replace(NSRange(location: 0, length: storage.length), with: text, actionName: "Restore Version")
        reparseNow()
        advanceReviewBaseline(to: text)
        changes.apply(hunks: hunks, newText: text, oldText: previous)
        unreadChanges = changes.isEmpty ? .none : .marked(count: changes.count)
        return true
    }
}

// MARK: - NSTextStorageDelegate

extension MarkdownDocument: NSTextStorageDelegate {
    nonisolated func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        // Capture the post-edit source while the delegate callback is still
        // describing this storage mutation. The task may run after another
        // edit, so reading `storage.string` in the task would lose the
        // transaction boundary and consume the wrong suppression token.
        let callbackText = textStorage.string
        MainActor.assumeIsolated {
            recordUndoRedoEdit(editedRange, delta: delta)
        }
        Task { @MainActor [weak self] in
            self?.handleTextStorageEdit(callbackText: callbackText)
        }
    }

    private func recordUndoRedoEdit(_ edited: NSRange, delta: Int) {
        guard undoManager.isApplyingUndoRedo else { return }
        let before = NSRange(location: edited.location, length: edited.length - delta)
        if delta != 0 {
            if !isReplacingSource && !isApplyingExternalChange {
                // AppKit's own typing undo mutates storage directly. The
                // attached runs already moved, but their payload offsets did not.
                projectFragmentPayloads(across: before, insertedLength: edited.length)
            }
            undoRedoShiftStart = min(undoRedoShiftStart ?? edited.location, edited.location)
        }
        if delta != 0 {
            undoRedoEditedRanges = undoRedoEditedRanges.map { previous in
                if previous.upperBound <= before.location { return previous }
                if previous.location >= before.upperBound {
                    return NSRange(location: previous.location + delta, length: previous.length)
                }
                let start = min(previous.location, edited.location)
                let end = max(edited.upperBound, previous.upperBound + delta)
                return NSRange(location: start, length: end - start)
            }
        }
        undoRedoEditedRanges.append(edited)
    }

    private func handleTextStorageEdit(callbackText: String) {
        guard !suppressReparse else { return }
        if let tokenIndex = ignoredExternalStorageCallbackTexts.firstIndex(of: callbackText) {
            ignoredExternalStorageCallbackTexts.remove(at: tokenIndex)
            return
        }
        // An explicit transaction may have already published its synchronous
        // parse before this delegate hop runs. Do not schedule a second parse
        // merely because NSTextStorage delivered the callback later.
        refreshDirtyState()
        guard !lastParse.text.utf16.elementsEqual(storage.string.utf16) else { return }
        // `NSTextStorageDelegate` is delivered on a later main-actor turn. The
        // external transaction already submitted this exact snapshot; consume
        // only its callback above. A subsequent user edit must take the normal
        // path, invalidate the external parse, and own the camera.
        nextExternalDirtyOverride = nil
        invalidateParseWorkForEdit()
        if undoManager.isApplyingUndoRedo || isApplyingBatch {
            // The enclosing command/undo transaction publishes one coherent
            // parse after all storage edits have landed.
            return
        }
        if undoManager.isUndoing || undoManager.isRedoing {
            reparseSynchronously(notifying: true, wholesale: false)
            return
        }
        scheduleReparse()
    }
}

// MARK: - Selective review

extension MarkdownDocument {
    struct Passage {
        let generation: UUID
        let index: Int
        let hunk: ChangeHunk
        let before: String
        let after: String
    }

    private func invalidateReview() {
        reviewGeneration = nil
        reviewSource = nil
        reviewHunks = []
    }

    private func installReview(_ hunks: [ChangeHunk], source: String, baseline: String) {
        invalidateReview()
        if !hunks.isEmpty, baseline.utf16.elementsEqual(reviewBaselineText.utf16),
           !baseline.isEmpty || reviewBaselineHash == SnapshotStore.hash("") {
            reviewGeneration = UUID()
            reviewSource = source
            reviewHunks = hunks
        }
        unreadChanges = hunks.isEmpty ? .none : .marked(count: hunks.count)
        changes.apply(hunks: hunks, newText: source, oldText: baseline)
    }

    private func rebuildReview() {
        let source = text
        let hunks = TextDiff.hunks(old: reviewBaselineText, new: source)
        installReview(hunks, source: source, baseline: reviewBaselineText)
    }

    /// A deletion's painted anchor can point at the final character. Only
    /// the diff's zero-length source range is a valid insertion point.
    var reviewableHunks: [ChangeHunk] {
        guard pendingConflict == nil, !isClosed, let reviewSource,
              reviewSource.utf16.elementsEqual(text.utf16) else { return [] }
        return reviewHunks
    }

    func passage(at index: Int) -> Passage? {
        guard let reviewGeneration, reviewableHunks.indices.contains(index) else { return nil }
        let hunk = reviewHunks[index]
        let baseline = reviewBaselineText as NSString
        guard hunk.oldRange.upperBound <= baseline.length, hunk.newRange.upperBound <= storage.length else { return nil }
        return Passage(
            generation: reviewGeneration, index: index, hunk: hunk,
            before: baseline.substring(with: hunk.oldRange),
            after: (text as NSString).substring(with: hunk.newRange)
        )
    }

    enum PassageDecision { case keep, restore }

    @discardableResult
    func decide(_ decision: PassageDecision, for preview: Passage) -> Bool {
        guard preview.generation == reviewGeneration, !isAbsorbingBurst,
              let current = passage(at: preview.index),
              case .unchanged = inspectDiskState() else { return false }
        switch decision {
        case .keep:
            let name = L10n.tr("Keep Change")
            undoManager.beginUndoGrouping()
            replaceReviewBaseline(current.hunk.oldRange, with: current.after)
            undoManager.setActionName(name)
            undoManager.endUndoGrouping()
        case .restore:
            let name = L10n.tr("Restore Change")
            undoManager.beginUndoGrouping()
            registerReviewRefresh(baselineHash: reviewBaselineHash)
            apply([TextEdit(
                range: current.hunk.newRange, replacement: current.before,
                summary: name, expectedOriginal: current.after
            )], actionName: name)
            undoManager.setActionName(name)
            undoManager.endUndoGrouping()
        }
        rebuildReview()
        return true
    }

    private func replaceReviewBaseline(_ range: NSRange, with replacement: String) {
        let old = reviewBaselineText as NSString
        let removed = old.substring(with: range)
        let updated = old.replacingCharacters(in: range, with: replacement)
        let hash = SnapshotStore.hash(updated)
        let inverse = NSRange(location: range.location, length: replacement.utf16.count)
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                guard document.reviewBaselineHash == hash else { return }
                document.replaceReviewBaseline(inverse, with: removed)
                document.refreshReviewAfterUndo = true
            }
        }
        adoptBaseline(text: updated, hash: hash)
        if let url { snapshotStore.recordReviewBaseline(updated, hash: hash, for: url) }
    }

    /// Run after the complete group, since redo reverses registration order.
    private func registerReviewRefresh(baselineHash: String) {
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                guard document.reviewBaselineHash == baselineHash else { return }
                document.refreshReviewAfterUndo = true
                document.registerReviewRefresh(baselineHash: baselineHash)
            }
        }
    }
}
