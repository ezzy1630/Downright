import AppKit
import MarkdownRender

@MainActor
protocol ReaderProfilePickerDelegate: AnyObject {
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile)
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didSelect profile: ReaderProfile)
}

/// A transient, keyboard-first profile picker. Profiles own reader metrics;
/// themes and colors stay in ThemeStore.
@MainActor
final class ReaderProfilePickerView: NSView, PanelSurface {
    weak var delegate: ReaderProfilePickerDelegate?

    var styleSheet: StyleSheet {
        didSet { backdrop.styleSheet = styleSheet; applyStyle() }
    }

    var preferredWidth: CGFloat { PanelMetrics.listWidth }
    private(set) var selectedProfile: ReaderProfile
    /// The profile that was active when the picker opened.  Every control here
    /// previews live into the document, so there has to be a way back (§11.4).
    private var initialProfile: ReaderProfile?
    var profiles: [ReaderProfile] { builtIns + customProfiles }
    var customProfiles: [ReaderProfile] {
        didSet { reloadProfileList() }
    }

    private let store: ReaderProfileStore
    private let builtIns = ReaderProfile.builtIns
    private let backdrop: PanelBackdrop
    private let titleLabel = NSTextField(labelWithString: Command.readerProfiles.panelTitle)
    private let detailLabel = NSTextField(labelWithString: L10n.tr("Presentation settings only"))
    /// Shown only when the profiles file couldn't be read and was moved
    /// aside: the picker is where the missing custom profiles are visible,
    /// so it is where the reason belongs.
    private let recoveryLabel = NSTextField(wrappingLabelWithString: "")
    private let profilePopup = NSPopUpButton()
    private var profilePopupTopBelowDetail: NSLayoutConstraint?
    private var profilePopupTopBelowRecovery: NSLayoutConstraint?
    private let nameField = NSTextField()
    private let saveButton = NSButton(title: L10n.tr("Save as Custom"), target: nil, action: nil)
    private let deleteButton = NSButton(title: L10n.tr("Delete Custom"), target: nil, action: nil)
    private let revertButton = NSButton(title: L10n.tr("Revert"), target: nil, action: nil)
    private let doneButton = NSButton(title: L10n.tr("Done"), target: nil, action: nil)
    private let measureChoices = TypographyConfig.measureChoices.map(Int.init)
    private var controls: [NSPopUpButton] = []
    private var isReloading = false

    convenience init() { self.init(store: JSONReaderProfileStore(url: AppPaths.supportDirectory.appendingPathComponent("reader-profiles.json"))) }

    init(store: ReaderProfileStore, styleSheet: StyleSheet = .current) {
        self.store = store
        self.styleSheet = styleSheet
        self.customProfiles = store.loadCustomProfiles()
        self.selectedProfile = ReaderProfile.builtIns[0]
        self.backdrop = PanelBackdrop(styleSheet: styleSheet)
        super.init(frame: .zero)
        deleteButton.hasDestructiveAction = true
        buildInterface()
        reloadProfileList()
        applyStyle()
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Reader profile picker"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Why custom profiles are missing, when the last load recovered a file
    /// that couldn't be read.  Nil when profiles loaded (or were absent) —
    /// the same `recovered` state `Preferences` reports at launch, surfaced
    /// here because this panel is where the load happens.
    var recoveryNotice: String? {
        guard case .recovered(let backup) = store.loadState else { return nil }
        return Self.recoveryMessage(backup: backup)
    }

    private static func recoveryMessage(backup: URL?) -> String {
        let whereItWent = backup.map { L10n.tr("The old file is kept as %@.", $0.lastPathComponent) }
            ?? L10n.tr("The old file couldn't be kept.")
        return L10n.tr("Your custom reader profiles couldn't be read. Downright is using the built-in profiles. %@", whereItWent)
    }

    func selectProfile(id: String) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        selectedProfile = profile
        // The first selection is the host telling the picker what was already
        // active; that is the state Revert returns to.
        if initialProfile == nil { initialProfile = profile }
        reloadProfileList()
        updateRevertState()
        delegate?.readerProfilePicker(self, didSelect: profile)
        delegate?.readerProfilePicker(self, didPreview: profile)
    }

    func updatePreview() {
        delegate?.readerProfilePicker(self, didPreview: selectedProfile)
    }

    func saveCustomProfileForTesting(name: String) {
        nameField.stringValue = name
        saveCustom(nil)
    }

    private func buildInterface() {
        installBackdrop(backdrop)

        for (field, font) in [(titleLabel, PanelFont.title), (detailLabel, PanelFont.secondary)] {
            field.font = font
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
        }

        recoveryLabel.font = PanelFont.secondary
        recoveryLabel.translatesAutoresizingMaskIntoConstraints = false
        recoveryLabel.isHidden = true
        addSubview(recoveryLabel)
        // The popup hangs below the recovery notice when it shows, below
        // the detail line otherwise; `updateRecoveryNotice` swaps these.
        profilePopupTopBelowDetail = profilePopup.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 12)
        profilePopupTopBelowRecovery = profilePopup.topAnchor.constraint(equalTo: recoveryLabel.bottomAnchor, constant: 10)

        profilePopup.target = self
        profilePopup.action = #selector(profileChanged(_:))
        profilePopup.setAccessibilityLabel(L10n.tr("Reader profile"))
        profilePopup.translatesAutoresizingMaskIntoConstraints = false
        addSubview(profilePopup)

        nameField.placeholderString = L10n.tr("Custom profile name")
        nameField.font = PanelFont.row
        nameField.setAccessibilityLabel(L10n.tr("Custom profile name"))
        nameField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameField)

        saveButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveCustom(_:))
        saveButton.setAccessibilityLabel(L10n.tr("Save reader profile as custom"))
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(saveButton)

        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteCustom(_:))
        deleteButton.setAccessibilityLabel(L10n.tr("Delete custom reader profile"))
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(deleteButton)

        addControl(label: L10n.tr("Typography scale"), titles: ReaderTypographyScale.allCases.map(\.title))
        addControl(label: L10n.tr("Measure width"), titles: measureChoices.map { L10n.measureTitle(CGFloat($0)) })
        addControl(label: L10n.tr("Chrome density"), titles: ReaderChromeDensity.allCases.map(\.title))
        addControl(label: L10n.tr("Motion"), titles: ReaderMotionPreference.allCases.map(\.title))

        // Every control above writes straight into the live style sheet, so the
        // panel owes the reader both a way back and a way out.
        revertButton.bezelStyle = .rounded
        revertButton.controlSize = .small
        revertButton.target = self
        revertButton.action = #selector(revert(_:))
        revertButton.setAccessibilityLabel(L10n.tr("Revert to the profile that was active"))
        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .small
        doneButton.keyEquivalent = "\r"
        doneButton.target = self
        doneButton.action = #selector(finish(_:))
        doneButton.setAccessibilityLabel(L10n.tr("Close the reader profile picker"))

        let dismissRow = NSStackView(views: [revertButton, doneButton])
        dismissRow.orientation = .horizontal
        dismissRow.alignment = .centerY
        dismissRow.spacing = 8
        dismissRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dismissRow)

        NSLayoutConstraint.activate([
            dismissRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            dismissRow.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: PanelMetrics.inset),
            dismissRow.topAnchor.constraint(
                equalTo: (controls.last ?? saveButton).bottomAnchor, constant: 14
            ),
            dismissRow.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -PanelMetrics.inset),
        ])

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            recoveryLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            recoveryLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            recoveryLabel.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 6),
            profilePopup.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            profilePopup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            nameField.leadingAnchor.constraint(equalTo: profilePopup.leadingAnchor),
            nameField.trailingAnchor.constraint(equalTo: profilePopup.trailingAnchor),
            nameField.topAnchor.constraint(equalTo: profilePopup.bottomAnchor, constant: 8),
            saveButton.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            saveButton.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 6),
            deleteButton.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),
            deleteButton.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
        ])
        // No key equivalent here: this button used to claim ⌘⇧S and take Save
        // As… away from the document for as long as the panel was open (§7.2).
    }

    private func addControl(label: String, titles: [String]) {
        let name = NSTextField(labelWithString: label)
        name.font = PanelFont.row
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.translatesAutoresizingMaskIntoConstraints = false
        let popup = NSPopUpButton()
        popup.addItems(withTitles: titles)
        popup.target = self
        popup.action = #selector(controlChanged(_:))
        popup.setAccessibilityLabel(label)
        popup.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        popup.translatesAutoresizingMaskIntoConstraints = false
        controls.append(popup)
        addSubview(name)
        addSubview(popup)
        let previous = controls.dropLast().last
        let top = previous?.bottomAnchor ?? saveButton.bottomAnchor
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            name.topAnchor.constraint(equalTo: top, constant: 10),
            popup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            popup.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            popup.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 8),
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
        ])
    }

    private func reloadProfileList() {
        isReloading = true
        profilePopup.removeAllItems()
        profilePopup.addItems(withTitles: profiles.map(\.displayName))
        profilePopup.selectItem(at: profiles.firstIndex(where: { $0.id == selectedProfile.id }) ?? 0)
        loadControls()
        isReloading = false
        updateRecoveryNotice()
    }

    /// Reflects the store's load state in the panel: a recovered profiles
    /// file gets its plain-language notice (and backup name) above the
    /// profile list; a clean load — including a save, which rewrites the
    /// file healthy — takes it away again.
    private func updateRecoveryNotice() {
        guard let notice = recoveryNotice else {
            recoveryLabel.isHidden = true
            recoveryLabel.stringValue = ""
            profilePopupTopBelowRecovery?.isActive = false
            profilePopupTopBelowDetail?.isActive = true
            return
        }
        recoveryLabel.stringValue = notice
        recoveryLabel.isHidden = false
        profilePopupTopBelowDetail?.isActive = false
        profilePopupTopBelowRecovery?.isActive = true
    }

    private func loadControls() {
        isReloading = true
        controls[safe: 0]?.selectItem(at: ReaderTypographyScale.allCases.firstIndex(of: selectedProfile.typographyScale) ?? 0)
        let measure = measureChoices.firstIndex(of: Int(TypographyConfig.clampedMeasureCharacters(selectedProfile.measureCharacters))) ?? 10
        controls[safe: 1]?.selectItem(at: measure)
        controls[safe: 2]?.selectItem(at: ReaderChromeDensity.allCases.firstIndex(of: selectedProfile.chromeDensity) ?? 0)
        controls[safe: 3]?.selectItem(at: ReaderMotionPreference.allCases.firstIndex(of: selectedProfile.motionPreference) ?? 0)
        nameField.stringValue = selectedProfile.isBuiltIn ? "" : selectedProfile.name
        deleteButton.isEnabled = !selectedProfile.isBuiltIn
        isReloading = false
    }

    @objc private func profileChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard !isReloading, profiles.indices.contains(index) else { return }
        selectedProfile = profiles[index]
        loadControls()
        delegate?.readerProfilePicker(self, didSelect: selectedProfile)
        updatePreview()
    }

    @objc private func controlChanged(_ sender: NSPopUpButton) {
        guard !isReloading else { return }
        guard sender.indexOfSelectedItem >= 0 else { return }
        var profile = selectedProfile
        if controls.indices.contains(0), sender === controls[0] { profile.typographyScale = ReaderTypographyScale.allCases[sender.indexOfSelectedItem] }
        else if controls.indices.contains(1), sender === controls[1] { profile.measureCharacters = CGFloat(measureChoices[sender.indexOfSelectedItem]) }
        else if controls.indices.contains(2), sender === controls[2] { profile.chromeDensity = ReaderChromeDensity.allCases[sender.indexOfSelectedItem] }
        else if controls.indices.contains(3), sender === controls[3] { profile.motionPreference = ReaderMotionPreference.allCases[sender.indexOfSelectedItem] }
        selectedProfile = profile
        updateRevertState()
        updatePreview()
    }

    // MARK: - Revert and dismiss

    @objc private func revert(_ sender: Any?) {
        guard let initialProfile else { return }
        selectedProfile = initialProfile
        reloadProfileList()
        updateRevertState()
        delegate?.readerProfilePicker(self, didSelect: initialProfile)
        updatePreview()
    }

    @objc private func finish(_ sender: Any?) {
        enclosingInspectorHost?.requestClose()
    }

    private func updateRevertState() {
        revertButton.isEnabled = initialProfile != nil && initialProfile != selectedProfile
    }

    @objc private func saveCustom(_ sender: Any?) {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var profile = selectedProfile
        profile.id = UUID().uuidString
        profile.name = name.isEmpty ? "Custom" : name
        profile.isBuiltIn = false
        customProfiles.append(profile)
        store.saveCustomProfiles(customProfiles)
        selectedProfile = profile
        reloadProfileList()
        delegate?.readerProfilePicker(self, didSelect: profile)
        updatePreview()
    }

    @objc private func deleteCustom(_ sender: Any?) {
        guard !selectedProfile.isBuiltIn else { return }
        customProfiles.removeAll { $0.id == selectedProfile.id }
        store.saveCustomProfiles(customProfiles)
        selectedProfile = builtIns[0]
        reloadProfileList()
        delegate?.readerProfilePicker(self, didSelect: selectedProfile)
        updatePreview()
    }

    private func applyStyle() {
        titleLabel.textColor = styleSheet.text
        detailLabel.textColor = styleSheet.textSecondary
        recoveryLabel.textColor = styleSheet.text
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
