import AppKit
import Foundation
import Testing
@testable import DownrightApp

/// A compare side that cannot be read must say so in its pane.  The old
/// behaviour substituted an empty string, so a missing file diffed as
/// "the other side added everything".
@MainActor
@Suite(.serialized)
struct CompareWindowTests {
    private func labelTexts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        var texts = (view as? NSTextField).map { [$0.stringValue] } ?? []
        for subview in view.subviews {
            texts.append(contentsOf: labelTexts(in: subview))
        }
        return texts
    }

    private func textFields(in view: NSView?) -> [NSTextField] {
        guard let view else { return [] }
        var fields = (view as? NSTextField).map { [$0] } ?? []
        for subview in view.subviews {
            fields.append(contentsOf: textFields(in: subview))
        }
        return fields
    }

    @Test func unreadableSideShowsTheErrorInsteadOfEmptyContent() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-compare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let present = directory.appendingPathComponent("present.md")
        try Data("# Hello\n".utf8).write(to: present)
        let missing = directory.appendingPathComponent("missing.md")

        // The error pane's wording comes from L10n at construction time, so
        // force English for this test: under zh-Hans or pseudo locales the
        // pane would (correctly) show translated text and an English
        // assertion would fail for localization reasons alone.
        let controller = L10n.withLanguage("en") {
            CompareWindowController(left: present, right: missing)
        }
        defer { controller.close() }

        let texts = labelTexts(in: controller.window?.contentView)
        #expect(texts.contains { $0.contains("Could not read missing.md") })
    }

    /// The error label wraps, so it must measure against the pane's laid-out
    /// width: without a `preferredMaxLayoutWidth` from layout it reports one
    /// long line and a long error clips instead of wrapping.
    @Test func errorPaneLabelMeasuresAtPaneWidth() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-compare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let present = directory.appendingPathComponent("present.md")
        try Data("# Hello\n".utf8).write(to: present)
        let missing = directory.appendingPathComponent("missing.md")

        let controller = L10n.withLanguage("en") {
            CompareWindowController(left: present, right: missing)
        }
        defer { controller.close() }

        controller.window?.contentView?.layoutSubtreeIfNeeded()
        // The pane header also contains "missing.md" (the file title), so
        // match the error wording the pane itself produced.
        let errorLabels = textFields(in: controller.window?.contentView)
            .filter { $0.stringValue.hasPrefix("Could not read") }
        let label = try #require(errorLabels.first)
        #expect(label.preferredMaxLayoutWidth > 0)
        #expect(label.preferredMaxLayoutWidth < (label.superview?.bounds.width ?? 0))
    }

    @Test func readableSidesShowNoReadError() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-compare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let left = directory.appendingPathComponent("left.md")
        let right = directory.appendingPathComponent("right.md")
        try Data("one\n".utf8).write(to: left)
        try Data("two\n".utf8).write(to: right)

        // Forced English for the same reason as above: the negative
        // assertion only has meaning against the language it names.
        let controller = L10n.withLanguage("en") {
            CompareWindowController(left: left, right: right)
        }
        defer { controller.close() }

        let texts = labelTexts(in: controller.window?.contentView)
        #expect(!texts.contains { $0.contains("Could not read") })
    }
}
