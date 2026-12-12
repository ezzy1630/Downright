import Foundation
import MarkdownCore

struct MarkdownParseRevision: RawRepresentable, Comparable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    static let zero = MarkdownParseRevision(rawValue: 0)

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    func advanced() -> Self {
        Self(rawValue: rawValue &+ 1)
    }
}

struct MarkdownParseResult: Sendable {
    let revision: MarkdownParseRevision
    let text: String
    let document: ParsedDocument
    let dirty: DirtySet
}

struct MarkdownParseRequest: Sendable {
    let text: String
    let previous: ParsedDocument
    let revision: MarkdownParseRevision
}

/// cmark does not provide a cancellation point for a parse already in flight.
/// A cancelled `Task` therefore cannot be used as a concurrency limit: a fast
/// typing burst would start one cmark parse per keystroke.  This actor keeps
/// one parse in flight and one pending snapshot.  A newer snapshot replaces
/// the pending snapshot before it starts.  Old results are still checked by
/// the document revision gate when they return.
actor MarkdownParseCoordinator {
    private let worker: MarkdownParseWorker
    private var pending: MarkdownParseRequest?
    private var wake: CheckedContinuation<Void, Never>?
    private var isSuspended = false
    private var isShutdown = false
    private var inFlight = false
    private var lastPublishedBusy = false
    nonisolated(unsafe) var onBusyChange: (@Sendable (Bool) -> Void)?

    init(worker: MarkdownParseWorker) {
        self.worker = worker
    }

    private var isBusy: Bool { pending != nil || inFlight }

    private func publishBusy() {
        let busy = isBusy
        guard busy != lastPublishedBusy else { return }
        lastPublishedBusy = busy
        onBusyChange?(busy)
    }

    func submit(_ request: MarkdownParseRequest) {
        guard !isSuspended, !isShutdown else { return }
        if let pendingRevision = pending?.revision {
            guard pendingRevision < request.revision else { return }
        }
        pending = request
        publishBusy()
        wake?.resume()
        wake = nil
    }

    func runImmediately(_ request: MarkdownParseRequest) async -> MarkdownParseResult {
        guard !isSuspended, !isShutdown else {
            return MarkdownParseResult(
                revision: request.revision,
                text: request.text,
                document: ParsedDocument.empty,
                dirty: DirtySet(ranges: [], isWholesale: false)
            )
        }
        return await worker.run(
            text: request.text,
            previous: request.previous,
            revision: request.revision
        )
    }

    func discardPending() {
        pending = nil
        publishBusy()
    }

    func suspend() {
        isSuspended = true
        pending = nil
        publishBusy()
        wake?.resume()
        wake = nil
    }

    func resume() {
        guard !isShutdown else { return }
        isSuspended = false
        wake?.resume()
        wake = nil
    }

    func shutdown() {
        isShutdown = true
        pending = nil
        inFlight = false
        publishBusy()
        wake?.resume()
        wake = nil
    }

    func nextResult() async -> MarkdownParseResult? {
        while true {
            if let request = pending {
                pending = nil
                inFlight = true
                publishBusy()
                let result = await worker.run(
                    text: request.text,
                    previous: request.previous,
                    revision: request.revision
                )
                inFlight = false
                publishBusy()
                return result
            }
            if isShutdown { return nil }
            await withCheckedContinuation { continuation in
                wake = continuation
            }
        }
    }
}

struct MarkdownParseWorker: Sendable {
    typealias Operation = @Sendable (
        _ text: String,
        _ previous: ParsedDocument,
        _ revision: MarkdownParseRevision
    ) async -> MarkdownParseResult

    let operation: Operation

    init(operation: Operation? = nil) {
        self.operation = operation ?? Self.defaultOperation
    }

    func run(
        text: String,
        previous: ParsedDocument,
        revision: MarkdownParseRevision
    ) async -> MarkdownParseResult {
        await operation(text, previous, revision)
    }

    private static let defaultOperation: Operation = { text, previous, revision in
        let document = MarkdownParser.parse(text)
        let dirty = previous.length == 0
            ? DirtySet.wholesale
            : ASTDiff.dirtySet(old: previous, new: document)
        return MarkdownParseResult(
            revision: revision, text: text, document: document, dirty: dirty
        )
    }
}
