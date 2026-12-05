import AppKit
import Foundation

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

@MainActor
final class UpdateCoordinator: UpdateDriverHost {
    static let shared = UpdateCoordinator()
    static let stateDidChange = Notification.Name("Downright.UpdateCoordinator.stateDidChange")


    private(set) var machine = UpdateStateMachine()
    private(set) var downloadedUpdate: UpdateMetadata?

    private(set) var currentCycleIsUserInitiated = false

    private(set) var panelShowCount = 0

    private(set) var isExpeditedInstall = false

    private(set) var releaseWatchTriggerCount = 0

    private(set) var currentCycleUpdate: UpdateMetadata?

    var phase: UpdateStateMachine.UpdatePhase { machine.phase }

    var isRunning: Bool { engine?.isRunning ?? false }


    var automaticallyChecksForUpdates: Bool {
        get { engine?.automaticallyChecksForUpdates ?? false }
        set {
            guard let engine else { return }
            engine.automaticallyChecksForUpdates = newValue
            if newValue {
                startReleaseWatch()
            } else {
                releaseWatch?.stop()
                releaseWatch = nil
            }
            notifyStateChanged()
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { engine?.automaticallyDownloadsUpdates ?? false }
        set {
            guard let engine else { return }
            engine.automaticallyDownloadsUpdates = newValue
            notifyStateChanged()
        }
    }

    var allowsAutomaticUpdates: Bool { engine?.allowsAutomaticUpdates ?? false }

    var lastUpdateCheckDate: Date? { engine?.lastUpdateCheckDate }

    var canCheckForUpdates: Bool {
        guard isConfigured else { return false }
        return engine?.canCheckForUpdates ?? (startupFailure != nil)
    }

    var isUpdateConfigurationPresent: Bool { isConfigured }


    private var engine: (any UpdateEngine)?
    private var driver: DownrightUpdateDriver?
    private var panel: UpdateWindowController?
    private var startupFailure: UpdateFailure?
    private var releaseWatch: ReleaseWatch?

    private var isConfigured: Bool {
        UpdateConfiguration.isValid(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    private init() {}

    init(engine: (any UpdateEngine)?) {
        self.engine = engine
        engine?.onBackgroundDownloadCompleted = { [weak self] update in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.backgroundDownloadCompleted(update) }
            } else {
                Task { @MainActor [weak self] in self?.backgroundDownloadCompleted(update) }
            }
        }
    }

    var suppressUIForTesting = false


    func start() {
        guard engine == nil else { return }
        guard isConfigured else {
            return
        }
        let driver = DownrightUpdateDriver()
        self.driver = driver
        driver.host = self
        guard let engine = SparkleUpdateEngine(userDriver: driver) else {
            self.driver = nil
            return
        }
        self.engine = engine
        engine.onBackgroundDownloadCompleted = { [weak self] update in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.backgroundDownloadCompleted(update) }
            } else {
                Task { @MainActor [weak self] in self?.backgroundDownloadCompleted(update) }
            }
        }
        do {
            try engine.start()
            if startupFailure != nil { machine.reduce(.dismissed) }
            startupFailure = nil
            startReleaseWatch()
            notifyStateChanged()
        } catch {
            self.engine = nil
            self.driver = nil
            let failure = UpdateFailure(error: error)
            startupFailure = failure
            machine.reduce(.updaterError(failure))
            notifyStateChanged()
        }
    }

    func tearDownForTesting() {
        discardAllCapabilities()
        engine?.onBackgroundDownloadCompleted = nil
        releaseWatch?.stop()
        releaseWatch = nil
        machine = UpdateStateMachine()
        downloadedUpdate = nil
        currentCycleUpdate = nil
        panel = nil
        engine = nil
        driver = nil
        startupFailure = nil
        isExpeditedInstall = false
        releaseNotes = .none
        notifyStateChanged()
    }


    private func startReleaseWatch() {
        guard releaseWatch == nil else { return }
        guard engine?.automaticallyChecksForUpdates == true else { return }
        guard let feedString = Bundle.main.infoDictionary?["SUFeedURL"] as? String,
              let feed = URL(string: feedString)
        else {
            return
        }
        let watch = ReleaseWatch(feed: feed)
        watch.onFeedChanged = { [weak self] in self?.releaseFeedDidChange() }
        releaseWatch = watch
        watch.start()
    }

    func releaseFeedDidChange() {
        guard let engine, engine.isRunning, engine.automaticallyChecksForUpdates else { return }
        guard case .idle = machine.phase, downloadedUpdate == nil else { return }
        releaseWatchTriggerCount += 1
        engine.checkForUpdatesInBackground()
    }


    func checkForUpdates() {
        guard isConfigured else {
            presentDisabledAlert()
            return
        }
        if engine == nil { start() }
        guard let engine else {
            if startupFailure != nil { showPanel() }
            return
        }
        engine.checkForUpdates()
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
            } else if pendingUpdate != nil, let engine, engine.isRunning {
                isExpeditedInstall = true
                engine.checkForUpdates()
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
            checkForUpdates()
        }
    }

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
        consume(&retryTermination, value: ())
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
        } else if retryTermination?.isArmed == true {
            discard(&retryTermination)
        } else if checkCancellation?.isArmed == true {
            // Closing the panel mid-check cancels it; Sparkle calls nothing
            // after a cancelled check, so the machine leaves `.checking` here.
            consume(&checkCancellation, value: ())
            machine.reduce(.checkCancelled)
        } else if downloadCancellation?.isArmed == true {
            consume(&downloadCancellation, value: ())
            machine.reduce(.downloadCancelled)
        } else {
            if case .readyToRelaunch = phase {
            } else {
                downloadedUpdate = nil
            }
        }
        notifyStateChanged()
    }


    private var checkCancellation: Capability<Void>?
    private var downloadCancellation: Capability<Void>?
    private var choiceReply: Capability<UpdateUserChoice>?
    private var readyReply: Capability<UpdateUserChoice>?
    private var retryTermination: Capability<Void>?
    private var acknowledgement: Capability<Void>?

    private func discardAllCapabilities() {
        discard(&checkCancellation)
        discard(&downloadCancellation)
        discard(&choiceReply)
        discard(&readyReply)
        discard(&retryTermination)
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
        } else {
            userDidAcknowledge()
        }
        notifyStateChanged()
    }

    func driverDidEncounterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        releaseNotes = .none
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
        discard(&self.retryTermination)
        discard(&downloadCancellation)
        self.retryTermination = Capability(retryTermination)
        isExpeditedInstall = false
        machine.reduce(.installingUpdate(applicationTerminated: applicationTerminated))
        if !applicationTerminated {
            showPanel()
        }
        notifyStateChanged()
    }

    func driverDidFinishInstallation(relaunched: Bool, acknowledgement: @escaping () -> Void) {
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


    private func backgroundDownloadCompleted(_ update: UpdateMetadata) {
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
            - The appcast is watched while the app is open, so a build lands here in about a minute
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
            guard let downloadedUpdate else { return nil }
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
            return .progress("Updating…", progress)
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
            return "Update \(metadata.displayVersionString)"
        }
        if let downloadedUpdate {
            return "Update \(downloadedUpdate.displayVersionString)"
        }
        return "Updating…"
    }

    func statusLine() -> String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let check = lastUpdateCheckDate.map { date in
            DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        } ?? "never"
        return "Version \(version) (\(build)) · Last check: \(check)"
    }

    private func notifyStateChanged() {
        NotificationCenter.default.post(name: UpdateCoordinator.stateDidChange, object: self)
    }

    private func presentDisabledAlert() {
        guard !suppressUIForTesting else { return }
        let alert = NSAlert()
        alert.messageText = "Updates aren't available for this build."
        alert.informativeText = "This copy of Downright doesn't carry the production update configuration."
        alert.alertStyle = .informational
        alert.runModal()
    }
}

enum UpdateReleaseNotesState: Equatable {
    case none
    case loaded(Data)
    case failed
}
