import AppKit
import Testing
import MarkdownCore
@testable import MarkdownRender
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct EditingKeyReproTests {
    @Test("opening a large document keeps offscreen TextKit elements lazy")
    func openingLargeDocumentDoesNotMaterializeEveryParagraph() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-lazy-open-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = String(repeating: "A paragraph with **bold** text.\n\n", count: 3_000)
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.primaryContainer.textView.prepareForDisplay()
        let elements = controller.primaryContainer.textView.cachedLayoutElementCountForTesting
        print("LAZY_OPEN materialized elements: \(elements)")
        #expect(controller.markdownDocument.text == text)
        #expect(controller.primaryContainer.textView.sourceSelectedRange == NSRange(location: 0, length: 0))
        #expect(elements > 0)
        #expect(elements < 1_000)
    }

    @Test("derived UI and native drawing keep a large task document lazy")
    func largeTaskDocumentRemainsLazyAfterDerivedUIRefresh() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("downright-lazy-tasks-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (1...1_200).map {
            "## Section \($0)\n\nA paragraph with **bold**, `code`, and a [link](https://example.com).\n\n- [ ] Task \($0) café 😀\n- [x] Done\n\n"
        }.joined()
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.refreshDerivedUI()
        controller.primaryContainer.textView.prepareForDisplay()
        let elements = controller.primaryContainer.textView.cachedLayoutElementCountForTesting
        print("LAZY_TASK_OPEN materialized elements: \(elements)")
        #expect(elements > 0)
        #expect(elements < 1_000)
        #expect(controller.markdownDocument.text == text)
    }

    @discardableResult
    private func pumpMainRunLoop(
        until condition: () -> Bool,
        timeout: TimeInterval = 1
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .common, before: min(
                deadline, Date().addingTimeInterval(0.01)))
        }
        return condition()
    }

    private func makeController(text: String, file fileURL: URL) throws -> DocumentWindowController {
        try text.write(to: fileURL, atomically: true, encoding: .utf8)
        let controller = DocumentWindowController()
        try controller.open(fileURL, mode: .live)
        return controller
    }

    private func type(_ character: Character, into textView: NSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: String(character),
            charactersIgnoringModifiers: String(character),
            isARepeat: false,
            keyCode: 0
        )!
        textView.keyDown(with: event)
    }

    private func pressCommandA(into textView: NSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        )!
        textView.keyDown(with: event)
    }

    private func pressDelete(into textView: NSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: String(UnicodeScalar(NSDeleteCharacter)!),
            charactersIgnoringModifiers: String(UnicodeScalar(NSDeleteCharacter)!),
            isARepeat: false,
            keyCode: 51
        )!
        textView.keyDown(with: event)
    }

    private func pressOptionDelete(into textView: NSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.option],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: String(UnicodeScalar(NSDeleteCharacter)!),
            charactersIgnoringModifiers: String(UnicodeScalar(NSDeleteCharacter)!),
            isARepeat: false,
            keyCode: 51
        )!
        textView.keyDown(with: event)
    }

    @Test("opening a document does not select all text")
    func openingDocumentStartsWithCaretOnly() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproInitialSelection-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "# Title\n\nBody text.\n"
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.primaryContainer.textView)

        #expect(pumpMainRunLoop {
            controller.primaryContainer.textView.selectedRange().length == 0
        })
        #expect(controller.primaryContainer.textView.selectedRange().length == 0)
        #expect(controller.primaryContainer.textView.sourceSelectedRange.length == 0)
    }

    @Test("opening a second document clears the previous document selection")
    func openingSecondDocumentClearsPreviousSelection() throws {
        let firstURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproPreviousSelection-\(UUID().uuidString).md")
        let secondURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproNextSelection-\(UUID().uuidString).md")
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }
        let controller = try makeController(text: "# First\n\nold body\n", file: firstURL)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        pressCommandA(into: view)
        #expect(view.selectedRange().length > 0)

        try "# Second\n\nnew body\n".write(to: secondURL, atomically: true, encoding: .utf8)
        try controller.open(secondURL, mode: .live)

        #expect(pumpMainRunLoop {
            view.selectedRange().length == 0
                && controller.markdownDocument.state.selectionLength == 0
        })
        #expect(view.selectedRange().length == 0)
        #expect(view.sourceSelectedRange.length == 0)
    }

    @Test("a stale persisted Select All becomes a caret on reopen")
    func staleFullDocumentSelectionIsMigrated() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproStaleSelection-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "# Existing selection\n\nBody text.\n"
        try source.write(to: url, atomically: true, encoding: .utf8)

        var state = DocumentStateStore.shared.state(for: url)
        state.selectionLocation = 0
        state.selectionLength = (source as NSString).length
        DocumentStateStore.shared.save(state, for: url)

        let controller = DocumentWindowController()
        try controller.open(url, mode: .live)
        defer { controller.close() }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.primaryContainer.textView)

        #expect(pumpMainRunLoop {
            controller.primaryContainer.textView.selectedRange().length == 0
                && controller.markdownDocument.state.selectionLength == 0
        })
        #expect(controller.primaryContainer.textView.sourceSelectedRange.length == 0)
    }

    private func pressTab(into textView: NSTextView) {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        )!
        textView.keyDown(with: event)
    }

    @Test func typingThroughRealKeyDownMutatesDocument() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyRepro-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: "# Title\n\nBody text.\n", file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.primaryContainer.textView)
        let body = (controller.markdownDocument.text as NSString).range(of: "Body text.")
        controller.primaryContainer.textView.setSourceSelectedRanges([
            NSRange(location: body.location, length: 0)
        ])
        #expect(pumpMainRunLoop {
            controller.primaryContainer.textView.rect(forOffset: body.location) != nil
        })

        let before = controller.markdownDocument.text
        type("x", into: controller.primaryContainer.textView)
        type("y", into: controller.primaryContainer.textView)
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("xyBody text.") })

        #expect(controller.primaryContainer.textView.isEditable)
        #expect(controller.markdownDocument.text != before)
        #expect(controller.markdownDocument.text.contains("xyBody text."))
    }

    @Test("native undo and redo round-trip a rendered edit")
    func nativeUndoRedoRoundTripTyping() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproUndoRedo-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "# Title\n\nBody text.\n"
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let body = (source as NSString).range(of: "Body text.")
        view.setSourceSelectedRanges([NSRange(location: body.location, length: 0)])
        #expect(pumpMainRunLoop { view.rect(forOffset: body.location) != nil })

        type("x", into: view)
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("xBody text.") })
        #expect(controller.markdownDocument.undoManager.canUndo)

        controller.markdownDocument.undoManager.undo()
        #expect(pumpMainRunLoop { controller.markdownDocument.text == source })
        #expect(controller.markdownDocument.text == source)
        #expect(controller.markdownDocument.undoManager.canRedo)

        controller.markdownDocument.undoManager.redo()
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("xBody text.") })
        #expect(controller.markdownDocument.text.contains("xBody text."))
    }

    @Test(arguments: [
        ("- item|\n", "- item\n- |\n"),
        ("* item|\n", "* item\n* |\n"),
        ("+ item|\n", "+ item\n+ |\n"),
        ("3) item|\n", "3) item\n4) |\n"),
        ("1. first\n2. second|\n", "1. first\n2. second\n3. |\n"),
        ("- [x] done|\n", "- [x] done\n- [ ] |\n"),
        ("- [ ] |\n", "|\n"),
        ("- top\n  * nested|\n", "- top\n  * nested\n  * |\n"),
        ("- - nested|\n", "- - nested\n  - |\n"),
        ("> - quoted|\n", "> - quoted\n> - |\n"),
        ("- first\n- |\n", "- first\n|\n"),
        ("- parent\n  - child\n  - |\n", "- parent\n  - child\n- |\n"),
        ("> - first\n> - |\n", "> - first\n> |\n"),
        ("- ```\n  sample|\n  ```\n", "- ```\n  sample\n|\n  ```\n"),
        ("prose|\n", "prose\n|\n"),
        ("- first\n|\n", "- first\n\n|\n"),
    ])
    func returnContinuesListInOneUndoStep(input: String, expected: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("return-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = input.replacingOccurrences(of: "|", with: "")
        let caret = (input as NSString).range(of: "|").location
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }
        let view = controller.primaryContainer.textView
        view.setSourceSelectedRanges([NSRange(location: caret, length: 0)])

        view.insertNewline(nil)

        let document = controller.markdownDocument
        #expect(document.text == expected.replacingOccurrences(of: "|", with: ""))
        #expect(view.sourceSelectedRange == NSRange(location: (expected as NSString).range(of: "|").location, length: 0))
        document.undoManager.undo()
        #expect(document.text == source)
        #expect(!document.undoManager.canUndo)
    }

    @Test func returnUsesCurrentSourceAndLeavesMarkedTextToAppKit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("return-ime-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: "- ", file: url)
        defer { controller.close() }
        let view = controller.primaryContainer.textView
        view.setSourceSelectedRanges([NSRange(location: 2, length: 0)])
        view.insertText("item", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertNewline(nil)
        #expect(controller.markdownDocument.text == "- item\n- ")

        view.setMarkedText("変換", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(view.hasMarkedText())
        view.insertNewline(nil)
        #expect(controller.markdownDocument.text.components(separatedBy: "\n- ").count == 2)
        view.unmarkText()
    }

    @Test(arguments: [
        ("> - parent\n>   * ", "nested", "> - parent\n>   * nested\n>   * "),
        ("- ```\n  ", "- still code", "- ```\n  - still code\n"),
        ("", "7. new list", "7. new list\n8. "),
    ])
    func returnUsesLiveListContextWithPendingParse(source: String, typed: String, expected: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("return-pending-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }
        let view = controller.primaryContainer.textView
        view.setSourceSelectedRanges([NSRange(location: source.utf16.count, length: 0)])
        view.insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(view.parsedDocument.text != controller.markdownDocument.text)

        view.insertNewline(nil)

        #expect(controller.markdownDocument.text == expected)
    }

    @Test func returnInLargePlainParagraphDoesNotSynchronouslyParse() throws {
        let source = "Plain paragraph.\n\n" + String(repeating: "**Bold** and *italic* with `code`.\n\n", count: 4_000)
        let caret = NSRange(location: "Plain paragraph.".utf16.count, length: 0)

        func newlineCPUTime(usingReturn: Bool) throws -> UInt64 {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("return-large-\(UUID()).md")
            defer { try? FileManager.default.removeItem(at: url) }
            let controller = try makeController(text: source, file: url)
            defer { controller.close() }
            let view = controller.primaryContainer.textView
            view.setSourceSelectedRanges([caret])
            view.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
            try #require(view.parsedDocument.text != controller.markdownDocument.text)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            if usingReturn {
                view.insertNewline(nil)
            } else {
                view.performSourceEdit(range: view.sourceSelectedRange, replacement: "\n")
            }
            let elapsed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            #expect(controller.markdownDocument.text == source.replacingOccurrences(of: "Plain paragraph.", with: "Plain paragraph.!\n"))
            return elapsed
        }

        let parseStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let parsed = MarkdownParser.parse(source)
        let parseTime = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - parseStart
        try #require(parsed.root.children.count == 4_001)
        let newlineTime = try newlineCPUTime(usingReturn: false)
        let returnTime = try newlineCPUTime(usingReturn: true)
        print("RETURN_CPU_NS return=\(returnTime) newline=\(newlineTime) fullParse=\(parseTime)")
        #expect(returnTime < newlineTime + parseTime / 2,
                "Return used \(returnTime) ns of main-thread CPU, plain newline \(newlineTime) ns, full parse \(parseTime) ns")
    }

    @Test(arguments: [false, true])
    func undoBeforeTableRestoresRenderedTableWithoutChangingMode(continuesList: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-undo-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "- List item\n\n| Name | Value |\n| --- | --- |\n| Hello | World |\n\nDone.\n"
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }
        let view = controller.primaryContainer.textView
        let document = controller.markdownDocument
        let body = "| Hello | World |"
        let layout = try #require(view.textLayoutManager)

        func rendersTable(at offset: Int) -> Bool {
            let textKit = view.currentDisplayMap.textKitOffset(forSource: offset)
            guard let location = layout.location(layout.documentRange.location, offsetBy: textKit) else { return false }
            layout.ensureLayout(for: NSTextRange(location: location))
            guard let row = layout.textLayoutFragment(for: location) as? TableRowFragment else { return false }
            return row.overrideHeight.map { $0 > 0 } == true
        }

        let originalRow = (source as NSString).range(of: body).location
        #expect(rendersTable(at: originalRow))
        view.setSourceSelectedRanges([NSRange(location: "- List item".utf16.count, length: 0)])
        if continuesList {
            view.insertNewline(nil)
        } else {
            try #require(view.performSourceEdit(range: view.sourceSelectedRange, replacement: "\n"))
        }
        let edited = document.text
        let shiftedRow = (edited as NSString).range(of: body).location
        try document.save()
        if !continuesList { document.ensureParsedCurrent() }
        #expect(rendersTable(at: shiftedRow))

        document.undoManager.undo()
        try document.save()

        #expect(try Data(contentsOf: url) == Data(source.utf8))
        #expect(rendersTable(at: originalRow))

        document.undoManager.redo()
        #expect(document.text == edited)
        #expect(rendersTable(at: shiftedRow))
    }

    @Test func typingAtHeadingStartExtendsVisibleTitle() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproHeading-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: "# Title\n\nBody text.\n", file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.primaryContainer.textView)
        controller.primaryContainer.textView.setSourceSelectedRanges([
            NSRange(location: 0, length: 0)
        ])
        #expect(pumpMainRunLoop { controller.primaryContainer.textView.rect(forOffset: 0) != nil })

        type("x", into: controller.primaryContainer.textView)
        type("y", into: controller.primaryContainer.textView)
        #expect(pumpMainRunLoop { controller.markdownDocument.text.hasPrefix("# xyTitle") })

        #expect(controller.markdownDocument.text.hasPrefix("# xyTitle"))
    }

    @Test("Select All includes hidden Markdown before a replacement")
    func selectAllReplacesTheWholeSourceDocument() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproSelectAll-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "## Existing heading\n\nBody.\n"
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        pressCommandA(into: view)

        #expect(view.sourceSelectedRange == NSRange(
            location: 0, length: (source as NSString).length
        ))

        for character in "## xyzxyz" { type(character, into: view) }
        #expect(pumpMainRunLoop { controller.markdownDocument.text == "## xyzxyz" })

        #expect(controller.markdownDocument.text == "## xyzxyz")
        #expect(view.sourceSelectedRange == NSRange(location: 9, length: 0))
    }

    @Test("Select All stays source-wide when the live projection is fully elided")
    func selectAllSurvivesFullyElidedProjection() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproElidedSelectAll-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "A body with no heading is hidden at top-level zoom.\n"
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        view.setSourceSelectedRanges([NSRange(location: 0, length: 1)])
        view.zoomLevel = .h1
        #expect(view.textStorage?.attribute(.drElided, at: 0, effectiveRange: nil) != nil)

        pressCommandA(into: view)
        #expect(view.sourceSelectedRange == NSRange(
            location: 0, length: (source as NSString).length
        ))

        type("x", into: view)
        #expect(pumpMainRunLoop { controller.markdownDocument.text == "x" })
        #expect(controller.markdownDocument.text == "x")
    }

    @Test("Real key events keep the caret line fixed through the async parse")
    func typingKeepsCaretLineFixed() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproCamera-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (0..<50).map {
            "## Section \($0)\n\nParagraph \($0) stays on screen while the user types."
        }.joined(separator: "\n\n")
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let target = (text as NSString).range(of: "Paragraph 25")
        var caret = target.upperBound
        view.setSourceSelectedRanges([NSRange(location: caret, length: 0)])
        view.resizeToFitContent()
        view.scroll(toOffset: target.location, position: .center, animated: false)
        let clip = controller.primaryContainer.scrollView.contentView
        let screenY = try #require(view.rect(forOffset: caret)).minY - clip.bounds.origin.y

        for character in "abc" {
            type(character, into: view)
            caret += 1
            let currentY = try #require(view.rect(forOffset: caret)).minY - clip.bounds.origin.y
            #expect(abs(currentY - screenY) < 1, "the key event moved the caret line")
        }
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("abc") })
        controller.window?.layoutIfNeeded()
        let settledY = try #require(view.rect(forOffset: caret)).minY - clip.bounds.origin.y
        #expect(abs(settledY - screenY) < 1, "the parse commit moved the caret line")
    }

    @Test func deleteThroughRealKeyDownMutatesDocument() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproDel-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: "# Title\n\nBody text.\n", file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.primaryContainer.textView)
        let end = (controller.markdownDocument.text as NSString).length
        controller.primaryContainer.textView.setSourceSelectedRanges([
            NSRange(location: end, length: 0)
        ])
        #expect(pumpMainRunLoop {
            controller.primaryContainer.textView.rect(forOffset: end) != nil
        })

        let before = controller.markdownDocument.text
        pressDelete(into: controller.primaryContainer.textView)
        #expect(pumpMainRunLoop { controller.markdownDocument.text == "# Title\n\nBody text." })

        #expect(controller.primaryContainer.textView.isEditable)
        #expect(controller.markdownDocument.text != before)
        #expect(controller.markdownDocument.text == "# Title\n\nBody text.")
    }

    @Test("Option-Delete deletes the previous source word")
    func deleteWordThroughRealKeyDownMutatesDocument() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproWordDel-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "alpha beta gamma\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let gamma = (text as NSString).range(of: "gamma")
        view.setSourceSelectedRanges([NSRange(location: gamma.upperBound, length: 0)])
        #expect(pumpMainRunLoop { view.rect(forOffset: gamma.upperBound) != nil })

        pressOptionDelete(into: view)
        #expect(pumpMainRunLoop { controller.markdownDocument.text == "alpha beta \n" })

        #expect(controller.markdownDocument.text == "alpha beta \n")
        #expect(view.sourceSelectedRange == NSRange(location: gamma.location, length: 0))
    }

    @Test("word deletion keeps a wrapped caret line on screen", arguments: [50, 1_600], [false, true])
    func wordDeletionKeepsWrappedCaretLineFixed(sectionCount: Int, offsetsDocument: Bool) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("EditingKeyReproWordCamera-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (0..<sectionCount).map {
            "## Section \($0)\n\nParagraph \($0) "
                + String(repeating: "Some **formatted** words wrap onto another line. ", count: 12)
                + "delete these words here."
        }.joined(separator: "\n\n")
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }
        controller.showWindow(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let paragraph = (text as NSString).range(of: "Paragraph \(sectionCount / 2) ")
        let target = (text as NSString).range(
            of: "delete these words here.", options: [],
            range: NSRange(location: paragraph.location, length: (text as NSString).length - paragraph.location))
        var caret = target.upperBound - 1
        view.setSourceSelectedRanges([NSRange(location: caret, length: 0)])
        view.resizeToFitContent()
        view.scroll(toOffset: caret, position: .center, animated: false)
        view.prepareForDisplay()
        try #require(await waitForAppKitState("initial document layout repair") {
            view.pendingResizeRequestForTesting == nil
        })
        let clip = controller.primaryContainer.scrollView.contentView
        for _ in 0..<4 {
            view.scroll(toOffset: caret, position: .center, animated: false)
            view.prepareForDisplay()
        }
        if offsetsDocument {
            view.setFrameOrigin(NSPoint(x: view.frame.minX, y: view.frame.minY - 0.8))
        }
        let referenceRect = try #require(view.rect(forOffset: caret))
        let referenceClipY = clip.bounds.minY
        let screenY = clip.convert(referenceRect, from: view).minY - referenceClipY
        #expect(screenY >= 0 && screenY < clip.bounds.height)

        let document = controller.markdownDocument
        for _ in 0..<3 {
            let beforeRevision = document.revision
            pressOptionDelete(into: view)
            caret = view.sourceSelectedRange.location
            let immediateRect = try #require(view.rect(forOffset: caret))
            let immediateY = clip.convert(immediateRect, from: view).minY - clip.bounds.minY
            #expect(abs(immediateY - screenY) < 1,
                    "word deletion moved the caret line immediately; reference rect/clip: \(referenceRect.minY)/\(referenceClipY), current: \(immediateRect.minY)/\(clip.bounds.minY), edit anchor: \(String(describing: view.localEditViewportAnchor))")
            document.flushScheduledReparse()
            let settled = await waitForAppKitState("word deletion to commit and finish viewport repair") {
                document.lastCompletedParseRevision.map { $0 > beforeRevision } == true
                    && document.lastCompletedParseRevision == document.revision
                    && view.parsedDocument === document.lastParse
                    && view.pendingResizeRequestForTesting == nil
            }
            try #require(settled, """
                Stuck after word deletion: revision \(document.revision.rawValue) (before \(beforeRevision.rawValue)), \
                parsed \(String(describing: document.lastCompletedParseRevision)), \
                snapshot adopted \(view.parsedDocument === document.lastParse), \
                pending resize \(String(describing: view.pendingResizeRequestForTesting))
                """)
            let converged = view.parsedDocument.text == controller.markdownDocument.text
            #expect(converged,
                    "the edit never reached its parsed presentation; source revision=\(document.revision.rawValue), parsed revision=\(String(describing: document.lastCompletedParseRevision)), snapshot matches=\(view.parsedDocument === document.lastParse)")
            let settledRect = try #require(view.rect(forOffset: caret))
            let settledY = clip.convert(settledRect, from: view).minY - clip.bounds.minY
            #expect(abs(settledY - screenY) < 1,
                    "word deletion moved the caret line after parsing; reference rect/clip: \(referenceRect.minY)/\(referenceClipY), current: \(settledRect.minY)/\(clip.bounds.minY)")
        }
        #expect(controller.markdownDocument.text != text)
    }

    @Test("native word movement stays in source coordinates")
    func nativeWordMovementPreservesSourceCaret() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproWordMove-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "alpha beta gamma\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let gamma = (text as NSString).range(of: "gamma")
        view.setSourceSelectedRanges([NSRange(location: gamma.upperBound, length: 0)])
        #expect(pumpMainRunLoop { view.rect(forOffset: gamma.upperBound) != nil })

        view.moveWordBackward(nil)

        #expect(view.sourceSelectedRange == NSRange(location: gamma.location, length: 0))
    }

    @Test("split panes keep their own caret and viewport")
    func splitPanesKeepInteractionStateIndependent() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproSplit-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (0..<45).map {
            "## Section \($0)\n\nParagraph \($0) keeps the two editing surfaces readable."
        }.joined(separator: "\n\n")
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 1000, height: 640))
        controller.toggleSplitView()
        controller.window?.layoutIfNeeded()
        let primary = controller.primaryContainer.textView
        let split = try #require(controller.splitContainer?.textView)
        primary.resizeToFitContent()
        split.resizeToFitContent()

        let firstTarget = (text as NSString).range(of: "Section 10")
        let secondTarget = (text as NSString).range(of: "Section 35")
        primary.scroll(toOffset: firstTarget.location, position: .top, animated: false)
        split.scroll(toOffset: secondTarget.location, position: .top, animated: false)
        let primaryViewport = primary.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let splitSelection = NSRange(location: secondTarget.location + 3, length: 0)
        split.setSourceSelectedRanges([splitSelection])

        controller.markdownTextViewDidChangeSelection(split)
        controller.markdownTextViewDidScroll(split)

        #expect(split.sourceSelectedRange == splitSelection)
        #expect(primary.sourceSelectedRange != splitSelection)
        #expect(abs((primary.enclosingScrollView?.contentView.bounds.origin.y ?? 0) - primaryViewport) < 1)

        controller.window?.makeFirstResponder(split)
        let splitAnchor = split.captureViewportAnchor()
        controller.toggleSplitView()

        #expect(controller.splitContainer == nil)
        #expect(controller.window?.firstResponder === primary)
        #expect(primary.sourceSelectedRange == splitSelection)
        #expect(abs(primary.captureViewportAnchor(at: splitAnchor.offset).gap - splitAnchor.gap) < 1)
    }

    @Test("an external Unicode normalization preserves subsequent source positions")
    func normalizedExternalTextProjectsLaterSelection() {
        let before = "caf\u{e9}\nreader"
        let after = "cafe\u{301}\nreader"
        let positions = ExternalTextPositions(
            before: before as NSString, after: after as NSString,
            hunks: TextDiff.hunks(old: before, new: after)
        )
        #expect(positions.range((before as NSString).range(of: "reader")) == (after as NSString).range(of: "reader"))
    }

    @Test("deleting a repeated line leaves its caret at the edit")
    func deletingOneOfTwoIdenticalLinesKeepsTheCaretLocal() {
        let before = "Start\nRemoved section\n---\nKeep this paragraph.\n---\nEnd\n"
        let after = "Start\nKeep this paragraph.\n---\nEnd\n"
        let positions = ExternalTextPositions(
            before: before as NSString, after: after as NSString,
            hunks: TextDiff.hunks(old: before, new: after)
        )
        let caret = (before as NSString).range(of: "---").location + 1
        #expect(positions.offset(caret) == (after as NSString).range(of: "Keep").location)
    }

    /// The deferred-width case raced on 1x runners: layout settling moved the
    /// clip a point, and the width flush took that for a reader scroll. It
    /// lost about 4 runs in 10, so the journey repeats to catch it reliably.
    @Test("external insertion preserves each pane's selected occurrence and caret",
          arguments: [false, true], 0..<8)
    func externalInsertionPreservesBothPanes(rebuildsWidthAfterCommit: Bool, repetition: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReloadPanes-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (0..<45).map { "## Part \($0)\n\nRepeated text here.\n" }.joined(separator: "\n")
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }
        controller.showWindow(nil)
        controller.toggleSplitView()
        controller.window?.layoutIfNeeded()
        let left = controller.primaryContainer.textView
        let right = try #require(controller.splitContainer?.textView)
        let ns = text as NSString
        func paragraph(_ section: Int) -> Int {
            ns.range(of: "## Part \(section)\n\n").upperBound
        }
        let caret = NSRange(location: paragraph(9) + 5, length: 0)
        let selection = NSRange(location: paragraph(32), length: 8)
        left.setSourceSelectedRanges([caret])
        right.setSourceSelectedRanges([selection])
        left.scroll(toOffset: paragraph(7), position: .top, animated: false)
        right.scroll(toOffset: paragraph(30), position: .top, animated: false)
        let leftAnchor = left.captureViewportAnchor()
        let rightAnchor = right.captureViewportAnchor()
        let prefix = "New first paragraph.\n\n"
        let incoming = prefix + text
        controller.markdownDocument.applyExternalText(incoming, hunks: TextDiff.hunks(old: text, new: incoming))
        if rebuildsWidthAfterCommit {
            controller.markdownDocument.reparseNow()
            left.flushResponsiveMeasure()
            right.flushResponsiveMeasure()
        }
        try #require(await waitForAppKitState("external edit, split widths and both pane layouts") {
            controller.markdownDocument.lastParse.text == incoming && [left, right].allSatisfy {
                !$0.responsiveMeasurePendingForTesting && $0.pendingResizeRequestForTesting == nil
            }
        })
        #expect(left.sourceSelectedRange == NSRange(location: caret.location + prefix.utf16.count, length: 0))
        #expect(right.sourceSelectedRange == NSRange(location: selection.location + prefix.utf16.count, length: selection.length))
        for (view, anchor) in [(left, leftAnchor), (right, rightAnchor)] {
            let restored = view.captureViewportAnchor(at: anchor.offset + prefix.utf16.count)
            #expect(abs(restored.gap - anchor.gap) < 2)
        }
    }

    @Test("opening split view preserves the current reading position")
    func openingSplitViewPreservesCurrentReadingPosition() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproSplitOpen-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = (0..<60).map {
            "## Section \($0)\n\nParagraph \($0) keeps the split opening at the current reading position."
        }.joined(separator: "\n\n")
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 1000, height: 640))
        controller.window?.layoutIfNeeded()
        let primary = controller.primaryContainer.textView
        primary.resizeToFitContent()
        let target = (text as NSString).range(of: "Section 40").location
        primary.scroll(toOffset: target, position: .top, animated: false)
        let expected = primary.topVisibleOffset
        #expect(expected > 0)

        controller.toggleSplitView()
        controller.window?.layoutIfNeeded()
        let split = try #require(controller.splitContainer?.textView)
        split.resizeToFitContent()

        #expect(abs(split.topVisibleOffset - expected) < 8)
    }

    @Test("enabling path resolution warms the open document immediately")
    func enablingPathResolutionWarmsCurrentDocument() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproPathPreference-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("document.md")
        try Data("ready\n".utf8).write(to: root.appendingPathComponent("generated.md"))

        let original = Preferences.shared.values.resolvePathTokens
        Preferences.shared.update { $0.resolvePathTokens = false }
        defer { Preferences.shared.update { $0.resolvePathTokens = original } }
        let controller = try makeController(text: "`generated.md`", file: url)
        defer { controller.close() }
        let token = PathToken(rawPath: "generated.md")
        #expect(controller.pathResolver?.cachedResolution(for: token) == nil)

        Preferences.shared.update { $0.resolvePathTokens = true }
        let deadline = Date().addingTimeInterval(2)
        while controller.pathResolver?.cachedResolution(for: token) == nil,
              Date() < deadline {
            await Task.yield()
        }
        #expect(controller.pathResolver?.cachedResolution(for: token)?.exists == true)
    }

    @Test("Tab after live edits cannot stack fragments or move the camera")
    func tabAfterLiveEditsKeepsLayoutAndViewportStable() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproTab-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let sections = (0..<30).map {
            "## Section \($0)\n\nParagraph \($0) stays readable with **emphasis** and `code`."
        }.joined(separator: "\n\n")
        let text = "---\ntitle: Layout fixture\nauthor: Downright\n---\n\n# Title\n\nFirst sentence.\n\n\(sections)\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let target = (text as NSString).range(of: "Paragraph 15 stays readable")
        view.setSourceSelectedRanges([NSRange(location: target.upperBound, length: 0)])
        view.resizeToFitContent()
        let clip = controller.primaryContainer.scrollView.contentView
        view.scroll(toOffset: target.location, position: .center, animated: false)
        let expectedY = clip.bounds.origin.y
        #expect(expectedY > 100)

        type("x", into: view)
        pressDelete(into: view)
        view.insertNewline(nil)
        type("t", into: view)
        type("a", into: view)
        type("i", into: view)
        type("l", into: view)
        pressTab(into: view)
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("\ntail\t") })
        controller.window?.layoutIfNeeded()
        view.resizeToFitContent()

        #expect(abs(clip.bounds.origin.y - expectedY) < 2)
        #expect(controller.markdownDocument.text.contains("\ntail\t"))
        let layout = try #require(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        var frames: [NSRect] = []
        layout.enumerateTextLayoutFragments(
            from: layout.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            frames.append(fragment.layoutFragmentFrame)
            return true
        }
        for pair in zip(frames, frames.dropFirst()) {
            #expect(
                pair.1.minY + 0.5 >= pair.0.maxY,
                "layout fragments overlap: \(pair.0) then \(pair.1)"
            )
        }
    }

    @Test("Outline jumps materialize only the destination viewport")
    func outlineJumpDoesNotRetainFragmentsFromTheOldCamera() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproOutline-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let rows = (0..<16).map { "| Row \($0) | Value \($0) |" }.joined(separator: "\n")
        let padding = (0..<35).map {
            "## Section \($0)\n\nParagraph \($0) keeps enough content between navigation targets."
        }.joined(separator: "\n\n")
        let text = "# Title\n\n\(padding)\n\n## Tables\n\n| Name | Value |\n| --- | --- |\n\(rows)\n\n## End\n\nDone.\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        view.resizeToFitContent()
        let tables = (text as NSString).range(of: "## Tables").location
        view.scroll(toOffset: tables, position: .top, animated: false)

        let clip = controller.primaryContainer.scrollView.contentView
        let visible = clip.documentVisibleRect
        let layout = try #require(view.textLayoutManager)
        var visibleFrames: [NSRect] = []
        layout.enumerateTextLayoutFragments(
            from: layout.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            if fragment.layoutFragmentFrame.intersects(visible) {
                visibleFrames.append(fragment.layoutFragmentFrame)
            }
            return true
        }
        #expect(!visibleFrames.isEmpty)
        for pair in zip(visibleFrames, visibleFrames.dropFirst()) {
            #expect(
                pair.1.minY + 0.5 >= pair.0.maxY,
                "destination fragments overlap: \(pair.0) then \(pair.1)"
            )
        }
        #expect(view.topVisibleOffset >= tables - 4)
    }

    @Test("Heading commands preserve the caret camera")
    func headingCommandKeepsViewportStable() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproHeading-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let sections = (0..<35).map {
            "## Section \($0)\n\nParagraph \($0) keeps the page tall.\n\n### Detail \($0)\n\nBody."
        }.joined(separator: "\n\n")
        let text = "# Title\n\n\(sections)\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        let target = (text as NSString).range(of: "### Detail 20")
        view.setSourceSelectedRanges([NSRange(location: target.location + 5, length: 0)])
        view.resizeToFitContent()
        view.scroll(toOffset: target.location, position: .center, animated: false)
        let clip = controller.primaryContainer.scrollView.contentView
        let expectedScreenY = try #require(view.rect(forOffset: target.location)).minY
            - clip.bounds.origin.y

        #expect(controller.perform(.promoteHeading))
        #expect(pumpMainRunLoop { controller.markdownDocument.text.contains("## Detail 20") })
        controller.window?.layoutIfNeeded()

        let actualScreenY = try #require(view.rect(forOffset: target.location)).minY
            - clip.bounds.origin.y
        #expect(abs(actualScreenY - expectedScreenY) < 2)
        #expect(controller.markdownDocument.text.contains("## Detail 20"))
    }

    @Test("Rendered heading picker commits in place before the next frame")
    func headingPickerKeepsClickedHeadingFixed() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproHeadingPicker-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let sections = (0..<35).map {
            "## Section \($0)\n\nParagraph \($0) keeps the page tall."
        }.joined(separator: "\n\n")
        let text = "# Title\n\n\(sections)\n"
        let controller = try makeController(text: text, file: url)
        defer { controller.close() }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 900, height: 640))
        controller.window?.layoutIfNeeded()
        let view = controller.primaryContainer.textView
        view.resizeToFitContent()
        let headingIndex = try #require(
            controller.markdownDocument.lastParse.headings.firstIndex { $0.title == "Section 20" }
        )
        let offset = controller.markdownDocument.lastParse.headings[headingIndex].range.location
        view.scroll(toOffset: offset, position: .center, animated: false)
        let clip = controller.primaryContainer.scrollView.contentView
        let before = try #require(view.rect(forOffset: offset)).minY - clip.bounds.origin.y

        controller.markdownTextView(view, didRequestHeadingLevel: 3, headingIndex: headingIndex)
        controller.window?.layoutIfNeeded()

        #expect(controller.markdownDocument.lastParse.headings[headingIndex].level == 3)
        let after = try #require(view.rect(forOffset: offset)).minY - clip.bounds.origin.y
        #expect(abs(after - before) < 2, "the picker moved its clicked heading")
    }

    @Test("An IME candidate owns its selection and a commit at EOF keeps the new caret",
          arguments: [RenderMode.live, .source])
    func markedTextAtEndOfFile(mode: RenderMode) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("candidate-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "# 标题\n\n**中文**: "
        let controller = try makeController(text: source, file: url)
        defer { controller.close() }
        controller.applyMode(mode)
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        view.configuration.typewriterScrolling = true
        view.setSourceSelectedRanges([NSRange(location: source.utf16.count, length: 0)])
        let unspecified = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("zhong", selectedRange: NSRange(location: 0, length: 5), replacementRange: unspecified)
        try #require(view.hasMarkedText())
        let board = NSPasteboard(name: .init("Downright.IME.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("other", forType: .string)
        view.cutSelection(to: board)
        view.applyPaste(mode: .smart, from: board)
        #expect(board.string(forType: .string) == "other")
        #expect(controller.markdownDocument.text == source + "zhong")
        #expect(view.inFlightScrollDestinationAnchor() == nil)
        view.insertText("中", replacementRange: view.markedRange())
        view.unmarkText()
        try #require(!view.hasMarkedText())
        #expect(controller.markdownDocument.text == source + "中")
        #expect(view.sourceSelectedRange == NSRange(location: source.utf16.count + 1, length: 0))
        controller.markdownDocument.ensureParsedCurrent()
        view.insertText("。", replacementRange: unspecified)
        #expect(controller.markdownDocument.text == source + "中。")
    }

    @Test("IME marked text owns a valid undo group")
    func markedTextUsesValidUndoGrouping() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EditingKeyReproIME-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = try makeController(text: "# 入力\n\nBody\n", file: url)
        defer { controller.close() }
        let view = controller.primaryContainer.textView
        controller.window?.makeFirstResponder(view)
        view.setSourceSelectedRanges([NSRange(location: 7, length: 0)])

        // NSTextView raises an Objective-C exception when its private marked-
        // text undo registration runs without a group. Reaching the assertions
        // is therefore the regression proof for the crash boundary.
        view.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: view.sourceSelectedRange
        )
        #expect(view.hasMarkedText())
        #expect(controller.markdownDocument.text.contains("かな"))
        view.unmarkText()
        #expect(!view.hasMarkedText())
    }
}
