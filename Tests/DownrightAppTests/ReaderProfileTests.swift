import AppKit
import Foundation
import Testing
import MarkdownRender
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct ReaderProfileTests {
    @Test func movedAsideFileStaysReportedUntilASave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID()).json")
        let backup = url.appendingPathExtension("bad")
        defer { [url, backup].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("not json".utf8).write(to: url)
        let store = JSONReaderProfileStore(url: url)
        _ = store.loadCustomProfiles()
        _ = store.loadCustomProfiles()
        #expect(store.loadState == .recovered(backup: backup))
        #expect(store.save(.upsert(.custom(name: "Recovered"))) != nil)
        #expect(store.loadState == .loaded)
    }

    @Test
    func builtInsCoverTheReaderJobs() {
        #expect(ReaderProfile.builtIns.map(\.name) == ["Documentation", "Long-form", "Academic", "Specification", "GitHub", "Presentation"])
        #expect(ReaderProfile.builtIns.allSatisfy { $0.isBuiltIn })
    }

    @Test
    func profileClampsReadingMeasure() {
        #expect(ReaderProfile(id: "x", name: "x", measureCharacters: 10).measureCharacters == 60)
        #expect(ReaderProfile(id: "x", name: "x", measureCharacters: 100).measureCharacters == 100)
        #expect(ReaderProfile(id: "x", name: "x", measureCharacters: 120).measureCharacters == 120)
    }

    @Test
    func customProfilesRoundTripThroughInjectedStore() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reader-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = JSONReaderProfileStore(url: url)
        let profile = ReaderProfile.custom(name: "My setup")
        #expect(store.save(.upsert(profile)) == [profile])
        #expect(store.save(.upsert(ReaderProfile.builtIns[0])) == [profile])
        #expect(store.loadCustomProfiles() == [profile])
    }

    @Test func refreshingProfilesKeepsANameBeingTyped() throws {
        let picker = ReaderProfilePickerView(store: InMemoryReaderProfileStore(), styleSheet: .current)
        func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields(in: $0) }
        }
        let name = try #require(fields(in: picker).first { $0.isEditable })
        name.stringValue = "Late night"
        picker.reloadSavedProfiles()
        #expect(name.stringValue == "Late night")
        picker.prepareForPresentation(profile: nil)
        #expect(name.stringValue.isEmpty)
    }

    @Test
    func pickerListsBuiltInsAndSendsLivePreview() {
        let store = InMemoryReaderProfileStore()
        let picker = ReaderProfilePickerView(store: store, styleSheet: .current)
        let delegate = ReaderProfileDelegateSpy()
        picker.delegate = delegate

        picker.selectProfile(id: ReaderProfileID.presentation.rawValue)

        #expect(picker.profiles.count == 6)
        #expect(picker.selectedProfile.name == "Presentation")
        #expect(delegate.previewed.compactMap { $0 }.last?.id == ReaderProfileID.presentation.rawValue)
    }

    @Test func pickerSupportsTheFullReadingMeasure() throws {
        let store = InMemoryReaderProfileStore()
        let profile = ReaderProfile(id: "wide", name: "Wide", measureCharacters: 83)
        #expect(store.save(.upsert(profile)) == [profile])
        let picker = ReaderProfilePickerView(store: store)
        picker.selectProfile(id: profile.id)
        let popup = try #require(descendants(of: picker).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Measure width" })
        #expect(popup.titleOfSelectedItem == "83 characters")
        #expect(popup.itemTitles.contains("60 characters"))
        #expect(popup.itemTitles.contains("110 characters"))
        popup.selectItem(withTitle: "110 characters")
        popup.sendAction(popup.action, to: popup.target)
        #expect(picker.selectedProfile.measureCharacters == 110)
        popup.selectItem(withTitle: "Full width")
        popup.sendAction(popup.action, to: popup.target)
        #expect(picker.selectedProfile.measureCharacters == TypographyConfig.fullWidthMeasure)
        picker.saveCustomProfileForTesting(name: "Widest")
        #expect(store.profiles.last?.measureCharacters == TypographyConfig.fullWidthMeasure)
    }

    @Test func pickerReportsRecoveredProfilesFile() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not json".utf8).write(to: directory.appendingPathComponent("reader-profiles.json"))

        let picker = ReaderProfilePickerView(
            store: JSONReaderProfileStore(url: directory.appendingPathComponent("reader-profiles.json")),
            styleSheet: .current
        )

        // Built-ins only, plus the plain-language reason and the backup name.
        #expect(picker.profiles.count == 6)
        #expect(picker.recoveryNotice?.contains("reader-profiles.json.bad") == true)
        // Saving rewrites the file healthy, so the notice goes away.
        picker.saveCustomProfileForTesting(name: "Fresh")
        #expect(picker.recoveryNotice == nil)
    }

    @Test func pickerShowsNoRecoveryNoticeWhenProfilesLoadCleanly() {
        let picker = ReaderProfilePickerView(store: InMemoryReaderProfileStore())
        #expect(picker.recoveryNotice == nil)
    }

    @Test func pickerNamesTheOriginalLocationWhenBackupFails() {
        let store = InMemoryReaderProfileStore()
        store.loadState = .recovered(backup: nil)
        let picker = ReaderProfilePickerView(store: store)
        #expect(picker.recoveryNotice?.contains("Application Support folder") == true)
    }

    @Test func failedSaveAndDeleteKeepThePickerListAndSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("reader-profiles.json")
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? manager.removeItem(at: directory)
        }
        let original = ReaderProfile.custom(name: "Original")
        let bytes = try JSONEncoder().encode([original])
        try bytes.write(to: url)
        let picker = ReaderProfilePickerView(store: JSONReaderProfileStore(url: url))
        picker.selectProfile(id: original.id)
        var sizeChanges = 0
        picker.onContentSizeChange = { sizeChanges += 1 }

        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        picker.saveCustomProfileForTesting(name: "Unsaved")
        #expect(picker.customProfiles == [original])
        #expect(picker.selectedProfile == original)
        #expect(sizeChanges == 1)

        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { ([$0 as? NSButton].compactMap { $0 }) + buttons(in: $0) }
        }
        let delete = try #require(buttons(in: picker).first {
            $0.accessibilityLabel() == L10n.tr("Delete custom reader profile")
        })
        picker.selectProfile(id: original.id)
        delete.sendAction(delete.action, to: delete.target)
        #expect(picker.customProfiles == [original])
        #expect(picker.selectedProfile == original)
        #expect(try Data(contentsOf: url) == bytes)

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        picker.saveCustomProfileForTesting(name: "Saved")
        #expect(picker.customProfiles.map(\.name) == ["Original", "Saved"])
        #expect(picker.selectedProfile.name == "Saved")
        #expect(sizeChanges == 2)
        delete.sendAction(delete.action, to: delete.target)
        #expect(picker.customProfiles == [original])
    }

    @Test
    func stalePickersKeepOtherWindowsProfileChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = JSONReaderProfileStore(url: url)
        let first = ReaderProfilePickerView(store: JSONReaderProfileStore(url: url))
        let second = ReaderProfilePickerView(store: JSONReaderProfileStore(url: url))

        second.saveCustomProfileForTesting(name: "From second")
        first.saveCustomProfileForTesting(name: "From first")
        #expect(store.loadCustomProfiles().map(\.name) == ["From second", "From first"])
        #expect(first.customProfiles.map(\.name) == ["From second", "From first"])

        let delete = try #require(descendants(of: second).compactMap { $0 as? NSButton }.first {
            $0.accessibilityLabel() == L10n.tr("Delete custom reader profile")
        })
        delete.sendAction(delete.action, to: delete.target)
        #expect(store.loadCustomProfiles().map(\.name) == ["From first"])
        #expect(second.customProfiles.map(\.name) == ["From first"])

        first.saveCustomProfileForTesting(name: "Another from first")
        #expect(store.loadCustomProfiles().map(\.name) == ["From first", "Another from first"])
    }

    @Test func savingFromAnOpenPickerBacksUpNewlyUnreadableProfiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("profiles-\(UUID()).json")
        let backup = url.appendingPathExtension("bad")
        defer { [url, backup].forEach { try? FileManager.default.removeItem(at: $0) } }
        let store = JSONReaderProfileStore(url: url)
        let picker = ReaderProfilePickerView(store: store)
        let unreadable = Data("broken profiles".utf8)
        try unreadable.write(to: url)

        picker.saveCustomProfileForTesting(name: "Fresh")

        #expect(try Data(contentsOf: backup) == unreadable)
        #expect(picker.customProfiles.map(\.name) == ["Fresh"])
        #expect(store.loadCustomProfiles() == picker.customProfiles)
    }

    @Test
    func savingCustomProfileUsesInjectedStore() {
        let store = InMemoryReaderProfileStore()
        let picker = ReaderProfilePickerView(store: store, styleSheet: .current)
        picker.saveCustomProfileForTesting(name: "Team")

        #expect(store.profiles.count == 1)
        #expect(store.profiles[0].name == "Team")
        #expect(!store.profiles[0].isBuiltIn)
    }

    @Test
    func shortReaderProfilesViewportKeepsRowsUsable() throws {
        let picker = ReaderProfilePickerView(store: InMemoryReaderProfileStore())
        picker.frame = NSRect(x: 0, y: 0, width: PanelMetrics.detailWidth, height: 190)
        picker.layoutSubtreeIfNeeded()

        let scroll = try #require(picker.subviews.compactMap { $0 as? NSScrollView }.first)
        let form = try #require(scroll.documentView)
        #expect(form.bounds.height > scroll.contentView.bounds.height)

        let rowLabels = [
            "Reader profile", "Custom profile name", "Save reader profile as custom",
            "Typography scale", "Measure width", "Chrome density", "Motion", "Close the reader profile picker",
        ]
        let controls = descendants(of: form)
        let rows = try rowLabels.map { label in
            try #require(controls.first { $0.accessibilityLabel() == L10n.tr(label) })
        }
        let frames = rows.map { $0.convert($0.bounds, to: form) }
        for frame in frames {
            #expect(frame.height > 0)
            #expect(form.bounds.contains(frame))
        }
        for (row, next) in zip(frames, frames.dropFirst()) {
            #expect(row.maxY <= next.minY)
        }

        let done = try #require(frames.last)
        #expect(!form.visibleRect.contains(done))
        form.scrollToVisible(done)
        #expect(form.visibleRect.contains(done))
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test
    func themeAndPreferenceChangesKeepEachWindowsProfileInBothPanes() throws {
        _ = NSApplication.shared
        let first = DocumentWindowController()
        let second = DocumentWindowController()
        let originalTheme = ThemeStore.shared.current
        defer {
            first.close()
            second.close()
            ThemeStore.shared.select(named: originalTheme.name)
        }
        let alternateTheme = try #require(ThemeStore.shared.themes.first {
            $0.name != originalTheme.name && $0.appearance != originalTheme.appearance
        })
        let bodySize = Preferences.shared.effectiveTypography.bodySize
        first.applyReaderProfile(ReaderProfile(
            id: "wide", name: "Wide", typographyScale: .large, measureCharacters: 120, motionPreference: .reduced
        ))
        first.setSplitView(true)
        second.applyReaderProfile(ReaderProfile(
            id: "full", name: "Full", typographyScale: .compact, measureCharacters: TypographyConfig.fullWidthMeasure
        ))

        ThemeStore.shared.select(named: alternateTheme.name)
        NotificationCenter.default.post(name: Preferences.didChange, object: nil)

        let split = try #require(first.splitContainer)
        for pane in [first.primaryContainer!, split] {
            let sheet = pane.textView.styleSheet
            #expect(sheet.theme.name == alternateTheme.name)
            #expect(sheet.theme.typography.measureCharacters == 120)
            #expect(sheet.theme.typography.bodySize == min(28, bodySize * ReaderTypographyScale.large.value))
            #expect(sheet.reduceMotion)
        }
        #expect(second.primaryContainer.textView.styleSheet.theme.typography.measureCharacters == TypographyConfig.fullWidthMeasure)
        #expect(second.primaryContainer.textView.styleSheet.theme.typography.bodySize == max(10, bodySize * ReaderTypographyScale.compact.value))
    }

    @Test
    func reopensWithTheEditedProfileWithoutReapplyingItsPreset() throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("profile-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = "# Reader profile\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let first = DocumentWindowController()
        try first.open(file, mode: .live)
        var profile = ReaderProfile.builtIns[0]
        profile.measureCharacters = 120
        first.applyReaderProfile(profile)
        first.close()

        let reopened = DocumentWindowController()
        defer { reopened.close() }
        try reopened.open(file, mode: .live)
        #expect(reopened.primaryContainer.textView.styleSheet.theme.typography.measureCharacters == 120)
        reopened.showReaderProfiles()
        #expect(reopened.primaryContainer.textView.styleSheet.theme.typography.measureCharacters == 120)
        #expect(try String(contentsOf: file, encoding: .utf8) == original)
    }

    @Test
    func revertingTheFirstPreviewRestoresSettings() throws {
        let picker = ReaderProfilePickerView(store: InMemoryReaderProfileStore())
        let delegate = ReaderProfileDelegateSpy()
        picker.delegate = delegate
        picker.selectProfile(id: ReaderProfileID.presentation.rawValue)

        let revert = try #require(descendants(of: picker).compactMap { $0 as? NSButton }.first {
            $0.title == "Revert"
        })
        #expect(revert.isEnabled)
        revert.performClick(nil)
        #expect(delegate.previewed.count == 2)
        #expect(delegate.previewed.last == .some(nil))
    }
}

/// Test double for `ReaderProfileStore`.  Lives with the tests that use
/// it: production has exactly one store (`JSONReaderProfileStore`), and
/// keeping an in-memory twin in the app target only invites it to be
/// wired into a real picker by mistake.
final class InMemoryReaderProfileStore: ReaderProfileStore {
    var profiles: [ReaderProfile]
    var loadState: JSONReaderProfileStore.LoadState = .absent

    init(_ profiles: [ReaderProfile] = []) { self.profiles = profiles }

    func loadCustomProfiles() -> [ReaderProfile] { profiles }
    func save(_ change: ReaderProfileChange) -> [ReaderProfile]? {
        change.apply(to: &profiles)
        return profiles
    }
}

@MainActor
private final class ReaderProfileDelegateSpy: ReaderProfilePickerDelegate {
    var previewed: [ReaderProfile?] = []
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile?) {
        previewed.append(profile)
    }
}
