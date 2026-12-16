import Foundation
import Testing
import MarkdownCore
@testable import DownrightApp
@testable import MarkdownRender

@Suite(.serialized)
struct AsyncParseTests {
    @Test @MainActor
    func synchronousCommitReleasesPreviousTreeBeforePresentation() {
        let document = MarkdownDocument()
        defer { document.close() }
        document.adopt(text: "# Old\n\nOriginal paragraph.\n", displayURL: nil)
        weak var previousRoot = document.lastParse.root
        #expect(document.replace(NSRange(location: 2, length: 3), with: "New", actionName: "Edit"))
        var committed = false
        document.onReparse = { _, _ in
            committed = true
            #expect(previousRoot == nil)
        }
        document.ensureParsedCurrent()
        #expect(committed)
    }
    @Test @MainActor
    func openingDocumentIsFullyParsedBeforeFirstPresentation() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-complete-open-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "# Complete open\n\nAn inline $x + y$ formula and `src/main.swift:42`.\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let document = MarkdownDocument()
        defer { document.close() }
        try document.open(file)
        #expect(document.text == text)
        #expect(document.lastParse.pathTokens.map(\.token.rawPath) == ["src/main.swift"])
    }

    @Test @MainActor
    func externalAbsorbPublishesBoundedIncrementalRender() async throws {
        let document = MarkdownDocument()
        let initial = "# One\n\nA calm paragraph.\n"
        let incoming = "# One\n\nA rewritten paragraph with a different shape.\n"
        document.adopt(text: initial, displayURL: nil)

        defer { document.close() }
        let reparsed = TestSignal()
        var observedDirty: DirtySet?
        document.onReparse = { _, dirty in
            observedDirty = dirty
            reparsed.signal()
        }
        document.applyExternalText(
            incoming,
            hunks: TextDiff.hunks(old: initial, new: incoming)
        )

        #expect(document.text == incoming)
        try #require(await reparsed.wait(), "External absorb never published its incremental render")
        #expect(observedDirty?.isWholesale == false)
        #expect(observedDirty?.ranges.isEmpty == false)
        #expect(observedDirty?.shiftedLayoutStart == "# One\n\n".utf16.count)
    }

    @Test @MainActor
    func externalFenceKeepsTheParsersWholeDocumentInvalidation() async throws {
        let document = MarkdownDocument()
        defer { document.close() }
        let source = (1...12).map { "# Section \($0)\n\nText." }.joined(separator: "\n\n")
        let incoming = "~~~\n" + source
        document.adopt(text: source, displayURL: nil)
        let finished = TestSignal()
        var observed: DirtySet?
        document.onReparse = { parsed, dirty in
            guard parsed.text == incoming else { return }
            observed = dirty
            finished.signal()
        }
        document.applyExternalText(incoming, hunks: TextDiff.hunks(old: source, new: incoming))
        try #require(await finished.wait())
        #expect(observed?.isWholesale == true)
        #expect(document.lastParse.headings.isEmpty)
    }

    @Test @MainActor
    func synchronousParseConsumesAnExternalShiftExactlyOnce() throws {
        let document = MarkdownDocument()
        defer { document.close() }
        let source = "# One\n\nBody\n\nTail"
        let incoming = "# One\n\nBody plus\n\nTail"
        document.adopt(text: source, displayURL: nil)
        var observed: DirtySet?
        document.onReparse = { _, dirty in observed = dirty }
        document.applyExternalText(incoming, hunks: TextDiff.hunks(old: source, new: incoming))
        document.ensureParsedCurrent()
        #expect(observed?.shiftedLayoutStart == "# One\n\n".utf16.count)
        try #require(document.replace(NSRange(location: 2, length: 3), with: "Two", actionName: "Edit"))
        document.reparseNow()
        #expect(observed?.shiftedLayoutStart == nil)
        #expect(observed?.ranges.first?.location == 0)
    }

    @Test @MainActor
    func externalAbsorbUndoRedoDoesNotConsumeNextLocalEdit() async throws {
        let document = MarkdownDocument()
        let original = "# One\n\nOriginal body.\n"
        let incoming = "# One\n\nExternal body.\n"
        document.adopt(text: original, displayURL: nil)
        defer { document.close() }

        let absorbed = TestSignal()
        document.onReparse = { parsed, _ in
            if parsed.text == incoming { absorbed.signal() }
        }
        document.applyExternalText(
            incoming,
            hunks: TextDiff.hunks(old: original, new: incoming)
        )
        try #require(await absorbed.wait(), "External absorb never committed the incoming revision")
        #expect(document.lastParse.text == incoming)

        document.undoManager.undo()
        #expect(document.text == original)
        #expect(document.lastParse.text == original)

        document.undoManager.redo()
        #expect(document.text == incoming)
        #expect(document.lastParse.text == incoming)

        await drainTestMainQueue()
        let reparsed = TestSignal()
        var reparseCount = 0
        document.onReparse = { parsed, _ in
            if parsed.text == document.text {
                reparseCount += 1
                reparsed.signal()
            }
        }
        #expect(document.replace(
            NSRange(location: document.storage.length, length: 0),
            with: "Local tail.\n",
            actionName: "Paste"
        ))
        #expect(document.isDirty)
        #expect(document.presentationState.phase == .edited)

        try #require(await reparsed.wait(), "The local edit following undo/redo never committed")
        await drainTestMainQueue()
        #expect(document.lastParse.text == document.text)
        #expect(reparseCount == 1)
    }

    @Test @MainActor
    func semanticEditConvergesBeforeReadingTree() {
        let document = MarkdownDocument()
        document.adopt(text: "# Heading\n", displayURL: nil)

        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "- [ ] task\n",
            actionName: nil
        ))
        document.toggleTask(atMarkOffset: 2)

        #expect(document.text == "- [x] task\n")
        #expect(document.lastParse.text == document.text)
    }

    @Test @MainActor
    func undoAndRedoLockViewportAndReparseBeforeReturning() {
        let document = MarkdownDocument()
        document.adopt(text: "one\n", displayURL: nil)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "two lines\nsecond\n",
            actionName: "Expand"
        ))
        document.ensureParsedCurrent()

        var viewportLocks = 0
        var reparsesObservedAfterLock = 0
        var textSeenAtLock: [String] = []
        document.onWillApplyUndoRedo = {
            viewportLocks += 1
            textSeenAtLock.append(document.text)
        }
        document.onReparse = { _, _ in
            if viewportLocks > reparsesObservedAfterLock {
                reparsesObservedAfterLock += 1
            }
        }

        document.undoManager.undo()
        #expect(document.text == "one\n")
        #expect(document.lastParse.text == document.text)

        document.undoManager.redo()
        #expect(document.text == "two lines\nsecond\n")
        #expect(document.lastParse.text == document.text)
        #expect(viewportLocks == 2)
        #expect(reparsesObservedAfterLock == 2)
        #expect(textSeenAtLock == ["two lines\nsecond\n", "one\n"])
    }

    @Test @MainActor
    func undoAndRedoKeepIndependentReadingLinesInBothPanes() async throws {
        let text = (0..<110).map { "Paragraph \($0) is still here.\n\n" }.joined()
        let inserted = String(repeating: "An inserted line.\n\n", count: 24)
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.adopt(text: text, displayURL: nil)
        controller.primaryContainer.textView.update(document: document.lastParse, dirty: .wholesale)
        controller.toggleSplitView()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let panes = controller.documentPanes
        try #require(panes.count == 2)
        for pane in panes { pane.textView.resizeToFitContent() }
        #expect(document.replace(NSRange(location: 0, length: 0), with: inserted, actionName: "Insert"))
        document.reparseNow()
        try #require(await waitForAppKitState("layout after insertion") {
            panes.allSatisfy { $0.textView.pendingResizeRequestForTesting == nil }
        })

        let targets = [28, 54].map { (text as NSString).range(of: "Paragraph \($0) ").location }
        let addedLength = inserted.utf16.count
        let expandedOffsets = targets.map { $0 + addedLength }
        for (pane, offset) in zip(panes, expandedOffsets) {
            pane.textView.resizeToFitContent()
            let clip = pane.scrollView.contentView
            let line = clip.convert(try #require(pane.textView.rect(forOffset: offset)), from: pane.textView)
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: line.minY + 2))
            pane.scrollView.reflectScrolledClipView(clip)
        }
        try #require(panes.map { $0.textView.topVisibleOffset } == expandedOffsets)

        document.undoManager.undo()
        #expect(document.text == text)
        #expect(panes.map { $0.textView.topVisibleOffset } == targets)
        await drainTestMainQueue()
        #expect(panes.map { $0.textView.topVisibleOffset } == targets)
        try #require(await waitForAppKitState("layout after undo") {
            panes.allSatisfy { $0.textView.pendingResizeRequestForTesting == nil }
        })
        #expect(panes.map { $0.textView.topVisibleOffset } == targets)

        document.undoManager.redo()
        #expect(document.text == inserted + text)
        #expect(panes.map { $0.textView.topVisibleOffset } == expandedOffsets)
        await drainTestMainQueue()
        #expect(panes.map { $0.textView.topVisibleOffset } == expandedOffsets)
        try #require(await waitForAppKitState("layout after redo") {
            panes.allSatisfy { $0.textView.pendingResizeRequestForTesting == nil }
        })
        #expect(panes.map { $0.textView.topVisibleOffset } == expandedOffsets)
    }

    @Test @MainActor
    func groupedUndoLocksOnceForSeveralInverseEdits() {
        let document = MarkdownDocument()
        let source = "alpha\nbeta\n"
        document.adopt(text: source, displayURL: nil)
        let alpha = (source as NSString).range(of: "alpha")
        let beta = (source as NSString).range(of: "beta")
        document.apply([
            TextEdit(range: alpha, replacement: "ALPHA", summary: "Uppercase"),
            TextEdit(range: beta, replacement: "BETA", summary: "Uppercase"),
        ], actionName: "Uppercase")
        #expect(document.text == "ALPHA\nBETA\n")

        var viewportLocks = 0
        var editLocks = 0
        document.onWillApplyUndoRedo = { viewportLocks += 1 }
        document.onWillApplyEdits = { _ in editLocks += 1 }

        document.undoManager.undo()

        #expect(viewportLocks == 1)
        #expect(editLocks == 0)
        #expect(document.text == source)
        #expect(document.lastParse.text == source)
    }

    @Test @MainActor
    func applyRefusesStaleExpectedOriginalEdits() {
        let document = MarkdownDocument()
        let source = "alpha\nbeta\n"
        document.adopt(text: source, displayURL: nil)
        let beta = (source as NSString).range(of: "beta")
        let couldUndoBefore = document.undoManager.canUndo

        document.apply([
            TextEdit(range: beta, replacement: "BETA", summary: "Shout", expectedOriginal: "gamma"),
        ], actionName: "Shout")
        #expect(document.text == source)
        #expect(document.undoManager.canUndo == couldUndoBefore)

        document.apply([
            TextEdit(range: beta, replacement: "BETA", summary: "Shout", expectedOriginal: "beta"),
        ], actionName: "Shout")
        #expect(document.text == "alpha\nBETA\n")
    }

    @Test
    func defaultWorkerRunsRealParseAndDiff() async {
        let worker = MarkdownParseWorker()
        let previous = MarkdownParser.parse("# One\n")
        let result = await worker.run(
            text: "# Two\n", previous: previous, revision: .zero.advanced()
        )

        #expect(result.document.text == "# Two\n")
        #expect(result.document.headings.first?.title == "Two")
        #expect(result.revision == .zero.advanced())
        #expect(!result.dirty.isEmpty)
    }

    @Test @MainActor
    func latestRevisionWinsWithOneInFlightWorker() async {
        let gate = ParseGate()
        let concurrency = WorkerConcurrencyCounter()
        let committed = ParseSignal()
        let worker = MarkdownParseWorker { text, previous, revision in
            concurrency.enter()
            let parsed = MarkdownParser.parse(text)
            let result = MarkdownParseResult(
                revision: revision, text: text, document: parsed,
                dirty: ASTDiff.dirtySet(old: previous, new: parsed)
            )
            let held = await gate.hold(result)
            concurrency.leave()
            return held
        }
        let document = MarkdownDocument(parseWorker: worker)
        document.adopt(text: "one\n", displayURL: nil)
        document.onReparse = { parsed, _ in
            if parsed.text == "three\n" { Task { await committed.signal() } }
        }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "two\n", actionName: nil)
        document.flushScheduledReparse()
        await gate.waitForRequestCount(1)

        document.replace(NSRange(location: 0, length: document.storage.length), with: "three\n", actionName: nil)
        document.flushScheduledReparse()
        for _ in 0..<4 { await Task.yield() }
        #expect(await gate.requestCount == 1)
        #expect(concurrency.maximum == 1)

        await gate.releaseNext()
        await gate.waitForRequestCount(2)
        await gate.releaseNext()
        await committed.wait()
        #expect(document.lastParse.text == "three\n")
        #expect(concurrency.maximum == 1)
    }

    @Test @MainActor
    func burstKeepsOnlyLatestPendingSnapshot() async {
        let gate = ParseGate()
        let committed = ParseSignal()
        let worker = MarkdownParseWorker { text, previous, revision in
            let parsed = MarkdownParser.parse(text)
            return await gate.hold(MarkdownParseResult(
                revision: revision, text: text, document: parsed,
                dirty: ASTDiff.dirtySet(old: previous, new: parsed)
            ))
        }
        let document = MarkdownDocument(parseWorker: worker)
        document.adopt(text: "zero\n", displayURL: nil)
        document.onReparse = { parsed, _ in
            if parsed.text == "four\n" { Task { await committed.signal() } }
        }

        document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "one\n",
            actionName: nil
        )
        document.flushScheduledReparse()
        await gate.waitForRequestCount(1)

        for text in ["two\n", "three\n", "four\n"] {
            document.replace(
                NSRange(location: 0, length: document.storage.length),
                with: text,
                actionName: nil
            )
            document.flushScheduledReparse()
        }

        await document.waitForEnqueuedParseRequestsForTesting()
        #expect(await gate.requestCount == 1)
        await gate.releaseNext()
        await gate.waitForRequestCount(2)
        await gate.releaseNext()
        await committed.wait()
        #expect(document.lastParse.text == "four\n")
    }

    @Test @MainActor
    func closeDropsQueuedParseBeforeWorkerStarts() async {
        let gate = ParseGate()
        let worker = MarkdownParseWorker { text, previous, revision in
            let parsed = MarkdownParser.parse(text)
            return await gate.hold(MarkdownParseResult(
                revision: revision, text: text, document: parsed,
                dirty: ASTDiff.dirtySet(old: previous, new: parsed)
            ))
        }
        let document = MarkdownDocument(parseWorker: worker)
        document.adopt(text: "one\n", displayURL: nil)
        document.replace(NSRange(location: 0, length: document.storage.length), with: "two\n", actionName: nil)
        document.close()
        document.flushScheduledReparse()
        await Task.yield()
        #expect(await gate.requestCount == 0)
    }

    @Test @MainActor
    func closeRejectsInFlightParseResult() async {
        let gate = ParseGate()
        let worker = MarkdownParseWorker { text, previous, revision in
            let parsed = MarkdownParser.parse(text)
            return await gate.hold(MarkdownParseResult(
                revision: revision, text: text, document: parsed,
                dirty: ASTDiff.dirtySet(old: previous, new: parsed)
            ))
        }
        let document = MarkdownDocument(parseWorker: worker)
        document.adopt(text: "one\n", displayURL: nil)
        document.replace(NSRange(location: 0, length: document.storage.length), with: "two\n", actionName: nil)
        document.flushScheduledReparse()
        await gate.waitForRequestCount(1)

        document.close()
        await gate.releaseNext()
        for _ in 0..<4 { await Task.yield() }
        #expect(document.lastParse.text == "one\n")
    }

    @Test @MainActor
    func reopenAfterCloseAcceptsTheNewestSnapshot() async {
        let committed = ParseSignal()
        let document = MarkdownDocument()
        document.adopt(text: "one\n", displayURL: nil)
        document.close()
        document.adopt(text: "two\n", displayURL: nil)
        document.onReparse = { parsed, _ in
            if parsed.text == "three\n" { Task { await committed.signal() } }
        }

        document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "three\n",
            actionName: nil
        )
        document.flushScheduledReparse()
        await committed.wait()

        #expect(document.lastParse.text == "three\n")
    }

    @Test @MainActor
    func sourceEditPathNeverParsesSynchronously() {
        let calls = WorkerCallCounter()
        let worker = MarkdownParseWorker { text, previous, revision in
            calls.increment()
            let parsed = MarkdownParser.parse(text)
            return MarkdownParseResult(
                revision: revision, text: text, document: parsed,
                dirty: ASTDiff.dirtySet(old: previous, new: parsed)
            )
        }
        let document = MarkdownDocument(parseWorker: worker)
        let corpus = String(repeating: "line of markdown\n", count: 5_000)
        document.adopt(text: corpus, displayURL: nil)

        var durations: [UInt64] = []
        durations.reserveCapacity(100)
        for _ in 0..<100 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = document.replace(
                NSRange(location: 0, length: 0), with: "x", actionName: nil
            )
            durations.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        durations.sort()
        let p95 = durations[94]
        print("[typing response] p95 \(Double(p95) / 1_000_000) ms (informational; budget enforced by drbench)")
        #expect(calls.value == 0)
    }
}

private actor ParseGate {
    private var requests = 0
    private var continuations: [(CheckedContinuation<MarkdownParseResult, Never>, MarkdownParseResult)] = []

    func hold(_ result: MarkdownParseResult) async -> MarkdownParseResult {
        requests += 1
        return await withCheckedContinuation { continuation in
            continuations.append((continuation, result))
        }
    }

    func waitForRequestCount(_ count: Int) async {
        while requests < count { await Task.yield() }
    }

    func releaseNext() {
        guard !continuations.isEmpty else { return }
        let (continuation, result) = continuations.removeFirst()
        continuation.resume(returning: result)
    }

    var requestCount: Int { requests }
}

private actor ParseSignal {
    private var signalled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        signalled = true
        waiter?.resume()
        waiter = nil
    }

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

private final class WorkerCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class WorkerConcurrencyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var currentCount = 0
    private(set) var maximum = 0

    func enter() {
        lock.lock()
        currentCount += 1
        maximum = max(maximum, currentCount)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        currentCount -= 1
        lock.unlock()
    }
}

struct TestSignal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    func signal() { continuation.yield(()) }

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await ContinuousClock().sleep(until: deadline)
                return false
            }
            let arrived = await group.next() ?? false
            group.cancelAll()
            return arrived
        }
    }
}

@MainActor
func drainTestMainQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

@MainActor
func waitForAppKitState(
    _ description: String,
    timeout: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    if condition() { return true }
    let deadline = ContinuousClock.now + timeout
    let ready = await withCheckedContinuation { continuation in
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler {
            MainActor.assumeIsolated {
                let ready = condition()
                if ready || ContinuousClock.now >= deadline {
                    timer.cancel()
                    continuation.resume(returning: ready)
                }
            }
        }
        timer.resume()
    }
    if !ready { Issue.record("Timed out waiting for \(description)", sourceLocation: sourceLocation) }
    return ready
}
