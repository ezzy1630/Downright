import Foundation
import Testing
@testable import DownrightApp

struct FindRegexRegressionTests {
    @Test func internalRegexErrorReportsIncompleteSearchAndRefusesReplaceAll() {
        let text = "ok " + String(repeating: "a", count: 10_000) + " tail"
        let query = FindQuery(text: #"(?:ok|(?:a?)++b|tail)"#, isRegex: true)
        let session = FindSession()
        session.update(query: query, in: text, caret: 0)
        #expect(session.matches == [NSRange(location: 0, length: 2)])
        #expect(session.isSearchTimedOut)
        #expect(session.statusText == L10n.tr("Search timed out"))
        switch FindEngine.replaceAllOutcome(in: text, query: query, template: "replacement") {
        case .timedOut: break
        case .edits(let edits): Issue.record("Incomplete search offered \(edits.count) replacements")
        }

        let sources = [("incomplete", text), ("complete", "okok")].map { name, contents in
            MultiFileSearch.Source(
                url: URL(fileURLWithPath: "/tmp/\(name).md"), fileID: name,
                relativePath: "\(name).md", displayName: name,
                byteCount: Int64(contents.utf8.count), indexedHeadings: nil, loadText: { contents }
            )
        }
        for context in [MultiFileSearch.ContextStyle.blockOrLine, .line] {
            let outcome = MultiFileSearch.search(query, sources: sources, limits: .sibling, context: context)
            #expect(outcome.timedOutFileCount == 1)
            #expect(outcome.hits.map(\.fileID) == ["complete", "complete"])
        }
    }

    @Test func replacementPreservesLookaroundCaptures() throws {
        let text = "foo bar foo baz"
        let query = FindQuery(text: #"(foo)(?= (bar|baz))"#, isRegex: true)
        let matches = FindEngine.matches(in: text, query: query)
        #expect(matches.count == 2)
        let first = try #require(matches.first)
        #expect(FindEngine.replacement(for: first, in: text, query: query, template: "$2:$1") == "bar:foo")
        let edits = FindEngine.replaceAllEdits(in: text, query: query, template: "$2:$1")
        #expect(edits.map(\.replacement) == ["bar:foo", "baz:foo"])
        #expect(edits.map(\.range) == matches)
    }

    @Test func replacementKeepsOriginalAnchorSemantics() throws {
        let text = "foo bar"
        let query = FindQuery(text: #"(foo$)|(foo)"#, isRegex: true)
        let match = try #require(FindEngine.matches(in: text, query: query).first)
        #expect(FindEngine.replacement(for: match, in: text, query: query, template: "$1/$2") == "/foo")
        #expect(FindEngine.replaceAllEdits(in: text, query: query, template: "$1/$2").first?.replacement == "/foo")
    }

    @Test func replacementPreservesSelectionScope() throws {
        let text = "outside foo bar outside"
        let query = FindQuery(text: #"^(foo)(?= bar$)"#, isRegex: true, scope: NSRange(location: 8, length: 7))
        let match = try #require(FindEngine.matches(in: text, query: query).first)
        #expect(FindEngine.replacement(for: match, in: text, query: query, template: "$1!") == "foo!")
        #expect(FindEngine.replaceAllEdits(in: text, query: query, template: "$1!").first?.replacement == "foo!")
    }

    @Test func wholeWordAppliesToEveryAlternativeWithoutShiftingCaptures() {
        let text = "foobar foo bar"
        let query = FindQuery(text: #"(foo)|(bar)"#, isRegex: true, wholeWord: true)
        #expect(FindEngine.matches(in: text, query: query) == [NSRange(location: 7, length: 3), NSRange(location: 11, length: 3)])
        #expect(FindEngine.replaceAllEdits(in: text, query: query, template: "$1/$2").map(\.replacement) == ["foo/", "/bar"])
    }

    @Test func literalReplacementLeavesDollarSignsAndBackslashesUntouched() {
        let query = FindQuery(text: "foo")
        #expect(FindEngine.replaceAllEdits(in: "foo foo", query: query, template: #"$1\bar"#).map(\.replacement) == [#"$1\bar"#, #"$1\bar"#])
    }
}

struct FindSessionReplacementTests {
    @Test func selectedReplacementUsesOriginalLookaroundCaptures() throws {
        let session = FindSession()
        let text = "foo bar foo baz"
        session.update(query: FindQuery(text: #"(foo)(?= (bar|baz))"#, isRegex: true), in: text, caret: 0)
        let first = try #require(session.replacementEdit(in: text, template: "$2:$1", caret: 0))
        #expect(first.range == NSRange(location: 0, length: 3))
        #expect(first.replacement == "bar:foo")
        session.advance(forward: true)
        let second = try #require(session.replacementEdit(in: text, template: "$2:$1", caret: 0))
        #expect(second.range == NSRange(location: 8, length: 3))
        #expect(second.replacement == "baz:foo")
    }

    @Test func selectedReplacementPreservesAnchoredSelectionScope() throws {
        let session = FindSession()
        let text = "outside foo bar outside"
        let query = FindQuery(text: #"^(foo)(?= bar$)"#, isRegex: true, scope: NSRange(location: 8, length: 7))
        session.update(query: query, in: text, caret: 0)
        let edit = try #require(session.replacementEdit(in: text, template: "$1!", caret: 0))
        #expect(edit.range == NSRange(location: 8, length: 3))
        #expect(edit.replacement == "foo!")
    }

    @Test func sameLengthEditRefreshesCapturesBeforeReplacement() throws {
        let session = FindSession()
        session.update(query: FindQuery(text: #"(foo)(?= (bar|baz))"#, isRegex: true), in: "foo bar", caret: 0)
        let edit = try #require(session.replacementEdit(in: "foo baz", template: "$2:$1", caret: 0))
        #expect(edit.range == NSRange(location: 0, length: 3))
        #expect(edit.replacement == "baz:foo")
    }

    @Test func deletingPrefixRefreshesFromTheLiveCaretRatherThanTheOldMatchOffset() throws {
        let session = FindSession()
        session.update(query: FindQuery(text: "foo"), in: "old foo tail foo", caret: 0)
        #expect(session.currentMatch?.location == 4)
        let edit = try #require(session.replacementEdit(in: "foo tail foo", template: "new", caret: 0))
        #expect(edit.range == NSRange(location: 0, length: 3))
        #expect(edit.replacement == "new")
    }

    @Test func canonicalUnicodeEqualityDoesNotReuseStaleSourceRanges() throws {
        let session = FindSession()
        let original = "[\u{e9}] tail"
        let edited = "[e\u{301}] tail"
        #expect(original == edited)
        session.update(query: FindQuery(text: #"\[(.*?)\]"#, isRegex: true), in: original, caret: 0)
        let edit = try #require(session.replacementEdit(in: edited, template: "$1", caret: 0))
        #expect(edit.range == NSRange(location: 0, length: 4))
        #expect(Array(edit.replacement.utf16) == Array("e\u{301}".utf16))
    }

    @Test func removedMatchAndClearedSessionProduceNoReplacement() {
        let session = FindSession()
        session.update(query: FindQuery(text: "foo"), in: "foo", caret: 0)
        #expect(session.replacementEdit(in: "bar", template: "new", caret: 0) == nil)
        #expect(session.matches.isEmpty)
        session.update(query: FindQuery(text: "foo"), in: "foo", caret: 0)
        session.clear()
        #expect(session.replacementEdit(in: "foo", template: "new", caret: 0) == nil)
    }

    @Test func changingQueryReplacesCachedMatchesAndKeepsLiteralTemplate() throws {
        let session = FindSession()
        session.update(query: FindQuery(text: "foo", isRegex: true), in: "foo bar", caret: 0)
        session.update(query: FindQuery(text: "bar"), in: "foo bar", caret: 0)
        let edit = try #require(session.replacementEdit(in: "foo bar", template: #"$1\tail"#, caret: 0))
        #expect(edit.range == NSRange(location: 4, length: 3))
        #expect(edit.replacement == #"$1\tail"#)
    }
}

/// Bounded and asynchronous searches: every match is found, a runaway pattern
/// stops, and superseded session updates are discarded.
@MainActor
struct FindSessionAsyncTests {
    @Test func replacementDuringPendingSearchUsesTheSameMatchAsItsCompletion() async throws {
        let text = "foo first\nfoo second"
        let query = FindQuery(text: "foo")
        let before = FindSession()
        let after = FindSession()
        before.updateAsync(query: query, in: text, caret: 10)
        after.updateAsync(query: query, in: text, caret: 10)

        // Async results can only publish on the main queue, so this Replace
        // runs before either result can land.
        let early = try #require(before.replacementEdit(in: text, template: "bar", caret: 0))
        try #require(await waitForAppKitState("async find result") { after.currentMatch != nil })
        let settled = try #require(after.replacementEdit(in: text, template: "bar", caret: 0))
        #expect(settled.range == NSRange(location: 10, length: 3))
        #expect(early.range == settled.range)
    }

    @Test
    func catastrophicPatternStopsInAShortDocument() {
        let text = String(repeating: "a", count: 30) + "!"
        let query = FindQuery(text: "(a+)+$", isRegex: true)
        #expect(FindEngine.outcomeMatches(in: text, query: query).timedOut)
        #expect(FindEngine.outcomeMatches(
            in: text, query: query, shouldCancel: { true }
        ).timedOut == false)
    }

    @Test func largeScopeSearchFindsEveryMatch() {
        let text = String(repeating: "foo ", count: 50_000)
        let query = FindQuery(text: "foo")
        #expect(FindEngine.matches(in: text, query: query).count == 50_000)
        #expect(FindEngine.outcomeMatches(in: text, query: query, limit: 100).ranges.count == 100)

        let session = FindSession()
        session.update(query: query, in: text, caret: 0)
        #expect(session.matches.count == 50_000)
        #expect(!session.isSearchTimedOut)
    }

    @Test func asyncUpdateAppliesItsResult() async {
        let session = FindSession()
        let text = String(repeating: "needle ", count: 20_000)
        session.updateAsync(query: FindQuery(text: "needle"), in: text, caret: 0)
        #expect(await waitForAppKitState("async find result") {
            session.matches.count == 20_000
        })
        #expect(!session.isSearchTimedOut)
    }

    @Test func cancelledAsyncResultCannotReplaceNewerResults() async {
        final class CompletionBox { var applied: Bool? }

        let session = FindSession()
        let box = CompletionBox()
        let large = String(repeating: "foo ", count: 50_000)
        session.updateAsync(query: FindQuery(text: "foo"), in: large, caret: 0) { applied in
            box.applied = applied
        }
        session.cancelPendingSearch()
        session.update(query: FindQuery(text: "bar"), in: "bar bar", caret: 0)
        #expect(session.matches.count == 2)

        // The abandoned worker's completion must land (as discarded)
        // without replacing the newer synchronous result.
        #expect(await waitForAppKitState("stale find completion") { box.applied == false })
        #expect(session.matches.count == 2)
        #expect(session.query.text == "bar")
    }
}
