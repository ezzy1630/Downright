import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@MainActor
@Suite(.serialized)
struct WorkspaceTests {
    @Test
    func policyAcceptsMarkdownAndSkipsHiddenBuildVendor() {
        let policy = WorkspaceIndexPolicy()
        #expect(policy.accepts(URL(fileURLWithPath: "/tmp/readme.md"), isDirectory: false))
        #expect(!policy.accepts(URL(fileURLWithPath: "/tmp/readme.txt"), isDirectory: false))
        #expect(!policy.accepts(URL(fileURLWithPath: "/tmp/.git"), isDirectory: true))
        #expect(!policy.accepts(URL(fileURLWithPath: "/tmp/vendor"), isDirectory: true))
        #expect(policy.accepts(URL(fileURLWithPath: "/tmp/docs"), isDirectory: true))
    }

    @Test
    func injectedIndexExtractsHeadingsFrontMatterAndLinks() async throws {
        let root = URL(fileURLWithPath: "/workspace")
        let file = root.appendingPathComponent("docs/guide.md")
        let source = "---\ntitle: Guide\n---\n\n# Guide\n\nSee [Home](../README.md) and [[Notes]].\n"
        let index = WorkspaceIndex(
            policy: WorkspaceIndexPolicy(readConcurrency: 2),
            enumerator: { _, _ in [file] },
            reader: { _ in (source, Int64(source.utf8.count)) }
        )
        let signal = WorkspaceSignal()
        index.onUpdate = { _ in signal.signal() }
        index.start(rootURL: root)
        await signal.wait()

        let entry = try #require(index.snapshot.entries.first)
        #expect(entry.relativePath == "docs/guide.md")
        #expect(entry.headings.first?.title == "Guide")
        #expect(entry.frontMatter.first?.key == "title")
        #expect(entry.links.count == 2)
        #expect(entry.links.first?.range == source.nsRange(of: "[Home](../README.md)"))
    }

    @Test
    func latestRevisionWinsWhenASecondScanStarts() async throws {
        let root = URL(fileURLWithPath: "/workspace")
        let first = root.appendingPathComponent("first.md")
        let gate = WorkspaceReadGate()
        let index = WorkspaceIndex(
            policy: WorkspaceIndexPolicy(),
            enumerator: { _, _ in [first] },
            reader: { url in
                if url == first { gate.wait() }
                return ("# \(url.lastPathComponent)", 10)
            }
        )
        var updates: [Int] = []
        index.onUpdate = { updates.append($0.revision) }
        index.start(rootURL: root)
        #expect(await gate.waitUntilBlocked())
        // A new scan has a new revision.  The old scan may finish later but
        // cannot publish its snapshot.
        index.start(rootURL: root.appendingPathComponent("second"))
        gate.release()
        for _ in 0..<100 where updates.isEmpty { await Task.yield() }
        #expect(updates == [2])
        #expect(index.snapshot.revision == 2)
    }

    @Test
    func indexEnforcesTotalByteBudget() async throws {
        let root = URL(fileURLWithPath: "/workspace")
        let first = root.appendingPathComponent("first.md")
        let second = root.appendingPathComponent("second.md")
        let index = WorkspaceIndex(
            policy: WorkspaceIndexPolicy(maximumTotalBytes: 10, readConcurrency: 2),
            enumerator: { _, _ in [first, second] },
            reader: { url in (url.lastPathComponent, 6) }
        )
        let signal = WorkspaceSignal()
        index.onUpdate = { _ in signal.signal() }
        index.start(rootURL: root)
        await signal.wait()

        #expect(index.snapshot.entries.count == 1)
        #expect(index.snapshot.entries.reduce(0) { $0 + $1.byteCount } <= 10)
        #expect(index.snapshot.skippedFiles == 1)
    }

    @Test
    func siblingUnseenStateUsesContentHash() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-sibling-hash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let current = root.appendingPathComponent("CURRENT.md")
        let sibling = root.appendingPathComponent("SIBLING.md")
        let original = "# Same\n"
        try Data(original.utf8).write(to: current)
        try Data(original.utf8).write(to: sibling)

        var state = DocumentStateStore.shared.state(for: sibling)
        state.lastSeenHash = SnapshotStore.hash(original)
        DocumentStateStore.shared.save(state, for: sibling)

        let scanner = SiblingScanner(documentURL: current, extraDirectories: [])
        #expect(scanner.siblings.count == 2)
        #expect(scanner.siblings.first(where: { $0.url.lastPathComponent == sibling.lastPathComponent })?.hasUnseenChanges == false)

        try Data("# Changed\n".utf8).write(to: sibling)
        scanner.scan(synchronously: true)
        #expect(scanner.siblings.first(where: { $0.url.lastPathComponent == sibling.lastPathComponent })?.hasUnseenChanges == true)
    }

    @Test
    func searchReturnsExactFileRangeAndContext() throws {
        let entry = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/readme.md"), relativePath: "readme.md",
            text: "# Intro\n\nShip the release.\n", headings: [WorkspaceHeading(title: "Intro", range: NSRange(location: 0, length: 7), level: 1)],
            frontMatter: [], links: [], byteCount: 28
        )
        let snapshot = WorkspaceIndexSnapshot(rootURL: URL(fileURLWithPath: "/workspace"), revision: 1, entries: [entry])
        let results = WorkspaceSearch.search(FindQuery(text: "release"), in: snapshot)
        let result = try #require(results.first)
        #expect(result.range == entry.text.nsRange(of: "release"))
        #expect(result.contextText == "Ship the release.")
        #expect(result.line == 3)
        #expect(result.heading == "Intro")
    }

    @Test
    func searchCapsHitsPerFileAtOneHundred() throws {
        let text = String(repeating: "needle ", count: 105)
        let entry = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/many.md"), relativePath: "many.md",
            text: text, headings: [], frontMatter: [], links: [], byteCount: Int64(text.utf8.count)
        )
        let snapshot = WorkspaceIndexSnapshot(rootURL: URL(fileURLWithPath: "/workspace"), revision: 1, entries: [entry])
        let results = WorkspaceSearch.search(FindQuery(text: "needle"), in: snapshot)
        #expect(results.count == 100)
    }

    @Test(arguments: [
        ("\n", "\n", false),
        ("\r\n", "\r\n", false),
        ("\r", "\r", false),
        ("\r\n", "\r", false),
        ("\r\n", "\r\n", true),
    ])
    func searchOpensTheExactWordAndLine(headingEnding: String, bodyEnding: String, utf16: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = root.appendingPathComponent("origin.md")
        let target = root.appendingPathComponent("target.md")
        try Data("# Origin\n".utf8).write(to: origin)

        let context = "The 🧪 needle remains."
        let source = "# Intro\(headingEnding)\(headingEnding)"
            + "## Target\(bodyEnding)Before\(bodyEnding)\(context)\(headingEnding)"
        let bytes: Data
        if utf16 {
            let body = try #require(source.data(using: .utf16LittleEndian))
            bytes = Data([0xFF, 0xFE]) + body
        } else {
            bytes = Data(source.utf8)
        }
        try bytes.write(to: target)

        let index = WorkspaceIndex(policy: WorkspaceIndexPolicy(maximumBytesPerFile: Int64(bytes.count)))
        let completed = TestSignal()
        index.onUpdate = { _ in completed.signal() }
        index.start(rootURL: root)
        try #require(await completed.wait())

        let entry = try #require(index.snapshot.entries.first { $0.relativePath == "target.md" })
        #expect(entry.byteCount == Int64(bytes.count))
        let results = WorkspaceSearch.search(FindQuery(text: "needle"), in: index.snapshot)
        try #require(results.count == 1)
        let result = results[0]
        #expect(result.line == 5)
        #expect(result.contextText == context)
        #expect(result.heading == "Target")

        let controller = DocumentWindowController()
        try controller.open(origin, mode: .source)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.orderFront(nil)
        controller.workspaceSidebar(WorkspaceSidebarView(), didSelect: result.url, range: result.range, inNewWindow: false)
        await drainTestMainQueue()

        let document = controller.markdownDocument.lastParse
        let selection = controller.containerTextView.sourceSelectedRange
        #expect(controller.markdownDocument.url == target.resolvingSymlinksInPath())
        #expect(selection == document.text.nsRange(of: "needle"))
        #expect(document.substring(selection) == "needle")
        #expect(document.line(at: selection.location) == result.line)
        #expect(document.range(ofLine: result.line) == result.contextRange)
        #expect(entry.headings.last?.range == document.headings.last?.range)
    }

    @Test
    func indexAndSearchEnforceFileByteBounds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target.md")
        let original = Data("# Notes\r\n\r\nneedle\r\n".utf8)
        var oversized = original
        oversized.append(0x20)
        try original.write(to: target)
        try oversized.write(to: root.appendingPathComponent("oversized.md"))

        let index = WorkspaceIndex(policy: WorkspaceIndexPolicy(maximumBytesPerFile: Int64(original.count)))
        let completed = TestSignal()
        index.onUpdate = { _ in completed.signal() }
        index.start(rootURL: root)
        try #require(await completed.wait())

        let snapshot = index.snapshot
        #expect(snapshot.entries.map(\.relativePath) == ["target.md"])
        #expect(snapshot.skippedFiles == 1)
        let query = FindQuery(text: "needle")
        #expect(WorkspaceSearch.search(query, in: snapshot).count == 1)

        try oversized.write(to: target)
        #expect(WorkspaceSearch.search(query, in: snapshot).isEmpty)
    }

    @Test
    func graphResolvesRelativeLinksAndBacklinks() throws {
        let root = URL(fileURLWithPath: "/workspace")
        let readme = WorkspaceIndexEntry(
            url: root.appendingPathComponent("README.md"), relativePath: "README.md", text: "", headings: [], frontMatter: [],
            links: [WorkspaceLink(destination: "docs/guide.md", range: NSRange(location: 0, length: 18), kind: .markdown)], byteCount: 0
        )
        let guide = WorkspaceIndexEntry(
            url: root.appendingPathComponent("docs/guide.md"), relativePath: "docs/guide.md", text: "", headings: [], frontMatter: [],
            links: [], byteCount: 0
        )
        let snapshot = WorkspaceIndexSnapshot(rootURL: root, revision: 1, entries: [readme, guide])
        let graph = WorkspaceLinkGraphBuilder.build(snapshot: snapshot)
        #expect(graph.unresolved.isEmpty)
        #expect(graph.linksTo(fileID: guide.id).count == 1)
        #expect(graph.linksTo(fileID: guide.id).first?.sourceFile == readme.id)
    }

    @Test
    func graphToleratesNormalizedPathCollisions() {
        // `normalize` folds backslashes to slashes and trims a leading `./`, so
        // `a\b.md` collides with `a/b.md` and `.x.md` with `x.md`.  The builder
        // used to trap on the first duplicate; it must instead prefer the
        // already-normalized path deterministically.
        let root = URL(fileURLWithPath: "/workspace")
        let slash = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/a/b.md"), relativePath: "a/b.md",
            text: "", headings: [], frontMatter: [], links: [], byteCount: 0
        )
        let backslash = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/a\\b.md"), relativePath: "a\\b.md",
            text: "", headings: [], frontMatter: [], links: [], byteCount: 0
        )
        let visible = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/x.md"), relativePath: "x.md",
            text: "", headings: [], frontMatter: [], links: [], byteCount: 0
        )
        let hidden = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/.x.md"), relativePath: ".x.md",
            text: "", headings: [], frontMatter: [], links: [], byteCount: 0
        )
        let source = WorkspaceIndexEntry(
            url: URL(fileURLWithPath: "/workspace/notes.md"), relativePath: "notes.md",
            text: "", headings: [], frontMatter: [],
            links: [
                WorkspaceLink(destination: "a/b.md", range: NSRange(location: 0, length: 6), kind: .markdown),
                WorkspaceLink(destination: "x.md", range: NSRange(location: 7, length: 4), kind: .markdown),
            ],
            byteCount: 0
        )
        let snapshot = WorkspaceIndexSnapshot(
            rootURL: root, revision: 1, entries: [slash, backslash, visible, hidden, source]
        )
        let graph = WorkspaceLinkGraphBuilder.build(snapshot: snapshot)
        let resolved = Set(graph.outgoing[source.id]?.compactMap(\.targetFile) ?? [])
        #expect(resolved.contains(slash.id))
        #expect(resolved.contains(visible.id))
        #expect(!resolved.contains(backslash.id))
        #expect(!resolved.contains(hidden.id))
        #expect(graph.unresolved.isEmpty)
    }

    @Test
    func treeGroupsFilesByRelativePathAndUsesFinderOrder() {
        let tree = WorkspaceTree(entries: [
            workspaceEntry("a.md"), workspaceEntry("Notes 10/日本語/intro.md"),
            workspaceEntry("Notes 2/日本語/page 10.md"), workspaceEntry("Notes 2/日本語/page 2.md"),
            workspaceEntry("Notes 2/about.md"),
        ])
        #expect(tree.roots.map(\.name) == ["Notes 2", "Notes 10", "a.md"])
        #expect(tree.roots[0].children.map(\.name) == ["日本語", "about.md"])
        #expect(tree.foldersByPath["Notes 2/日本語"]?.children.map(\.name) == ["page 2.md", "page 10.md"])
        #expect(tree.foldersByPath["Notes 10/日本語"]?.children.map(\.name) == ["intro.md"])
        #expect(WorkspaceTree(entries: []).roots.isEmpty)
    }

    @Test
    func outlineRestoresOpenAndClosedFoldersAfterRescan() throws {
        let view = WorkspaceSidebarView()
        let current = workspaceEntry("a/shared/current.md")
        let other = workspaceEntry("b/shared/other.md")
        view.selectedFileID = current.id
        view.entries = [current, other]
        let outline = view.outline
        let a = try #require(outline.item(atRow: 0) as? WorkspaceTree.Item)
        let b = try #require(outline.item(atRow: 3) as? WorkspaceTree.Item)
        let bChild = try #require(b.children.first)
        outline.collapseItem(a)
        outline.expandItem(b)
        outline.expandItem(bChild)

        view.entries = [current, other, workspaceEntry("b/shared/new.md")]
        let newA = try #require(outline.item(atRow: 0) as? WorkspaceTree.Item)
        let newB = try #require(outline.item(atRow: 1) as? WorkspaceTree.Item)
        let newAChild = try #require(newA.children.first)
        let newBChild = try #require(newB.children.first)
        #expect(newA.relativePath == "a")
        #expect(!outline.isItemExpanded(newA))
        #expect(newB.relativePath == "b")
        #expect(outline.isItemExpanded(newB))
        #expect(outline.isItemExpanded(newBChild))
        #expect(outline.selectedRow == -1)

        outline.expandItem(newA)
        #expect(outline.isItemExpanded(newAChild))
    }

    @Test
    func outlineRevealsCurrentFileWithoutRebuildingWhenSelectionChanges() throws {
        let view = WorkspaceSidebarView()
        view.frame.size = NSSize(width: 300, height: 250)
        view.layoutSubtreeIfNeeded()
        let first = workspaceEntry("a/current.md")
        let second = workspaceEntry("z/deep/next.md")
        view.selectedFileID = first.id
        view.entries = [first, second] + (0..<9_998).map {
            workspaceEntry("m\($0 / 200)/notes \($0).md")
        }
        let outline = view.outline
        let initialFolder = try #require(outline.item(atRow: 0) as? WorkspaceTree.Item)
        #expect(outline.isItemExpanded(initialFolder))
        #expect((outline.item(atRow: outline.selectedRow) as? WorkspaceTree.Item)?.entry?.id == first.id)
        let other = try #require(outline.item(atRow: outline.numberOfRows - 1) as? WorkspaceTree.Item)
        #expect(!outline.isItemExpanded(other))

        view.selectedFileID = second.id
        #expect((outline.item(atRow: 0) as? WorkspaceTree.Item) === initialFolder)
        #expect(outline.isItemExpanded(initialFolder))
        #expect(outline.isItemExpanded(other))
        #expect((outline.item(atRow: outline.selectedRow) as? WorkspaceTree.Item)?.entry?.id == second.id)
        #expect(outline.visibleRect.intersects(outline.rect(ofRow: outline.selectedRow)))

        view.selectedFileID = nil
        #expect(outline.selectedRow == -1)
    }

    @Test
    func automaticRootFollowsOnlyDocumentsOutsideItsFolder() {
        let root = WorkspaceRoot.forDocument(URL(fileURLWithPath: "/workspace/docs/start.md"))
        #expect(root.following(URL(fileURLWithPath: "/workspace/docs/sub/a.md")) == root)
        #expect(root.following(URL(fileURLWithPath: "/elsewhere/a.md")).url.path == "/elsewhere")
        #expect(root.following(URL(fileURLWithPath: "/workspace/docs-old/a.md")).url.path == "/workspace/docs-old")
        let chosen = WorkspaceRoot(url: root.url, isChosen: true)
        #expect(chosen.following(URL(fileURLWithPath: "/workspace/docs-old/a.md")) == chosen)
    }

    @Test
    func chosenFolderOutlivesThePanel() throws {
        _ = NSApplication.shared
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let docs = base.appendingPathComponent("docs", isDirectory: true)
        let chosen = base.appendingPathComponent("chosen", isDirectory: true)
        for folder in [docs, chosen] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        let file = docs.appendingPathComponent("a.md")
        try Data("# A\n".utf8).write(to: file)
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live)

        func reopenPanel() -> WorkspaceSidebarView {
            controller.removeWorkspaceSidebar()
            let panel = WorkspaceSidebarView()
            controller.workspaceSidebar = panel
            controller.workspaceIndex = WorkspaceIndex()
            controller.resetWorkspaceState(for: file)
            return panel
        }
        let first = reopenPanel()
        #expect(first.root == WorkspaceRoot(url: docs))
        controller.chooseWorkspaceFolder(chosen, in: first)
        let second = reopenPanel()
        #expect(second.root == WorkspaceRoot(url: chosen, isChosen: true))

        try FileManager.default.removeItem(at: chosen)
        controller.resetWorkspaceState(for: file)
        #expect(second.root == WorkspaceRoot(url: docs), "an open panel falls back too")
        #expect(reopenPanel().root == WorkspaceRoot(url: docs), "a deleted folder falls back to the document's own")
        controller.removeWorkspaceSidebar()
    }

    @Test
    func workspaceCommandBringsAHiddenPanelForward() throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try Data("# A\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live)

        controller.toggleWorkspaceSidebar()
        let panel = try #require(controller.workspaceSidebar)
        controller.inspectorHost?.select(.history)
        #expect(!controller.isInspectorShowing(.context))
        controller.toggleWorkspaceSidebar()
        #expect(controller.workspaceSidebar === panel)
        #expect(controller.isInspectorShowing(.context))
        controller.toggleWorkspaceSidebar()
        #expect(controller.workspaceSidebar == nil)
    }

    @Test
    func searchReportsNoMatchesOnlyAfterSearching() {
        let view = WorkspaceSidebarView()
        view.selectedTab = .search
        #expect(view.accessibilityValue() as? String == "")
        view.setSearchTextForTesting("missing")
        view.searchResults = []
        #expect(view.accessibilityValue() as? String == "No matches")
    }

    @Test
    func automaticRootUsesTheResolvedDirectoryForContainment() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let docs = base.appendingPathComponent("docs", isDirectory: true)
        let external = base.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("alias", isDirectory: true)
        let escape = docs.appendingPathComponent("escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: docs)
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: external)
        try Data().write(to: docs.appendingPathComponent("inside.md"))
        try Data().write(to: external.appendingPathComponent("outside.md"))

        let root = WorkspaceRoot(url: alias)
        #expect(root.following(docs.appendingPathComponent("inside.md")) == root)
        #expect(root.following(alias.appendingPathComponent("inside.md")) == root)
        #expect(root.following(escape.appendingPathComponent("outside.md")) == WorkspaceRoot(url: external))
    }

    @Test
    func sidebarShowsTreeSearchAndAccessibleRows() throws {
        let entry = workspaceEntry("docs/readme.md", heading: "Readme")
        let view = WorkspaceSidebarView()
        let delegate = RecordingWorkspaceDelegate()
        view.delegate = delegate
        view.selectedFileID = entry.id
        view.entries = [entry]
        let outline = view.outline
        #expect(outline.numberOfRows == 2)
        let folder = try #require(outline.item(atRow: 0))
        let file = try #require(outline.item(atRow: 1))
        let folderRow = try #require(view.outlineView(outline, rowViewForItem: folder))
        let cell = try #require(view.outlineView(outline, viewFor: nil, item: file))
        #expect(folderRow.accessibilityLabel() == "docs")
        #expect(cell.accessibilityLabel() == "readme.md. Readme")
        view.selectedTab = .search
        view.setSearchTextForTesting("readme")
        #expect(delegate.queries.first?.text == "readme")
        view.refreshSearch()
        #expect(delegate.queries.map(\.text) == ["readme", "readme"])
        #expect(view.accessibilityLabel() == "Workspace")
    }

    @Test
    func clearingWorkspaceSearchImmediatelyRemovesItsRows() {
        let view = WorkspaceSidebarView()
        let delegate = RecordingWorkspaceDelegate()
        view.delegate = delegate
        view.setSearchTextForTesting("needle")
        view.isSearchPartial = true
        view.searchResults = [SearchHit(
            fileID: "notes", url: URL(fileURLWithPath: "/workspace/notes.md"),
            relativePath: "notes.md", displayName: "notes", range: NSRange(location: 0, length: 6),
            contextRange: NSRange(location: 0, length: 6), contextText: "needle", line: 1, heading: nil
        )]

        view.setSearchTextForTesting("")

        #expect(view.searchResults.isEmpty)
        #expect(!view.isSearchPartial)
        #expect(delegate.queries.map(\.text) == ["needle", ""])
    }

    @Test
    func emptyWorkspaceQueryDoesNotReadIndexedFiles() {
        let source = MultiFileSearch.Source(
            url: URL(fileURLWithPath: "/workspace/notes.md"), fileID: "notes",
            relativePath: "notes.md", displayName: "notes", byteCount: 6, indexedHeadings: nil,
            loadText: {
                Issue.record("Cleared search read an indexed file")
                return "needle"
            }
        )
        let outcome = MultiFileSearch.search(FindQuery(), sources: [source], limits: .workspace(), context: .line)
        #expect(outcome.hits.isEmpty)
        #expect(!outcome.isPartial)
    }

}

private func workspaceEntry(_ path: String, heading: String? = nil) -> WorkspaceIndexEntry {
    WorkspaceIndexEntry(
        url: URL(fileURLWithPath: "/workspace/\(path)"), relativePath: path, text: "",
        headings: heading.map { [WorkspaceHeading(title: $0, range: NSRange(location: 0, length: 0), level: 1)] } ?? [],
        frontMatter: [], links: [], byteCount: 0
    )
}

private extension String {
    func nsRange(of value: String) -> NSRange {
        (self as NSString).range(of: value)
    }
}

@MainActor
private final class WorkspaceSignal {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didSignal = false

    func signal() {
        didSignal = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        if didSignal { return }
        await withCheckedContinuation { continuation = $0 }
    }
}

private final class WorkspaceReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private let blocked = TestSignal()
    private var released = false

    func wait() {
        condition.lock()
        blocked.signal()
        let deadline = Date().addingTimeInterval(5)
        while !released && condition.wait(until: deadline) {
            // The condition may wake spuriously; re-check the release flag.
        }
        condition.unlock()
    }

    func waitUntilBlocked() async -> Bool {
        await blocked.wait()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

@MainActor
private final class RecordingWorkspaceDelegate: WorkspaceSidebarViewDelegate {
    var queries: [FindQuery] = []

    func workspaceSidebar(_ view: WorkspaceSidebarView, didSelect url: URL, range: NSRange?, inNewWindow: Bool) {}
    func workspaceSidebar(_ view: WorkspaceSidebarView, didSearch query: FindQuery) { queries.append(query) }
    func workspaceSidebarDidRequestFolder(_ view: WorkspaceSidebarView) {}
}
