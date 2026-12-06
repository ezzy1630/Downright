import AppKit
import Foundation
import MarkdownCore
@testable import MarkdownRender
import Testing

@testable import DownrightApp

/// The "Keep tables rendered" preference is one persisted switch that reaches
/// every pane and applies live.
@Suite("Keep tables rendered setting", .serialized)
@MainActor
struct KeepTablesRenderedSettingTests {
    @Test func thePreferenceDefaultsOffAndRoundTrips() throws {
        let defaults = try JSONDecoder().decode(
            Preferences.Values.self,
            from: Data("{}".utf8)
        )
        #expect(defaults.keepTablesRendered == false)

        var values = Preferences.Values()
        values.keepTablesRendered = true
        let decoded = try JSONDecoder().decode(
            Preferences.Values.self,
            from: JSONEncoder().encode(values)
        )
        #expect(decoded.keepTablesRendered)
    }

    @Test func theSettingReachesEveryPaneAndAppliesLive() throws {
        let previous = Preferences.shared.values
        defer { Preferences.shared.update { $0 = previous } }

        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keep-tables-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("table.md")
        try "# Table\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"
            .write(to: file, atomically: true, encoding: .utf8)

        Preferences.shared.update { $0.keepTablesRendered = true }
        let controller = DocumentWindowController()
        defer { controller.close() }
        try controller.open(file, mode: .live)

        #expect(controller.primaryContainer.textView.configuration.keepTablesRendered)
        controller.toggleSplitView()
        #expect(controller.splitContainer?.textView.configuration.keepTablesRendered == true)

        Preferences.shared.update { $0.keepTablesRendered = false }
        #expect(controller.primaryContainer.textView.configuration.keepTablesRendered == false)
        #expect(controller.splitContainer?.textView.configuration.keepTablesRendered == false)
    }
}
