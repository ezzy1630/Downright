import AppKit
import MarkdownRender

@MainActor
extension DocumentWindowController: ReaderProfilePickerDelegate {
    private var readerProfilePicker: ReaderProfilePickerView? {
        inspectorHost?.content(for: .readerProfiles) as? ReaderProfilePickerView
    }

    func showReaderProfiles() {
        if isInspectorShowing(.readerProfiles) {
            closeInspector()
            return
        }
        showInInspector(readerProfilePicker ?? makeReaderProfilePicker(), section: .readerProfiles)
    }

    func makeReaderProfilePicker() -> ReaderProfilePickerView {
        let store = JSONReaderProfileStore(
            url: AppPaths.supportDirectory.appendingPathComponent("reader-profiles.json")
        )
        let picker = ReaderProfilePickerView(
            store: store, styleSheet: activeStyleSheet, activeProfile: markdownDocument.state.readerProfile
        )
        picker.delegate = self
        picker.onContentSizeChange = { [weak self] in self?.refitFloatingSurfaceAfterContentChange() }
        return picker
    }

    /// Starts a fresh preview session, so Revert returns to this document's profile.
    func prepareReaderProfilePicker() {
        readerProfilePicker?.prepareForPresentation(profile: markdownDocument.state.readerProfile)
    }

    func applyReaderProfile(_ profile: ReaderProfile?) {
        markdownDocument.state.readerProfile = profile
        refreshReaderProfilePresentation()
    }

    func refreshReaderProfilePresentation() {
        rebuildStyleSheet(theme: ThemeStore.shared.current)
        let compact = markdownDocument.state.readerProfile?.chromeDensity == .compact
        window?.toolbar?.sizeMode = compact ? .small : .regular
        breadcrumbView.isHidden = compact || focusModeApplied
        refreshChangeSummaryTopInset()
    }

    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile?) {
        applyReaderProfile(profile)
    }
}
