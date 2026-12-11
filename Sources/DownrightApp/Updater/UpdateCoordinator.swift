import AppKit
import Foundation
import Sparkle

final class Capability<T> {
    private var body: ((T) -> Void)?
    init(_ body: @escaping (T) -> Void) { self.body = body }
    var isArmed: Bool { body != nil }
    func call(_ value: T) {
        let body = self.body
        self.body = nil
        body?(value)
    }
    func discard() { body = nil }
}

enum UpdateConfiguration {
    static func isValid(infoDictionary: [String: Any]) -> Bool {
        guard let feedString = infoDictionary["SUFeedURL"] as? String,
              let feedURL = URL(string: feedString),
              feedURL.scheme?.lowercased() == "https",
              feedURL.host?.isEmpty == false,
              let publicKey = infoDictionary["SUPublicEDKey"] as? String,
              let publicKeyData = Data(base64Encoded: publicKey),
              publicKeyData.count == 32
        else {
            return false
        }
        return true
    }
}

enum UpdatePillModel: Equatable {
    case updateNow(version: String, isReady: Bool)
    case restartToUpdate
    case progress(String, Double?)
    case warning
    case informational(String)

    static let hidden: UpdatePillModel? = nil

    var offersInstall: Bool {
        switch self {
        case .updateNow, .restartToUpdate: return true
        case .progress, .warning, .informational: return false
        }
    }
}

enum UpdateUserChoice: Equatable {
    case install
    case later
    case skip
}

@MainActor
final class UpdateCoordinator: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    static let shared = UpdateCoordinator()
    static let stateDidChange = Notification.Name("Downright.UpdateCoordinator.stateDidChange")

    private(set) var machine = UpdateStateMachine()
    private(set) var downloadedUpdate: UpdateMetadata?

    private(set) var currentCycleIsUserInitiated = false

    private(set) var panelShowCount = 0

    private(set) var isExpeditedInstall = false

    private(set) var currentCycleUpdate: UpdateMetadata?

    var phase: UpdateStateMachine.UpdatePhase { machine.phase }

    var isRunning: Bool { engine?.isRunning ?? isUpdaterRunning }

    var automaticallyChecksForUpdates: Bool {
        get { engine?.automaticallyChecksForUpdates ?? updater?.automaticallyChecksForUpdates ?? false }
        set {
            if let engine {
                engine.automaticallyChecksForUpdates = newValue
            } else if let updater {
                updater.automaticallyChecksForUpdates = newValue
            } else {
                return
            }
            notifyStateChanged()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { engine?.automaticallyDownloadsUpdates ?? updater?.automaticallyDownloadsUpdates ?? false }
        set {
            if let engine {
                engine.automaticallyDownloadsUpdates = newValue
            } else if let updater {
                updater.automaticallyDownloadsUpdates = newValue
            } else {
                return
            }
            notifyStateChanged()
        }
    }

    var lastUpdateCheckDate: Date? { engine?.lastUpdateCheckDate ?? updater?.lastUpdateCheckDate }

    var canCheckForUpdates: Bool {
        guard isConfigured else { return false }
        return updateCheckAvailability ?? (startupFailure != nil)
    }

    private var updateCheckAvailability: Bool? {
        engine?.canCheckForUpdates ?? updater?.canCheckForUpdates
    }

    var isUpdateConfigurationPresent: Bool { isConfigured }

    private var engine: (any UpdateEngine)?
    private var updater: SPUUpdater?
    private var checkAvailabilityObservation: NSKeyValueObservation?
    private var isUpdaterRunning = false
    private var panel: UpdateWindowController?
    private var startupFailure: UpdateFailure?

    private var isConfigured: Bool {
        UpdateConfiguration.isValid(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    private override init() {
        super.init()
    }

    init(engine: (any UpdateEngine)?) {
        self.engine = engine
        super.init()
        engine?.onBackgroundUpdateStaged = { [weak self] update in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.backgroundUpdateStaged(update) }
            } else {
                Task { @MainActor [weak self] in self?.backgroundUpdateStaged(update) }
            }
        }
    }

    var suppressUIForTesting = false

    func start() {
        guard engine == nil else { return }
        guard isConfigured else {
            return
        }
        // The coordinator is its own user driver and updater delegate.  The
        // delegate half matters: with automatic downloads enabled, silent
        // background cycles report staged updates through the updater delegate.
        let updater = SPUUpdater(
            hostBundle: Bundle.main,
            applicationBundle: Bundle.main,
            userDriver: self,
            delegate: self
        )
        self.updater = updater
        checkAvailabilityObservation = updater.observe(\.canCheckForUpdates) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.notifyStateChanged() }
        }
        do {
            updater.clearFeedURLFromUserDefaults()
            try updater.start()
            isUpdaterRunning = true
            if startupFailure != nil { machine.reduce(.dismissed) }
            startupFailure = nil
            notifyStateChanged()
        } catch {
            checkAvailabilityObservation = nil
            self.updater = nil
            isUpdaterRunning = false
            let failure = UpdateFailure(error: error)
            startupFailure = failure
            machine.reduce(.updaterError(failure))
            notifyStateChanged()
        }
    }

    func tearDownForTesting() {
        discardAllCapabilities()
        engine?.onBackgroundUpdateStaged = nil
        machine = UpdateStateMachine()
        downloadedUpdate = nil
        currentCycleUpdate = nil
        panel = nil
        engine = nil
        checkAvailabilityObservation = nil
        updater = nil
        isUpdaterRunning = false
        startupFailure = nil
        isExpeditedInstall = false
        releaseNotes = .none
        notifyStateChanged()
    }

    func checkForUpdates() {
        guard isConfigured else {
            presentDisabledAlert()
            return
        }
        if engine == nil, updater == nil { start() }
        if engine != nil {
            engine?.checkForUpdates()
        } else if isUpdaterRunning {
            updater?.checkForUpdates()
        } else if startupFailure != nil {
            showPanel()
        }
    }

    private func requestUpdateCheck() {
        if let engine {
            engine.checkForUpdates()
        } else {
            updater?.checkForUpdates()
        }
    }

    func showPanel() {
        panelShowCount += 1
        guard !suppressUIForTesting else { return }
        panel = panel ?? UpdateWindowController(coordinator: self)
        panel?.showWindow(nil)
        panel?.window?.makeKeyAndOrderFront(nil)
    }

    func closePanel() {
        guard !suppressUIForTesting else { return }
        panel?.window?.performClose(nil)
    }

    /// Unsaved work is deliberately *not* handled here.  Sparkle's install
    /// asks the app to terminate, which runs `applicationShouldTerminate` and
    /// the one policy this app has for dirty buffers — ask, and cancel the
    /// quit if the reader cancels.  A second flush here would be a second
    /// policy for the same moment, and the state machine already carries
    /// `.waitingForTermination` for the cancelled case.
    func userDidPressUpdateNow() {
        switch machine.phase {
        case .waitingForTermination:
            userDidRetryTermination()
        case .failed:
            showPanel()
        case .downloading, .extracting, .checking:
            showPanel()
        case .informational(let metadata):
            userDidRequestLearnMore(metadata)
        default:
            if readyReply?.isArmed == true || choiceReply?.isArmed == true {
                userDidChooseInstall()
            } else if downloadedUpdate != nil, isRunning, updateCheckAvailability == true {
                isExpeditedInstall = true
                requestUpdateCheck()
            }
        }
        notifyStateChanged()
    }

    func userDidChooseInstall() {
        if readyReply?.isArmed == true {
            consume(&readyReply, value: .install)
        } else if choiceReply?.isArmed == true {
            consume(&choiceReply, value: .install)
        } else if downloadedUpdate != nil {
            // A background download with no pending prompt: asking Sparkle to
            // check again presents the already-downloaded update for install.
            checkForUpdates()
        }
    }

    /// Retry after a failed check/download.  The failed cycle must finish
    /// (acknowledge) before Sparkle will allow a new one, so the new check is
    /// scheduled for the next runloop turn.
    func userDidRetry() {
        guard case .failed = machine.phase else { return }
        consume(&acknowledgement, value: ())
        discardAllCapabilities()
        machine.reduce(.dismissed)
        downloadedUpdate = nil
        DispatchQueue.main.async { [weak self] in
            self?.checkForUpdates()
        }
    }

    func userDidChooseLater() {
        if choiceReply?.isArmed == true {
            consume(&choiceReply, value: .later)
            machine.reduce(.dismissed)
            closePanel()
        } else if readyReply?.isArmed == true {
            consume(&readyReply, value: .later)
            closePanel()
        } else if case .upToDate = machine.phase {
            userDidAcknowledge()
            closePanel()
        } else {
            closePanel()
        }
        notifyStateChanged()
    }

    func userDidChooseSkip() {
        consume(&choiceReply, value: .skip)
        machine.reduce(.dismissed)
        closePanel()
        notifyStateChanged()
    }

    func userDidCancelCheck() {
        consume(&checkCancellation, value: ())
        machine.reduce(.checkCancelled)
        closePanel()
        notifyStateChanged()
    }

    func userDidCancelDownload() {
        consume(&downloadCancellation, value: ())
        machine.reduce(.downloadCancelled)
        closePanel()
        notifyStateChanged()
    }

    func userDidRetryTermination() {
        retryTermination?()
    }

    func userDidAcknowledge() {
        consume(&acknowledgement, value: ())
    }

    func userDidRequestLearnMore(_ metadata: UpdateMetadata) {
        guard let url = metadata.infoURL, url.scheme == "https" else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    func userDidDismissPanel() {
        if choiceReply?.isArmed == true {
            consume(&choiceReply, value: .later)
            machine.reduce(.dismissed)
        } else if readyReply?.isArmed == true {
            consume(&readyReply, value: .later)
        } else if acknowledgement?.isArmed == true {
            consume(&acknowledgement, value: ())
        } else if checkCancellation?.isArmed == true {
            // Closing the panel mid-check cancels it; Sparkle calls nothing
            // after a cancelled check, so the machine leaves `.checking` here.
            consume(&checkCancellation, value: ())
            machine.reduce(.checkCancelled)
        } else if downloadCancellation?.isArmed == true {
            consume(&downloadCancellation, value: ())
            machine.reduce(.downloadCancelled)
        } else {
            switch phase {
            case .readyToRelaunch, .waitingForTermination: break
            default: downloadedUpdate = nil
            }
        }
        notifyStateChanged()
    }

    private var checkCancellation: Capability<Void>?
    private var downloadCancellation: Capability<Void>?
    private var choiceReply: Capability<UpdateUserChoice>?
    private var readyReply: Capability<UpdateUserChoice>?
    private var retryTermination: (() -> Void)?
    private var acknowledgement: Capability<Void>?

    private func discardAllCapabilities() {
        discard(&checkCancellation)
        discard(&downloadCancellation)
        discard(&choiceReply)
        discard(&readyReply)
        retryTermination = nil
        discard(&self.acknowledgement)
    }

    private func discard<T>(_ capability: inout Capability<T>?) {
        capability?.discard()
        capability = nil
    }

    private func consume<T>(_ capability: inout Capability<T>?, value: T) {
        let pending = capability
        capability = nil
        pending?.call(value)
    }

    /// Never called in production: `SUEnableAutomaticChecks` is set in the
    /// Info.plist, which opts out of Sparkle's permission prompt entirely.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(
            automaticUpdateChecks: true,
            automaticUpdateDownloading: nil,
            sendSystemProfile: false
        ))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        driverDidBeginUserCheck(cancellation: cancellation)
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        let stage: UpdateStage = switch state.stage {
        case .notDownloaded: .notDownloaded
        case .downloaded: .downloaded
        case .installing: .installing
        @unknown default: .notDownloaded
        }
        driverDidFindUpdate(
            UpdateMetadata(appcastItem: appcastItem),
            stage: stage,
            userInitiated: state.userInitiated,
            reply: { choice in reply(choice.sparkleValue) }
        )
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        driverDidReceiveReleaseNotes(downloadData.data)
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {
        driverDidFailToDownloadReleaseNotes(error)
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let nsError = error as NSError
        let userInitiated = (nsError.userInfo[SPUNoUpdateFoundUserInitiatedKey] as? NSNumber)?.boolValue ?? false
        driverDidFindNoUpdate(userInitiated: userInitiated, acknowledgement: acknowledgement)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        driverDidEncounterError(error, acknowledgement: acknowledgement)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        driverDidBeginDownload(cancellation: cancellation)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        driverDidReceiveExpectedLength(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        driverDidReceiveData(length)
    }

    func showDownloadDidStartExtractingUpdate() {
        driverDidBeginExtraction()
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        driverDidReceiveExtractionProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        driverDidBecomeReadyToRelaunch(reply: { choice in reply(choice.sparkleValue) })
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        driverDidBeginInstallation(
            applicationTerminated: applicationTerminated,
            retryTermination: retryTerminatingApplication
        )
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        driverDidFinishInstallation(relaunched: relaunched, acknowledgement: acknowledgement)
    }

    func dismissUpdateInstallation() {
        driverDidDismiss()
    }

    func showUpdateInFocus() {
        driverDidRequestFocus()
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        backgroundUpdateStaged(UpdateMetadata(appcastItem: item))
        // Let Sparkle finish the background session and resume its scheduler.
        return false
    }

    func driverDidBeginUserCheck(cancellation: @escaping () -> Void) {
        releaseNotes = .none
        currentCycleUpdate = nil
        currentCycleIsUserInitiated = true
        discard(&checkCancellation)
        checkCancellation = Capability(cancellation)
        machine.reduce(.userInitiatedCheckBegan)
        if !isExpeditedInstall { showPanel() }
        notifyStateChanged()
    }

    func driverDidFindUpdate(
        _ metadata: UpdateMetadata,
        stage: UpdateStage,
        userInitiated: Bool = true,
        reply: @escaping (UpdateUserChoice) -> Void
    ) {
        releaseNotes = .none
        discard(&checkCancellation)
        discard(&choiceReply)
        discard(&readyReply)
        choiceReply = Capability(reply)
        downloadedUpdate = nil
        currentCycleUpdate = metadata
        currentCycleIsUserInitiated = userInitiated
        machine.reduce(.updateFound(metadata, stage: stage))
        if isExpeditedInstall {
            consume(&choiceReply, value: .install)
        } else if userInitiated {
            showPanel()
        }
        notifyStateChanged()
    }

    func driverDidReceiveReleaseNotes(_ data: Data) {
        releaseNotes = .loaded(data)
        notifyStateChanged()
    }

    func driverDidFailToDownloadReleaseNotes(_ error: Error) {
        releaseNotes = .failed
        notifyStateChanged()
    }

    func driverDidFindNoUpdate(userInitiated: Bool, acknowledgement: @escaping () -> Void) {
        releaseNotes = .none
        isExpeditedInstall = false
        currentCycleUpdate = nil
        discard(&checkCancellation)
        discard(&choiceReply)
        discard(&readyReply)
        currentCycleIsUserInitiated = false
        discard(&self.acknowledgement)
        self.acknowledgement = Capability(acknowledgement)
        machine.reduce(.updateNotFound(userInitiated: userInitiated))
        if userInitiated {
            showPanel()
            // Keep the result panel open until the user dismisses it. Sparkle
            // waits for this acknowledgement, which is exactly what lets the
            // custom UI communicate a useful no-update result.
        } else {
            userDidAcknowledge()
        }
        notifyStateChanged()
    }

    func driverDidEncounterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        releaseNotes = .none
        retryTermination = nil
        isExpeditedInstall = false
        let userInitiated = currentCycleIsUserInitiated
        currentCycleIsUserInitiated = false
        discard(&self.acknowledgement)
        self.acknowledgement = Capability(acknowledgement)
        guard userInitiated else {
            // A background check that could not reach the feed is a non-event.
            // Sparkle's cycle has to be finished here, or `canCheckForUpdates`
            // stays false until relaunch and every window carries an orange
            // alarm badge because a laptop was opened without wifi — which is
            // exactly the alarm DESIGN.md says not to raise.
            userDidAcknowledge()
            discardAllCapabilities()
            machine.reduce(.dismissed)
            notifyStateChanged()
            return
        }
        machine.reduce(.updaterError(UpdateFailure(error: error)))
        showPanel()
        notifyStateChanged()
    }

    func driverDidBeginDownload(cancellation: @escaping () -> Void) {
        discard(&downloadCancellation)
        downloadCancellation = Capability(cancellation)
        machine.reduce(.downloadInitiated)
        if currentCycleIsUserInitiated && !isExpeditedInstall { showPanel() }
        notifyStateChanged()
    }

    func driverDidReceiveExpectedLength(_ length: UInt64) {
        machine.reduce(.expectedLength(length))
        notifyStateChanged()
    }

    func driverDidReceiveData(_ length: UInt64) {
        machine.reduce(.dataReceived(length))
        notifyStateChanged()
    }

    func driverDidBeginExtraction() {
        machine.reduce(.extractionBegan)
        notifyStateChanged()
    }

    func driverDidReceiveExtractionProgress(_ progress: Double) {
        machine.reduce(.extractionProgress(progress))
        notifyStateChanged()
    }

    func driverDidBecomeReadyToRelaunch(reply: @escaping (UpdateUserChoice) -> Void) {
        discard(&downloadCancellation)
        discard(&choiceReply)
        discard(&readyReply)
        readyReply = Capability(reply)
        machine.reduce(.readyToInstallAndRelaunch)
        if isExpeditedInstall {
            consume(&readyReply, value: .install)
        } else if currentCycleIsUserInitiated {
            showPanel()
        }
        notifyStateChanged()
    }

    func driverDidBeginInstallation(applicationTerminated: Bool, retryTermination: @escaping () -> Void) {
        discard(&downloadCancellation)
        // Sparkle permits repeated quit requests while this installation is active.
        self.retryTermination = applicationTerminated ? nil : retryTermination
        isExpeditedInstall = false
        machine.reduce(.installingUpdate(applicationTerminated: applicationTerminated))
        if !applicationTerminated {
            showPanel()
        }
        notifyStateChanged()
    }

    func driverDidFinishInstallation(relaunched: Bool, acknowledgement: @escaping () -> Void) {
        retryTermination = nil
        discard(&self.acknowledgement)
        self.acknowledgement = Capability(acknowledgement)
        machine.reduce(.updateInstalled(relaunched: relaunched))
        currentCycleIsUserInitiated = false
        isExpeditedInstall = false
        currentCycleUpdate = nil
        downloadedUpdate = nil
        userDidAcknowledge()
        closePanel()
        notifyStateChanged()
    }

    func driverDidDismiss() {
        discardAllCapabilities()
        currentCycleIsUserInitiated = false
        isExpeditedInstall = false
        currentCycleUpdate = nil
        machine.reduce(.dismissed)
        downloadedUpdate = nil
        releaseNotes = .none
        closePanel()
        notifyStateChanged()
    }

    func driverDidRequestFocus() {
        showPanel()
    }

    private func backgroundUpdateStaged(_ update: UpdateMetadata) {
        downloadedUpdate = update
        notifyStateChanged()
    }

#if DEBUG
    func presentDemoUpdateForDebugging(version: String = "9.9.9") {
        downloadedUpdate = UpdateMetadata(
            versionString: "99999",
            displayVersionString: version,
            title: "Downright \(version)",
            itemDescription: """
            # Downright \(version)

            - Update Now installs from the titlebar, without a window in the way
            - Resting on the button unfurls these notes
            - Sparkle checks on its schedule while the app is open, so this demo is the fastest way to see the pill
            """,
            releaseNotesURL: nil,
            infoURL: URL(string: "https://github.com/ezzy1630/Downright/releases"),
            contentLength: 18_400_000,
            isInformationOnly: false,
            isMajorUpgrade: false,
            isCritical: false,
            minimumSystemVersion: nil
        )
        notifyStateChanged()
    }
#endif

    private(set) var releaseNotes: UpdateReleaseNotesState = .none

    var pillModel: UpdatePillModel? {
        switch machine.phase {
        case .idle:
            // Sparkle still owns an active session when it reports a staged
            // update. The pill can resume it once a new check is allowed.
            guard let downloadedUpdate, updateCheckAvailability != false else { return nil }
            return .updateNow(version: downloadedUpdate.displayVersionString, isReady: true)
        case .checking:
            return nil
        case .available(let metadata, let stage):
            return .updateNow(
                version: metadata.displayVersionString,
                isReady: stage == .downloaded || stage == .installing
            )
        case .downloading(let received, let expected):
            let fraction = expected.map { expected in Double(received) / Double(max(1, expected)) }
            return .progress(updateLabel, fraction)
        case .extracting(let progress):
            return .progress(L10n.tr("Updating…"), progress)
        case .readyToRelaunch:
            return .updateNow(version: readyVersionString, isReady: true)
        case .waitingForTermination:
            return .restartToUpdate
        case .installing:
            return .hidden
        case .informational(let metadata):
            return .informational(metadata.displayVersionString)
        case .upToDate:
            return .hidden
        case .failed:
            return .warning
        }
    }

    var pendingUpdate: UpdateMetadata? {
        switch machine.phase {
        case .available(let metadata, _), .informational(let metadata):
            return metadata
        default:
            return downloadedUpdate ?? currentCycleUpdate
        }
    }

    private var readyVersionString: String {
        pendingUpdate?.displayVersionString ?? ""
    }

    private var updateLabel: String {
        if case .available(let metadata, _) = machine.phase {
            return L10n.tr("Update %@", metadata.displayVersionString)
        }
        if let downloadedUpdate {
            return L10n.tr("Update %@", downloadedUpdate.displayVersionString)
        }
        return L10n.tr("Updating…")
    }

    private func notifyStateChanged() {
        NotificationCenter.default.post(name: UpdateCoordinator.stateDidChange, object: self)
    }

    private func presentDisabledAlert() {
        guard !suppressUIForTesting else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("Updates aren't available for this build.")
        alert.informativeText = L10n.tr("This copy of Downright doesn't carry the production update configuration.")
        alert.alertStyle = .informational
        alert.runModal()
    }
}

enum UpdateReleaseNotesState: Equatable {
    case none
    case loaded(Data)
    case failed
}

extension UpdateMetadata {
    init(appcastItem: SUAppcastItem) {
        self.init(
            versionString: appcastItem.versionString,
            displayVersionString: appcastItem.displayVersionString,
            title: appcastItem.title,
            itemDescription: appcastItem.itemDescription,
            releaseNotesURL: appcastItem.releaseNotesURL,
            infoURL: appcastItem.infoURL,
            fullReleaseNotesURL: appcastItem.fullReleaseNotesURL,
            contentLength: appcastItem.contentLength,
            isInformationOnly: appcastItem.isInformationOnlyUpdate,
            isMajorUpgrade: appcastItem.isMajorUpgrade,
            isCritical: appcastItem.isCriticalUpdate,
            minimumSystemVersion: appcastItem.minimumSystemVersion
        )
    }
}

extension UpdateUserChoice {
    fileprivate var sparkleValue: SPUUserUpdateChoice {
        switch self {
        case .install: return .install
        case .later: return .dismiss
        case .skip: return .skip
        }
    }
}
