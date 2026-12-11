import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@Suite("Document save trust and presentation state", .serialized)
struct DocumentTrustStateTests {
    @Test @MainActor
    func missingFileSaveFailsClosedUntilExplicitRecreation() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "after\n",
            actionName: "Replace"
        ))
        try FileManager.default.removeItem(at: fixture.url)

        let result = document.saveIfNeeded()
        guard case .failure(let error as SaveError) = result, case .fileMissing = error else {
            Issue.record("a missing path must be an explicit save failure")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(document.isDirty)
        #expect(document.presentationState.phase == .saveFailed)

        guard case .success = document.recreateMissingFile(authorizedBy: error) else {
            Issue.record("explicit recreation should write the retained buffer")
            return
        }
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "after\n")
        #expect(!document.isDirty)
        #expect(document.presentationState.phase == .saved)
        document.close()
    }

    @Test @MainActor
    func unreadablePathIsNotOverwritten() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "after\n",
            actionName: "Panel action"
        ))
        try FileManager.default.removeItem(at: fixture.url)
        try FileManager.default.createDirectory(at: fixture.url, withIntermediateDirectories: false)

        let result = document.saveIfNeeded()
        guard case .failure(SaveError.fileUnreadable) = result else {
            Issue.record("an unreadable existing path must fail closed")
            return
        }
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: fixture.url.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(document.isDirty)
        document.close()
    }

    @Test @MainActor
    func taskToggleImmediateSaveNeverRecreatesADeletedFile() throws {
        let fixture = try Fixture(text: "- [ ] trust the save boundary\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        try FileManager.default.removeItem(at: fixture.url)

        document.toggleTask(atMarkOffset: 2)

        #expect(document.text == "- [x] trust the save boundary\n")
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(document.isDirty)
        #expect(document.presentationState.phase == .saveFailed)
        document.close()
    }

    @Test @MainActor
    func conflictAndMutationProvenanceHaveDistinctStates() throws {
        let fixture = try Fixture(text: "one\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "mine\n",
            actionName: "Paste"
        ))
        #expect(document.presentationState.phase == .edited)
        #expect(document.presentationState.provenance == "Paste")

        try Data("theirs\n".utf8).write(to: fixture.url, options: .atomic)
        let result = document.saveIfNeeded()
        guard case .failure(SaveError.blockedByExternalConflict) = result else {
            Issue.record("a newer disk version must become a conflict")
            return
        }
        #expect(document.presentationState.phase == .conflict)
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "theirs\n")
        document.close()
    }

    @Test @MainActor
    func explicitKeepMineResolvesAndWritesARealConflict() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "mine\n", actionName: "Replace"
        ))
        try Data("theirs\n".utf8).write(to: fixture.url, options: .atomic)
        guard case .failure(SaveError.blockedByExternalConflict) = document.saveIfNeeded() else {
            Issue.record("the initial save must surface a conflict")
            return
        }

        guard case .success = document.resolveConflictKeepingMine() else {
            Issue.record("Keep Mine must be an explicit permitted overwrite")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == Data("mine\n".utf8))
        #expect(!document.isDirty)
        #expect(document.pendingConflict == nil)
        document.close()
    }

    @Test @MainActor
    func atomicReplacementAtCommitBoundaryIsRestoredAndBecomesConflict() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "mine\n", actionName: "Paste"
        ))
        document.beforeSaveCommitForTesting = {
            try! Data("external-at-boundary\n".utf8).write(to: fixture.url, options: .atomic)
        }

        guard case .failure(SaveError.blockedByExternalConflict) = document.saveIfNeeded() else {
            Issue.record("a replacement at the exact commit boundary must fail closed")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == Data("external-at-boundary\n".utf8))
        #expect(document.isDirty)
        document.close()
    }

    @Test @MainActor
    func deletionAtCommitBoundaryNeverRecreatesThePath() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "mine\n", actionName: "Replace"
        ))
        document.beforeSaveCommitForTesting = { try! FileManager.default.removeItem(at: fixture.url) }

        guard case .failure = document.saveIfNeeded() else {
            Issue.record("a concurrent deletion must fail")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(document.isDirty)
        document.close()
    }

    @Test @MainActor
    func recreateChoiceDoesNotClobberAFileThatReappeared() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "mine\n", actionName: "Replace"
        ))
        try FileManager.default.removeItem(at: fixture.url)
        guard case .failure(let error as SaveError) = document.saveIfNeeded(), case .fileMissing = error else {
            Issue.record("missing file recovery must be active")
            return
        }
        try Data("restored-by-someone-else\n".utf8).write(to: fixture.url)

        guard case .failure(SaveError.blockedByExternalConflict) = document.recreateMissingFile(authorizedBy: error) else {
            Issue.record("Recreate must reconcile a readable file that appeared after the alert")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == Data("restored-by-someone-else\n".utf8))
        document.close()
    }

    @Test @MainActor
    func recreationDoesNotOverwriteAFileCreatedAtCommitBoundary() throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        try FileManager.default.removeItem(at: fixture.url)
        guard case .failure(let error as SaveError) = document.saveIfNeeded(), case .fileMissing = error else {
            Issue.record("missing file recovery must be active")
            return
        }
        document.beforeSaveCommitForTesting = {
            try! Data("external\n".utf8).write(to: fixture.url, options: .atomic)
        }
        guard case .failure(SaveError.blockedByExternalConflict) = document.recreateMissingFile(authorizedBy: error) else {
            Issue.record("recreation must not replace a concurrent external creation")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == Data("external\n".utf8))
        #expect(document.isDirty)
    }

    @Test(arguments: [false, true]) @MainActor
    func recreateChoiceDoesNotClobberAnUninspectedUndecodableGeneration(initiallyMissing: Bool) throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        if initiallyMissing {
            try FileManager.default.removeItem(at: fixture.url)
        } else {
            try Data([0xEF, 0xBB, 0xBF, 0xFF]).write(to: fixture.url, options: .atomic)
        }
        guard case .failure(let error) = document.saveIfNeeded() else {
            Issue.record("The first save must require recovery")
            return
        }
        let replacement = Data([0xEF, 0xBB, 0xBF, 0xFE])
        try replacement.write(to: fixture.url, options: .atomic)

        // Another save may detect the new bytes while the original prompt
        // stays open. That prompt still carries only the first save's error.
        guard case .failure(SaveError.fileUnreadable) = document.saveIfNeeded() else {
            Issue.record("The new bytes must also require recovery")
            return
        }
        #expect(throws: SaveError.self) { try document.recreateMissingFile(authorizedBy: error).get() }
        #expect(try Data(contentsOf: fixture.url) == replacement)
        #expect(document.text == "mine\n")
        #expect(document.isDirty)
    }

    @Test @MainActor
    func keepMineRetiresAnExternalSnapshotAlreadyReadByTheWatcher() async throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        try Data("theirs\n".utf8).write(to: fixture.url, options: .atomic)
        guard case .failure(SaveError.blockedByExternalConflict) = document.saveIfNeeded() else {
            Issue.record("The save must present the external version")
            return
        }
        var keepMine: Result<Void, Error>?
        document.onExternalSnapshotReadForTesting = { [weak document] in
            keepMine = document?.resolveConflictKeepingMine()
        }

        document.handleWatchEvent(.changed)
        let preparation = try #require(document.flushPendingExternalWrite())
        // The observer saves after the real disk read and before prepared
        // results are delivered. Await that delivery before checking the buffer.
        await preparation.value
        try #require(keepMine, "The watcher never read the external bytes").get()

        #expect(try Data(contentsOf: fixture.url) == Data("mine\n".utf8))
        #expect(document.text == "mine\n")
        #expect(document.pendingConflict == nil)
        #expect(!document.isDirty)
    }

    @Test(arguments: [false, true]) @MainActor
    func recreationOfUndecodableFileProtectsTheInspectedGeneration(replacedDuringSave: Bool) throws {
        let fixture = try Fixture(text: "before\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        try Data([0xEF, 0xBB, 0xBF, 0xFF]).write(to: fixture.url, options: .atomic)
        guard case .failure(let error as SaveError) = document.saveIfNeeded(), case .fileUnreadable = error else {
            Issue.record("the file must require explicit recovery")
            return
        }

        let external = Data("another writer's replacement\n".utf8)
        if replacedDuringSave {
            document.beforeSaveCommitForTesting = { try! external.write(to: fixture.url, options: .atomic) }
            guard case .failure(SaveError.blockedByExternalConflict) = document.recreateMissingFile(authorizedBy: error) else {
                Issue.record("Recreate File overwrote a replacement that arrived during saving")
                return
            }
            #expect(try Data(contentsOf: fixture.url) == external)
            #expect(document.isDirty)
        } else {
            try document.recreateMissingFile(authorizedBy: error).get()
            #expect(try Data(contentsOf: fixture.url) == Data("mine\n".utf8))
            #expect(!document.isDirty)
        }
    }

    @Test @MainActor
    func discardedEditsCannotReturnOnTheNextKeystroke() throws {
        let fixture = try Fixture(text: "saved\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "discard-me\n", actionName: "Paste"
        ))
        document.discardUnsavedChanges()
        #expect(document.text == "saved\n")
        #expect(!document.isDirty)
        #expect(document.replace(
            NSRange(location: document.storage.length, length: 0),
            with: "new\n", actionName: "Typing"
        ))
        try document.save()
        #expect(try Data(contentsOf: fixture.url) == Data("saved\nnew\n".utf8))
        document.close()
    }

    /// §6.4: indent/outdent renumber ordered lists automatically, and the
    /// renumbering lands in the SAME undo group as the indentation — one ⌘Z
    /// restores the original text exactly.
    @Test @MainActor
    func outdentingAnOrderedListRenumbersInOneUndoGroup() throws {
        let fixture = try Fixture(text: "1. one\n   1. child\n2. two\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)

        // Outdent the nested item: the raw edit only removes its indent.
        document.ensureParsedCurrent()
        let line = (document.text as NSString).lineRange(for: NSRange(location: 7, length: 0))
        let edits = ListEditing.indent(document.lastParse, lineRange: line, outdent: true)
        #expect(!edits.isEmpty)
        document.apply(edits, actionName: "Outdent", tidyRules: [.orderedListNumbers])

        #expect(document.text == "1. one\n2. child\n3. two\n",
                "the outdented list is renumbered automatically")

        // One undo step removes the renumber and the indent together.
        document.undoManager.undo()
        #expect(document.text == "1. one\n   1. child\n2. two\n")
        document.close()
    }

    /// The Discard composition, end to end: whatever implicit save work was
    /// already queued when the user pressed Discard must find a clean buffer
    /// afterwards and leave the declined bytes off disk.
    @Test @MainActor
    func lateImplicitSaveAfterDiscardWritesNothing() throws {
        let fixture = try Fixture(text: "on disk\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "declined\n", actionName: "Paste"
        ))
        let diskBefore = try Data(contentsOf: fixture.url)

        // The alert handler's action for "Discard Changes".
        document.discardUnsavedChanges()
        #expect(!document.isDirty)

        guard case .success = document.saveIfNeeded() else {
            Issue.record("a discarded buffer must read as clean to implicit saves")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == diskBefore,
                "the declined edits must not reach disk through any later save")
        document.close()
    }

    @Test @MainActor
    func byteOnlyExternalRewriteUpdatesFidelityBeforeSaving() throws {
        let fixture = try Fixture(text: "one\ntwo\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        let bomCRLF = Data([0xEF, 0xBB, 0xBF]) + Data("one\r\ntwo\r\n".utf8)
        try bomCRLF.write(to: fixture.url, options: .atomic)
        #expect(document.replace(
            NSRange(location: 0, length: 3), with: "ONE", actionName: "Replace"
        ))

        guard case .success = document.saveIfNeeded() else {
            Issue.record("a byte-only disk generation should reconcile without a content conflict")
            return
        }
        #expect(try Data(contentsOf: fixture.url) == Data([0xEF, 0xBB, 0xBF]) + Data("ONE\r\ntwo\r\n".utf8))
        document.close()
    }

    @Test(arguments: [false, true]) @MainActor
    func mixedLineEndingExternalEditPreservesConflictDetection(changesContent: Bool) async throws {
        let fixture = try Fixture(text: "original\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        #expect(document.replace(
            NSRange(location: 0, length: document.storage.length),
            with: "header\na", actionName: "Replace"
        ))
        let incoming = Data((changesContent ? "header\nab\r\n" : "header\na\r\n").utf8)
        try incoming.write(to: fixture.url, options: .atomic)
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        #expect(document.text == "header\na")
        #expect((document.pendingConflict != nil) == changesContent)
        if changesContent {
            guard case .failure = document.saveIfNeeded() else {
                Issue.record("an external content change must block saving")
                return
            }
        }
        #expect(try Data(contentsOf: fixture.url) == incoming)
    }

    @Test @MainActor
    func removingFinalNewlineIsARealUserEdit() throws {
        let fixture = try Fixture(text: "body\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        #expect(document.replace(NSRange(location: 4, length: 1), with: "", actionName: "Delete"))
        try document.save()
        #expect(try Data(contentsOf: fixture.url) == Data("body".utf8))
        document.close()
    }

    @Test @MainActor
    func cleanExternalFinalNewlineEditSurvivesTheNextSave() async throws {
        let fixture = try Fixture(text: "body\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        try Data("body".utf8).write(to: fixture.url, options: .atomic)
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        #expect(document.text == "body")
        #expect(!document.isDirty)
        document.replace(NSRange(location: 0, length: 4), with: "changed", actionName: "Typing")
        try document.save()
        #expect(try Data(contentsOf: fixture.url) == Data("changed".utf8))
    }

    @Test @MainActor
    func watcherDoesNotUndoALocalFinalNewlineEdit() async throws {
        let fixture = try Fixture(text: "body\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 4, length: 1), with: "", actionName: "Delete")
        try await completeExternalWrite(document) { document.handleExternalWrite() }
        #expect(document.text == "body")
        #expect(document.isDirty)
        #expect(document.pendingConflict == nil)
        try document.save()
        #expect(try Data(contentsOf: fixture.url) == Data("body".utf8))
    }

    @Test @MainActor
    func takingTheirsAdoptsRecoveryTextAndByteFidelity() throws {
        let fixture = try Fixture(text: "original\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        let incoming = Data([0xEF, 0xBB, 0xBF]) + Data("theirs\r\n".utf8)
        try incoming.write(to: fixture.url, options: .atomic)
        _ = document.saveIfNeeded()
        let conflict = try #require(document.pendingConflict)
        try FileManager.default.removeItem(at: fixture.url)
        document.resolveConflictTakingTheirs(conflict)
        #expect(try DocumentIO.encodedData(document.text, fidelity: document.fidelity) == incoming)
        document.replace(NSRange(location: 0, length: document.storage.length), with: "discard me\n", actionName: "Typing")
        document.discardUnsavedChanges()
        #expect(document.text == "theirs\n")
        #expect(!document.isDirty)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
    }

    @Test @MainActor
    func missingFileBarOffersOnlyWhatCanBeDone() throws {
        _ = NSApplication.shared
        let fixture = try Fixture(text: "mine\n")
        defer { fixture.remove() }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(fixture.url, mode: .live)
        func shownButtons() -> [String] {
            func buttons(in view: NSView) -> [String] {
                if view.isHidden { return [] }
                if let button = view as? NSButton { return button.imagePosition == .imageOnly ? [] : [button.title] }
                return view.subviews.flatMap(buttons)
            }
            return controller.conflictBar.map(buttons) ?? []
        }

        controller.showConflictBar("Changed on disk")
        #expect(shownButtons() == ["Review", "Keep Mine", "Take Theirs"])

        try FileManager.default.removeItem(at: fixture.url)
        controller.markdownDocument.handleWatchEvent(.removed)
        #expect(shownButtons() == ["Save a Copy…", "Recreate File"])

        // An unedited document still has to land on disk.
        let bar = try #require(controller.conflictBar)
        controller.conflictBarDidRequestRecreateFile(bar)
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "mine\n")
        #expect(controller.conflictBar == nil)
        #expect(controller.markdownDocument.presentationState.detail != "File missing")
    }

    @Test @MainActor
    func identicalRestoreClearsTheMissingFilePresentation() async throws {
        let fixture = try Fixture(text: "same\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        document.handleWatchEvent(.removed)
        #expect(document.presentationState.phase == .changedOnDisk)
        #expect(document.presentationState.detail == "File missing")

        try await completeExternalWrite(document) { document.handleWatchEvent(.restored) }
        #expect(document.presentationState == .neutral)
        document.close()
    }

    @Test(arguments: [false, true]) @MainActor
    func watcherReportsPermissionFailureUntilTheFileIsReadable(dirty: Bool) async throws {
        let fixture = try Fixture(text: "original\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        defer { document.close() }
        if dirty {
            document.replace(NSRange(location: 0, length: document.storage.length), with: "mine\n", actionName: "Typing")
        }
        let visible = document.text
        let diskHash = document.diskHash
        let path = fixture.url.path
        let manager = FileManager.default
        let permissions = try #require(manager.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: path) }
        guard case .unreadable(let error as CocoaError, nil) = document.inspectDiskState() else {
            Issue.record("The permission fixture must block reading while the path exists")
            return
        }
        #expect(error.code == .fileReadNoPermission)
        var saveFailures = 0
        document.onSaveFailure = { _ in saveFailures += 1 }

        try await completeExternalWrite(document) { document.handleWatchEvent(.changed) }
        #expect(document.presentationState.externalReadFailure != nil)
        #expect(document.text == visible)
        #expect(document.diskHash == diskHash)
        #expect(document.isDirty == dirty)
        #expect(document.pendingConflict == nil)
        #expect(saveFailures == 0)

        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        try await completeExternalWrite(document) { document.handleWatchEvent(.changed) }
        #expect(document.presentationState.externalReadFailure == nil)
        #expect(document.text == visible)
        #expect(document.isDirty == dirty)
        #expect(document.pendingConflict == nil)
        #expect(try String(contentsOf: fixture.url, encoding: .utf8) == "original\n")
    }

    @Test @MainActor
    func parsingAndOtherNonMutatingWorkNeverMarksDirty() throws {
        let fixture = try Fixture(text: "# Heading\n\nBody.\n")
        defer { fixture.remove() }
        let document = MarkdownDocument()
        try document.open(fixture.url)
        document.ensureParsedCurrent()
        document.markChangesReviewed()
        _ = document.restoredOffset()
        #expect(!document.isDirty)
        #expect(document.presentationState == .neutral)
        document.close()
    }

    @Test @MainActor
    func cleanExternalRewriteParsesAsynchronouslyAndRestoresAfterCommit() async throws {
        let document = MarkdownDocument()
        let original = "# One\n\nBody.\n"
        let incoming = "# One\n\n" + String(repeating: "A longer external paragraph.\n\n", count: 2_000)
        document.adopt(text: original, displayURL: nil)
        let reparsed = TestSignal()
        var incomingCommits = 0
        document.onReparse = { parsed, _ in
            if parsed.text == incoming {
                incomingCommits += 1
                reparsed.signal()
            }
        }

        document.applyExternalText(
            incoming,
            hunks: TextDiff.hunks(old: original, new: incoming)
        )
        #expect(document.text == incoming)
        #expect(document.lastParse.text != incoming, "the main actor must not synchronously parse a wholesale rewrite")

        try #require(await reparsed.wait(), "The external rewrite never committed")
        #expect(document.lastParse.text == incoming)
        #expect(incomingCommits == 1)
        document.close()
    }

    @Test @MainActor
    func localEditDuringExternalParseOwnsTheLatestRevision() async throws {
        let document = MarkdownDocument()
        let original = "# One\n\nBody.\n"
        let incoming = "# External\n\nBody.\n"
        document.adopt(text: original, displayURL: nil)
        let reparsed = TestSignal()
        document.onReparse = { parsed, _ in
            if parsed.text.hasSuffix("Local tail.\n") { reparsed.signal() }
        }
        document.applyExternalText(
            incoming,
            hunks: TextDiff.hunks(old: original, new: incoming)
        )
        #expect(document.replace(
            NSRange(location: document.storage.length, length: 0),
            with: "Local tail.\n",
            actionName: "Paste"
        ))

        try #require(await reparsed.wait(), "The latest local revision never committed")
        #expect(document.lastParse.text == document.text)
        #expect(document.text.hasSuffix("Local tail.\n"))
        #expect(document.isDirty)
        #expect(document.presentationState.provenance == "Paste")
        document.close()
    }
}

@MainActor
func completeExternalWrite(_ document: MarkdownDocument, trigger: () throws -> Void) async throws {
    let finished = TestSignal()
    let existingObserver = document.onExternalWriteActivity
    defer { document.onExternalWriteActivity = existingObserver }
    document.onExternalWriteActivity = { active in
        existingObserver?(active)
        if !active { finished.signal() }
    }
    try trigger()
    document.flushPendingExternalWrite()
    try #require(await finished.wait(), "External write reconciliation never finished")
}

private struct Fixture {
    let root: URL
    let url: URL

    init(text: String) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-document-trust-\(UUID().uuidString)", isDirectory: true)
        url = root.appendingPathComponent("note.md")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
