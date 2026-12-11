import AppKit
import MarkdownRender

@MainActor
protocol ReaderProfilePickerDelegate: AnyObject {
    func readerProfilePicker(_ picker: ReaderProfilePickerView, didPreview profile: ReaderProfile?)
}

/// A transient, keyboard-first profile picker. Profiles own reader metrics;
/// themes and colors stay in ThemeStore.
@MainActor
final class ReaderProfilePickerView: NSView, PanelSurface, FloatingContentMeasuring {
    weak var delegate: ReaderProfilePickerDelegate?
    var onContentSizeChange: (() -> Void)?

    var styleSheet: StyleSheet {
        didSet { backdrop.styleSheet = styleSheet; applyStyle() }
    }

    var preferredWidth: CGFloat { PanelMetrics.listWidth }
    var fittedContentHeight: CGFloat { form.fittingSize.height }
    var minimumFloatingContentHeight: CGFloat { fittedContentHeight }
    var selectedProfile: ReaderProfile { previewProfile ?? defaultProfile }
    private var previewProfile: ReaderProfile?
    /// The document's profile when the picker opened.  Every control here
    /// previews live into the document, so there has to be a way back (§11.4).
    private var initialProfile: ReaderProfile?
    private var defaultProfile: ReaderProfile {
        var profile = ReaderProfile.builtIns[0]
        profile.measureCharacters = styleSheet.theme.typography.measureCharacters
        return profile
    }
    var profiles: [ReaderProfile] { builtIns + customProfiles }
    private(set) var customProfiles: [ReaderProfile]
    private var saveFailed = false

    private let store: ReaderProfileStore
    private let builtIns = ReaderProfile.builtIns
    private let backdrop: PanelBackdrop
    private let detailLabel = NSTextField(labelWithString: L10n.tr("Changes how documents look, not what’s in them"))
    /// Shows read and write failures beside the affected profile list.
    private let recoveryLabel = NSTextField(wrappingLabelWithString: "")
    private let form = ReaderProfileFormView()
    private let fields = NSStackView()
    private lazy var scrollView = PanelList.makeScrollView(documentView: form)
    private let profilePopup = NSPopUpButton()
    private let nameField = NSTextField()
    private let saveButton = NSButton(title: L10n.tr("Save as Custom"), target: nil, action: nil)
    private let deleteButton = NSButton(title: L10n.tr("Delete Custom"), target: nil, action: nil)
    private let revertButton = NSButton(title: L10n.tr("Revert"), target: nil, action: nil)
    private let doneButton = NSButton(title: L10n.tr("Done"), target: nil, action: nil)
    private let measureChoices = TypographyConfig.measureChoices.map(Int.init)
    private var controls: [NSPopUpButton] = []
    private var isReloading = false

    init(store: ReaderProfileStore, styleSheet: StyleSheet = .current, activeProfile: ReaderProfile? = nil) {
        self.store = store
        self.styleSheet = styleSheet
        self.customProfiles = store.loadCustomProfiles()
        self.previewProfile = activeProfile
        self.initialProfile = activeProfile
        self.backdrop = PanelBackdrop(styleSheet: styleSheet)
        super.init(frame: .zero)
        deleteButton.hasDestructiveAction = true
        buildInterface()
        reloadProfileList()
        updateRevertState()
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
            ?? L10n.tr("The original file is still in Downright's Application Support folder. Reopen this picker once the file is accessible.")
        return L10n.tr("Your custom reader profiles couldn't be read. Downright is using the built-in profiles. %@", whereItWent)
    }

    func selectProfile(id: String) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        previewProfile = profile
        reloadProfileList()
        updatePreview()
    }

    func prepareForPresentation(profile: ReaderProfile?) {
        previewProfile = profile
        initialProfile = profile
        saveFailed = false
        customProfiles = store.loadCustomProfiles()
        reloadProfileList()
        updateRevertState()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Picks up profiles saved elsewhere, keeping a name being typed here.
    func reloadSavedProfiles() {
        let draft = (id: selectedProfile.id, name: nameField.stringValue)
        customProfiles = store.loadCustomProfiles()
        reloadProfileList()
        if selectedProfile.id == draft.id { nameField.stringValue = draft.name }
    }

    private func updatePreview() {
        updateRevertState()
        delegate?.readerProfilePicker(self, didPreview: previewProfile)
    }

    func saveCustomProfileForTesting(name: String) {
        nameField.stringValue = name
        saveCustom(nil)
    }

    private func buildInterface() {
        installBackdrop(backdrop)

        addSubview(scrollView)
        form.translatesAutoresizingMaskIntoConstraints = false
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        fields.translatesAutoresizingMaskIntoConstraints = false
        form.addSubview(fields)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            form.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            fields.leadingAnchor.constraint(equalTo: form.leadingAnchor, constant: PanelMetrics.inset),
            fields.trailingAnchor.constraint(equalTo: form.trailingAnchor, constant: -PanelMetrics.inset),
            fields.topAnchor.constraint(equalTo: form.topAnchor, constant: 10),
            fields.bottomAnchor.constraint(equalTo: form.bottomAnchor, constant: -PanelMetrics.inset),
        ])

        detailLabel.font = PanelFont.secondary
        detailLabel.lineBreakMode = .byTruncatingTail
        addFormRow(detailLabel)
        fields.setCustomSpacing(12, after: detailLabel)

        recoveryLabel.font = PanelFont.secondary
        recoveryLabel.isHidden = true
        addFormRow(recoveryLabel)

        profilePopup.target = self
        profilePopup.action = #selector(profileChanged(_:))
        profilePopup.setAccessibilityLabel(L10n.tr("Reader profile"))
        addFormRow(profilePopup, minimumHeight: 28)

        nameField.placeholderString = L10n.tr("Custom profile name")
        nameField.font = PanelFont.row
        nameField.setAccessibilityLabel(L10n.tr("Custom profile name"))
        addFormRow(nameField, minimumHeight: 24)

        saveButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveCustom(_:))
        saveButton.setAccessibilityLabel(L10n.tr("Save reader profile as custom"))

        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteCustom(_:))
        deleteButton.setAccessibilityLabel(L10n.tr("Delete custom reader profile"))
        let customActions = NSStackView(views: [saveButton, deleteButton])
        customActions.orientation = .horizontal
        customActions.alignment = .centerY
        customActions.distribution = .equalSpacing
        customActions.spacing = 8
        addFormRow(customActions, minimumHeight: 28)

        addControl(label: L10n.tr("Text size"), titles: ReaderTypographyScale.allCases.map(\.title))
        addControl(label: L10n.tr("Line width"), titles: measureChoices.map { L10n.measureTitle(CGFloat($0)) })
        addControl(label: L10n.tr("Interface density"), titles: ReaderChromeDensity.allCases.map(\.title))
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
        let dismissContainer = NSView()
        dismissRow.translatesAutoresizingMaskIntoConstraints = false
        dismissContainer.addSubview(dismissRow)
        addFormRow(dismissContainer, minimumHeight: 24)
        NSLayoutConstraint.activate([
            dismissRow.trailingAnchor.constraint(equalTo: dismissContainer.trailingAnchor),
            dismissRow.leadingAnchor.constraint(greaterThanOrEqualTo: dismissContainer.leadingAnchor),
            dismissRow.centerYAnchor.constraint(equalTo: dismissContainer.centerYAnchor),
            dismissContainer.heightAnchor.constraint(greaterThanOrEqualTo: dismissRow.heightAnchor),
        ])
        // No key equivalent here: this button used to claim ⌘⇧S and take Save
        // As… away from the document for as long as the panel was open (§7.2).
    }

    /// The form owns its row heights even before its AppKit controls have a window.
    private func addFormRow(_ row: NSView, minimumHeight: CGFloat = 0) {
        row.translatesAutoresizingMaskIntoConstraints = false
        fields.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: fields.widthAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight),
        ])
    }

    private func addControl(label: String, titles: [String]) {
        let name = NSTextField(labelWithString: label)
        name.font = PanelFont.row
        name.lineBreakMode = .byTruncatingTail
        name.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let popup = NSPopUpButton()
        popup.addItems(withTitles: titles)
        popup.target = self
        popup.action = #selector(controlChanged(_:))
        popup.setAccessibilityLabel(label)
        popup.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        controls.append(popup)
        let row = NSStackView(views: [name, popup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        addFormRow(row, minimumHeight: 28)
        popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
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

    private func updateRecoveryNotice() {
        var notices = [recoveryNotice].compactMap { $0 }
        if saveFailed {
            notices.append(L10n.tr("Downright couldn't save changes to your custom reader profiles."))
        }
        let notice = notices.joined(separator: "\n")
        let noticeChanged = recoveryLabel.stringValue != notice
        defer { if noticeChanged { onContentSizeChange?() } }
        guard !notice.isEmpty else {
            recoveryLabel.isHidden = true
            recoveryLabel.stringValue = ""
            return
        }
        recoveryLabel.stringValue = notice
        recoveryLabel.isHidden = false
    }

    private func loadControls() {
        isReloading = true
        controls.element(at: 0)?.selectItem(at: ReaderTypographyScale.allCases.firstIndex(of: selectedProfile.typographyScale) ?? 0)
        let measure = measureChoices.firstIndex(of: Int(TypographyConfig.clampedMeasureCharacters(selectedProfile.measureCharacters))) ?? 10
        controls.element(at: 1)?.selectItem(at: measure)
        controls.element(at: 2)?.selectItem(at: ReaderChromeDensity.allCases.firstIndex(of: selectedProfile.chromeDensity) ?? 0)
        controls.element(at: 3)?.selectItem(at: ReaderMotionPreference.allCases.firstIndex(of: selectedProfile.motionPreference) ?? 0)
        nameField.stringValue = selectedProfile.isBuiltIn ? "" : selectedProfile.name
        deleteButton.isEnabled = !selectedProfile.isBuiltIn
        isReloading = false
    }

    @objc private func profileChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard !isReloading, profiles.indices.contains(index) else { return }
        previewProfile = profiles[index]
        loadControls()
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
        previewProfile = profile
        updatePreview()
    }

    // MARK: - Revert and dismiss

    @objc private func revert(_ sender: Any?) {
        previewProfile = initialProfile
        reloadProfileList()
        updatePreview()
    }

    @objc private func finish(_ sender: Any?) {
        enclosingInspectorHost?.requestClose()
    }

    private func updateRevertState() {
        revertButton.isEnabled = initialProfile != previewProfile
    }

    @objc private func saveCustom(_ sender: Any?) {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var profile = selectedProfile
        profile.id = UUID().uuidString
        profile.name = name.isEmpty ? "Custom" : name
        profile.isBuiltIn = false
        guard saveProfileChange(.upsert(profile)) else { return }
        previewProfile = profile
        reloadProfileList()
        updatePreview()
    }

    @objc private func deleteCustom(_ sender: Any?) {
        guard !selectedProfile.isBuiltIn else { return }
        guard saveProfileChange(.remove(id: selectedProfile.id)) else { return }
        previewProfile = builtIns[0]
        reloadProfileList()
        updatePreview()
    }

    private func saveProfileChange(_ change: ReaderProfileChange) -> Bool {
        guard let profiles = store.save(change) else {
            saveFailed = true
            updateRecoveryNotice()
            return false
        }
        saveFailed = false
        customProfiles = profiles
        return true
    }

    private func applyStyle() {
        detailLabel.textColor = styleSheet.textSecondary
        recoveryLabel.textColor = styleSheet.text
    }
}

private final class ReaderProfileFormView: NSView {
    override var isFlipped: Bool { true }
}
