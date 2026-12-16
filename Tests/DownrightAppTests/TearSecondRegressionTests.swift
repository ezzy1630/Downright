import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@MainActor
@Suite(.serialized)
struct TearSecondRegressionTests {
    private func withDocument(_ body: (MarkdownDocument, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("note.md")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("A".utf8).write(to: url)
        let document = MarkdownDocument()
        try document.open(url)
        defer { document.close() }
        try await body(document, url)
    }

    @Test func keepingMineChecksTheGenerationEvenWhenDiskReturnsToOpeningBytes() async throws {
        try await withDocument { document, url in
            document.replace(NSRange(location: 0, length: 1), with: "L", actionName: "Typing")
            try Data("B".utf8).write(to: url, options: .atomic)
            #expect(throws: SaveError.self, "normal save must report B as a conflict") { try document.save() }
            try #require(document.pendingConflict?.incomingText == "B", "the decision was about B")
            try Data("A".utf8).write(to: url, options: .atomic)

            #expect(throws: SaveError.self, "Keep Mine requires a fresh choice for A") {
                try document.resolveConflictKeepingMine().get()
            }
            #expect(try Data(contentsOf: url) == Data("A".utf8), "Keep Mine must leave the newer disk generation intact")
            #expect(document.pendingConflict?.incomingText == "A", "the conflict must show the current disk text")
        }
    }

    @Test func takingTheirsRefreshesTheConflictBeforeAcceptingNewDiskText() async throws {
        try await withDocument { document, url in
            document.replace(NSRange(location: 0, length: 1), with: "L", actionName: "Typing")
            try Data("B".utf8).write(to: url, options: .atomic)
            #expect(throws: SaveError.self, "normal save must report B as a conflict") { try document.save() }
            let displayed = try #require(document.pendingConflict, "there must be a generation to review")
            try Data("C".utf8).write(to: url, options: .atomic)

            #expect(!document.resolveConflictTakingTheirs(displayed), "Take Theirs must decline a stale choice")
            #expect(document.text == "L", "the visible local buffer survives a stale choice")
            let current = try #require(document.pendingConflict, "a newer conflict must remain available")
            #expect(current.incomingText == "C", "the renewed choice is for the current generation")
            #expect(document.resolveConflictTakingTheirs(current), "the current choice succeeds")
            #expect(document.text == "C", "the buffer adopts exactly the approved disk text")
        }
    }

    @Test func redoingAnExternalChangeAfterSavingAnotherVersionStaysDirty() async throws {
        try await withDocument { document, url in
            try Data("B".utf8).write(to: url, options: .atomic)
            try await completeExternalWrite(document) { document.handleExternalWrite() }
            #expect(document.text == "B", "clean buffer first absorbs B")
            document.replace(NSRange(location: 0, length: 1), with: "C", actionName: "Typing")
            try document.save()
            document.undoManager.undo()
            document.undoManager.undo()
            #expect(document.text == "A", "undo restores the text before the external change")
            #expect(document.pendingConflict?.incomingText == "C", "undo review must describe saved C, not undone B")

            document.undoManager.redo()
            #expect(document.text == "B", "redo restores the external edit itself")
            #expect(document.isDirty, "B remains an unsaved change with C on disk")
            #expect(try Data(contentsOf: url) == Data("C".utf8), "undo and redo never write to disk")
        }
    }

    @Test func sameSizeRewritesNeedReviewAgain() throws {
        let tracker = ChangeTracker()
        let before = "A"
        tracker.apply(hunks: TextDiff.hunks(old: before, new: "B"), newText: "B", oldText: before)
        let mark = try #require(tracker.marks.first, "first external edit creates a mark")
        tracker.markVisited(mark.id)
        let stored = tracker.persistedMarks
        tracker.apply(hunks: TextDiff.hunks(old: before, new: "C"), newText: "C", oldText: before)
        #expect(tracker.unreadMarks.count == 1, "different text at the same offset needs review")
        tracker.merge(persisted: stored)
        #expect(tracker.unreadMarks.count == 1, "a persisted mark for B cannot mark C as read")
    }

    @Test func duplicateShiftedReviewAnchorsDoNotEditTheFirstCopy() throws {
        let section = String(repeating: "a", count: 48) + "x" + String(repeating: "b", count: 48)
        let anchor = try #require(ReviewAnchorResolver.makeAnchor(
            in: section, range: NSRange(location: 48, length: 1)
        ), "the original suggestion has an exact anchor")
        let review = ReviewItem(kind: .suggestion, anchor: anchor, body: "Change x", replacement: "y")
        let duplicate = "\n" + section + "\n" + section
        let resolution = ReviewAnchorResolver.resolve(anchor, in: duplicate)
        #expect(resolution.range == nil, "two matching shifted passages cannot select one target")
        if case .applied = ReviewSidecarEngine.applySuggestion(review, to: duplicate) {
            Issue.record("an ambiguous shifted review must not emit a source edit")
        }
    }

    @Test func findRefreshesWhenTheQueryChangesOnlyInUnicodeNormalization() {
        let precomposed = "é"
        let decomposed = "e\u{301}"
        let text = precomposed + " " + decomposed
        let session = FindSession()
        session.update(query: FindQuery(text: precomposed, isRegex: true), in: text, caret: 0)
        let changed = FindQuery(text: decomposed, isRegex: true)
        session.update(query: changed, in: text, caret: 0, preservingCurrentMatch: true)
        let fresh = FindEngine.outcomeMatches(in: text, query: changed).ranges
        #expect(fresh == [NSRange(location: 2, length: 2)], "the regex matches the exact decomposed source")
        #expect(session.matches == fresh, "changing a regex must invalidate the cached source ranges")
    }

    @Test func undoWhileAnExternalDiffIsPreparingMakesTheBufferEligibleForReload() async throws {
        try await withDocument { document, url in
            document.replace(NSRange(location: 0, length: 1), with: "L", actionName: "Typing")
            try Data("B".utf8).write(to: url, options: .atomic)
            document.onExternalSnapshotReadForTesting = { [weak document] in
                document?.undoManager.undo()
            }
            try await completeExternalWrite(document) { document.handleExternalWrite() }
            #expect(document.text == "B", "the clean buffer adopts the external text after undo")
            #expect(document.pendingConflict == nil, "an undone edit cannot force a new conflict")
            #expect(!document.isDirty, "the adopted disk version is clean")
        }
    }

    @Test func undoingWhatDiskAlreadySaysStillMarksTheChangeWhenItIsAdopted() async throws {
        try await withDocument { document, url in
            document.replace(NSRange(location: 0, length: 1), with: "B", actionName: "Typing")
            try Data("B".utf8).write(to: url, options: .atomic)
            document.onExternalSnapshotReadForTesting = { [weak document] in
                document?.undoManager.undo()
            }
            try await completeExternalWrite(document) { document.handleExternalWrite() }
            #expect(document.text == "B", "the clean buffer adopts the external text")
            #expect(!document.changes.isEmpty, "text the reader undid came back, so it needs review")
        }
    }

    @Test func undoingAnExternalChangeKeepsTheMissingFileBar() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("note.md")
        try Data("A".utf8).write(to: url)
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(url, mode: .live)
        let document = controller.markdownDocument
        try Data("B".utf8).write(to: url, options: .atomic)
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        try #require(document.text == "B")

        try FileManager.default.removeItem(at: url)
        document.handleWatchEvent(.removed)
        try #require(controller.conflictBar?.situation == .missing)
        document.undoManager.undo()
        #expect(document.text == "A")
        #expect(controller.conflictBar?.situation == .missing)
        document.undoManager.redo()
        #expect(document.text == "B")
        #expect(controller.conflictBar?.situation == .missing)
        #expect(document.presentationState.detail == "File missing")
    }

    @Test func theLensPointsAtTheTextAsItIsNow() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.replace(NSRange(location: 0, length: 0), with: "# Heading\n", actionName: "Typing")
        document.reparseNow()
        document.replace(NSRange(location: 0, length: 0), with: "Opening words\n\n", actionName: "Typing")
        let lens = controller.makeDocumentLensPanel()
        controller.configureDocumentLens(lens)
        let heading = try #require(lens.model.sections.flatMap(\.items).first { $0.title == "Heading" })
        #expect((document.text as NSString).substring(with: heading.range).contains("Heading"))
    }

    @Test func staleChangeFadeCannotDismissANewerMessage() throws {
        let controller = sizedSwipeController(reduceMotion: false)
        defer { controller.close() }
        controller.showChangeSummary("First")
        let previous = try #require(controller.changeSummaryDismissWorkItem)
        let bar = try #require(controller.changeSummaryBar)
        previous.perform()
        controller.showChangeSummary("Second")
        controller.finishChangeSummaryDismissal(previous)
        #expect(controller.changeSummaryBar === bar)
        #expect(bar.message == "Second")
        #expect(bar.alphaValue == 1)
        #expect(bar.layer?.animation(forKey: "change-summary-opacity") == nil)
        let current = try #require(controller.changeSummaryDismissWorkItem)
        #expect(current !== previous)
        controller.finishChangeSummaryDismissal(current)
        #expect(controller.changeSummaryBar == nil)
        #expect(controller.changeSummaryTopConstraint == nil)
    }

    @Test func reducedMotionSkipsBothChangeFades() throws {
        let controller = sizedSwipeController(reduceMotion: true)
        defer { controller.close() }
        controller.showChangeSummary("Updated")
        let bar = try #require(controller.changeSummaryBar)
        #expect(bar.layer?.animation(forKey: "change-summary-opacity") == nil)
        let ticket = try #require(controller.changeSummaryDismissWorkItem)
        ticket.perform()
        #expect(controller.changeSummaryBar == nil)
    }

    @Test func theChangeBarStaysWhileThePointerIsOnIt() throws {
        let controller = DocumentWindowController()
        defer { controller.close() }
        controller.showChangeSummary("Updated")
        let bar = try #require(controller.changeSummaryBar)
        let event = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        bar.mouseEntered(with: event)
        #expect(controller.changeSummaryDismissWorkItem?.isCancelled == true)
        controller.showChangeSummary("Updated again")
        #expect(controller.changeSummaryDismissWorkItem?.isCancelled == true)
        bar.mouseExited(with: event)
        #expect(controller.changeSummaryDismissWorkItem?.isCancelled == false)
    }
}
