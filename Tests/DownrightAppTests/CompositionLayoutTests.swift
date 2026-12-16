import AppKit
import MarkdownCore
import NativeUITestSupport
import Testing

@testable import DownrightApp
@testable import MarkdownRender

@Suite(.serialized)
@MainActor
struct CompositionLayoutTests {
    private static let composing = "介绍一下法律上的直接修复和替代修复是怎么规定的，怎么才算修复了。"
    private static let document = """
    # 认购碳汇的逻辑

    ## 三、替代性修复

    ### （一）前提

    如果认购碳汇能够成为一种替代性修复机制，那么必须**作为一种救济“生态环境损害”的方式，并且在直接修复责任无法履行时才采用**。因为环境法律责任包含人身财产损害和生态环境损害，显然认购碳汇与人身财产关系不大。

    2014年以来，生态环境司法倡导环境修复。2020年《解释》完善生态环境修复责任制度，催生认购碳汇。那个时候，认购碳汇的运用场景是盗伐林木，认购的钱可以用来种树，种了树就相当于修复了生态功能。一开始这只是法院认可、被告自愿的，没有成为机制化的承担责任方式。

    ### （二）到底能不能作为替代性修复（怎么才算能，能的条件）

    \(composing)

    替代性修复不能直接用，必须先直接修复，不能直接修复的才能替代修复。然后讲一下怎样才算“不能直接修复”（“无法完全修复”）。替代性修复的应用不能过宽。而且替代性修复的要求也很高。一言以蔽之，替代性修复不是避难所。

    那么**认购碳汇能不能算一种替代性修复**？碳汇的交易早就有了，而且一开始也不是用于实现替代性修复的。那么能不能够用认购碳汇来进行替代性修复？需满足法理条件：

    1. 无法直接修复为前提
    2. 合乎修复策略位序（先修复什么后修复什么），总而言之还是主张优先选择原位的同等类型和质量的生态服务功能
    3. 要确实能够直接救济生态环境，换言之要保证这个钱确实用来改善环境，要有配套的措施和方案

    上面条件都满足才可说：认购碳汇能作为替代性修复条件。

    ## 四、有了理论就对照实务开始打靶

    ### （一）认购碳汇在实务中的处理（处理得并不好）

    给了一些数据。大部分认购碳汇的案件都是福建的。所有都是一审案件，被告认购的都是森林碳汇。

    """

    private struct Row { let offset: Int; let frame: NSRect; let text: String }

    /// What TextKit would draw now. No layout is requested here.
    private func rows(in view: MarkdownTextView) -> [Row] {
        guard let layout = view.textLayoutManager,
              let viewport = layout.textViewportLayoutController.viewportRange else { return [] }
        var rows: [Row] = []
        layout.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else { return false }
            // A row TextKit has not laid out yet has no place on screen.
            guard fragment.state == .layoutAvailable else { return true }
            let offset = layout.offset(from: layout.documentRange.location, to: fragment.rangeInElement.location)
            let text = (fragment.textElement as? NSTextParagraph)?.attributedString.string ?? ""
            rows.append(Row(offset: offset, frame: fragment.layoutFragmentFrame, text: String(text.prefix(14))))
            return true
        }
        return rows
    }

    private func describe(_ rows: [Row]) -> String {
        rows.map { "\($0.offset) y=\(Int($0.frame.minY))–\(Int($0.frame.maxY)) \($0.text.debugDescription)" }
            .joined(separator: "\n")
    }

    private func check(_ ui: UIDriver, _ stage: String, displayed: Bool) {
        let rows = rows(in: ui.textView)
        if displayed { ui.check(rows.count >= 5, "\(stage): the page lost its rows\n\(describe(rows))") }
        for (upper, lower) in zip(rows, rows.dropFirst()) where lower.frame.minY < upper.frame.maxY - 1 {
            ui.check(false, "\(stage): \(lower.text) starts at \(lower.frame.minY), above the end of \(upper.text) at \(upper.frame.maxY)\n\(describe(rows))")
            return
        }
        let raw = rows.filter { $0.text.hasPrefix("#") }
        ui.check(raw.isEmpty, "\(stage): heading markers appeared in a paragraph nobody is editing\n\(describe(rows))")
    }

    /// Where the paragraphs around the caret sit on screen.
    private func positions(_ ui: UIDriver) throws -> [CGFloat] {
        let view = ui.textView
        let top = view.visibleRect.minY
        return try ["2014年", "（二）到底", "介绍一下", "替代性修复不能直接用", "那么**认购"].map { needle in
            let offset = try ui.range(of: needle).location
            return try #require(view.rect(forOffset: offset)).minY - top
        }
    }

    private func checkStill(_ ui: UIDriver, since before: [CGFloat], _ stage: String) throws {
        let now = try positions(ui)
        ui.check(zip(before, now).allSatisfy { abs($0 - $1) <= 1 }, "\(stage): the page moved from \(before) to \(now)")
    }

    @Test(arguments: [true, false])
    func pinyinKeepsParagraphsApart(displaysBetweenEvents: Bool) async throws {
        try await UIDriver.withDocument(Self.document) { ui in
            let view = ui.textView
            ui.window.setContentSize(NSSize(width: 1000, height: 715))
            ui.layout()
            let caret = try ui.range(of: Self.composing).upperBound
            view.scroll(toOffset: caret, position: .center, animated: false)
            view.setSourceSelectedRanges([NSRange(location: caret, length: 0)])
            ui.layout()
            let model = ui.controller.markdownDocument
            check(ui, "before", displayed: displaysBetweenEvents)
            let before = try positions(ui)
            let none = NSRange(location: NSNotFound, length: 0)
            for text in ["s", "sa", "saa", "saa s", "saas'd"] {
                view.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: none)
                if displaysBetweenEvents { view.prepareForDisplay() }
                check(ui, "typed \(text)", displayed: displaysBetweenEvents)
                try checkStill(ui, since: before, "typed \(text)")
                try await ui.wait(until: {
                    view.parsedDocument.text == model.text && model.lastCompletedParseRevision == model.revision
                }, "the parse of \(text)")
                if displaysBetweenEvents { view.prepareForDisplay() }
                check(ui, "parsed \(text)", displayed: displaysBetweenEvents)
                try checkStill(ui, since: before, "parsed \(text)")
                try #require(view.hasMarkedText())
            }
            view.insertText("撒旦", replacementRange: none)
            if displaysBetweenEvents { view.prepareForDisplay() }
            check(ui, "committed", displayed: displaysBetweenEvents)
            try await ui.wait(until: { view.parsedDocument.text == model.text }, "the committed parse")
            if displaysBetweenEvents { view.prepareForDisplay() }
            check(ui, "settled", displayed: displaysBetweenEvents)
            try checkStill(ui, since: before, "settled")
            #expect(model.text == Self.document.replacingOccurrences(of: Self.composing, with: Self.composing + "撒旦"))
        }
    }

    @Test(arguments: ["前 $x^2$ 后", "**粗体** [链接](https://example.com) 后"])
    func candidateLandsAtTheCaret(line: String) async throws {
        try await UIDriver.withDocument("# 标题\n\n\(line)\n\n末尾\n") { ui in
            let view = ui.textView
            let caret = try ui.range(of: line).upperBound
            view.setSourceSelectedRanges([NSRange(location: caret, length: 0)])
            ui.layout()
            let none = NSRange(location: NSNotFound, length: 0)
            for text in ["z", "zh", "zhong"] {
                view.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: none)
                try await ui.wait(until: { view.parsedDocument.text == ui.source }, "the parse")
                ui.check(ui.source.contains(line + text + "\n"), "\(text) landed in \(ui.source.debugDescription)")
            }
            view.insertText("中", replacementRange: none)
            ui.check(ui.source == "# 标题\n\n\(line)中\n\n末尾\n", "Committed \(ui.source.debugDescription)")
        }
    }

    private static let none = NSRange(location: NSNotFound, length: 0)

    @Test func candidateBesideAClosingMarkerStaysInsideIt() async throws {
        try await UIDriver.withDocument("**ab** tail\n") { ui in
            let view = ui.textView
            view.setSourceSelectedRanges([NSRange(location: 4, length: 0)], preservingEditCaret: true)
            view.handleSelectionChanged()
            ui.layout()
            try #require(view.sourceSelectedRange == NSRange(location: 4, length: 0))
            for text in ["z", "zh"] {
                view.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: Self.none)
                ui.check(view.sourceSelectedRange == NSRange(location: 4 + text.utf16.count, length: 0),
                         "\(text) left the caret at \(view.sourceSelectedRange)")
            }
            view.insertText("中", replacementRange: Self.none)
            view.insertText("!", replacementRange: Self.none)
            ui.check(ui.source == "**ab中!** tail\n", "Typed \(ui.source.debugDescription)")
        }
    }

    @Test func parsingLeavesACandidateInTheSecondPaneAlone() async throws {
        try await UIDriver.withDocument("abcdef\n\nTail\n") { ui in
            let split = MainMenu.commandItem(.splitView)
            try ui.input.sendAction(try #require(split.action), to: ui.controller, from: split)
            let view = try #require(ui.controller.splitContainer?.textView)
            ui.layout()
            try #require(ui.window.makeFirstResponder(view))
            view.focusSource(in: NSRange(location: 0, length: 6))
            view.setSourceSelectedRanges([NSRange(location: 0, length: 4)])
            view.setMarkedText("z", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.none)
            try await ui.wait(until: { view.parsedDocument.text == "zef\n\nTail\n" }, "the parse")
            ui.check(view.hasMarkedText() && view.sourceSelectedRange == NSRange(location: 1, length: 0),
                     "The parse selected \(view.sourceSelectedRange)")
        }
    }

    @Test func cancellingLeavesChangeMarksAlone() async throws {
        let source = "A changed line.\n\nTail\n"
        try await UIDriver.withDocument(source) { ui in
            let view = ui.textView
            let changes = ui.controller.markdownDocument.changes
            changes.apply(hunks: [ChangeHunk(kind: .modified, newRange: NSRange(location: 0, length: 15),
                                             oldRange: NSRange(location: 0, length: 12))],
                          newText: source, oldText: "An old line.\n\nTail\n")
            try #require(changes.count == 1)
            view.setSourceSelectedRanges([NSRange(location: 5, length: 0)])
            view.setMarkedText("z", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.none)
            view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: Self.none)
            ui.check(ui.source == source && !view.hasMarkedText(), "Cancelling left \(ui.source.debugDescription)")
            ui.check(changes.count == 1, "Cancelling dropped the change mark")
            view.setMarkedText("z", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.none)
            view.insertText("中", replacementRange: Self.none)
            ui.check(changes.count == 0, "Editing the line kept its change mark")
        }
    }

    @Test(arguments: [true, false])
    func textRemovedBeforeItsParseKeepsItsRendering(composes: Bool) async throws {
        try await UIDriver.withDocument("Before $x$ after.\n\nTail\n") { ui in
            let view = ui.textView
            let formula = NSRange(location: 7, length: 3)
            func isRendered() -> Bool {
                view.currentDisplayMap.substitutions.contains { !$0.isHidden && $0.sourceRange == formula }
            }
            view.setSourceSelectedRanges([NSRange(location: 14, length: 0)])
            view.handleSelectionChanged()
            try #require(isRendered())
            view.setSourceSelectedRanges([NSRange(location: 9, length: 0)])
            if composes {
                view.setMarkedText("z", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.none)
                view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: Self.none)
            } else {
                view.insertText("z", replacementRange: Self.none)
                view.deleteBackward(nil)
            }
            ui.check(ui.source == "Before $x$ after.\n\nTail\n", "Left \(ui.source.debugDescription)")
            view.setSourceSelectedRanges([NSRange(location: 14, length: 0)])
            view.handleSelectionChanged()
            try await ui.wait(until: isRendered, "the formula to draw again")
        }
    }
}
