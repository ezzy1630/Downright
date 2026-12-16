import AppKit
import Foundation
import MarkdownRender
import Testing
@testable import DownrightApp

@MainActor
@Suite(.serialized)
struct CommandPaletteNavigationRegressionTests {
    @Test func closingASplitDocumentRemembersTheFocusedSelection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try openDocumentController(text: "Left and right", at: url)
        defer { controller.close() }
        controller.toggleSplitView()
        let right = try #require(controller.splitContainer?.textView)
        try #require(controller.window?.makeFirstResponder(right) == true)
        let selected = NSRange(location: 9, length: 5)
        right.setSourceSelectedRanges([selected])
        #expect(controller.primaryContainer.textView.sourceSelectedRange != selected)
        try #require(controller.documentWillClose())
        #expect(controller.markdownDocument.state.selectionLocation == selected.location)
        #expect(controller.markdownDocument.state.selectionLength == selected.length)
        #expect(controller.markdownDocument.state.splitViewEnabled)
    }

    @Test func sameDocumentHistoryKeepsTheOtherPaneAtItsOwnReadingPosition() async throws {
        let source = (0..<120).map { "Paragraph \($0) has text." }.joined(separator: "\n\n")
        let controller = DocumentWindowController(window: nil)
        let document = controller.markdownDocument
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: source)
        document.ensureParsedCurrent()
        let primary = MarkdownContainerView(storage: document.storage)
        primary.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        primary.layoutSubtreeIfNeeded()
        let active = primary.textView
        active.update(document: document.lastParse, dirty: .wholesale)
        let sibling = MarkdownContainerView(
            storage: document.storage, styleSheet: active.styleSheet, sharingPresentationOf: active)
        sibling.frame = primary.frame
        sibling.layoutSubtreeIfNeeded()
        sibling.textView.resizeToFitContent()
        controller.primaryContainer = primary
        controller.splitContainer = sibling

        let destination = (source as NSString).range(of: "Paragraph 55 ").location
        active.scroll(toOffset: (source as NSString).range(of: "Paragraph 25 ").location,
                      position: .top, animated: false)
        let original = active.topVisibleOffset
        controller.recordJump(to: destination, label: "Destination")
        active.scroll(toOffset: destination, position: .top, animated: false)
        let forward = active.topVisibleOffset
        sibling.textView.scroll(toOffset: (source as NSString).range(of: "Paragraph 85 ").location,
                                 position: .top, animated: false)
        let siblingLine = sibling.textView.topVisibleOffset
        let siblingY = sibling.scrollView.contentView.bounds.minY

        for (navigate, offset) in [(controller.goBack, original), (controller.goForward, forward)] {
            navigate()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let clip = primary.scrollView.contentView
            let rect = clip.convert(try #require(active.rect(forOffset: offset)), from: active)
            #expect(abs(rect.minY - clip.bounds.minY - RenderMetrics.verticalInset) < 1)
            #expect(sibling.textView.topVisibleOffset == siblingLine)
            #expect(abs(sibling.scrollView.contentView.bounds.minY - siblingY) < 0.5)
        }
    }

    @Test func inPlaceLinkReusesOpenDocumentWithoutChangingOriginHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = root.appendingPathComponent("A.md")
        let destination = root.appendingPathComponent("B.md")
        try Data("[Jump to B](B.md#target)\n".utf8).write(to: origin)
        try Data("# B\n\n## Target\n".utf8).write(to: destination)
        let app = AppDelegate()
        let a = DocumentWindowController()
        let b = DocumentWindowController()
        try a.open(origin, mode: .live)
        try b.open(destination, mode: .live)
        app.adopt(a)
        app.adopt(b)
        defer {
            a.documentWillClose()
            b.documentWillClose()
            a.close()
            b.close()
        }
        let history = a.jumpHistory.entries
        #expect(a.openInPlace(destination, fragment: "target") === b)
        #expect(a.markdownDocument.url == origin.resolvingSymlinksInPath())
        #expect(a.jumpHistory.entries == history)
        #expect(b.markdownDocument.url == destination.resolvingSymlinksInPath())
        #expect(b.jumpHistory.canGoBack)
    }

    @Test func openInPlaceReportsWhetherTheIntendedDestinationOpened() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("current.md")
        let destination = root.appendingPathComponent("destination.md")
        try Data("# Current\n".utf8).write(to: current)
        try Data("# Destination\n".utf8).write(to: destination)
        let controller = DocumentWindowController()
        try controller.open(current, mode: .source)
        defer { controller.close() }
        #expect(controller.openInPlace(root.appendingPathComponent("missing.md")) == nil)
        #expect(controller.markdownDocument.url == current.resolvingSymlinksInPath())
        #expect(controller.openInPlace(destination) === controller)
        #expect(controller.markdownDocument.url == destination.resolvingSymlinksInPath())
    }

    @Test func failedWorkspaceOpenDoesNotSelectDestinationRangeInPreviousDocument() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("current.md")
        try Data("# Current\n\nThe original document remains open.\n".utf8).write(to: current)
        let controller = DocumentWindowController()
        try controller.open(current, mode: .source)
        defer { controller.close() }
        let destinationRange = NSRange(location: 15, length: 5)
        let result = QuickOpenResult(
            id: "missing-heading", kind: .symbol, title: "Missing",
            action: .openAt(root.appendingPathComponent("missing.md"), destinationRange)
        )
        controller.commandPalette(CommandPaletteView(), didChoose: result)
        #expect(controller.markdownDocument.url == current.resolvingSymlinksInPath())
        #expect(controller.containerTextView.sourceSelectedRange != destinationRange)
    }

    @Test(arguments: [false, true])
    func successfulWorkspaceOpenSelectsHeadingInDestination(viaSymlink: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("current.md")
        let destination = root.appendingPathComponent("destination.md")
        try Data("# Current\n".utf8).write(to: current)
        try Data("# Destination\n\n## Target\n".utf8).write(to: destination)
        let controller = DocumentWindowController()
        try controller.open(current, mode: .source)
        defer { controller.close() }
        let range = NSRange(location: 15, length: 9)
        let target = viaSymlink ? root.appendingPathComponent("alias.md") : destination
        if viaSymlink { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: destination) }
        let result = QuickOpenResult(id: "heading", kind: .symbol, title: "Target", action: .openAt(target, range))
        controller.commandPalette(CommandPaletteView(), didChoose: result)
        #expect(controller.markdownDocument.url == destination.resolvingSymlinksInPath())
        #expect(controller.containerTextView.sourceSelectedRange == range)
    }
}
