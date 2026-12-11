import AppKit
import Foundation
import MarkdownCore
import Testing
@testable import DownrightApp

@MainActor
@Suite(.serialized)
struct DiagnosticsViewTests {
    @Test(arguments: [false, true])
    func healthRefusesFixWhenHeadingContextChanges(configureWhilePending: Bool) {
        _ = NSApplication.shared
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.adopt(text: "# Title\n\n#### Café\n", displayURL: nil)
        let view = DocumentHealthView()
        controller.configureDocumentHealth(view)

        document.storage.replaceCharacters(in: NSRange(location: 0, length: 7), with: "### Top")
        #expect(document.lastParse.text != document.text)
        if configureWhilePending { controller.configureDocumentHealth(view) }
        view.applySafeFixesForTesting()

        #expect(document.text == "### Top\n\n#### Café\n")
        #expect(view.diagnostics.isEmpty)
        #expect(view.actionStatusForTesting == L10n.tr("Applied %lld safe fixes.", 0))
    }

    @Test(arguments: ["See `[[Design Notes]]`.\n", ""])
    func renderTargetsRefusesFixWhenWikilinkIsNoLongerPresent(_ edited: String) {
        _ = NSApplication.shared
        let controller = DocumentWindowController()
        defer { controller.close() }
        let document = controller.markdownDocument
        document.adopt(text: "See  [[Design Notes]].\n", displayURL: nil)
        let view = RenderTargetsView()
        controller.configureRenderTargets(view)

        document.storage.replaceCharacters(in: NSRange(location: 0, length: document.storage.length), with: edited)
        #expect(document.lastParse.text != document.text)
        view.applySafeFixesForTesting()

        #expect(document.text == edited)
        #expect(view.report.diagnostics.isEmpty)
        #expect(view.actionStatusForTesting == L10n.tr("Applied %lld safe fixes.", 0))
    }

    @Test
    func healthGroupsFindingsAndKeepsExactRanges() throws {
        let source = "# Title\n\n#### Café\n"
        let finding = try #require(DocumentHealth.analyze(source).first { $0.id == "heading.skipped-level" })
        let view = DocumentHealthView()
        view.sourceText = source
        view.diagnostics = [finding]

        #expect(view.accessibilityLabel() == L10n.tr("Document health"))
        #expect(view.numberOfRows(in: NSTableView()) == 2)
        #expect(view.tableView(NSTableView(), isGroupRow: 0))
        let row = view.tableView(NSTableView(), viewFor: nil, row: 1)
        #expect(row?.accessibilityLabel()?.contains("Source range 9–18") == true)
    }

    @Test
    func healthSendsOnlySafeFixesAsOneBatch() throws {
        let source = "# Title\n\n#### Café\n"
        let findings = DocumentHealth.analyze(source)
        let view = DocumentHealthView()
        let delegate = RecordingDiagnosticsDelegate()
        view.delegate = delegate
        view.sourceText = source
        view.diagnostics = findings

        view.applySafeFixesForTesting()

        #expect(delegate.healthFixes.count == 1)
        #expect(delegate.healthFixes.first?.replacement == "## ")
        #expect(view.actionStatusForTesting == L10n.tr("Applied 1 safe fix."))
    }

    @Test
    func healthStatusReportsAcceptedCountNotCapturedCount() {
        let source = "# Title\n\n#### Café\n"
        let view = DocumentHealthView()
        let delegate = RecordingDiagnosticsDelegate()
        delegate.acceptedCount = 0
        view.delegate = delegate
        view.sourceText = source
        view.diagnostics = DocumentHealth.analyze(source)

        view.applySafeFixesForTesting()

        // One fix was captured, but the validating apply refused it as stale:
        // the announcement must not claim it landed.
        #expect(delegate.healthFixes.count == 1)
        #expect(view.actionStatusForTesting == L10n.tr("Applied %lld safe fixes.", 0))
    }

    @Test
    func healthLocalIgnoreCanBeReset() throws {
        let source = "# Title\n\n#### Café\n"
        let finding = try #require(DocumentHealth.analyze(source).first { $0.id == "heading.skipped-level" })
        let view = DocumentHealthView()
        view.sourceText = source
        view.diagnostics = [finding]
        view.selectFindingForTesting(at: 1)
        view.ignoreSelectionForTesting()
        #expect(view.numberOfRows(in: NSTableView()) == 0)
        // Reset is intentionally local.  It does not change the source or the report.
        view.resetIgnoredFindings()
        #expect(view.numberOfRows(in: NSTableView()) == 2)
    }

    @Test
    func renderTargetsAcceptInjectedCustomProfileAndExposeProposal() throws {
        let source = "See [[Design Notes|the notes]].\n"
        let document = MarkdownParser.parse(source)
        let custom = RenderTargetProfile.custom(name: "Strict docs", capabilities: [.rawHTML])
        let view = RenderTargetsView()
        let delegate = RecordingDiagnosticsDelegate()
        view.delegate = delegate
        view.profiles = [custom, .gitHub]
        view.selectedProfile = custom
        view.document = document

        #expect(view.selectedProfile == custom)
        #expect(view.numberOfRows(in: NSTableView()) == 2)
        view.applySafeFixesForTesting()
        #expect(delegate.targetFixes.count == 1)
        #expect(delegate.targetFixes.first?.replacement == "[the notes](<Design Notes>)")
        // The captured edit carries the text its range held when the report
        // was diagnosed, so the validating apply can refuse it if stale.
        #expect(delegate.targetFixes.first?.expectedOriginal == "[[Design Notes|the notes]]")
        #expect(view.actionStatusForTesting == L10n.tr("Applied 1 safe fix."))
    }

    @Test
    func renderTargetFixIsRefusedWhenItsExpectedTextChanged() throws {
        let source = "See [[Design Notes|the notes]].\n"
        let view = RenderTargetsView()
        let delegate = RecordingDiagnosticsDelegate()
        view.delegate = delegate
        view.document = MarkdownParser.parse(source)

        view.applySafeFixesForTesting()

        let fix = try #require(delegate.targetFixes.first)
        // Matching text: the validating apply lands the fix.
        #expect([fix].applied(to: source) == "See [the notes](<Design Notes>).\n")
        // The text inside the captured range changed: refused, not written
        // into whatever now occupies the range.
        let changed = "See [[Design Notes|the notez]].\n"
        #expect([fix].applied(to: changed) == changed)
    }

    @Test
    func renderTargetStatusReportsAcceptedCountNotCapturedCount() {
        let source = "See [[Design Notes]].\n"
        let view = RenderTargetsView()
        let delegate = RecordingDiagnosticsDelegate()
        delegate.acceptedCount = 0
        view.delegate = delegate
        view.document = MarkdownParser.parse(source)

        view.applySafeFixesForTesting()

        #expect(delegate.targetFixes.count == 1)
        #expect(view.actionStatusForTesting == L10n.tr("Applied %lld safe fixes.", 0))
    }

    @Test
    func renderTargetRowsExposeSourceRangeToVoiceOver() throws {
        let source = "See [[Design Notes]].\n"
        let view = RenderTargetsView()
        view.document = MarkdownParser.parse(source)
        let row = view.tableView(NSTableView(), viewFor: nil, row: 1)
        let label = try #require(row?.accessibilityLabel())
        #expect(label.contains("Source range"))
        #expect(label.contains("Wikilinks"))
    }
}

@MainActor
private final class RecordingDiagnosticsDelegate: DocumentHealthViewDelegate, RenderTargetsViewDelegate {
    var healthFixes: [TextEdit] = []
    var targetFixes: [TextEdit] = []
    /// Landed count to report back; nil accepts everything captured.  Set it
    /// to simulate the validating apply refusing stale fixes.
    var acceptedCount: Int?

    func documentHealthView(_ view: DocumentHealthView, didSelect diagnostic: DocumentHealthDiagnostic) {}
    func documentHealthView(_ view: DocumentHealthView, didApply fixes: [TextEdit]) -> Int {
        healthFixes = fixes
        return acceptedCount ?? fixes.count
    }
    func documentHealthViewWantsSourceMode(_ view: DocumentHealthView) {}

    func renderTargetsView(_ view: RenderTargetsView, didSelect profile: RenderTargetProfile) {}
    func renderTargetsView(_ view: RenderTargetsView, didSelect diagnostic: CompatibilityDiagnostic) {}
    func renderTargetsView(_ view: RenderTargetsView, didApply fixes: [TextEdit]) -> Int {
        targetFixes = fixes
        return acceptedCount ?? fixes.count
    }
    func renderTargetsViewWantsSourceMode(_ view: RenderTargetsView) {}
}
