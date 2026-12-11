import Foundation
import Testing
import MarkdownCore
@testable import DownrightApp

@Suite(.serialized)
struct ReviewBaselineTests {

    private static func makeSandbox() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-baseline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor
    private static func makeIsolatedDocument(in root: URL) -> MarkdownDocument {
        let support = root.appendingPathComponent("support", isDirectory: true)
        return MarkdownDocument(
            parseWorker: MarkdownParseWorker(),
            snapshotStore: SnapshotStore(
                historyDirectory: support.appendingPathComponent("history", isDirectory: true)
            ),
            documentStateStore: DocumentStateStore(supportDirectory: support)
        )
    }

    private static let original = """
    # Report

    Alpha paragraph.

    Bravo paragraph.

    Charlie paragraph.

    """

    private static let writes = [
        original.replacingOccurrences(of: "Alpha paragraph.", with: "Alpha paragraph, revised."),
        original
            .replacingOccurrences(of: "Alpha paragraph.", with: "Alpha paragraph, revised.")
            .replacingOccurrences(of: "Bravo paragraph.", with: "Bravo paragraph, revised."),
        original
            .replacingOccurrences(of: "Alpha paragraph.", with: "Alpha paragraph, revised.")
            .replacingOccurrences(of: "Bravo paragraph.", with: "Bravo paragraph, revised.")
            .replacingOccurrences(of: "Charlie paragraph.", with: "Charlie paragraph, revised."),
    ]

    @Test @MainActor
    func burstOfWritesReportsChangesAgainstTheOriginalBaseline() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let document = Self.makeIsolatedDocument(in: root)
        try document.open(url)
        defer { document.close() }

        for write in Self.writes {
            try Data(write.utf8).write(to: url)
            try await completeExternalWrite(document) { document.handleExternalWrite() }
            #expect(document.text == write)
        }

        #expect(document.text == Self.writes[2])
        #expect(
            document.changes.count == 3,
            """
            after three writes the reader must still see all three changes; \
            got \(document.changes.count), which means the diff was taken \
            against the previous write instead of the review baseline
            """
        )
        #expect(document.reviewBaselineText == Self.original, "an incoming write must not move the baseline")

        document.markChangesReviewed()
        #expect(document.changes.isEmpty)
        #expect(document.reviewBaselineText == Self.writes[2])
        #expect(document.unreadChanges == .none)
    }

    @Test @MainActor
    func aDebouncedBurstAbsorbsOnceAndStillReportsEveryChange() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let document = Self.makeIsolatedDocument(in: root)
        try document.open(url)
        defer { document.close() }

        var appliedEvents = 0
        document.onExternalEvent = { event in
            if case .applied = event { appliedEvents += 1 }
        }

        try await completeExternalWrite(document) {
            for write in Self.writes {
                try Data(write.utf8).write(to: url)
                document.handleExternalWrite()
            }
        }

        #expect(appliedEvents == 1, "a burst must rebuild the document once, not once per write")
        #expect(document.text == Self.writes[2])
        #expect(document.changes.count == 3)
    }

    @Test @MainActor
    func marksSurviveACloseAndReopenCycle() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let first = MarkdownDocument()
        try first.open(url)
        try Data(Self.writes[2].utf8).write(to: url)
        try await completeExternalWrite(first) { first.handleExternalWrite() }
        #expect(first.text == Self.writes[2])

        let markCount = first.changes.count
        #expect(markCount == 3)
        let reviewed = try #require(first.changes.marks.first)
        first.changes.markVisited(reviewed.id)
        first.close()

        await SnapshotStore.shared.waitForPendingWrites()

        let second = MarkdownDocument()
        try second.open(url)
        defer { second.close() }

        #expect(
            second.changes.count == markCount,
            "closing a window is not reviewing its changes"
        )
        #expect(second.unreadChanges == .marked(count: markCount))
        #expect(
            second.changes.marks.filter(\.visited).count == 1,
            "the one mark the reader had worked through must come back dimmed, not unread"
        )
        #expect(second.changes.unreadCount == markCount - 1)
    }

    @Test @MainActor
    func aPrunedBaselineSurfacesADegradedStateRatherThanSilence() throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.writes[2].utf8).write(to: url)

        var state = DocumentStateStore.shared.state(for: url)
        state.reviewBaselineHash = String(repeating: "0", count: 64)
        DocumentStateStore.shared.save(state, for: url)

        let document = MarkdownDocument()
        try document.open(url)
        defer { document.close() }

        #expect(document.unreadChanges == .previousVersionUnavailable(reason: .pruned))
        #expect(document.changes.isEmpty, "there is nothing to anchor a mark to")
    }

    @Test
    func aCorruptObjectIsReportedAsCorruptRatherThanReturnedAsMojibake() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        let store = SnapshotStore.shared
        defer { store.forget(url) }

        let record = try #require(store.record(Self.original, for: url, kind: .baseline))
        await store.waitForPendingWrites()
        #expect(store.content(forHash: record.hash) == .text(Self.original))

        let objectURL = AppPaths.historyDirectory
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(record.hash.prefix(2)), isDirectory: true)
            .appendingPathComponent(record.hash)
        let intact = try Data(contentsOf: objectURL)
        defer { try? intact.write(to: objectURL, options: .atomic) }
        try intact.prefix(intact.count / 2).write(to: objectURL)

        #expect(store.content(forHash: record.hash) == .corrupt)
        #expect(store.text(forHash: record.hash) == nil)
        #expect(store.content(forHash: String(repeating: "f", count: 64)) == .missing)
    }

    @Test
    func visitingAMarkDimsItRatherThanRemovingIt() throws {
        let tracker = ChangeTracker()
        tracker.apply(hunks: [
            ChangeHunk(kind: .inserted,
                       newRange: NSRange(location: 0, length: 5),
                       oldRange: NSRange(location: 0, length: 0)),
        ])
        let mark = try #require(tracker.marks.first)

        tracker.markVisited(mark.id)
        #expect(tracker.marks.count == 1, "a visited mark stays drawable so the reader can find it again")
        #expect(tracker.marks[0].visited, "…dimmed")
        #expect(tracker.unreadMarks.isEmpty, "…but no longer counted as unread")
        #expect(tracker.next(after: 0)?.id == mark.id, "…and still navigable")
    }

    @Test
    func aMarkIsVisitedOnDepartureNotOnArrival() throws {
        let tracker = ChangeTracker()
        tracker.dwell = 1.5
        tracker.apply(hunks: [
            ChangeHunk(kind: .modified,
                       newRange: NSRange(location: 100, length: 20),
                       oldRange: NSRange(location: 100, length: 20)),
        ])
        let start = Date()

        tracker.noteVisibleRange(NSRange(location: 80, length: 120), now: start)
        #expect(tracker.marks[0].visited == false, "arriving at a change must not dim it")

        tracker.noteVisibleRange(NSRange(location: 80, length: 120), now: start.addingTimeInterval(0.2))
        #expect(tracker.marks[0].visited == false, "a glance is not a read")

        tracker.noteVisibleRange(NSRange(location: 400, length: 120), now: start.addingTimeInterval(0.4))
        #expect(tracker.marks[0].visited, "scrolling past it counts as having seen it")
        #expect(tracker.marks.count == 1)
    }

    @Test
    func dwellingOnAMarkVisitsItWithoutScrollingAway() {
        let tracker = ChangeTracker()
        tracker.dwell = 1.0
        tracker.apply(hunks: [
            ChangeHunk(kind: .modified,
                       newRange: NSRange(location: 10, length: 5),
                       oldRange: NSRange(location: 10, length: 5)),
        ])
        let start = Date()
        tracker.noteVisibleRange(NSRange(location: 0, length: 200), now: start)
        #expect(tracker.marks[0].visited == false)
        tracker.noteVisibleRange(NSRange(location: 0, length: 200), now: start.addingTimeInterval(1.2))
        #expect(tracker.marks[0].visited)
    }

    @Test
    func deletionsProduceAHunkTheUICanLocate() throws {
        let old = "Keep this.\nDelete this whole line.\nKeep this too.\n"
        let new = "Keep this.\nKeep this too.\n"
        let hunks = TextDiff.hunks(old: old, new: new)
        let hunk = try #require(hunks.first)
        #expect(hunk.kind == .deleted)
        #expect((old as NSString).substring(with: hunk.oldRange) == "Delete this whole line.\n")

        #expect(hunk.newRange.length == 0)
        let anchor = TextDiff.anchorRange(for: hunk, inNewTextOfLength: (new as NSString).length)
        #expect(anchor.length > 0, "a zero-length range is clamped away by the overlay")
        #expect(anchor.upperBound <= (new as NSString).length)

        let tracker = ChangeTracker()
        tracker.apply(hunks: hunks, newText: new, oldText: old)
        let mark = try #require(tracker.marks.first)
        #expect(mark.kind == .deleted)
        #expect(mark.range.length > 0)
        #expect(mark.range.upperBound <= (new as NSString).length)
        #expect(mark.deletedText == "Delete this whole line.\n", "the ghost block needs the removed bytes")
    }

    @Test
    func aDeletionAtTheEndOfTheDocumentStillAnchors() throws {
        let old = "Alpha.\nOmega.\n"
        let new = "Alpha.\n"
        let hunks = TextDiff.hunks(old: old, new: new)
        let hunk = try #require(hunks.first)
        #expect(hunk.kind == .deleted)
        let anchor = TextDiff.anchorRange(for: hunk, inNewTextOfLength: (new as NSString).length)
        #expect(anchor.length == 1)
        #expect(anchor.upperBound <= (new as NSString).length, "the anchor must stay inside the buffer")
    }

    @Test
    func insertionsCarryWordRanges() throws {
        let old = "Opening line.\nClosing line.\n"
        let new = "Opening line.\nA brand new paragraph the agent added.\nClosing line.\n"
        let hunks = TextDiff.hunks(old: old, new: new)
        let hunk = try #require(hunks.first)
        #expect(hunk.kind == .inserted)
        #expect(
            !hunk.wordRanges.isEmpty,
            "new prose got a hairline while merely modified text got a full highlight — the signal was inverted"
        )

        let ns = new as NSString
        for range in hunk.wordRanges {
            #expect(range.location >= hunk.newRange.location)
            #expect(range.upperBound <= hunk.newRange.upperBound)
        }
        let highlighted = hunk.wordRanges.map { ns.substring(with: $0) }.joined(separator: " ")
        #expect(highlighted.contains("brand new paragraph"))
        #expect(
            !highlighted.contains("\n"),
            "a background painted over a line terminator draws a full-width block"
        )

        let tracker = ChangeTracker()
        tracker.apply(hunks: hunks, newText: new, oldText: old)
        #expect(tracker.marks.first?.wordRanges.isEmpty == false)
    }

    @Test
    func persistedMarksRoundTripThroughDocumentState() throws {
        let tracker = ChangeTracker()
        tracker.apply(
            hunks: TextDiff.hunks(old: "a\ngone\nb\n", new: "a\nb\nnew\n"),
            newText: "a\nb\nnew\n",
            oldText: "a\ngone\nb\n"
        )
        #expect(!tracker.marks.isEmpty)
        tracker.markVisited(tracker.marks[0].id)

        var state = DocumentState(path: "/tmp/note.md")
        state.marks = tracker.persistedMarks
        state.reviewBaselineHash = "abc123"

        let encoded = try JSONEncoder.snapshotEncoder.encode(state)
        let decoded = try JSONDecoder.snapshotDecoder.decode(DocumentState.self, from: encoded)
        #expect(decoded.reviewBaselineHash == "abc123")
        // The state file dates are ISO 8601 to the second, so `created` is
        // deliberately lossy and whole-value equality can only pass by luck.
        // What has to survive is the reader's progress and the anchors.
        #expect(decoded.marks.map(\.id) == state.marks.map(\.id))
        #expect(decoded.marks.map(\.kind) == state.marks.map(\.kind))
        #expect(decoded.marks.map(\.range) == state.marks.map(\.range))
        #expect(decoded.marks.map(\.wordRanges) == state.marks.map(\.wordRanges))
        #expect(decoded.marks.map(\.deletedText) == state.marks.map(\.deletedText))
        #expect(decoded.marks.map(\.visited) == state.marks.map(\.visited))
        for (decodedMark, original) in zip(decoded.marks, state.marks) {
            #expect(abs(decodedMark.created.timeIntervalSince(original.created)) < 1)
        }

        let restored = ChangeTracker()
        restored.restore(decoded.marks, textLength: ("a\nb\nnew\n" as NSString).length)
        #expect(restored.marks.count == tracker.marks.count)
        #expect(restored.marks[0].visited)
        #expect(restored.marks[0].deletedText == tracker.marks[0].deletedText)
    }

    @Test
    func legacyStateFallsBackToTheDiskHashAsItsBaseline() throws {
        let legacy = """
        {"path":"/tmp/note.md","lastSeenHash":"deadbeef","anchor":\
        {"headingSlug":"","headingIndex":0,"fractionThroughSection":0},\
        "mode":"live","zoomLevel":5,"foldedHeadings":[],\
        "expandedCodeBlocks":[],"collapsedCodeBlocks":[],\
        "lastOpened":"2024-01-01T00:00:00Z","sidebarVisible":false,\
        "selectionLocation":0,"selectionLength":0,"splitViewEnabled":false}
        """
        let decoded = try JSONDecoder.snapshotDecoder.decode(
            DocumentState.self, from: Data(legacy.utf8)
        )
        #expect(decoded.reviewBaselineHash == "deadbeef")
        #expect(decoded.marks.isEmpty)
    }

    @Test @MainActor
    func undoingAnExternalChangeSurfacesAConflict() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let document = MarkdownDocument()
        try document.open(url)
        defer { document.close() }

        var conflicts = 0
        document.onExternalEvent = { event in
            if case .conflict = event { conflicts += 1 }
        }

        try Data(Self.writes[2].utf8).write(to: url)
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        #expect(document.text == Self.writes[2])
        #expect(document.text == Self.writes[2])
        #expect(document.isDirty == false)

        document.undoManager.undo()

        #expect(document.text == Self.original, "⌘Z must put the agent's rewrite back")
        #expect(document.isDirty, "the buffer now disagrees with the file on disk")
        #expect(conflicts == 1, "and that disagreement has to be visible, not discovered at save time")
        #expect(document.pendingConflict != nil)

        #expect(throws: SaveError.self) { try document.save() }
    }

    @Test @MainActor
    func undoWalksBackThroughBurstOfExternalWrites() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let document = Self.makeIsolatedDocument(in: root)
        try document.open(url)
        defer { document.close() }

        for write in Self.writes {
            try Data(write.utf8).write(to: url)
            try await completeExternalWrite(document) { document.handleExternalWrite() }
            #expect(document.text == write)
        }

        for expected in Self.writes.dropLast().reversed() {
            document.undoManager.undo()
            #expect(document.text == expected)
        }
        document.undoManager.undo()
        #expect(document.text == Self.original)
    }

    @Test @MainActor
    func redoRestoresExternalVersion() async throws {
        let root = try Self.makeSandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.md")
        try Data(Self.original.utf8).write(to: url)

        let document = Self.makeIsolatedDocument(in: root)
        try document.open(url)
        defer { document.close() }

        try Data(Self.writes[2].utf8).write(to: url)
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        #expect(document.text == Self.writes[2])

        document.undoManager.undo()
        #expect(document.text == Self.original)
        document.undoManager.redo()
        #expect(document.text == Self.writes[2])
    }

    @Test @MainActor
    func externalChangeUndoStackIsBounded() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-undo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = Self.makeIsolatedDocument(in: root)
        #expect(document.undoManager.levelsOfUndo == 200)
    }
}
