import AppKit
import Foundation
import Testing
import MarkdownRender
@testable import DownrightApp

@Suite(.serialized)
@MainActor
struct ReaderProfileTests {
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
        store.saveCustomProfiles([profile, ReaderProfile.builtIns[0]])
        #expect(store.loadCustomProfiles() == [profile])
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
        #expect(delegate.previewed.last?.id == ReaderProfileID.presentation.rawValue)
    }

    @Test func pickerSupportsTheFullReadingMeasure() throws {
        let store = InMemoryReaderProfileStore()
        let profile = ReaderProfile(id: "wide", name: "Wide", measureCharacters: 83)
        store.saveCustomProfiles([profile])
        let picker = ReaderProfilePickerView(store: store)
        picker.selectProfile(id: profile.id)
        let popup = try #require(picker.subviews.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Measure width" })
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

    @Test
    func savingCustomProfileUsesInjectedStore() {
        let store = InMemoryReaderProfileStore()
        let picker = ReaderProfilePickerView(store: store, styleSheet: .current)
        picker.saveCustomProfileForTesting(name: "Team")

        #expect(store.profiles.count == 1)
        #expect(store.profiles[0].name == "Team")
        #expect(!store.profiles[0].isBuiltIn)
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
    func saveCustomProfiles(_ profiles: [ReaderProfile]) { self.profiles = profiles }
}

@MainActor
private final class ReaderProfileDelegateSpy: ReaderProfilePickerDelegate {
    var previewed: [ReaderProfile] = []
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile) {
        previewed.append(profile)
    }
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didSelect profile: ReaderProfile) { }
}
