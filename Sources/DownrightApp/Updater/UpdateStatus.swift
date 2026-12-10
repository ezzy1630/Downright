import Foundation

/// Where updates stand, in one sentence, for Settings.
struct UpdateStatus: Equatable {
    /// What the button beside the sentence does, when there's a next step.
    enum Action: Equatable {
        case updateNow, restart, details, learnMore

        var title: String {
            switch self {
            case .updateNow: return L10n.tr("Update Now")
            case .restart: return L10n.tr("Restart to Update")
            case .details: return L10n.tr("Show Details")
            case .learnMore: return L10n.tr("Learn More")
            }
        }
    }

    var message: String
    var action: Action?

    /// "Up to date" is only said right after a check found nothing.  Between
    /// checks all Downright knows is that nothing is waiting.
    init(phase: UpdateStateMachine.UpdatePhase, pendingVersion: String?, hasChecked: Bool, isConfigured: Bool = true) {
        guard isConfigured else {
            message = L10n.tr("Updates are off in this build")
            return
        }
        switch phase {
        case .idle:
            if let pendingVersion {
                message = L10n.tr("Version %@ is ready to install", pendingVersion)
                action = .updateNow
            } else if hasChecked {
                message = L10n.tr("No update is waiting")
            } else {
                message = L10n.tr("Downright hasn’t checked for updates yet")
            }
        case .checking:
            message = L10n.tr("Checking for updates…")
        case .available(let update, let stage):
            message = stage == .notDownloaded
                ? L10n.tr("Version %@ is available", update.displayVersionString)
                : L10n.tr("Version %@ is ready to install", update.displayVersionString)
            action = .updateNow
        case .downloading, .extracting:
            message = pendingVersion.map { L10n.tr("Downloading version %@…", $0) } ?? L10n.tr("Downloading update…")
            action = .details
        case .readyToRelaunch:
            message = pendingVersion.map { L10n.tr("Version %@ is ready to install", $0) }
                ?? L10n.tr("An update is ready to install")
            action = .updateNow
        case .waitingForTermination:
            message = pendingVersion.map { L10n.tr("Version %@ installs when Downright quits", $0) }
                ?? L10n.tr("An update installs when Downright quits")
            action = .restart
        case .installing:
            message = L10n.tr("Installing the update…")
        case .informational(let update):
            message = L10n.tr("Version %@ is available", update.displayVersionString)
            action = .learnMore
        case .upToDate:
            message = L10n.tr("Downright is up to date")
        case .failed:
            message = L10n.tr("The last update check didn’t finish")
            action = .details
        }
    }
}
