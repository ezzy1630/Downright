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
        case unchanged(data: Data, fidelity: ByteFidelity)
        case changed(text: String, hunks: [ChangeHunk], data: Data, fidelity: ByteFidelity)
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

        static let neutral = PresentationState(phase: .neutral, provenance: nil, detail: nil)
    }
    struct Conflict {
        var incomingText: String
        var hunks: [ChangeHunk]
        var changedBlockCount: Int
        var incomingFidelity: ByteFidelity? = nil
        var incomingByteHash: String? = nil
    }

    enum ExternalEvent {
        case applied(hunks: [ChangeHunk])
        case conflict(Conflict)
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
    private(set) var parsed: ParsedDocument = .empty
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
    var state: DocumentState
    let undoManager = MarkdownUndoManager()
    private var undoRedoEditedRanges: [NSRange] = []
    private var undoRedoShiftStart: Int?
    private var isReplacingSource = false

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
    var restoreOffsetHandler: ((Int) -> Void)?
    var currentSelectionProvider: (() -> NSRange)?
    var restoreSelectionHandler: ((NSRange) -> Void)?
    var onExternalWriteActivity: ((Bool) -> Void)?
    var onFileRenamed: ((URL) -> Void)?

    private var watcher: FileWatcher?
    private var pendingExternalWrite: DispatchWorkItem?
    private var externalPreparationGeneration: UInt64 = 0
    private var isAbsorbingBurst = false
    private var reparseScheduled = false
    private var isApplyingExternalChange = false
    private var ignoredExternalStorageCallbackTexts: [String] = []
    private static let maximumIgnoredExternalCallbackTexts = 8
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
    private struct PendingExternalRestore {
        var previousText: String
        var selection: NSRange
        var anchor: ScrollAnchor
    }
    private var pendingExternalRestore: PendingExternalRestore?
    private var nextExternalDirtyOverride: DirtySet?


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


    func open(_ fileURL: URL) throws {
        let canonical = fileURL.resolvingSymlinksInPath()
        let snapshot = try DocumentIO.readSnapshot(contentsOf: canonical)
        let (text, fidelity) = (snapshot.text, snapshot.fidelity)

        isClosed = false
        enqueueParseControl { await $0.resume() }
        cancelParseWork()
        cancelPendingExternalWrite()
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
        isDirty = false
        lastCompletedParseRevision = nil
        publishPresentationState(.neutral)

        let document = MarkdownParser.parse(text)
        parsed = document
        lastCompletedParseRevision = revision

        snapshotStore.record(text, for: canonical, kind: .baseline)
        documentStateStore.noteOpened(canonical, document: document)

        restoreReviewState(currentText: text)

        startWatching(canonical)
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
        changes.apply(hunks: hunks, newText: currentText, oldText: previous)
        changes.merge(persisted: state.marks)
        unreadChanges = .marked(count: changes.count)
    }

    private func adoptBaseline(text: String, hash: String) {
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
        publishPresentationState(.neutral)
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
                throw presentBlockingConflict(conflict, incoming: conflict.incomingText, incomingHash: nil)
            }
            switch inspectDiskState() {
            case .unchanged(let data, let freshFidelity):
                expectedDiskData = data
                fidelity = freshFidelity
            case .changed(let incoming, let hunks, let data, let freshFidelity):
                let incomingHash = SnapshotStore.hash(incoming)
                let approvedHash = pendingConflict.map { SnapshotStore.hash($0.incomingText) }
                guard case .keepMine = intent, incomingHash == approvedHash else {
                    let conflict = Conflict(
                        incomingText: incoming,
                        hunks: hunks,
                        changedBlockCount: hunks.count,
                        incomingFidelity: freshFidelity,
                        incomingByteHash: DocumentIO.contentHash(data)
                    )
                    throw presentBlockingConflict(
                        conflict, incoming: incoming, incomingHash: incomingHash
                    )
                }
                expectedDiskData = data
                fidelity = freshFidelity
            case .missing:
                let error = SaveError.fileMissing(url)
                publishSaveFailure(error)
                throw error
            case .unreadable(let underlying, let inspectedData):
                let error = SaveError.fileUnreadable(url, underlying: underlying, inspectedData: inspectedData)
                publishSaveFailure(error)
                throw error
            }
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
            case .changed(let incoming, let hunks, let data, let freshFidelity):
                let conflict = Conflict(
                    incomingText: incoming, hunks: hunks, changedBlockCount: hunks.count,
                    incomingFidelity: freshFidelity, incomingByteHash: DocumentIO.contentHash(data)
                )
                throw presentBlockingConflict(
                    conflict, incoming: incoming, incomingHash: SnapshotStore.hash(incoming)
                )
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
            return .unchanged(data: data, fidelity: snapshot.fidelity)
        }
        if incomingHash == diskHash {
            diskByteHash = incomingByteHash
            fidelity = snapshot.fidelity
            return .unchanged(data: data, fidelity: snapshot.fidelity)
        }
        guard incomingHash != SnapshotStore.hash(storage.string) else {
            diskHash = incomingHash
            diskByteHash = incomingByteHash
            fidelity = snapshot.fidelity
            return .unchanged(data: data, fidelity: snapshot.fidelity)
        }
        return .changed(
            text: incoming,
            hunks: TextDiff.hunks(old: storage.string, new: incoming),
            data: data,
            fidelity: snapshot.fidelity
        )
    }

    private func finalNewlineDifferenceOnly(_ a: String, _ b: String) -> Bool {
        Self.finalNewlineDifferenceOnlyValue(a, b)
    }

    nonisolated private static func finalNewlineDifferenceOnlyValue(
        _ a: String,
        _ b: String
    ) -> Bool {
        func strippedNewline(_ s: String) -> String {
            if s.hasSuffix("\r\n") { return String(s.dropLast()) }
            if s.hasSuffix("\n") || s.hasSuffix("\r") { return String(s.dropLast()) }
            return s
        }
        return strippedNewline(a) == strippedNewline(b)
    }

    private func presentBlockingConflict(
        _ conflict: Conflict, incoming: String, incomingHash: String?
    ) -> SaveError {
        pendingConflict = conflict
        if let incomingHash { diskHash = incomingHash }
        if let url { snapshotStore.record(incoming, for: url, kind: .external) }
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
        if let url, let snapshot = try? DocumentIO.readSnapshot(contentsOf: url) {
            replacement = snapshot.text
            fidelity = snapshot.fidelity
            diskHash = DocumentIO.contentHash(snapshot.text)
            diskByteHash = DocumentIO.contentHash(snapshot.data)
            lastCommittedText = snapshot.text
        } else {
            replacement = lastCommittedText
        }
        suppressReparse = true
        storage.beginEditing()
        storage.replaceCharacters(
            in: NSRange(location: 0, length: storage.length), with: replacement
        )
        storage.endEditing()
        suppressReparse = false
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
        pendingExternalRestore = nil
        cancelParseWork()
        cancelPendingExternalWrite()
        persistState()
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
            state.anchor = ScrollAnchoring.anchor(for: top, in: parsed)
        }
        state.lastOpened = Date()
        self.state = state
        documentStateStore.save(state, for: url)
    }

    func restoredOffset() -> Int {
        ScrollAnchoring.offset(for: state.anchor, in: parsed)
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
        let ordered = edits.sorted { $0.range.location > $1.range.location }
        var accepted: [TextEdit] = []
        var lastStart = Int.max
        for edit in ordered {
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
            reparseSynchronously(notifying: false, wholesale: false)
            var tidyLastStart = Int.max
            for edit in TidyDocument.plan(parsed, rules: tidyRules)
                .sorted(by: { $0.range.location > $1.range.location }) {
                guard edit.range.upperBound <= tidyLastStart,
                      edit.range.upperBound <= storage.length
                else { continue }
                tidyLastStart = edit.range.location
                replace(edit.range, with: edit.replacement, actionName: nil)
            }
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
        reparseNow()
    }

    func toggleTask(atMarkOffset offset: Int) {
        ensureParsedCurrent()
        guard let edit = Restructure.toggleTask(parsed, atMarkOffset: offset) else { return }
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
        publishPresentationState(PresentationState(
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
        guard !undoRedoEditedRanges.isEmpty || !parsed.text.utf16.elementsEqual(storage.string.utf16) else { return }
        reparseNow()
    }

    func ensureParsedCurrent() {
        guard !parsed.text.utf16.elementsEqual(storage.string.utf16) else { return }
        reparseNow()
    }

    private func reparseSynchronously(notifying: Bool, wholesale: Bool) {
        autoreleasepool {
            cancelParseWork()
            let fresh = MarkdownParser.parse(storage.string)
            var dirty: DirtySet? = notifying
                ? (wholesale ? .wholesale : ASTDiff.dirtySet(old: parsed, new: fresh))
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
            parsed = fresh
            lastCompletedParseRevision = revision
            if let dirty { onReparse?(fresh, dirty) }
        }
    }

    private func startAsyncReparse() {
        guard !suppressReparse, !isClosed else { return }
        let text = storage.string
        let previous = parsed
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
            previous: parsed,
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
        parsed = result.document
        lastCompletedParseRevision = result.revision
        let dirty = nextExternalDirtyOverride ?? result.dirty
        nextExternalDirtyOverride = nil
        onReparse?(result.document, dirty)
        if let restore = pendingExternalRestore {
            pendingExternalRestore = nil
            let restored = ScrollAnchoring.offset(for: restore.anchor, in: result.document)
            restoreOffsetHandler?(restored)
            restoreSelection(restore.previousText, restore.selection, near: restored)
        }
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
        guard !isClosed else { return }
        switch event {
        case .removed:
            publishPresentationState(PresentationState(
                phase: .changedOnDisk,
                provenance: presentationState.provenance,
                detail: "File missing"
            ))
            onExternalEvent?(.fileRemoved)
        case .restored:
            onExternalEvent?(.fileRestored)
            handleExternalWrite()
        case .changed:
            handleExternalWrite()
        case .renamed(let newURL):
            adoptRenamedFile(newURL)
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
        let generation: UInt64
        let url: URL
        let capturedText: String
        let baseline: String
        let incoming: String
        let fidelity: ByteFidelity
        let incomingHash: String
        let incomingByteHash: String
        let baselineHunks: [ChangeHunk]
        let applicationHunks: [ChangeHunk]
    }

    private func absorbExternalWrite() -> Task<Void, Never>? {
        pendingExternalWrite = nil
        guard let url else {
            endBurstIfNeeded()
            return nil
        }
        let generation = externalPreparationGeneration
        let capturedText = storage.string
        let baseline = effectiveBaselineText(fallback: capturedText)
        let snapshotStore = snapshotStore
        let onSnapshotRead = onExternalSnapshotReadForTesting

        return Task.detached(priority: .userInitiated) { [weak self] in
            guard let snapshot = try? DocumentIO.readSnapshot(contentsOf: url) else {
                await self?.finishExternalPreparation(generation: generation, prepared: nil)
                return
            }
            await onSnapshotRead?()
            let incoming = snapshot.text
            let freshFidelity = snapshot.fidelity
            let incomingHash = SnapshotStore.hash(incoming)
            let incomingByteHash = DocumentIO.contentHash(snapshot.data)
            let currentHash = SnapshotStore.hash(capturedText)
            if incomingHash != currentHash {
                snapshotStore.record(incoming, for: url, kind: .external)
            }
            let baselineHunks = incomingHash == currentHash
                ? [] : TextDiff.hunks(old: baseline, new: incoming)
            let applicationHunks = incomingHash == currentHash
                ? [] : TextDiff.hunks(old: capturedText, new: incoming)
            let prepared = PreparedExternalWrite(
                generation: generation,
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

    private func finishExternalPreparation(
        generation: UInt64,
        prepared: PreparedExternalWrite?
    ) {
        guard !isClosed else { return }
        guard generation == externalPreparationGeneration else { return }
        defer { endBurstIfNeeded() }
        guard let prepared, url == prepared.url else { return }

        guard storage.string == prepared.capturedText else {
            let current = storage.string
            externalPreparationGeneration &+= 1
            let nextGeneration = externalPreparationGeneration
            isAbsorbingBurst = true
            Task.detached(priority: .userInitiated) { [weak self] in
                let hunks = TextDiff.hunks(old: current, new: prepared.incoming)
                await self?.finishPreparedConflict(
                    generation: nextGeneration,
                    incoming: prepared.incoming,
                    incomingHash: prepared.incomingHash,
                    incomingFidelity: prepared.fidelity,
                    incomingByteHash: prepared.incomingByteHash,
                    hunks: hunks
                )
            }
            return
        }

        guard prepared.incomingHash != SnapshotStore.hash(prepared.capturedText) else {
            diskHash = prepared.incomingHash
            diskByteHash = prepared.incomingByteHash
            fidelity = prepared.fidelity
            if !isDirty, pendingConflict == nil { publishPresentationState(.neutral) }
            return
        }
        if isDirty, finalNewlineDifferenceOnly(prepared.capturedText, prepared.incoming) {
            diskHash = prepared.incomingHash
            diskByteHash = prepared.incomingByteHash
            fidelity = prepared.fidelity
            return
        }

        diskHash = prepared.incomingHash
        diskByteHash = prepared.incomingByteHash
        if isDirty {
            presentPreparedConflict(
                incoming: prepared.incoming, hunks: prepared.applicationHunks,
                fidelity: prepared.fidelity, byteHash: prepared.incomingByteHash
            )
            return
        }

        pendingConflict = nil
        fidelity = prepared.fidelity
        lastCommittedText = prepared.incoming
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
        incoming: String,
        incomingHash: String,
        incomingFidelity: ByteFidelity,
        incomingByteHash: String,
        hunks: [ChangeHunk]
    ) {
        guard !isClosed, generation == externalPreparationGeneration else { return }
        defer { endBurstIfNeeded() }
        diskHash = incomingHash
        presentPreparedConflict(
            incoming: incoming, hunks: hunks,
            fidelity: incomingFidelity, byteHash: incomingByteHash
        )
    }

    private func presentPreparedConflict(
        incoming: String, hunks: [ChangeHunk], fidelity: ByteFidelity, byteHash: String
    ) {
        let conflict = Conflict(
            incomingText: incoming, hunks: hunks, changedBlockCount: hunks.count,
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
        reviewBaselineText.isEmpty ? fallback : reviewBaselineText
    }

    func applyExternalText(
        _ incoming: String,
        hunks: [ChangeHunk],
        baseline: String? = nil,
        applicationHunks preparedApplicationHunks: [ChangeHunk]? = nil
    ) {
        pendingConflict = nil
        let topOffset = currentTopOffsetProvider?() ?? 0
        let anchor = ScrollAnchoring.anchor(for: topOffset, in: parsed)
        let previousText = storage.string
        let previousSelection = currentSelectionProvider?() ?? NSRange(location: 0, length: 0)

        invalidateParseWorkForEdit()
        let applicationHunks = preparedApplicationHunks ?? (
            (baseline ?? previousText) == previousText
                ? hunks
                : TextDiff.hunks(old: previousText, new: incoming)
        )
        adoptExternalBuffer(incoming, hunks: applicationHunks)
        setDirty(false)

        changes.apply(hunks: hunks, newText: incoming, oldText: baseline ?? previousText)
        pendingExternalRestore = PendingExternalRestore(
            previousText: previousText,
            selection: previousSelection,
            anchor: anchor
        )
        nextExternalDirtyOverride = DirtySet(
            ranges: applicationHunks.map {
                TextDiff.anchorRange(for: $0, inNewTextOfLength: (incoming as NSString).length)
            },
            isWholesale: false
        )
        startPriorityAsyncReparse()
    }

    private func adoptExternalBuffer(_ incoming: String, hunks: [ChangeHunk]? = nil) {
        let previous = storage.string
        let whole = NSRange(location: 0, length: storage.length)

        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                document.revertExternalBuffer(
                    to: previous,
                    incoming: document.storage.string
                )
            }
        }
        undoManager.setActionName("External Change")
        undoManager.endUndoGrouping()

        isApplyingExternalChange = true
        ignoredExternalStorageCallbackTexts.append(incoming)
        if ignoredExternalStorageCallbackTexts.count > Self.maximumIgnoredExternalCallbackTexts {
            ignoredExternalStorageCallbackTexts.removeFirst()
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
            if storage.string != incoming {
                storage.replaceCharacters(
                    in: NSRange(location: 0, length: storage.length),
                    with: incoming
                )
            }
        } else {
            storage.replaceCharacters(in: whole, with: incoming)
        }
        storage.endEditing()
        isApplyingExternalChange = false
    }

    private func revertExternalBuffer(to previous: String, incoming: String) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                document.adoptExternalBuffer(incoming)
                document.setDirty(false)
                document.pendingConflict = nil
                document.reparseNow()
            }
        }
        undoManager.setActionName("External Change")
        undoManager.endUndoGrouping()

        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: previous)
        storage.endEditing()
        reparseNow()
        changes.reset()
        setDirty(true)

        let hunks = TextDiff.hunks(old: previous, new: incoming)
        let conflict = Conflict(
            incomingText: incoming, hunks: hunks, changedBlockCount: hunks.count,
            incomingFidelity: fidelity, incomingByteHash: diskByteHash
        )
        pendingConflict = conflict
        unreadChanges = .none
        onExternalEvent?(.conflict(conflict))
    }

    private func restoreSelection(_ previousText: String, _ selection: NSRange, near offset: Int) {
        guard let restoreSelectionHandler else { return }
        let previous = previousText as NSString
        guard selection.length > 0, selection.upperBound <= previous.length,
              selection.length <= 4096 else {
            restoreSelectionHandler(NSRange(location: min(offset, storage.length), length: 0))
            return
        }
        let needle = previous.substring(with: selection)
        let haystack = storage.string as NSString
        let forward = haystack.range(
            of: needle,
            options: [.literal],
            range: NSRange(location: min(offset, haystack.length), length: haystack.length - min(offset, haystack.length))
        )
        let found = forward.location != NSNotFound
            ? forward
            : haystack.range(of: needle, options: [.literal, .backwards])
        restoreSelectionHandler(
            found.location != NSNotFound
                ? found
                : NSRange(location: min(offset, haystack.length), length: 0)
        )
    }

    func resolveConflictTakingTheirs(_ conflict: Conflict) {
        lastCommittedText = conflict.incomingText
        if let incomingFidelity = conflict.incomingFidelity { fidelity = incomingFidelity }
        diskHash = DocumentIO.contentHash(conflict.incomingText)
        if let incomingByteHash = conflict.incomingByteHash { diskByteHash = incomingByteHash }
        applyExternalText(conflict.incomingText, hunks: conflict.hunks)
        publishPresentationState(.neutral)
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

    func content(of version: SnapshotStore.VersionRecord) -> SnapshotStore.Content {
        snapshotStore.content(for: version)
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
        refreshDirtyState()
        guard !parsed.text.utf16.elementsEqual(storage.string.utf16) else { return }
        pendingExternalRestore = nil
        nextExternalDirtyOverride = nil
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
}
