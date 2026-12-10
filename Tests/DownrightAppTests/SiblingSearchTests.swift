import AppKit
import Foundation
import MarkdownRender
import Testing
@testable import DownrightApp

@MainActor
@Suite(.serialized)
struct SiblingSearchTests {
    @Test
    func typingRefreshesSiblingResults() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n\nNothing here.\n",
            "NOTES.md": "# Notes\n\nThe reactive needle is here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }

        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        #expect(controller.siblingSearchActive)
        #expect(results.query.isEmpty)
        #expect(!results.isSearching)

        bar.setQueryText("needle")

        #expect(await eventually {
            results.query == "needle"
                && !results.isSearching
                && results.hits.count == 1
        })
        #expect(results.hits.first?.url.lastPathComponent == "NOTES.md")
        #expect(controller.currentFindQuery.text == "needle")
    }

    @Test
    func aSlowOldQueryCannotReplaceNewerResults() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "OLD.md": "The old query lands here.\n",
            "NEW.md": "The new query lands here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        let gate = BlockingSearch(query: "old")
        defer { gate.release() }
        controller.siblingSearchSession.searchOverride = { query, sources, shouldCancel in
            gate.run(query, sources.map(\.url), shouldCancel)
        }

        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("old")
        #expect(await gate.waitUntilStarted())

        bar.setQueryText("new")
        // The keystroke retires the visible old result immediately, before
        // the debounced filesystem pass has a chance to begin.
        #expect(results.query == "new")
        #expect(results.hits.isEmpty)
        #expect(results.isSearching)
        #expect(await eventually { controller.currentFindQuery.text == "new" })

        gate.release()
        await drainSiblingSearchSession(controller)
        #expect(results.query == "new")
        #expect(!results.isSearching)
        #expect(results.hits.map(\.url.lastPathComponent) == ["NEW.md"])
    }

    @Test
    func closingTheInspectorInvalidatesAnInFlightSearch() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "BLOCKED.md": "The blocked query lands here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        let gate = BlockingSearch(query: "blocked")
        defer { gate.release() }
        controller.siblingSearchSession.searchOverride = { query, sources, shouldCancel in
            gate.run(query, sources.map(\.url), shouldCancel)
        }

        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("blocked")
        #expect(await gate.waitUntilStarted())

        controller.closeInspector(restoringFocus: false)
        #expect(!controller.siblingSearchActive)
        #expect(!results.isSearching)

        gate.release()
        await drainSiblingSearchSession(controller)
        #expect(results.hits.isEmpty)
    }

    @Test
    func replacingTheScannerInvalidatesOldDirectoryResults() async throws {
        let oldFixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "OLD.md": "The shared query belongs to the old directory.\n",
        ])
        let newFixture = try Fixture(files: [
            "CURRENT.md": "# Replacement\n",
            "NEW.md": "The shared query belongs to the new directory.\n",
        ])
        defer {
            oldFixture.remove()
            newFixture.remove()
        }

        let controller = try oldFixture.openController()
        defer { controller.close() }
        let gate = BlockingSearch(query: "shared")
        defer { gate.release() }
        controller.siblingSearchSession.searchOverride = { query, sources, shouldCancel in
            gate.run(query, sources.map(\.url), shouldCancel)
        }

        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("shared")
        #expect(await gate.waitUntilStarted())

        controller.scanner = SiblingScanner(
            documentURL: newFixture.current,
            extraDirectories: []
        )
        #expect(results.query == "shared")
        #expect(results.hits.isEmpty)
        #expect(results.isSearching)

        gate.release()
        await drainSiblingSearchSession(controller)
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["NEW.md"]
        })
    }

    @Test
    func inPlaceNavigationRefreshesTheVisibleSearchInTheNewDirectory() async throws {
        let oldFixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "OLD.md": "The shared query belongs to the old directory.\n",
        ])
        let newFixture = try Fixture(files: [
            "CURRENT.md": "# Replacement\n",
            "NEW.md": "The shared query belongs to the new directory.\n",
        ])
        defer {
            oldFixture.remove()
            newFixture.remove()
        }

        let controller = try oldFixture.openController()
        defer { controller.close() }
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("shared")
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["OLD.md"]
        })

        controller.openInPlace(newFixture.current)

        #expect(controller.inspectorHost?.selectedSection == .search)
        #expect(controller.siblingSearchActive)
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["NEW.md"]
        })
    }

    @Test
    func aSameScannerRescanRefreshesTheVisibleQuery() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "NOTES.md": "The live needle starts here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("needle")
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["NOTES.md"]
        })

        try fixture.write("The live needle moved here.\n", to: "ADDED.md")
        try fixture.write("No match remains in notes.\n", to: "NOTES.md")
        controller.scanner?.scan(synchronously: true, computeChanges: false)
        #expect(await eventually {
            !results.isSearching
                && results.searchedFileCount == 3
                && results.hits.map(\.url.lastPathComponent) == ["ADDED.md"]
        })

        try fixture.delete("ADDED.md")
        controller.scanner?.scan(synchronously: true, computeChanges: false)
        #expect(await eventually {
            !results.isSearching
                && results.searchedFileCount == 2
                && results.hits.isEmpty
        })
    }

    @Test
    func selectingAnotherInspectorStopsHiddenSiblingScans() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n\n- [ ] One task\n",
            "NOTES.md": "The hidden needle is nearby.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        let counter = CountingSearch()
        controller.siblingSearchSession.searchOverride = { query, sources, shouldCancel in
            counter.run(query, sources.map(\.url), shouldCancel)
        }
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("needle")
        #expect(await eventually { !results.isSearching && counter.count > 0 })
        await drainSiblingSearchSession(controller)
        let completedSearches = counter.count

        controller.toggleTaskPanel()
        #expect(controller.inspectorHost?.selectedSection == .tasks)
        #expect(!controller.siblingSearchActive)

        // Document edits eventually call this same Find refresh path. A hidden
        // sibling panel must not turn that local refresh into filesystem work.
        controller.runFind(controller.currentFindQuery, scrollToMatch: false)
        await drainSiblingSearchSession(controller)
        #expect(counter.count == completedSearches)
    }

    @Test
    func hidingSearchKeepsThePendingQueryForFindNextWithoutRestoringHighlights() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "old new\n\n- [ ] A task\n",
        ])
        defer { fixture.remove() }
        let controller = try fixture.openController()
        defer { controller.close() }
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let view = controller.primaryContainer.textView
        bar.setQueryText("old")
        #expect(await eventually { view.searchHits.count == 1 })

        bar.setQueryText("new")
        controller.toggleTaskPanel()
        #expect(controller.inspectorHost?.selectedSection == .tasks)
        #expect(view.searchHits.isEmpty)
        defer { controller.markdownDocument.discardUnsavedChanges() }
        #expect(controller.markdownDocument.replace(
            NSRange(location: 0, length: 0), with: "start ", actionName: "Insert prefix"
        ))
        controller.markdownDocument.ensureParsedCurrent()
        controller.advanceFind(forward: true)
        #expect(view.currentSearchHit == NSRange(location: 10, length: 3))
        #expect(view.searchHits.isEmpty)

        controller.showSiblingSearch()
        #expect(controller.findBar === bar)
        #expect(await eventually { view.searchHits == [NSRange(location: 10, length: 3)] })
        controller.closeInspector(restoringFocus: false)
        #expect(view.searchHits.isEmpty)
        #expect(view.currentSearchHit == nil)
    }

    @Test
    func aVisibleInspectorKeepsItsQueryButLosesItsSelectionOnADocumentHop() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "new outside\n\nold new selected\n",
            "OTHER.md": "new outside\n\nold new in another file\n",
        ])
        defer { fixture.remove() }
        let controller = try fixture.openController()
        defer { controller.close() }
        let selection = (controller.markdownDocument.text as NSString).range(of: "old new selected")
        controller.primaryContainer.textView.setSourceSelectedRanges([selection])
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let menu = bar.makeOptionsMenuForTesting()
        let option = try #require(menu.item(withTitle: "In Selection"))
        #expect(option.isEnabled)
        let action = try #require(option.action)
        #expect(NSApp.sendAction(action, to: option.target, from: option))
        #expect(bar.currentQuery.scope == selection)
        bar.setQueryText("old")
        #expect(await eventually { controller.findSession.count == 1 })

        bar.setQueryText("new")
        #expect(controller.openInPlace(fixture.url(named: "OTHER.md")) === controller)
        #expect(controller.findBar === bar)
        #expect(controller.currentFindQuery.text == "new")
        #expect(bar.currentQuery.scope == FindQuery.unavailableScope)
        #expect(controller.primaryContainer.textView.searchHits.isEmpty)
        let results = try #require(controller.searchResults)
        #expect(await eventually {
            results.query == "new" && !results.isSearching && !results.hits.isEmpty
        })
        #expect(controller.markdownDocument.text == "new outside\n\nold new in another file\n")
    }

    @Test
    func removingContextReactivatesTheRetainedSearch() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "NOTES.md": "The returning needle starts here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        controller.showSiblingSearch()
        let bar = try #require(controller.findBar)
        let results = try #require(controller.searchResults)
        bar.setQueryText("needle")
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["NOTES.md"]
        })

        let context = NSView()
        controller.installTrailing(context, title: "Document")
        #expect(controller.inspectorHost?.selectedSection == .context)
        #expect(!controller.siblingSearchActive)

        try fixture.write("No match remains in notes.\n", to: "NOTES.md")
        try fixture.write("The returning needle moved here.\n", to: "ADDED.md")
        controller.scanner?.scan(synchronously: true, computeChanges: false)

        controller.dismissTrailing(context)
        #expect(controller.inspectorHost?.selectedSection == .search)
        #expect(controller.siblingSearchActive)
        #expect(await eventually {
            !results.isSearching
                && results.hits.map(\.url.lastPathComponent) == ["ADDED.md"]
        })
    }

    @Test
    func anImmediateReopenOwnsAFreshFloatingSurface() throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "NOTES.md": "# Notes\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        controller.activeStyleSheet = StyleSheet(
            theme: ThemeStore.shared.current,
            appearance: NSApp.effectiveAppearance,
            reduceMotionOverride: false
        )
        controller.window?.makeKeyAndOrderFront(nil)

        controller.showSiblingSearch()
        let first = try #require(controller.floatingSurface)
        controller.closeInspector(restoringFocus: false)
        #expect(first.isDismissing)

        controller.showSiblingSearch()
        let reopened = try #require(controller.floatingSurface)
        #expect(reopened !== first)
        #expect(!reopened.isDismissing)
        #expect(controller.siblingSearchActive)

        // Settling the retired surface must not tear down the replacement.
        first.settleForTesting()
        #expect(controller.floatingSurface === reopened)
    }

    @Test
    func reopeningAfterOrdinaryFindReattachesRetainedResults() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "NOTES.md": "The returning needle is here.\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        controller.activeStyleSheet = StyleSheet(
            theme: ThemeStore.shared.current,
            appearance: NSApp.effectiveAppearance,
            reduceMotionOverride: true
        )
        controller.showSiblingSearch()
        let firstInspector = try #require(controller.searchInspector)
        let results = try #require(controller.searchResults)

        controller.showFindBar(replace: false)
        #expect(await eventually { firstInspector.superview == nil })
        #expect(controller.searchResults === results)

        controller.showSiblingSearch()
        let reopenedInspector = try #require(controller.searchInspector)
        #expect(reopenedInspector !== firstInspector)
        #expect(results.isDescendant(of: reopenedInspector))
    }

    @Test
    func anAlreadyCancelledSearchReadsNoFiles() throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "FIRST.md": "The cancellation needle is first.\n",
            "SECOND.md": "The cancellation needle is second.\n",
        ])
        defer { fixture.remove() }

        let hits = siblingSearch(
            FindQuery(text: "needle"),
            in: [fixture.url(named: "FIRST.md"), fixture.url(named: "SECOND.md")],
            shouldCancel: { true }
        )

        #expect(hits.isEmpty)
    }

    @Test
    func siblingHitsCarryParagraphContextHeadingAndLine() throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "NOTES.md": "# Notes\n\nFirst para needle\ncontinued line.\n\n- list needle item\n",
        ])
        defer { fixture.remove() }

        let hits = siblingSearch(FindQuery(text: "needle"), in: [fixture.url(named: "NOTES.md")])

        #expect(hits.count == 2)
        // Paragraph hits carry the whole paragraph as context, not one line.
        #expect(hits.first?.contextText.contains("First para needle") == true)
        #expect(hits.first?.contextText.contains("continued line.") == true)
        #expect(hits.first?.heading == "Notes")
        #expect(hits.first?.line == 3)
        // A list item's paragraph context is its content range, marker excluded.
        #expect(hits.last?.contextText == "list needle item")
        #expect(hits.last?.line == 6)
    }

    @Test
    func siblingSearchSkipsFilesOverThePerFileCap() throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "SMALL.md": "The needle is small.\n",
            "HUGE.md": String(repeating: "needle ", count: 600_000),
        ])
        defer { fixture.remove() }

        let hits = siblingSearch(
            FindQuery(text: "needle"),
            in: [fixture.url(named: "HUGE.md"), fixture.url(named: "SMALL.md")]
        )

        #expect(hits.map(\.url.lastPathComponent) == ["SMALL.md"])
    }

    @Test
    func siblingSearchCapsHitsPerFileAtTwenty() throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n",
            "MANY.md": String(repeating: "needle ", count: 25),
        ])
        defer { fixture.remove() }

        let hits = siblingSearch(FindQuery(text: "needle"), in: [fixture.url(named: "MANY.md")])

        #expect(hits.count == 20)
    }

    @Test
    func multiFileSearchEnforcesTheTotalCapWithoutLoadingSkippedFiles() {
        final class Counter: @unchecked Sendable { var loaded = 0 }
        let counter = Counter()
        let sources = (0..<11).map { index in
            MultiFileSearch.Source(
                url: URL(fileURLWithPath: "/tmp/downright-core-\(index).md"),
                fileID: "f\(index)",
                relativePath: "f\(index).md",
                displayName: "f\(index)",
                byteCount: 3 * 1_024 * 1_024,
                indexedHeadings: nil,
                loadText: {
                    counter.loaded += 1
                    return "needle"
                }
            )
        }

        let hits = MultiFileSearch.search(
            FindQuery(text: "needle"), sources: sources, limits: .sibling, context: .line
        ).hits

        // Ten 3 MB sources fit the 32 MB total; the eleventh is skipped
        // before its text is ever loaded.
        #expect(hits.count == 10)
        #expect(counter.loaded == 10)
    }

    @Test
    func multiFileSearchSkipsOversizedAndUnknownSizeSources() {
        let oversized = MultiFileSearch.Source(
            url: URL(fileURLWithPath: "/tmp/downright-big.md"),
            fileID: "big", relativePath: "big.md", displayName: "big",
            byteCount: 5 * 1_024 * 1_024, indexedHeadings: nil, loadText: { "needle" }
        )
        let unknown = MultiFileSearch.Source(
            url: URL(fileURLWithPath: "/tmp/downright-unknown.md"),
            fileID: "unknown", relativePath: "unknown.md", displayName: "unknown",
            byteCount: nil, indexedHeadings: nil, loadText: { "needle" }
        )

        let hits = MultiFileSearch.search(
            FindQuery(text: "needle"), sources: [oversized, unknown], limits: .sibling, context: .line
        ).hits

        #expect(hits.isEmpty)
    }

    @Test
    func multiFileLineContextUsesIndexedHeadingsAndTheContainingLine() {
        let text = "# Notes\n\nFirst para needle\ncontinued line.\n"
        let source = MultiFileSearch.Source(
            url: URL(fileURLWithPath: "/tmp/downright-notes.md"),
            fileID: "notes", relativePath: "notes.md", displayName: "notes",
            byteCount: Int64(text.utf8.count),
            indexedHeadings: [WorkspaceHeading(title: "Notes", range: NSRange(location: 0, length: 7), level: 1)],
            loadText: { text }
        )

        let hits = MultiFileSearch.search(
            FindQuery(text: "needle"), sources: [source], limits: .workspace(), context: .line
        ).hits

        #expect(hits.count == 1)
        #expect(hits.first?.contextText == "First para needle")
        #expect(hits.first?.line == 3)
        #expect(hits.first?.heading == "Notes")
    }

    @Test
    func timedOutFileContributesNoHitsInEitherContext() {
        // Shorten the bound so the timeout is deterministic (see the
        // Replace All outcome test); the suite is serialized and the
        // duration is restored on exit.
        let saved = FindEngine.maximumSearchDuration
        FindEngine.maximumSearchDuration = 0.05
        defer { FindEngine.maximumSearchDuration = saved }

        // Found at once, then stuck backtracking.
        let slowText = "foo " + String(repeating: "a", count: 30) + "!"
        func source(_ name: String, text: String) -> MultiFileSearch.Source {
            MultiFileSearch.Source(
                url: URL(fileURLWithPath: "/tmp/downright-\(name).md"),
                fileID: name,
                relativePath: "\(name).md",
                displayName: name,
                byteCount: Int64(text.utf8.count),
                indexedHeadings: nil,
                loadText: { text }
            )
        }
        // Slow file first: its partial prefix must contribute nothing, and
        // the scan must continue to the good file in both contexts (the
        // sibling panel's block context and the workspace line context go
        // through this same core).
        let sources = [source("slow", text: slowText), source("good", text: "foo foo")]
        for context in [MultiFileSearch.ContextStyle.blockOrLine, .line] {
            let outcome = MultiFileSearch.search(
                FindQuery(text: "foo|(a+)+$", isRegex: true), sources: sources, limits: .sibling, context: context
            )
            #expect(outcome.timedOutFileCount == 1)
            #expect(outcome.isPartial)
            #expect(outcome.hits.map(\.fileID) == ["good", "good"])
        }
    }

    @Test
    func aSkippedSlowFileIsNotReportedAsNoMatches() async {
        let saved = FindEngine.maximumSearchDuration
        FindEngine.maximumSearchDuration = 0.05
        defer { FindEngine.maximumSearchDuration = saved }

        let text = String(repeating: "a", count: 30) + "!"
        let session = MultiFileSearchSession()
        var outcome: MultiFileSearch.SearchOutcome?
        session.onUpdate = { outcome = $0 }
        session.start(
            query: FindQuery(text: "(a+)+$", isRegex: true),
            sources: [MultiFileSearch.Source(
                url: URL(fileURLWithPath: "/tmp/downright-slow.md"), fileID: "slow",
                relativePath: "slow.md", displayName: "slow",
                byteCount: Int64(text.utf8.count), indexedHeadings: nil, loadText: { text }
            )],
            limits: .sibling, context: .line
        )
        #expect(await eventually { outcome != nil })

        let panel = SearchResultsPanelView()
        panel.query = "(a+)+$"
        panel.isPartial = outcome?.isPartial ?? false
        panel.hits = outcome?.hits ?? []
        #expect(panel.accessibilityValue() as? String == L10n.tr("Search timed out"))
    }

    @Test
    func startingANewSearchCancelsThePreviousSearchToken() async {
        final class Gate: @unchecked Sendable {
            private let proceed = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var startedFlag = false
            var hasStarted: Bool { lock.withLock { startedFlag } }
            func block() {
                lock.withLock { startedFlag = true }
                _ = proceed.wait(timeout: .now() + 10)
            }
            func release() { _ = proceed.signal() }
        }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var loads = 0
            var value: Int { lock.withLock { loads } }
            func increment() { lock.withLock { loads += 1 } }
        }

        let gate = Gate()
        let secondLoads = Counter()
        func source(_ name: String, loadText: @escaping @Sendable () -> String?) -> MultiFileSearch.Source {
            MultiFileSearch.Source(
                url: URL(fileURLWithPath: "/tmp/downright-\(name).md"),
                fileID: name,
                relativePath: "\(name).md",
                displayName: name,
                byteCount: 10,
                indexedHeadings: nil,
                loadText: loadText
            )
        }
        // The first search blocks inside its first file; its second file
        // must never load once the restart cancels the first search's token
        // (the detached search checks the token between files).
        let blocking = source("blocking") {
            gate.block()
            return "needle"
        }
        let counting = source("counting") {
            secondLoads.increment()
            return "needle"
        }
        let quick = source("quick") { "needle" }

        let session = MultiFileSearchSession()
        let published = HitBox()
        session.onUpdate = { outcome in published.store(outcome.hits) }
        session.start(
            query: FindQuery(text: "needle"), sources: [blocking, counting],
            limits: .sibling, context: .line
        )
        #expect(await eventually { gate.hasStarted })

        session.start(
            query: FindQuery(text: "needle"), sources: [quick],
            limits: .sibling, context: .line
        )
        gate.release()

        #expect(await eventually { published.hits.count == 1 })
        #expect(published.hits.first?.fileID == "quick")
        // The superseded search was unblocked above; if its token were
        // still live it would load `counting` within milliseconds. Wait
        // for that observable load with a deadline (it exits as soon as a
        // load happens) and assert it never came.
        let countingLoaded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let deadline = ContinuousClock.now + .seconds(2)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5))
            timer.setEventHandler {
                MainActor.assumeIsolated {
                    let loaded = secondLoads.value > 0
                    if loaded || ContinuousClock.now >= deadline {
                        timer.cancel()
                        continuation.resume(returning: loaded)
                    }
                }
            }
            timer.resume()
        }
        #expect(!countingLoaded)
        #expect(secondLoads.value == 0)
    }

    @Test
    func supersededAsyncSearchDoesNotPublish() async {
        final class AppliedBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Bool?
            var applied: Bool? { lock.withLock { stored } }
            func store(_ applied: Bool) { lock.withLock { stored = applied } }
        }

        let session = FindSession()
        let box = AppliedBox()
        let large = String(repeating: "foo ", count: 50_000)
        session.updateAsync(query: FindQuery(text: "foo"), in: large, caret: 0) { applied in
            box.store(applied)
        }
        // Superseding cancels the first search's token and retires its
        // generation, so its completion reports not-applied and the newer
        // result is the one that lands.
        session.updateAsync(query: FindQuery(text: "bar"), in: "bar bar", caret: 0)
        #expect(await eventually { box.applied == false })
        #expect(await eventually { session.query.text == "bar" && session.matches.count == 2 })
    }

    @Test
    func cacheHitRetiresPendingAsyncSearchForOlderSnapshot() async {
        final class AppliedBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Bool?
            var applied: Bool? { lock.withLock { stored } }
            func store(_ applied: Bool) { lock.withLock { stored = applied } }
        }

        let session = FindSession()
        let appliedText = "foo foo"
        let appliedRanges = [
            NSRange(location: 0, length: 3),
            NSRange(location: 4, length: 3),
        ]
        session.update(query: FindQuery(text: "foo"), in: appliedText, caret: 0)
        #expect(session.matches == appliedRanges)

        // A pending search for a different snapshot must not apply after a
        // cache-hit update for the already-applied snapshot: the cache hit
        // retires the pending token and generation.
        let box = AppliedBox()
        let large = String(repeating: "foo ", count: 50_000)
        session.updateAsync(query: FindQuery(text: "foo"), in: large, caret: 0) { applied in
            box.store(applied)
        }
        let cacheHitBox = AppliedBox()
        session.updateAsync(
            query: FindQuery(text: "foo"), in: appliedText, caret: 0,
            preservingCurrentMatch: true
        ) { applied in
            cacheHitBox.store(applied)
        }
        #expect(await eventually { cacheHitBox.applied == true })
        #expect(await eventually { box.applied == false })
        #expect(session.query.text == "foo")
        #expect(await eventually { session.matches == appliedRanges })
    }

    @Test
    func asyncIssuanceNeverExposesThePreviousQueryMatches() async {
        let session = FindSession()
        let text = "foo bar foo"
        session.update(query: FindQuery(text: "foo"), in: text, caret: 0)
        #expect(session.matches.count == 2)

        // Issuing the async search for a new query exposes the new query
        // immediately; the old query's matches must already be gone, or a
        // single Replace in this window reuses the cached "foo" hit.
        session.updateAsync(query: FindQuery(text: "bar"), in: text, caret: 0)
        #expect(session.query.text == "bar")
        #expect(session.matches.isEmpty)

        // Replace re-derives from the live query instead of the stale cache.
        let edit = session.replacementEdit(in: text, template: "baz", caret: 0)
        #expect(edit?.range == NSRange(location: 4, length: 3))
        #expect(edit?.replacement == "baz")
        #expect(session.matches == [NSRange(location: 4, length: 3)])

        // And the async path on its own applies the new query's matches.
        let fresh = FindSession()
        let large = String(repeating: "needle ", count: 20_000)
        fresh.updateAsync(query: FindQuery(text: "needle"), in: large, caret: 0)
        #expect(fresh.matches.isEmpty)
        #expect(await eventually { fresh.matches.count == 20_000 })
    }

    @Test
    func replaceAllOutcomeDistinguishesTimedOutSearch() {
        switch FindEngine.replaceAllOutcome(in: "foo foo", query: FindQuery(text: "foo"), template: "bar") {
        case .edits(let edits):
            #expect(edits.map(\.replacement) == ["bar", "bar"])
        case .timedOut:
            Issue.record("small search must not time out")
        }
        #expect(FindEngine.replaceAllEdits(in: "foo foo", query: FindQuery(text: "foo"), template: "bar").count == 2)

        // Shorten the bound so the timeout path is deterministic: 600k
        // matches cannot enumerate within 50 ms on any machine.
        let saved = FindEngine.maximumSearchDuration
        FindEngine.maximumSearchDuration = 0.05
        defer { FindEngine.maximumSearchDuration = saved }
        let text = String(repeating: "foo ", count: 600_000)
        switch FindEngine.replaceAllOutcome(in: text, query: FindQuery(text: "foo"), template: "bar") {
        case .timedOut:
            break
        case .edits(let edits):
            Issue.record("timed-out search reported \(edits.count) edits")
        }
        // The legacy wrapper still maps the timeout to no edits.
        #expect(FindEngine.replaceAllEdits(in: text, query: FindQuery(text: "foo"), template: "bar").isEmpty)
    }

    @Test
    func ordinaryFindDoesNotStartSiblingSearch() async throws {
        let fixture = try Fixture(files: [
            "CURRENT.md": "# Current\n\nlocal needle\n",
            "NOTES.md": "sibling needle\n",
        ])
        defer { fixture.remove() }

        let controller = try fixture.openController()
        defer { controller.close() }
        controller.showFindBar(replace: false)
        let bar = try #require(controller.findBar)

        bar.setQueryText("needle")

        #expect(await eventually { controller.currentFindQuery.text == "needle" && controller.findSession.count == 1 })
        #expect(controller.findSession.count == 1)
        #expect(!controller.siblingSearchActive)
        #expect(controller.searchResults == nil)
    }
}

private struct Fixture {
    let root: URL
    let current: URL

    init(files: [String: String]) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-sibling-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, contents) in files {
            try Data(contents.utf8).write(to: root.appendingPathComponent(name))
        }
        current = root.appendingPathComponent("CURRENT.md")
    }

    @MainActor
    func openController() throws -> DocumentWindowController {
        let controller = DocumentWindowController()
        try controller.open(current, mode: .live)
        return controller
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func url(named name: String) -> URL {
        root.appendingPathComponent(name)
    }

    func write(_ contents: String, to name: String) throws {
        try Data(contents.utf8).write(to: url(named: name))
    }

    func delete(_ name: String) throws {
        try FileManager.default.removeItem(at: url(named: name))
    }
}

private final class BlockingSearch: @unchecked Sendable {
    private let blockedQuery: String
    private let proceed = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    private var hasStarted = false
    private var hasReleased = false

    init(query: String) {
        blockedQuery = query
    }

    func run(
        _ query: FindQuery,
        _ urls: [URL],
        _ shouldCancel: @escaping @Sendable () -> Bool
    ) -> [SearchHit] {
        let shouldBlock = stateLock.withLock {
            guard query.text == blockedQuery else { return false }
            hasStarted = true
            return true
        }
        if shouldBlock {
            // The folder scan can finish late and repeat the query, so every
            // pass waits; each one lets the next through.
            proceed.wait()
            proceed.signal()
        }
        return siblingSearch(query, in: urls, shouldCancel: shouldCancel)
    }

    @MainActor
    func waitUntilStarted() async -> Bool {
        await eventually {
            self.stateLock.withLock { self.hasStarted }
        }
    }

    func release() {
        let shouldSignal = stateLock.withLock {
            guard !hasReleased else { return false }
            hasReleased = true
            return true
        }
        if shouldSignal { proceed.signal() }
    }
}

private final class HitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SearchHit] = []

    var hits: [SearchHit] { lock.withLock { stored } }

    func store(_ hits: [SearchHit]) {
        lock.withLock { stored = hits }
    }
}

private final class CountingSearch: @unchecked Sendable {
    private let lock = NSLock()
    private var searches = 0

    var count: Int {
        lock.withLock { searches }
    }

    func run(
        _ query: FindQuery,
        _ urls: [URL],
        _ shouldCancel: @escaping @Sendable () -> Bool
    ) -> [SearchHit] {
        lock.withLock { searches += 1 }
        return siblingSearch(query, in: urls, shouldCancel: shouldCancel)
    }
}

/// The production sibling wiring, shared by the tests above: sibling file
/// sources through the one multi-file core with the sibling caps.
private func siblingSearch(
    _ query: FindQuery,
    in urls: [URL],
    shouldCancel: @escaping @Sendable () -> Bool = { false }
) -> [SearchHit] {
    MultiFileSearch.search(
        query,
        sources: urls.map(MultiFileSearch.siblingSource),
        limits: .sibling,
        context: .blockOrLine,
        shouldCancel: shouldCancel
    ).hits
}

@MainActor
private func drainSiblingSearchSession(_ controller: DocumentWindowController) async {
    await controller.siblingSearchSession.waitForIdleForTesting()
}

@MainActor
private func eventually(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    await waitForAppKitState("sibling search presentation", sourceLocation: sourceLocation, condition)
}
