import AppKit

/// Settings → Updates: which version this is, whether a newer one is waiting,
/// and when Downright last looked.
@MainActor
final class UpdateStatusView: NSView {
    private let coordinator: UpdateCoordinator
    private let isConfigured: Bool
    private let version = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let lastChecked = NSTextField(labelWithString: "")
    private let action = NSButton(title: "", target: nil, action: nil)
    private let checkNow = NSButton(title: L10n.tr("Check Now"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var observer: NSObjectProtocol?

    /// A build either carries the update configuration or it doesn't, so it's
    /// read once; passing it in lets a build without one show the others.
    init(coordinator: UpdateCoordinator = .shared, isConfigured: Bool? = nil) {
        self.coordinator = coordinator
        self.isConfigured = isConfigured ?? coordinator.isUpdateConfigurationPresent
        super.init(frame: .zero)

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        version.font = .systemFont(ofSize: 13, weight: .semibold)
        version.isSelectable = true
        status.font = .systemFont(ofSize: 12)
        lastChecked.font = .systemFont(ofSize: 11)
        lastChecked.textColor = .secondaryLabelColor
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        action.target = self
        action.action = #selector(runAction)
        checkNow.target = self
        checkNow.action = #selector(check)
        let whatsNew = NSButton(title: L10n.tr("What's New"), target: self, action: #selector(showWhatsNew))

        let text = NSStackView(views: [version, status, lastChecked])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let buttons = NSStackView(views: [action, checkNow, whatsNew, spinner])
        buttons.spacing = 8

        for view in [icon, text, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor),
            icon.widthAnchor.constraint(equalToConstant: 48),
            icon.heightAnchor.constraint(equalToConstant: 48),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            text.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            text.topAnchor.constraint(equalTo: topAnchor),
            buttons.leadingAnchor.constraint(equalTo: text.leadingAnchor),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            buttons.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 10),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        observer = NotificationCenter.default.addObserver(
            forName: UpdateCoordinator.stateDidChange, object: coordinator, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    /// Between cycles only a finished download is still waiting.
    private var pendingUpdate: UpdateMetadata? {
        coordinator.phase == .idle ? coordinator.downloadedUpdate : coordinator.pendingUpdate
    }

    private var current: UpdateStatus {
        UpdateStatus(
            phase: coordinator.phase,
            pendingVersion: pendingUpdate?.displayVersionString,
            hasChecked: coordinator.lastUpdateCheckDate != nil,
            isConfigured: isConfigured
        )
    }

    private func refresh() {
        let info = Bundle.main.infoDictionary ?? [:]
        let number = info["CFBundleShortVersionString"] as? String ?? "—"
        let build = info["CFBundleVersion"] as? String ?? "—"
        version.stringValue = L10n.tr("Downright %@ (%@)", number, build)
        status.stringValue = current.message
        lastChecked.stringValue = coordinator.lastUpdateCheckDate.map {
            L10n.tr("Last checked %@", L10n.formatDate($0, dateStyle: .medium, timeStyle: .short))
        } ?? ""
        lastChecked.isHidden = lastChecked.stringValue.isEmpty
        action.title = current.action?.title ?? ""
        action.isHidden = current.action == nil
        // A finished download installs through a fresh check.
        action.isEnabled = coordinator.phase != .idle || coordinator.canCheckForUpdates
        action.keyEquivalent = current.action == nil ? "" : "\r"
        checkNow.isHidden = !isConfigured
        checkNow.isEnabled = coordinator.canCheckForUpdates
        if case .checking = coordinator.phase { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    @objc private func check() { coordinator.checkForUpdates() }

    @objc private func showWhatsNew() {
        _ = (NSApp.delegate as? AppDelegate)?.handleApplicationCommand(.whatsNew)
    }

    @objc private func runAction() {
        switch current.action {
        case .updateNow, .restart, .learnMore: coordinator.userDidPressUpdateNow()
        case .details: coordinator.showPanel()
        case nil: break
        }
    }
}
