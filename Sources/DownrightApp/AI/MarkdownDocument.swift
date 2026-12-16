import AppKit
import Foundation
import MarkdownCore
import MarkdownRender

enum SaveIntent {
    case normal
    case keepMine
    case recreateFile(url: URL, expected: Data?)
}

enum SaveError: Error, LocalizedError {
    case blockedByExternalConflict
    case fileMissing(URL)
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

@MainActor
final class MarkdownDocument: NSObject {
    enum DiskState {
        case unchanged(text: String, data: Data, fidelity: ByteFidelity)
        case changed(text: String, data: Data, fidelity: ByteFidelity)
        case missing
        case unreadable(Error, inspectedData: Data?)
    }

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
        case applied(hunks: [ChangeHunk])
        case conflict(Conflict)
        case conflictResolved
        case fileRemoved
        case fileRestored
    }

    enum UnreadChanges: Equatable {
        case none
        case marked(count: Int)
        case previousVersionUnavailable(reason: Unavailable)

        enum Unavailable: Equatable {
            case pruned
            case corrupt
        }
    }

    let storage = NSTextStorage()
    private(set) var url: URL?
    private(set) var fidelity: ByteFidelity = .default
    private(set) var lastParse: ParsedDocument = .empty
    @available(*, unavailable, message: "Use currentParse() for anything you edit, copy, export or jump to. Use lastParse only to draw or to validate a menu: it lags typing.")
    var parsed: ParsedDocument { fatalError() }
    private(set) var isDirty = false
    private(set) var diskHash: String = ""
    private var diskByteHash: String = ""
    private var lastCommittedLength = 0
    private var lastCommittedText: String = "" {
        didSet { lastCommittedLength = lastCommittedText.utf16.count }
    }
    private(set) var pendingConflict: Conflict?
    private(set) var presentationState: PresentationState = .neutral

    private(set) var reviewBaselineText: String = ""
    private(set) var reviewBaselineHash: String = ""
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
    private var unparsedEdit: EditExtent?
    private var isReplacingSource = false

    var onReviewFailure: ((Error) -> Void)?
    var onReparse: ((ParsedDocument, DirtySet) -> Void)?
    var onWillApplyEdits: (([TextEdit]) -> Void)?
    var onParseActivity: ((Bool) -> Void)?
    var onExternalEvent: ((ExternalEvent) -> Void)?
    var beforeSaveCommitForTesting: (() -> Void)?
    var onExternalSnapshotReadForTesting: (@MainActor @Sendable () -> Void)?
    var onDirtyChanged: ((Bool) -> Void)?
    var onSourceEdit: (() -> Void)?
    var onPresentationStateChanged: ((PresentationState) -> Void)?
    var onWillApplyUndoRedo: (() -> Void)? {
        didSet { undoManager.onWillApplyUndoRedo = onWillApplyUndoRedo }
    }
    var onSaveFailure: ((Error) -> Void)?
    var currentTopOffsetProvider: (() -> Int)?
    var prepareForExternalReplacement: ((ExternalTextPositions) -> () -> Void)?
    var onExternalWriteActivity: ((Bool) -> Void)?
    var onFileRenamed: ((URL) -> Void)?

    private var watcher: FileWatcher?
    private var pendingExternalWrite: DispatchWorkItem?
    private var externalPreparationGeneration: UInt64 = 0
    private var isAbsorbingBurst = false
    private var reparseScheduled = false
    private var isApplyingExternalChange = false
    private var isApplyingBatch = false
    private var suppressReparse = false
    private let parseCoordinator: MarkdownParseCoordinator
    private let snapshotStore: SnapshotStore
    private let documentStateStore: DocumentStateStore
    private var parseTask: Task<Void, Never>?
    private var parseControlTask: Task<Void, Never>?
    private(set) var revision = MarkdownParseRevision.zero
    private(set) var lastCompletedParseRevision: MarkdownParseRevision?
    private var isClosed = false
    private var preferencesObservation: NSObjectProtocol?
    private var savedStateWorkItem: DispatchWorkItem?
    private var pendingExternalInvalidation: DirtySet?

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
        undoManager.levelsOfUndo = 200
        undoManager.onDidApplyUndoRedo = { [weak self] in
            self?.finishUndoRedo()
        }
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

    func open(
        _ fileURL: URL, linkData: Data? = nil, load: DocumentLoad? = nil,
        willAdopt: () -> Void = {}
    ) throws {
        // Canonicalise once, up front.  A `.atomic` write renames a new file
        // over the destination, which would *replace a symlink with a regular
        // file* while the link's target kept its stale content.  Resolving here
        // makes the identity, the watcher, and the write path agree, so saving
        // a file opened through a symlink edits the target it points at rather
        // than clobbering the link itself (§8.1).
        let canonical = linkData == nil ? fileURL.resolvingSymlinksInPath() : fileURL
        let loaded = linkData == nil ? try load?.wait() : nil
        let newWatcher = makeWatcher(for: canonical)
        let data = try linkData ?? Data(contentsOf: canonical)
        let currentLoad = loaded.flatMap { $0.snapshot.data == data ? $0 : nil }
        let text: String
        let fidelity: ByteFidelity
        if let currentLoad {
            (text, fidelity) = (currentLoad.snapshot.text, currentLoad.snapshot.fidelity)
        } else {
            (text, fidelity) = try DocumentIO.decodeSnapshot(data, sourceURL: canonical)
        }

        // A broken link must not close the live document. Only retire this
        // model and its views after the last throwing read or decode.
        if url != nil, !isClosed { close() }
        willAdopt()
        isClosed = false
        enqueueParseControl { await $0.resume() }
        cancelParseWork()
        cancelPendingExternalWrite()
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
        diskByteHash = DocumentIO.contentHash(data)
        lastCommittedText = text
        pendingConflict = nil
        isDirty = false
        lastCompletedParseRevision = nil
        updatePresentationState(.neutral)

        let document = currentLoad?.parsed ?? MarkdownParser.parse(text)
        lastParse = document
        lastCompletedParseRevision = revision
        unparsedEdit = nil

        snapshotStore.record(text, for: canonical, kind: .baseline)
        documentStateStore.noteOpened(canonical, document: document)

        restoreReviewState(currentText: text)

        watcher?.stop()
        watcher = newWatcher
    }

    private func restoreReviewState(currentText: String) {
        let storedBaseline = state.reviewBaselineHash.isEmpty
            ? state.lastSeenHash
            : state.reviewBaselineHash

        guard !storedBaseline.isEmpty, storedBaseline != diskHash else {
            adoptBaseline(text: currentText, hash: diskHash)
            changes.reset()
            unreadChanges = .none
            return
        }

        let stored = snapshotStore.content(forHash: storedBaseline)
        guard case .text(let previous) = stored else {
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
        changes.merge(persisted: state.marks, allowLegacy: state.lastSeenHash == diskHash)
        unreadChanges = .marked(count: changes.count)
    }

    private func adoptBaseline(text: String, hash: String) {
        invalidateReview()
        reviewBaselineText = text
        reviewBaselineHash = hash
    }

    func advanceReviewBaseline(to text: String) {
        adoptBaseline(text: text, hash: SnapshotStore.hash(text))
        unreadChanges = .none
        state.reviewBaselineHash = reviewBaselineHash
        state.marks = []
    }

    func markChangesReviewed() {
        changes.clear()
        if !isDirty, pendingConflict == nil { publishPresentationState(.neutral) }
    }

    func adopt(text: String, displayURL: URL?) {
        pendingExternalInvalidation = nil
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
        guard !isClosed else { return }
        guard let url else {
            let error = CocoaError(.fileNoSuchFile)
            publishSaveFailure(error)
            throw error
        }
        let text = storage.string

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
        cancelPendingExternalWrite()
        snapshotStore.record(text, for: url, kind: .local)
        setDirty(false)
        persistState()
        publishSavedState()
    }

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
        if incomingHash == diskHash {
            diskByteHash = incomingByteHash
            fidelity = snapshot.fidelity
            return .unchanged(text: incoming, data: data, fidelity: snapshot.fidelity)
        }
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

    private func finalNewlineDifferenceOnly(_ a: String, _ b: String) -> Bool {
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

    func recreateMissingFile(authorizedBy error: Error) -> Result<Void, Error> {
        guard let intent = (error as? SaveError)?.recreationIntent else { return .failure(error) }
        return Result { try save(intent: intent) }
    }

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
        pendingExternalInvalidation = nil
        savedStateWorkItem?.cancel()
        cancelParseWork()
        cancelPendingExternalWrite()
        persistState()
        invalidateReview()
        changes.reset()
        undoManager.removeAllActions()
        enqueueParseControl { await $0.suspend() }
        watcher?.stop()
        watcher = nil
    }

    private func persistState() {
        guard let url else { return }
        var state = self.state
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

    func restoredOffset() -> Int {
        ScrollAnchoring.offset(for: state.anchor, in: lastParse)
    }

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

    func apply(_ edits: [TextEdit], actionName: String, tidyRules: Set<TidyRule>? = nil) {
        guard !edits.isEmpty else { return }
        // This acceptance pass is the validating path every deferred edit
        // (Tidy plans, health fixes) travels, so a stale edit is refused here
        // instead of landing in whatever now occupies its range.
        let accepted = edits.accepted(in: storage.string)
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
            reparseSynchronously(notifying: false, wholesale: false)
            // it honours the same refusal rule.
            for edit in TidyDocument.plan(lastParse, rules: tidyRules).accepted(in: storage.string) {
                replace(edit.range, with: edit.replacement, actionName: nil)
            }
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
        reparseNow()
    }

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
        invalidateReview()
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

    private func scheduleReparse() {
        guard !reparseScheduled, !suppressReparse else { return }
        reparseScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.flushScheduledReparse() }
        }
    }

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
        if undoRedoEditedRanges.isEmpty, lastParse.text.utf16.elementsEqual(storage.string.utf16) {
            onReparse?(lastParse, DirtySet(ranges: [], isWholesale: false))
        } else {
            reparseNow()
        }
    }

    func currentParse() -> ParsedDocument {
        ensureParsedCurrent()
        return lastParse
    }

    func ensureParsedCurrent() {
        guard !lastParse.text.utf16.elementsEqual(storage.string.utf16) else { return }
        reparseNow()
    }

    private func reparseSynchronously(notifying: Bool, wholesale: Bool) {
        autoreleasepool {
            cancelParseWork()
            let fresh = MarkdownParser.parse(storage.string)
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
            unparsedEdit = nil
            if let dirty { onReparse?(fresh, consumingExternalInvalidation(dirty)) }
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
              result.text.utf16.elementsEqual(storage.string.utf16),
              result.document.text.utf16.elementsEqual(result.text.utf16) else { return }
        lastParse = result.document
        lastCompletedParseRevision = result.revision
        unparsedEdit = nil
        onReparse?(result.document, consumingExternalInvalidation(result.dirty))
    }

    /// A one-line edit to a fence can change the entire document. Hunks
    /// supplement, rather than replace, the parser's semantic ranges.
    private func consumingExternalInvalidation(_ parsed: DirtySet) -> DirtySet {
        guard let external = pendingExternalInvalidation else { return parsed }
        pendingExternalInvalidation = nil
        guard !external.isWholesale, !parsed.isWholesale else { return .wholesale }
        var merged = parsed
        merged.ranges = MarkdownRender.RangeSet.normalized(parsed.ranges + external.ranges)
        if let shifted = external.shiftedLayoutStart {
            merged.shiftedLayoutStart = min(shifted, parsed.shiftedLayoutStart ?? shifted)
        }
        return merged
    }

    private func cancelParseWork() {
        reparseScheduled = false
        revision = revision.advanced()
        enqueueParseControl { await $0.discardPending() }
    }

    private func invalidateParseWorkForEdit() {
        revision = revision.advanced()
    }

#if DEBUG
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

    private func makeWatcher(for fileURL: URL) -> FileWatcher? {
        guard Preferences.shared.values.watchFiles else { return nil }
        return FileWatcher(url: fileURL) { [weak self] event in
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
        // Most settings have nothing to do with watching. A new watcher reads
        // the whole file again, and starts from what it finds, so it would
        // also miss a write the old one had not reported yet.
        if watcher == nil { watcher = makeWatcher(for: url) }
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

    private func adoptRenamedFile(_ newURL: URL) {
        guard url != nil else { return }
        let canonical = newURL.resolvingSymlinksInPath()
        guard canonical != url else { return }
        url = canonical
        state.path = canonical.path
        documentStateStore.save(state, for: canonical)
        snapshotStore.record(storage.string, for: canonical, kind: .baseline)
        onFileRenamed?(canonical)
    }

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

        guard storage.string.utf16.elementsEqual(prepared.capturedText.utf16) else {
            let current = storage.string
            Task.detached(priority: .userInitiated) { [weak self] in
                let hunks = TextDiff.hunks(old: current, new: prepared.incoming)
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

    private func effectiveBaselineText(fallback: String) -> String {
        if reviewBaselineText.isEmpty && reviewBaselineHash != SnapshotStore.hash("") { return fallback }
        return reviewBaselineText
    }

    func applyExternalText(
        _ incoming: String,
        hunks: [ChangeHunk],
        baseline: String? = nil,
        applicationHunks preparedApplicationHunks: [ChangeHunk]? = nil
    ) {
        pendingConflict = nil
        lastCommittedText = incoming
        let previousText = storage.string

        invalidateParseWorkForEdit()
        let applicationHunks = preparedApplicationHunks ?? (
            (baseline ?? previousText).utf16.elementsEqual(previousText.utf16)
                ? hunks
                : TextDiff.hunks(old: previousText, new: incoming)
        )
        adoptExternalBuffer(incoming, hunks: applicationHunks)
        setDirty(false)

        installReview(hunks, source: incoming, baseline: baseline ?? previousText)
        // A second replacement before the first parse commits changes
        // coordinate spaces. Do not apply the first edit's ranges to it.
        if pendingExternalInvalidation != nil {
            pendingExternalInvalidation = .wholesale
        } else {
            let length = storage.length
            var dirty = DirtySet(
                ranges: applicationHunks.map { TextDiff.anchorRange(for: $0, inNewTextOfLength: length) },
                isWholesale: false
            )
            dirty.shiftedLayoutStart = applicationHunks.compactMap { hunk in
                hunk.oldRange.length != hunk.newRange.length ? hunk.newRange.location : nil
            }.min()
            pendingExternalInvalidation = dirty
        }
        startPriorityAsyncReparse()
    }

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
        replaceStorageText(with: incoming, hunks: hunks)
        isApplyingExternalChange = false
    }

    private func replaceStorageText(with incoming: String, hunks: [ChangeHunk]?) {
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
                projectFragmentPayloads(
                    across: hunk.oldRange,
                    insertedLength: incomingText.substring(with: hunk.newRange).utf16.count
                )
                storage.replaceCharacters(
                    in: hunk.oldRange,
                    with: incomingText.substring(with: hunk.newRange)
                )
            }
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
            // The file disappeared between showing the conflict and the
            // decision. A cached version is not a copy on disk.
            handleWatchEvent(.removed)
            return false
        } catch {
            publishExternalReadFailure(error)
            return false
        }
        cancelPendingExternalWrite()
        if let incomingFidelity = accepted.incomingFidelity { fidelity = incomingFidelity }
        diskHash = DocumentIO.contentHash(accepted.incomingText)
        if let incomingByteHash = accepted.incomingByteHash { diskByteHash = incomingByteHash }
        let baseline = effectiveBaselineText(fallback: accepted.comparedText)
        let reviewHunks = baseline.utf16.elementsEqual(accepted.comparedText.utf16)
            ? accepted.hunks : TextDiff.hunks(old: baseline, new: accepted.incomingText)
        applyExternalText(accepted.incomingText, hunks: reviewHunks, baseline: baseline)
        publishExternalReadFailure(nil)
        publishPresentationState(.neutral)
        return true
    }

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

    func versions() -> [SnapshotStore.VersionRecord] {
        guard let url else { return [] }
        return snapshotStore.versions(for: url)
    }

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

extension MarkdownDocument: NSTextStorageDelegate {
    nonisolated func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            recordUndoRedoEdit(editedRange, delta: delta)
            // Classify the callback while the mutation still owns its flags.
            // A later comparison can suppress a different user edit and
            // needlessly retain whole copies of the document.
            guard !isClosed, !suppressReparse, !isApplyingExternalChange else { return }
            if pendingExternalInvalidation != nil { pendingExternalInvalidation = .wholesale }
            let extent = EditExtent(edited: editedRange, delta: delta, length: textStorage.length)
            unparsedEdit = unparsedEdit?.followed(by: extent) ?? extent
            Task { @MainActor [weak self] in self?.handleTextStorageEdit() }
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

    private func handleTextStorageEdit() {
        guard !isClosed, !suppressReparse else { return }
        refreshDirtyState()
        guard !lastParse.text.utf16.elementsEqual(storage.string.utf16) else {
            republishLastParseAfterEdit()
            return
        }
        invalidateParseWorkForEdit()
        if undoManager.isApplyingUndoRedo || isApplyingBatch {
            return
        }
        if undoManager.isUndoing || undoManager.isRedoing {
            reparseSynchronously(notifying: true, wholesale: false)
            return
        }
        scheduleReparse()
    }

    /// Text typed and removed before its parse landed returns to the last
    /// parse, but the editors already dropped what they drew there.
    private func republishLastParseAfterEdit() {
        guard let edit = unparsedEdit, !undoManager.isApplyingUndoRedo, !isApplyingBatch else { return }
        cancelParseWork()
        lastCompletedParseRevision = revision
        unparsedEdit = nil
        let touched = (storage.string as NSString).paragraphRange(for: edit.inserted(in: storage.length))
        onReparse?(lastParse, consumingExternalInvalidation(DirtySet(ranges: [touched], isWholesale: false)))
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

    func validatedPassage(_ preview: Passage) -> Passage? {
        guard preview.generation == reviewGeneration, !isAbsorbingBurst,
              let current = passage(at: preview.index),
              case .unchanged = inspectDiskState() else { return nil }
        return current
    }

    @discardableResult
    func decide(_ decision: PassageDecision, for preview: Passage) -> Bool {
        guard let current = validatedPassage(preview) else { return false }
        switch decision {
        case .keep:
            let name = L10n.tr("Keep Change")
            undoManager.beginUndoGrouping()
            guard replaceReviewBaseline(current.hunk.oldRange, with: current.after) else {
                undoManager.endUndoGrouping()
                return false
            }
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

    private func replaceReviewBaseline(_ range: NSRange, with replacement: String) -> Bool {
        let old = reviewBaselineText as NSString
        let removed = old.substring(with: range)
        let updated = old.replacingCharacters(in: range, with: replacement)
        let hash = SnapshotStore.hash(updated)
        do {
            if let url { try snapshotStore.recordReviewBaseline(updated, hash: hash, for: url) }
        } catch {
            onReviewFailure?(error)
            return false
        }
        let inverse = NSRange(location: range.location, length: replacement.utf16.count)
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                guard document.reviewBaselineHash == hash else { return }
                guard document.replaceReviewBaseline(inverse, with: removed) else { return }
                document.refreshReviewAfterUndo = true
            }
        }
        adoptBaseline(text: updated, hash: hash)
        return true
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
