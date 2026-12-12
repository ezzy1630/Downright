import AppKit
import MarkdownCore
import MarkdownRender
import Testing

@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct ChangeReviewTests {
    private func mark(_ kind: ChangeKind, at location: Int, length: Int = 10) -> ChangeTracker.Mark {
        ChangeTracker.Mark(kind: kind, range: NSRange(location: location, length: length))
    }

    @Test("Marks are counted by the kind of change they are")
    func countsByKind() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [
                mark(.inserted, at: 0),
                mark(.inserted, at: 20),
                mark(.modified, at: 40),
                mark(.deleted, at: 60),
            ],
            documentLength: 100
        )
        #expect(summary.added == 2)
        #expect(summary.rewritten == 1)
        #expect(summary.removed == 1)
        #expect(summary.total == 4)
    }

    @Test("An empty write summarises to nothing")
    func emptySummary() {
        let summary = ChangeSummaryBarView.Summary(marks: [], documentLength: 100)
        #expect(summary.total == 0)
        #expect(summary.positions.isEmpty)
        #expect(summary.headline == "Updated on disk")
        #expect(summary.distributionDescription == nil)
    }

    @Test("A single kind reads as a sentence, several read as a breakdown")
    func headlineWording() {
        let added = ChangeSummaryBarView.Summary(marks: [mark(.inserted, at: 0)], documentLength: 100)
        #expect(added.headline == "1 passage added")

        let rewritten = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 0), mark(.modified, at: 10)],
            documentLength: 100
        )
        #expect(rewritten.headline == "2 passages rewritten")

        let mixed = ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 0), mark(.modified, at: 10), mark(.deleted, at: 20)],
            documentLength: 100
        )
        #expect(mixed.headline == "1 added · 1 rewritten · 1 removed")
    }

    @Test("A kind with no changes is left out of the breakdown")
    func headlineOmitsEmptyKinds() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 0), mark(.deleted, at: 50)],
            documentLength: 100
        )
        #expect(summary.headline == "1 added · 1 removed")
        #expect(!summary.headline.contains("rewritten"))
    }

    @Test("Positions are the midpoint of each change as a fraction of the document")
    func positionsAreNormalisedMidpoints() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 0, length: 20)],
            documentLength: 100
        )
        #expect(summary.positions.count == 1)
        #expect(abs(summary.positions[0].fraction - 0.1) < 0.0001)
        #expect(summary.positions[0].kind == .inserted)
    }

    @Test("Positions are sorted into document order")
    func positionsAreSorted() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 80), mark(.modified, at: 10), mark(.deleted, at: 45)],
            documentLength: 100
        )
        let fractions = summary.positions.map(\.fraction)
        #expect(fractions == fractions.sorted())
    }

    @Test("A change beyond the end of the document clamps into range")
    func positionsClamp() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 500, length: 10)],
            documentLength: 100
        )
        #expect(summary.positions[0].fraction == 1)
    }

    @Test("An empty document yields counts but no positions", arguments: [0, -1])
    func emptyDocumentHasNoPositions(_ length: Int) {
        let summary = ChangeSummaryBarView.Summary(marks: [mark(.modified, at: 0)], documentLength: length)
        #expect(summary.rewritten == 1)
        #expect(summary.positions.isEmpty)
    }

    @Test("Clustered changes are described by where they cluster")
    func describesClusters() {
        let start = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 0, length: 2), mark(.modified, at: 8, length: 2)],
            documentLength: 100
        )
        #expect(start.distributionDescription == "Clustered near the start")

        let end = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 90, length: 2), mark(.modified, at: 96, length: 2)],
            documentLength: 100
        )
        #expect(end.distributionDescription == "Clustered near the end")

        let middle = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 46, length: 2), mark(.modified, at: 52, length: 2)],
            documentLength: 100
        )
        #expect(middle.distributionDescription == "Clustered in the middle")
    }

    @Test("Changes spread across the document are not claimed to cluster")
    func describesSpread() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.modified, at: 0, length: 2), mark(.modified, at: 96, length: 2)],
            documentLength: 100
        )
        #expect(summary.distributionDescription == "Spread through the document")
    }

    @Test("A single change makes no claim about distribution")
    func singleChangeHasNoDistribution() {
        let summary = ChangeSummaryBarView.Summary(marks: [mark(.modified, at: 50)], documentLength: 100)
        #expect(summary.distributionDescription == nil)
    }

    @Test("The spoken description carries the breakdown and the distribution")
    func accessibilityDescriptionCarriesTheDistribution() {
        let summary = ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 90, length: 2), mark(.inserted, at: 96, length: 2)],
            documentLength: 100
        )
        let spoken = summary.accessibilityDescription
        #expect(spoken.contains("2 passages added"))
        #expect(spoken.contains("Clustered near the end"))
    }

    @Test("An empty summary says so rather than staying silent")
    func accessibilityDescriptionWhenEmpty() {
        let summary = ChangeSummaryBarView.Summary(marks: [], documentLength: 100)
        #expect(summary.accessibilityDescription.contains("No unread changes"))
    }

    @Test("Configuring from marks leads with the breakdown")
    func barShowsBreakdown() {
        let bar = ChangeSummaryBarView()
        bar.configure(summary: ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 0), mark(.modified, at: 50)],
            documentLength: 100
        ))
        #expect(bar.message == "1 added · 1 rewritten")
        #expect(bar.intrinsicContentSize.height == ChangeSummaryBarView.toastHeight)
    }

    @Test("The count-only entry point still works for callers with no marks")
    func countOnlyConfigurationStillWorks() {
        let bar = ChangeSummaryBarView()
        bar.configure(message: "Updated on disk", changeCount: 4)
        #expect(bar.message == "Updated on disk")
        #expect(bar.positionStatusForTesting.isEmpty)
        #expect(bar.intrinsicContentSize.height == ChangeSummaryBarView.toastHeight)
    }

    @Test("Drawing a configured bar does not fail")
    func barDraws() {
        let bar = ChangeSummaryBarView()
        bar.frame = NSRect(x: 0, y: 0, width: 320, height: ChangeSummaryBarView.toastHeight)
        bar.configure(summary: ChangeSummaryBarView.Summary(
            marks: [mark(.inserted, at: 0), mark(.modified, at: 50), mark(.deleted, at: 99)],
            documentLength: 100
        ))
        #expect(bar.bitmapImageRepForCachingDisplay(in: bar.bounds) != nil)
        bar.displayIfNeeded()
    }

    @Test("Positions carry the identity of their mark, in document order")
    func positionsCarryMarkIdentity() {
        let late = mark(.inserted, at: 900, length: 0)
        let early = mark(.modified, at: 100, length: 0)
        let summary = ChangeSummaryBarView.Summary(marks: [late, early], documentLength: 1000)
        #expect(summary.positions.map(\.id) == [early.id, late.id])
    }

    private final class Clicks: ChangeSummaryBarDelegate {
        var shown: [UUID] = []
        func changeSummaryBar(_ bar: ChangeSummaryBarView, didRequestJump forward: Bool) {}
        func changeSummaryBar(_ bar: ChangeSummaryBarView, didSelectChange id: UUID) { shown.append(id) }
        func changeSummaryBar(_ bar: ChangeSummaryBarView, isHovered: Bool) {}
        func changeSummaryBarDidRequestMarkReviewed(_ bar: ChangeSummaryBarView) {}
        func changeSummaryBarDidRequestDismiss(_ bar: ChangeSummaryBarView) {}
    }

    private func click(_ bar: ChangeSummaryBarView, at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { bar.mouseDown(with: event) } else { bar.mouseUp(with: event) }
        }
    }

    @Test("Clicking the notice shows each change in turn")
    func clickingShowsEachChange() throws {
        let bar = ChangeSummaryBarView()
        bar.frame = NSRect(x: 0, y: 0, width: 240, height: ChangeSummaryBarView.toastHeight)
        let late = mark(.inserted, at: 900)
        let early = mark(.modified, at: 100)
        bar.configure(summary: ChangeSummaryBarView.Summary(marks: [late, early], documentLength: 1000))
        let clicks = Clicks()
        bar.delegate = clicks

        #expect(bar.hitTest(NSPoint(x: 40, y: 19)) === bar)
        try click(bar, at: NSPoint(x: 40, y: 19))
        try click(bar, at: NSPoint(x: 40, y: 19))
        #expect(bar.accessibilityPerformPress())
        #expect(clicks.shown == [early.id, late.id, early.id])
        try click(bar, at: NSPoint(x: 400, y: 19))
        #expect(clicks.shown.count == 3)
        #expect(bar.accessibilityRole() == .button)
    }

    @Test("A notice with nothing to show isn't a button")
    func noticeWithoutChangesIsNotClickable() throws {
        let bar = ChangeSummaryBarView()
        bar.frame = NSRect(x: 0, y: 0, width: 240, height: ChangeSummaryBarView.toastHeight)
        bar.configure(message: "Renamed", summary: ChangeSummaryBarView.Summary(marks: [], documentLength: 100))
        let clicks = Clicks()
        bar.delegate = clicks
        #expect(!bar.accessibilityPerformPress())
        #expect(bar.accessibilityRole() == .group)
        #expect(clicks.shown.isEmpty)
    }

    @Test("The tint ladder follows the action hierarchy")
    func actionTintHierarchy() {
        let bar = ChangeSummaryBarView()
        let byLabel = Dictionary(
            uniqueKeysWithValues: buttons(in: bar).map { ($0.accessibilityLabel() ?? "", $0) }
        )
        let sheet = bar.styleSheet
        #expect(byLabel["Previous change"]?.contentTintColor == sheet.textSecondary)
        #expect(byLabel["Next change"]?.contentTintColor == sheet.textSecondary)
        #expect(byLabel["Mark changes as reviewed"]?.contentTintColor == sheet.changeColor(.inserted))
        #expect(byLabel["Dismiss"]?.contentTintColor == sheet.textFaint)
    }

    private func buttons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { subview -> [NSButton] in
            (subview as? NSButton).map { [$0] } ?? buttons(in: subview)
        }
    }

    @Test("Every conflict action states its consequence")
    func conflictActionsExplainThemselves() throws {
        let bar = ConflictBarView()
        let titled = buttons(in: bar).filter { !$0.title.isEmpty }
        let byTitle = Dictionary(uniqueKeysWithValues: titled.map { ($0.title, $0) })

        let review = try #require(byTitle["Review"])
        #expect(review.toolTip?.contains("Changes nothing") == true)

        let keepMine = try #require(byTitle["Keep Mine"])
        #expect(keepMine.toolTip?.contains("discarding the change on disk") == true)

        let takeTheirs = try #require(byTitle["Take Theirs"])
        #expect(takeTheirs.toolTip?.contains("discarding your unsaved edits") == true)
    }

    @Test("Consequences reach VoiceOver as well as the pointer")
    func conflictConsequencesAreAccessible() {
        let bar = ConflictBarView()
        for button in buttons(in: bar).filter({ !$0.title.isEmpty }) {
            #expect(button.accessibilityHelp()?.isEmpty == false)
            #expect(button.accessibilityHelp() == button.toolTip)
        }
    }

    @Test("The conflict bar names the situation, not just the file")
    func conflictBarNamesTheSituation() {
        let bar = ConflictBarView()
        #expect(bar.message.contains("while you were editing"))
    }

    @Test("Neither review bar becomes first responder")
    func reviewBarsNeverTakeTheKeyboard() {
        #expect(!ConflictBarView().acceptsFirstResponder)
        #expect(!ChangeSummaryBarView().acceptsFirstResponder)
    }

    private func tracker(marksAgedBy ages: [TimeInterval]) -> ChangeTracker {
        let tracker = ChangeTracker()
        let now = Date()
        tracker.apply(
            hunks: ages.indices.map {
                ChangeHunk(kind: .modified, newRange: NSRange(location: $0 * 20, length: 10), oldRange: NSRange(location: 0, length: 0))
            },
            newText: String(repeating: "x", count: 1000)
        )
        tracker.merge(
            persisted: ages.enumerated().map { index, age in
                ChangeTracker.PersistedMark(
                    id: UUID(),
                    kind: ChangeKind.modified.rawValue,
                    range: ChangeTracker.PersistedRange(NSRange(location: index * 20, length: 10)),
                    wordRanges: [],
                    deletedText: "",
                    created: now.addingTimeInterval(-age),
                    visited: false
                )
            },
            allowLegacy: true
        )
        return tracker
    }

    @Test("Expired marks leave the page")
    func expiredMarksAreNotDecorated() {
        let tracker = tracker(marksAgedBy: [30, 10_000])
        #expect(tracker.decoratedMarks.count == 1, "an expired mark never comes back from disk")

        let fresh = ChangeTracker()
        fresh.apply(hunks: [], newText: "", oldText: "")
        #expect(fresh.decoratedMarks.isEmpty)
    }

    @Test("Reopening hides marks that outlived their session")
    func reopeningHidesExpiredMarks() {
        #expect(tracker(marksAgedBy: [1, 2, 3]).decoratedMarks.count == 3)
        #expect(tracker(marksAgedBy: [1, 10_000, 3]).decoratedMarks.count == 2)
        #expect(tracker(marksAgedBy: [10_000, 20_000]).decoratedMarks.count == 0)
    }

    @Test("Expiry retires marks without claiming they were reviewed")
    func expiryDoesNotAdvanceTheBaseline() {
        let tracker = tracker(marksAgedBy: [30])
        var reviewed = 0
        var changed = 0
        tracker.onReviewed = { reviewed += 1 }
        tracker.onChange = { changed += 1 }

        #expect(tracker.dropExpiredMarks(now: Date()) == false)
        #expect(changed == 0)

        #expect(tracker.dropExpiredMarks(now: Date().addingTimeInterval(tracker.lifetime + 1)))
        #expect(tracker.isEmpty)
        #expect(changed == 1)
        #expect(reviewed == 0, "a mark ageing out is not a review")

        tracker.clear()
        #expect(reviewed == 1, "explicitly finishing review is")
    }

    @Test("Change navigation skips expired marks")
    func navigationSkipsExpiredMarks() {
        #expect(tracker(marksAgedBy: [10_000]).next(after: 0) == nil)
        #expect(tracker(marksAgedBy: [10_000]).previous(before: 500) == nil)
        #expect(tracker(marksAgedBy: [30]).next(after: 0) != nil)
    }

    @Test("Mark Changes Reviewed is a first-class command")
    func markReviewedIsReachable() {
        #expect(Command.markChangesReviewed.title == "Mark Changes Reviewed")
        #expect(Command.markChangesReviewed.menu == .navigate)
        #expect(KeybindingDefaults.table[.markChangesReviewed]?.isEmpty == false)

        let withMarks = CommandContext(hasDocument: true, hasChangeMarks: true)
        let without = CommandContext(hasDocument: true, hasChangeMarks: false)
        #expect(Command.markChangesReviewed.isEnabled(in: withMarks))
        #expect(!Command.markChangesReviewed.isEnabled(in: without))
        #expect(!Command.nextChange.isEnabled(in: without))
        #expect(Command.reviewChanges.isEnabled(in: without))
        #expect(!Command.reviewChanges.isEnabled(in: CommandContext()))
    }
}
