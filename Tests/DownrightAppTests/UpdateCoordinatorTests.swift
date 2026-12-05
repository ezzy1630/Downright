import AppKit
import Foundation
import MarkdownRender
import Testing
@testable import DownrightApp


private let sampleMetadata = UpdateMetadata(
    versionString: "47",
    displayVersionString: "1.1.0",
    title: "Downright 1.1.0",
    itemDescription: "## What's new\n- Faster parsing",
    releaseNotesURL: nil,
    infoURL: URL(string: "https://github.com/ezzy1630/Downright/releases/tag/v1.1.0"),
    contentLength: 4_000_000,
    isInformationOnly: false,
    isMajorUpgrade: false,
    isCritical: false,
    minimumSystemVersion: nil
)

private let informationalMetadata = UpdateMetadata(
    versionString: "50",
    displayVersionString: "1.2.0",
    title: nil,
    itemDescription: nil,
    releaseNotesURL: nil,
    infoURL: URL(string: "https://github.com/ezzy1630/Downright/releases/tag/v1.2.0"),
    contentLength: 0,
    isInformationOnly: true,
    isMajorUpgrade: false,
    isCritical: false,
    minimumSystemVersion: nil
)


@Suite(.serialized)
struct UpdateStateMachineTests {
    private var machine: UpdateStateMachine { UpdateStateMachine() }

    @Test func checkPhases() {
        var m = machine
        m.reduce(.userInitiatedCheckBegan)
        #expect(m.phase == .checking(userInitiated: true))
        m.reduce(.automaticCheckBegan)
        #expect(m.phase == .checking(userInitiated: false))
    }

    @Test func updateFoundDistinguishesInformational() {
        var m = machine
        m.reduce(.updateFound(sampleMetadata, stage: .notDownloaded))
        #expect(m.phase == .available(sampleMetadata, stage: .notDownloaded))

        var i = machine
        i.reduce(.updateFound(informationalMetadata, stage: .notDownloaded))
        #expect(i.phase == .informational(informationalMetadata))
    }

    @Test func notFoundDependsOnUserInitiation() {
        var manual = machine
        manual.reduce(.updateNotFound(userInitiated: true))
        #expect(manual.phase == .upToDate)

        var automatic = machine
        automatic.reduce(.updateNotFound(userInitiated: false))
        #expect(automatic.phase == .idle)
    }

    @Test func errorPhase() {
        var m = machine
        let failure = UpdateFailure(message: "boom", technicalDetail: "detail", code: 2001, retryable: true)
        m.reduce(.updaterError(failure))
        #expect(m.phase == .failed(failure, retryable: true))
    }

    @Test func downloadProgressAccounting() {
        var m = machine
        m.reduce(.downloadInitiated)
        #expect(m.phase == .downloading(received: 0, expected: nil))

        m.reduce(.dataReceived(500))
        #expect(m.phase == .downloading(received: 500, expected: nil))
        m.reduce(.expectedLength(1_000))
        #expect(m.phase == .downloading(received: 500, expected: 1_000))

        m.reduce(.expectedLength(1_200))
        #expect(m.phase == .downloading(received: 500, expected: 1_200))

        m.reduce(.dataReceived(100_000))
        #expect(m.phase == .downloading(received: 1_200, expected: 1_200))
    }

    @Test func extractionProgressIsClamped() {
        var m = machine
        m.reduce(.extractionBegan)
        m.reduce(.extractionProgress(1.4))
        #expect(m.phase == .extracting(progress: 1.0))
        m.reduce(.extractionProgress(-0.2))
        #expect(m.phase == .extracting(progress: 0.0))
    }

    @Test func installationStages() {
        var delayed = machine
        delayed.reduce(.installingUpdate(applicationTerminated: false))
        #expect(delayed.phase == .waitingForTermination)

        var terminated = machine
        terminated.reduce(.installingUpdate(applicationTerminated: true))
        #expect(terminated.phase == .installing)
    }

    @Test func releaseNotesEventsDoNotMoveThePhase() {
        var m = machine
        m.reduce(.updateFound(sampleMetadata, stage: .notDownloaded))
        m.reduce(.releaseNotesAvailable)
        #expect(m.phase == .available(sampleMetadata, stage: .notDownloaded))
        m.reduce(.releaseNotesFailed)
        #expect(m.phase == .available(sampleMetadata, stage: .notDownloaded))
    }

    @Test func cancellationsReturnToIdle() {
        var checking = machine
        checking.reduce(.userInitiatedCheckBegan)
        checking.reduce(.checkCancelled)
        #expect(checking.phase == .idle)

        var downloading = machine
        downloading.reduce(.downloadInitiated)
        downloading.reduce(.downloadCancelled)
        #expect(downloading.phase == .idle)
    }

    @Test func dismissalReturnsToIdleFromAnyState() {
        for setup in [machine, {
            var m = UpdateStateMachine()
            m.reduce(.updateFound(sampleMetadata, stage: .notDownloaded))
            return m
        }(), {
            var m = UpdateStateMachine()
            m.reduce(.downloadInitiated)
            m.reduce(.expectedLength(10))
            m.reduce(.dataReceived(5))
            return m
        }(), {
            var m = UpdateStateMachine()
            m.reduce(.updaterError(.generic))
            return m
        }()] {
            var m = setup
            m.reduce(.dismissed)
            #expect(m.phase == .idle)
        }
    }

    @Test func fullHappyPathOrdering() {
        var m = machine
        let expected: [UpdateStateMachine.UpdatePhase] = [
            .checking(userInitiated: true),
            .available(sampleMetadata, stage: .notDownloaded),
            .downloading(received: 0, expected: nil),
            .downloading(received: 100, expected: 1_000),
            .extracting(progress: nil),
            .extracting(progress: 0.5),
            .readyToRelaunch,
            .waitingForTermination,
            .installing,
            .idle,
        ]
        for event in [
            UpdateStateMachine.UpdateEvent.userInitiatedCheckBegan,
            .updateFound(sampleMetadata, stage: .notDownloaded),
            .downloadInitiated,
            .expectedLength(1_000),
            .dataReceived(100),
            .extractionBegan,
            .extractionProgress(0.5),
            .readyToInstallAndRelaunch,
            .installingUpdate(applicationTerminated: false),
            .installingUpdate(applicationTerminated: true),
            .updateInstalled(relaunched: true),
        ] {
            m.reduce(event)
        }
        #expect(m.phase == expected.last)
    }
}


@Suite(.serialized)
struct UpdateCapabilityTests {
    @Test func callInvokesExactlyOnce() {
        var count = 0
        let capability = Capability<Int> { _ in count += 1 }
        capability.call(1)
        capability.call(2)
        capability.call(3)
        #expect(count == 1)
        #expect(!capability.isArmed)
    }

    @Test func discardPreventsInvocation() {
        var count = 0
        let capability = Capability<Void> { count += 1 }
        capability.discard()
        capability.call(())
        #expect(count == 0)
        #expect(!capability.isArmed)
    }
}


@Suite
struct UpdateConfigurationTests {
    @Test func acceptsValidHTTPSFeedAndEd25519Key() {
        let info: [String: Any] = [
            "SUFeedURL": "https://updates.example.test/appcast.xml",
            "SUPublicEDKey": Data(repeating: 0, count: 32).base64EncodedString(),
        ]

        #expect(UpdateConfiguration.isValid(infoDictionary: info))
    }

    @Test(arguments: [
        "https://updates.example.test/appcast.xml",
        "http://updates.example.test/appcast.xml",
        "not a URL",
    ])
    func rejectsInvalidFeedOrKey(feed: String) {
        let info: [String: Any] = [
            "SUFeedURL": feed,
            "SUPublicEDKey": "PLACEHOLDER_DOWNRIGHT_ED25519_PUBLIC_KEY",
        ]

        #expect(!UpdateConfiguration.isValid(infoDictionary: info))
    }
}


@Suite(.serialized)
@MainActor
struct UpdateCoordinatorFlowTests {
    private func makeCoordinator() -> (UpdateCoordinator, FakeUpdateEngine) {
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()
        return (coordinator, engine)
    }


    @Test func installReplyIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { replies.append($0) }
        coordinator.userDidChooseInstall()
        coordinator.userDidChooseInstall()
        #expect(replies == [.install])
    }

    @Test func skipReplyIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { replies.append($0) }
        coordinator.userDidChooseSkip()
        coordinator.userDidChooseSkip()
        #expect(replies == [.skip])
    }

    @Test func laterReplyIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { replies.append($0) }
        coordinator.userDidChooseLater()
        coordinator.userDidChooseLater()
        #expect(replies == [.later])
    }

    @Test func readyToRelaunchUsesItsOwnReply() {
        let (coordinator, _) = makeCoordinator()
        var readyReplies: [UpdateUserChoice] = []
        var foundReplies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { foundReplies.append($0) }
        coordinator.driverDidBecomeReadyToRelaunch { readyReplies.append($0) }
        coordinator.userDidChooseInstall()
        #expect(readyReplies == [.install])
        #expect(foundReplies.isEmpty)
    }

    @Test func errorAcknowledgementIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var acks = 0
        coordinator.driverDidEncounterError(NSError(domain: "sparkle", code: 2001)) { acks += 1 }
        coordinator.userDidDismissPanel()
        coordinator.userDidDismissPanel()
        #expect(acks == 1)
    }

    @Test func notFoundAcknowledgementIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var acks = 0
        coordinator.driverDidFindNoUpdate(userInitiated: true) { acks += 1 }
        #expect(acks == 0)
        coordinator.userDidChooseLater()
        coordinator.userDidDismissPanel()
        #expect(acks == 1)
    }

    @Test func checkCancellationIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var cancels = 0
        coordinator.driverDidBeginUserCheck { cancels += 1 }
        coordinator.userDidCancelCheck()
        coordinator.userDidCancelCheck()
        #expect(cancels == 1)
    }

    @Test func downloadCancellationIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var cancels = 0
        coordinator.driverDidBeginDownload { cancels += 1 }
        coordinator.userDidCancelDownload()
        coordinator.userDidCancelDownload()
        #expect(cancels == 1)
    }

    @Test func retryTerminationIsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var retries = 0
        coordinator.driverDidBeginInstallation(applicationTerminated: false) { retries += 1 }
        coordinator.userDidRetryTermination()
        coordinator.userDidRetryTermination()
        #expect(retries == 1)
    }

    @Test func dismissalDuringCheckCancelsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var cancels = 0
        coordinator.driverDidBeginUserCheck { cancels += 1 }
        #expect(coordinator.phase == .checking(userInitiated: true))
        coordinator.userDidDismissPanel()
        coordinator.userDidDismissPanel()
        #expect(cancels == 1)
        #expect(coordinator.phase == .idle)
    }

    @Test func dismissalDuringDownloadCancelsExactlyOnce() {
        let (coordinator, _) = makeCoordinator()
        var cancels = 0
        coordinator.driverDidBeginDownload { cancels += 1 }
        #expect(coordinator.phase == .downloading(received: 0, expected: nil))
        coordinator.userDidDismissPanel()
        coordinator.userDidDismissPanel()
        #expect(cancels == 1)
        #expect(coordinator.phase == .idle)
    }

    @Test func cancelButtonsResolveTheMachine() {
        let (coordinator, _) = makeCoordinator()
        var checkCancels = 0
        coordinator.driverDidBeginUserCheck { checkCancels += 1 }
        coordinator.userDidCancelCheck()
        #expect(checkCancels == 1)
        #expect(coordinator.phase == .idle)

        var downloadCancels = 0
        coordinator.driverDidBeginDownload { downloadCancels += 1 }
        coordinator.userDidCancelDownload()
        #expect(downloadCancels == 1)
        #expect(coordinator.phase == .idle)
    }

    @Test func laterAndSkipLeaveTheOfferedState() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { _ in }
        coordinator.userDidChooseLater()
        #expect(coordinator.phase == .idle)

        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { _ in }
        coordinator.userDidChooseSkip()
        #expect(coordinator.phase == .idle)
    }


    @Test func backgroundUpdateDoesNotOpenThePanel() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .downloaded, userInitiated: false) { _ in }
        #expect(coordinator.panelShowCount == 0)
        #expect(coordinator.phase == .available(sampleMetadata, stage: .downloaded))
        #expect(coordinator.pillModel == .updateNow(version: "1.1.0", isReady: true))

        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded, userInitiated: true) { _ in }
        #expect(coordinator.panelShowCount > 0)
    }

    @Test func backgroundDownloadAndReadyStayOnThePill() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidBeginDownload { }
        #expect(coordinator.panelShowCount == 0)
        #expect(coordinator.phase == .downloading(received: 0, expected: nil))
        coordinator.driverDidBecomeReadyToRelaunch { _ in }
        #expect(coordinator.panelShowCount == 0)
        #expect(coordinator.phase == .readyToRelaunch)
        #expect(coordinator.pillModel?.offersInstall == true)
    }

    @Test func backgroundErrorIsSilentAndFinishesTheCycle() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidEncounterError(NSError(domain: "Sparkle", code: 1002)) { }
        #expect(coordinator.panelShowCount == 0)
        #expect(coordinator.pillModel == nil)
        #expect(coordinator.phase == .idle, "the cycle must end, or the next check can never start")
    }

    @Test func teardownDiscardsPendingReply() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { replies.append($0) }
        coordinator.tearDownForTesting()
        coordinator.userDidChooseInstall()
        #expect(replies.isEmpty)
        #expect(coordinator.phase == .idle)
    }

    @Test func dismissalDiscardsPendingReply() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { replies.append($0) }
        coordinator.driverDidDismiss()
        coordinator.userDidChooseInstall()
        #expect(replies.isEmpty)
        #expect(coordinator.phase == .idle)
    }

    @Test func releaseNotesNeverLeakIntoTheNextUpdateCycle() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { _ in }
        coordinator.driverDidReceiveReleaseNotes(Data("v1 notes".utf8))
        #expect(coordinator.releaseNotes == .loaded(Data("v1 notes".utf8)))

        coordinator.driverDidDismiss()
        #expect(coordinator.releaseNotes == .none)
        coordinator.driverDidFindUpdate(
            UpdateMetadata(
                versionString: "48",
                displayVersionString: "1.1.1",
                title: nil,
                itemDescription: nil,
                releaseNotesURL: nil,
                infoURL: nil,
                contentLength: 0,
                isInformationOnly: false,
                isMajorUpgrade: false,
                isCritical: false,
                minimumSystemVersion: nil
            ),
            stage: .notDownloaded
        ) { _ in }
        #expect(coordinator.releaseNotes == .none)
    }


    @Test func backgroundDownloadDrivesUpdateNowPill() {
        let (coordinator, engine) = makeCoordinator()
        #expect(coordinator.pillModel == nil)
        engine.completeBackgroundDownload(sampleMetadata)
        #expect(coordinator.pillModel == .updateNow(version: "1.1.0", isReady: true))
        #expect(coordinator.downloadedUpdate != nil)
        coordinator.driverDidDismiss()
        #expect(coordinator.downloadedUpdate == nil)
        #expect(coordinator.pillModel == nil)
    }

    @Test func backgroundDownloadKeepsTheAppcastReleaseNotes() {
        let (coordinator, engine) = makeCoordinator()
        engine.completeBackgroundDownload(sampleMetadata)
        #expect(coordinator.pendingUpdate?.itemDescription == sampleMetadata.itemDescription)
        #expect(coordinator.pendingUpdate?.infoURL == sampleMetadata.infoURL)
    }


    @Test func userInitiatedErrorProducesWarningPillAndRetryableState() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidBeginUserCheck { }
        coordinator.driverDidEncounterError(
            NSError(domain: "Sparkle", code: 1002, userInfo: [NSLocalizedDescriptionKey: "The feed couldn't be loaded."])
        ) { }
        #expect(coordinator.pillModel == .warning)
        guard case .failed(_, let retryable) = coordinator.phase else {
            Issue.record("expected failed phase")
            return
        }
        #expect(retryable)
    }

    @Test func retryAcknowledgesAndReturnsToIdle() async {
        let (coordinator, _) = makeCoordinator()
        var acks = 0
        coordinator.driverDidEncounterError(NSError(domain: "sparkle", code: 3001)) { acks += 1 }
        coordinator.userDidRetry()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(acks == 1)
        #expect(coordinator.phase == .idle)
    }


    @Test func informationalUpdateNeverOffersInstall() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(informationalMetadata, stage: .notDownloaded) { replies.append($0) }
        #expect(coordinator.phase == .informational(informationalMetadata))
        coordinator.userDidChooseLater()
        #expect(replies == [.later])
    }

    @Test func criticalUpdateKeepsSkipAvailableToTheMachine() {
        let (coordinator, _) = makeCoordinator()
        var critical = sampleMetadata
        critical.isCritical = true
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(critical, stage: .notDownloaded) { replies.append($0) }
        coordinator.userDidChooseSkip()
        #expect(replies == [.skip])
    }


    @Test func settingsProxyWritesThroughToEngine() {
        let (coordinator, engine) = makeCoordinator()
        coordinator.automaticallyChecksForUpdates = false
        #expect(!engine.automaticallyChecksForUpdates)
        coordinator.automaticallyDownloadsUpdates = false
        #expect(!engine.automaticallyDownloadsUpdates)
        coordinator.automaticallyChecksForUpdates = true
        #expect(engine.automaticallyChecksForUpdates)
    }

    @Test func canCheckForUpdatesReflectsEngine() {
        let (coordinator, engine) = makeCoordinator()
        #expect(!coordinator.canCheckForUpdates)
        engine._canCheckForUpdates = false
        #expect(!coordinator.canCheckForUpdates)
    }


    @Test func stateChangeBroadcastsToOneCoordinatorForAllPills() {
        let (coordinator, _) = makeCoordinator()
        var received = 0
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(
            forName: UpdateCoordinator.stateDidChange, object: coordinator, queue: .main
        ) { _ in received += 1 }
        defer { if let token { NotificationCenter.default.removeObserver(token) } }
        coordinator.driverDidReceiveData(500)
        coordinator.driverDidReceiveExpectedLength(1_000)
        #expect(received >= 2)
    }
}

@Suite(.serialized)
@MainActor
struct UpdatePanelFooterTests {
    @Test func rebuildsAfterCheckIntoAvailableState() {
        _ = NSApplication.shared
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()

        let footer = UpdatePanelFooter(
            frame: NSRect(x: 0, y: 0, width: 540, height: 34)
        )
        coordinator.driverDidBeginUserCheck(cancellation: {})
        footer.update(coordinator: coordinator)

        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { _ in }
        footer.update(coordinator: coordinator)

        #expect(coordinator.phase == .available(sampleMetadata, stage: .notDownloaded))
    }
}

@Suite(.serialized)
@MainActor
struct UpdatePanelTransitionTests {
    @Test func rendersTheActionsForEachUpdaterPhase() {
        _ = NSApplication.shared
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()

        let panel = UpdatePanelView(coordinator: coordinator)
        func buttons(in view: NSView) -> [String] {
            if let button = view as? NSButton { return [button.accessibilityLabel() ?? button.title] }
            return view.subviews.flatMap(buttons(in:))
        }
        func expectActions(_ expected: Set<String>, sourceLocation: SourceLocation = #_sourceLocation) {
            panel.refresh()
            #expect(Set(buttons(in: panel)) == expected, sourceLocation: sourceLocation)
        }

        coordinator.driverDidBeginUserCheck(cancellation: {})
        expectActions(["Cancel"])

        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded) { _ in }
        expectActions(["Skip This Version", "Later", "Update"])

        coordinator.driverDidBeginDownload(cancellation: {})
        coordinator.driverDidReceiveExpectedLength(1_000)
        coordinator.driverDidReceiveData(250)
        expectActions(["Cancel Download"])

        coordinator.driverDidBeginExtraction()
        coordinator.driverDidReceiveExtractionProgress(0.5)
        expectActions([])

        coordinator.driverDidBecomeReadyToRelaunch { _ in }
        expectActions(["Later", "Update & Relaunch"])

        coordinator.driverDidBeginInstallation(applicationTerminated: false) { }
        expectActions(["Later", "Retry Quit"])

        coordinator.driverDidBeginInstallation(applicationTerminated: true) { }
        expectActions([])

        coordinator.driverDidBeginUserCheck(cancellation: {})
        coordinator.driverDidFindNoUpdate(userInitiated: true) { }
        expectActions(["OK"])

        coordinator.driverDidBeginUserCheck(cancellation: {})
        coordinator.driverDidEncounterError(NSError(domain: "sparkle", code: 2001)) { }
        expectActions(["Later", "Retry", "Show technical details", "Copy diagnostics"])

        coordinator.driverDidFindUpdate(informationalMetadata, stage: .notDownloaded) { _ in }
        expectActions(["Skip This Version", "Later", "Learn More"])
    }
}


@Suite(.serialized)
struct UpdateBuildContractTests {
    @Test func sparkleIsImportedOnlyByTheHostApp() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let enumerator = FileManager.default.enumerator(
            at: root.appendingPathComponent("Sources"),
            includingPropertiesForKeys: nil
        )!
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("import Sparkle") else { continue }
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            if !relative.hasPrefix("Sources/DownrightApp") {
                offenders.append(relative)
            }
        }
        #expect(offenders.isEmpty, "Sparkle imported outside the host app: \(offenders)")
    }

    @Test func packageAndXcodeProjectDeclareSparkleExactly() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        struct Resolution: Decodable {
            struct Pin: Decodable {
                struct State: Decodable { let version: String? }
                let identity: String
                let state: State
            }
            let pins: [Pin]
        }
        let resolution = try JSONDecoder().decode(Resolution.self, from: Data(contentsOf: root.appendingPathComponent("Package.resolved")))
        let version = try #require(resolution.pins.first { $0.identity == "sparkle" }?.state.version)
        #expect(manifest.contains("exact: \"\(version)\""), "SwiftPM must match its resolved Sparkle version")
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        #expect(project.contains("exactVersion: \(version)"), "Xcode must use the same Sparkle version")
        let toolsURL = "https://github.com/sparkle-project/Sparkle/releases/download/\(version)/Sparkle-\(version).tar.xz"
        let release = try String(contentsOf: root.appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
        let checksumLine = try #require(release.components(separatedBy: "\n").first { $0.contains("SPARKLE_SHA256=\"") })
        let checksum = try #require(checksumLine.components(separatedBy: "\"").dropFirst().first)
        #expect(checksum.count == 64)
        for path in [".github/workflows/release.yml", "Scripts/generate-sparkle-keys.sh"] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            #expect(source.contains(toolsURL), "\(path) must use matching Sparkle signing tools")
            #expect(source.contains(checksum), "\(path) must use the same verified signing-tools checksum")
        }
        guard let marker = manifest.range(of: "\"DownrightApp\"") else {
            Issue.record("DownrightApp target not found in Package.swift")
            return
        }
        let targetText = String(manifest[marker.lowerBound...])
        let appTarget = targetText.prefix { $0 != "}" }
        #expect(appTarget.contains("Sparkle"), "DownrightApp target must link Sparkle")
    }
}


@Suite
struct ReleaseWatchPolicyTests {
    @Test func frontmostChecksFarMoreOftenThanBackgrounded() {
        var policy = ReleaseWatchPolicy()
        policy.isAppActive = true
        #expect(policy.interval == ReleaseWatchPolicy.activeInterval)
        policy.isAppActive = false
        #expect(policy.interval == ReleaseWatchPolicy.backgroundInterval)
    }

    @Test func noNetworkSuspendsEntirely() {
        var policy = ReleaseWatchPolicy(isAppActive: true, isLowPower: false, hasNetwork: false)
        #expect(policy.interval == nil)
        policy.hasNetwork = true
        #expect(policy.interval != nil)
    }

    @Test func lowPowerBacksOffInFrontAndStopsBehind() {
        var policy = ReleaseWatchPolicy(isAppActive: true, isLowPower: true, hasNetwork: true)
        #expect(policy.interval == ReleaseWatchPolicy.backgroundInterval)
        policy.isAppActive = false
        #expect(policy.interval == nil)
    }
}


@MainActor
private final class FakeReleaseFeedProbe: ReleaseFeedProbe {
    private var results: [ReleaseFeedProbeResult]
    private(set) var validators: [String?] = []

    init(_ results: [ReleaseFeedProbeResult]) { self.results = results }

    func probe(feed: URL, validator: String?) async -> ReleaseFeedProbeResult {
        validators.append(validator)
        return results.isEmpty ? .unchanged : results.removeFirst()
    }
}

@Suite(.serialized)
@MainActor
struct ReleaseWatchTests {
    private let feed = URL(string: "https://example.invalid/appcast.xml")!

    private func settle(_ watch: ReleaseWatch, probes: Int) async {
        for _ in 0..<500 where watch.completedProbeCount < probes {
            await Task.yield()
        }
    }

    private func makeWatch(
        _ results: [ReleaseFeedProbeResult]
    ) -> (ReleaseWatch, FakeReleaseFeedProbe) {
        let probe = FakeReleaseFeedProbe(results)
        return (ReleaseWatch(feed: feed, prober: probe), probe)
    }

    @Test func firstProbeEstablishesTheBaselineWithoutFiring() async {
        let (watch, _) = makeWatch([.changed(validator: "etag:a")])
        var fired = 0
        watch.onFeedChanged = { fired += 1 }
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        #expect(watch.hasBaseline)
        #expect(fired == 0)
        watch.stop()
    }

    @Test func aMovedFeedFiresOnce() async {
        let (watch, probe) = makeWatch([.changed(validator: "etag:a"), .changed(validator: "etag:b")])
        var fired = 0
        watch.onFeedChanged = { fired += 1 }
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        watch.probeNow()
        await settle(watch, probes: 2)
        #expect(fired == 1)
        #expect(probe.validators == [nil, "etag:a"])
        watch.stop()
    }

    @Test func anUnchangedFeedIsSilent() async {
        let (watch, _) = makeWatch([.changed(validator: "etag:a"), .unchanged, .unchanged])
        var fired = 0
        watch.onFeedChanged = { fired += 1 }
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        watch.probeNow()
        await settle(watch, probes: 2)
        watch.probeNow()
        await settle(watch, probes: 3)
        #expect(fired == 0)
        watch.stop()
    }

    @Test func anUnreachableFeedDoesNotEstablishTheBaseline() async {
        let (watch, _) = makeWatch([.unreachable, .changed(validator: "etag:a")])
        var fired = 0
        watch.onFeedChanged = { fired += 1 }
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        #expect(!watch.hasBaseline)
        watch.probeNow()
        await settle(watch, probes: 2)
        #expect(watch.hasBaseline)
        #expect(fired == 0)
        watch.stop()
    }

    @Test func coincidingEventsCollapseIntoOneProbe() async {
        let (watch, _) = makeWatch([.changed(validator: "etag:a")])
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        watch.systemDidWake()
        watch.applicationDidChangeActivation(isActive: true)
        watch.networkAvailabilityDidChange(hasNetwork: true)
        await Task.yield()
        #expect(watch.completedProbeCount == 1)
        watch.stop()
    }

    @Test func losingTheNetworkStopsProbing() async {
        let (watch, _) = makeWatch([.changed(validator: "etag:a")])
        watch.start(observingSystemEvents: false)
        await settle(watch, probes: 1)
        watch.networkAvailabilityDidChange(hasNetwork: false)
        watch.probeNow()
        await Task.yield()
        #expect(watch.completedProbeCount == 1)
        watch.stop()
    }
}


@Suite
struct UpdateNotesSummaryTests {
    @Test func dropsTheLeadingTitle() {
        let summary = UpdateNotesSummary.summary(from: "# Downright 1.1.0\n\n- Faster parsing")
        #expect(!summary.contains("Downright 1.1.0"))
        #expect(summary.contains("Faster parsing"))
    }

    @Test func stopsWellShortOfAWallOfText() {
        let long = (1...60).map { "- change number \($0)" }.joined(separator: "\n")
        let summary = UpdateNotesSummary.summary(from: long)
        #expect(summary.contains("change number 1"))
        #expect(!summary.contains("change number 40"))
        #expect(summary.hasSuffix("…"), "a trimmed summary has to say that it was trimmed")
    }

    @Test func handlesNoNotesAtAll() {
        #expect(UpdateNotesSummary.summary(from: nil).isEmpty)
        #expect(UpdateNotesSummary.summary(from: "   \n\n  ").isEmpty)
    }

    @Test func keepsShortNotesWhole() {
        let summary = UpdateNotesSummary.summary(from: "- one\n- two")
        #expect(summary == "- one\n- two")
    }
}


@Suite(.serialized)
@MainActor
struct UpdateNowPressTests {
    private func makeCoordinator() -> (UpdateCoordinator, FakeUpdateEngine) {
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()
        return (coordinator, engine)
    }

    @Test func onlyActionableStatesOfferAnInstall() {
        #expect(UpdatePillModel.updateNow(version: "1.1.0", isReady: false).offersInstall)
        #expect(UpdatePillModel.restartToUpdate.offersInstall)
        #expect(!UpdatePillModel.warning.offersInstall)
        #expect(!UpdatePillModel.progress("Updating…", nil).offersInstall)
        #expect(!UpdatePillModel.informational("1.2.0").offersInstall)
    }

    @Test func pressInstallsWithoutOpeningThePanel() {
        let (coordinator, _) = makeCoordinator()
        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded, userInitiated: false) {
            replies.append($0)
        }
        #expect(coordinator.pillModel == .updateNow(version: "1.1.0", isReady: false))
        coordinator.userDidPressUpdateNow()
        #expect(replies == [.install])
        #expect(coordinator.panelShowCount == 0)
    }

    @Test func pressOnABackgroundDownloadReentersSparkleSilently() {
        let (coordinator, engine) = makeCoordinator()
        engine.completeBackgroundDownload(sampleMetadata)
        coordinator.userDidPressUpdateNow()
        #expect(engine.foregroundCheckCount == 1)
        #expect(coordinator.isExpeditedInstall)

        coordinator.driverDidBeginUserCheck { }
        #expect(coordinator.panelShowCount == 0, "a press must not open the panel it replaced")

        var replies: [UpdateUserChoice] = []
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .downloaded, userInitiated: true) {
            replies.append($0)
        }
        #expect(replies == [.install])
        #expect(coordinator.panelShowCount == 0)
    }

    @Test func anExpeditedReadyToRelaunchInstallsImmediately() {
        let (coordinator, engine) = makeCoordinator()
        engine.completeBackgroundDownload(sampleMetadata)
        coordinator.userDidPressUpdateNow()
        coordinator.driverDidBeginUserCheck { }
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded, userInitiated: true) { _ in }
        coordinator.driverDidBeginDownload { }
        #expect(coordinator.panelShowCount == 0, "progress belongs on the pill during a press")

        var replies: [UpdateUserChoice] = []
        coordinator.driverDidBecomeReadyToRelaunch { replies.append($0) }
        #expect(replies == [.install])
        #expect(coordinator.panelShowCount == 0)
    }

    @Test func anExpeditedFailureFallsBackToThePanel() {
        let (coordinator, engine) = makeCoordinator()
        engine.completeBackgroundDownload(sampleMetadata)
        coordinator.userDidPressUpdateNow()
        coordinator.driverDidBeginUserCheck { }
        coordinator.driverDidEncounterError(
            NSError(domain: "Sparkle", code: 2001, userInfo: [NSLocalizedDescriptionKey: "no"])
        ) { }
        #expect(!coordinator.isExpeditedInstall)
        #expect(coordinator.panelShowCount > 0)
        #expect(coordinator.pillModel == .warning)
    }

    @Test func pressWhileWaitingForTerminationRetriesTheQuit() {
        let (coordinator, _) = makeCoordinator()
        var retries = 0
        coordinator.driverDidBeginInstallation(applicationTerminated: false) { retries += 1 }
        #expect(coordinator.pillModel == .restartToUpdate)
        coordinator.userDidPressUpdateNow()
        #expect(retries == 1)
    }

    @Test func theVersionSurvivesToReadyToRelaunch() {
        let (coordinator, _) = makeCoordinator()
        coordinator.driverDidFindUpdate(sampleMetadata, stage: .notDownloaded, userInitiated: false) { _ in }
        coordinator.driverDidBeginDownload { }
        coordinator.driverDidBecomeReadyToRelaunch { _ in }
        #expect(coordinator.pendingUpdate?.displayVersionString == "1.1.0")
        #expect(coordinator.pillModel == .updateNow(version: "1.1.0", isReady: true))
        coordinator.driverDidDismiss()
        #expect(coordinator.pendingUpdate == nil)
    }
}


@Suite(.serialized)
@MainActor
struct ReleaseWatchTriggerTests {
    private func makeCoordinator() -> (UpdateCoordinator, FakeUpdateEngine) {
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()
        return (coordinator, engine)
    }

    @Test func aMovedFeedAsksSparkleToLook() {
        let (coordinator, engine) = makeCoordinator()
        #expect(engine.backgroundCheckCount == 0)
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 1)
        #expect(coordinator.releaseWatchTriggerCount == 1)
    }

    @Test func aLiveCycleIsLeftAlone() {
        let (coordinator, engine) = makeCoordinator()
        coordinator.driverDidBeginUserCheck { }
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 0)
    }

    @Test func anAlreadyWaitingUpdateIsNotRechecked() {
        let (coordinator, engine) = makeCoordinator()
        engine.completeBackgroundDownload(sampleMetadata)
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 0)
    }

    @Test func aStoppedEngineIsNeverTriggered() {
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 0)
        #expect(coordinator.releaseWatchTriggerCount == 0)
    }
}


@Suite(.serialized)
@MainActor
struct ReleaseWatchSettingTests {
    @Test func turningAutomaticChecksOffSilencesTheWatch() {
        let engine = FakeUpdateEngine()
        let coordinator = UpdateCoordinator(engine: engine)
        coordinator.suppressUIForTesting = true
        try? engine.start()

        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 1)

        coordinator.automaticallyChecksForUpdates = false
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 1, "the watch must not outlive the setting")

        coordinator.automaticallyChecksForUpdates = true
        coordinator.releaseFeedDidChange()
        #expect(engine.backgroundCheckCount == 2)
    }
}

@Suite struct UpdateReleaseNotesReductionTests {
    @Test @MainActor func stripsTagsAndKeepsReadableText() {
        let html = """
        <html><head><style>body { color: red }</style>​<script>alert(1)</script></head>
        <body><h1>Downright 1.0.17</h1><p>First &amp; second &#8212; line</p>
        <ul><li>one</li><li>two</li></ul><p>Bye<br/>now</p></body></html>
        """
        let text = UpdateNotesView.textFromHTML(Data(html.utf8))
        #expect(text.contains("Downright 1.0.17"))
        #expect(text.contains("First & second — line"))
        #expect(text.contains("one") && text.contains("two"))
        #expect(text.contains("Bye\nnow"))
        #expect(!text.lowercased().contains("alert"), "script content is dropped whole")
        #expect(!text.contains("{ color"), "style content is dropped whole")
        #expect(!text.contains("<"), "no tags survive")
    }

    @Test @MainActor func nonHTMLDataPassesThroughAsText() {
        let markdown = "## Notes\n- plain"
        let view = UpdateNotesView.releaseNotesTextView(
            for: Data(markdown.utf8),
            sheet: StyleSheet(
                theme: ThemeStore.shared.current,
                appearance: NSAppearance.current,
                reduceMotionOverride: false
            )
        )
        #expect(view.string.contains("Notes"))
    }
}
