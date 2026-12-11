import AppKit
import Foundation
import Testing
@testable import DownrightApp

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

        let controller = L10n.withLanguage("en") {
            CompareWindowController(left: present, right: missing)
        }
        defer { controller.close() }

        let texts = labelTexts(in: controller.window?.contentView)
        #expect(texts.contains { $0.contains("Could not read missing.md") })
    }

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

        let controller = L10n.withLanguage("en") {
            CompareWindowController(left: left, right: right)
        }
        defer { controller.close() }

        let texts = labelTexts(in: controller.window?.contentView)
        #expect(!texts.contains { $0.contains("Could not read") })
    }
}
