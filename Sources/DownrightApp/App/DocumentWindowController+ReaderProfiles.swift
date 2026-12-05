import AppKit
import MarkdownRender

final class ReaderProfileControllerState: NSObject {
    var profile = ReaderProfile.builtIns[0]
    var baseTheme: Theme?
    /// The open picker, so the command can close the one it opened.  The
    /// picker's delegate reference back to the controller is weak.
    var picker: ReaderProfilePickerView?
    var store: ReaderProfileStore = JSONReaderProfileStore(
        url: AppPaths.supportDirectory.appendingPathComponent("reader-profiles.json")
    )
}

@MainActor
extension DocumentWindowController {
    private var readerProfileState: ReaderProfileControllerState {
        if let readerProfileStateStorage { return readerProfileStateStorage }
        let state = ReaderProfileControllerState()
        readerProfileStateStorage = state
        return state
    }

    /// The active profile is presentation state. It is not written into the
    /// markdown document and does not select or modify a color theme.
    var readerProfile: ReaderProfile { readerProfileState.profile }

    /// The command toggles, like every other panel command.  Building a fresh
    /// picker on each invocation replaced the panel instead of closing it, so
    /// the command had no off state.
    func showReaderProfiles() {
        if let picker = readerProfileState.picker {
            dismissTrailing(picker)
            readerProfileState.picker = nil
            return
        }
        let picker = ReaderProfilePickerView(store: readerProfileState.store, styleSheet: activeStyleSheet)
        picker.onPreviewProfile = { [weak self, weak picker] profile in
            guard let self, let picker else { return }
            readerProfilePicker(picker, didPreview: profile)
        }
        picker.onSelectProfile = { [weak self, weak picker] profile in
            guard let self, let picker else { return }
            readerProfilePicker(picker, didSelect: profile)
        }
        readerProfileState.picker = picker
        // Establishes the Revert baseline: without a selection the picker has
        // nothing to revert a preview to.
        picker.selectProfile(id: readerProfile.id)
        installTrailing(picker, title: Command.readerProfiles.panelTitle)
    }

    func applyReaderProfile(_ profile: ReaderProfile) {
        let state = readerProfileState
        state.profile = profile
        if state.baseTheme == nil || state.baseTheme?.name != activeStyleSheet.theme.name {
            state.baseTheme = activeStyleSheet.theme
        }

        var theme = state.baseTheme ?? activeStyleSheet.theme
        var typography = theme.typography
        typography.bodySize = max(10, min(28, typography.bodySize * profile.typographyScale.value))
        typography.measureCharacters = profile.measureCharacters
        theme.typography = typography
        let reduceMotion = profile.motionPreference == .reduced ? true : nil
        let sheet = StyleSheet(
            theme: theme,
            appearance: window?.effectiveAppearance ?? NSApp.effectiveAppearance,
            reduceMotionOverride: reduceMotion
        )
        activeStyleSheet = sheet
        applyStyleSheet()

        window?.toolbar?.displayMode = .iconOnly
        window?.toolbar?.sizeMode = profile.chromeDensity == .compact
            ? .small : .regular
        breadcrumbView.isHidden = profile.chromeDensity == .compact
    }

    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile) {
        applyReaderProfile(profile)
    }

    func readerProfilePicker(_ picker: ReaderProfilePickerView, didSelect profile: ReaderProfile) {
        applyReaderProfile(profile)
    }
}
