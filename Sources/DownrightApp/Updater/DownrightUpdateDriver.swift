import AppKit
import Foundation
import Sparkle

enum UpdateUserChoice: Equatable {
    case install
    case later
    case skip
}

@MainActor
protocol UpdateDriverHost: AnyObject {
    func driverDidBeginUserCheck(cancellation: @escaping () -> Void)
    func driverDidFindUpdate(_ metadata: UpdateMetadata, stage: UpdateStage, userInitiated: Bool, reply: @escaping (UpdateUserChoice) -> Void)
    func driverDidReceiveReleaseNotes(_ data: Data)
    func driverDidFailToDownloadReleaseNotes(_ error: Error)
    func driverDidFindNoUpdate(userInitiated: Bool, acknowledgement: @escaping () -> Void)
    func driverDidEncounterError(_ error: Error, acknowledgement: @escaping () -> Void)
    func driverDidBeginDownload(cancellation: @escaping () -> Void)
    func driverDidReceiveExpectedLength(_ length: UInt64)
    func driverDidReceiveData(_ length: UInt64)
    func driverDidBeginExtraction()
    func driverDidReceiveExtractionProgress(_ progress: Double)
    func driverDidBecomeReadyToRelaunch(reply: @escaping (UpdateUserChoice) -> Void)
    func driverDidBeginInstallation(applicationTerminated: Bool, retryTermination: @escaping () -> Void)
    func driverDidFinishInstallation(relaunched: Bool, acknowledgement: @escaping () -> Void)
    func driverDidDismiss()
    func driverDidRequestFocus()
}

@MainActor
final class DownrightUpdateDriver: NSObject, SPUUserDriver {
    weak var host: UpdateDriverHost?

    init(host: UpdateDriverHost? = nil) {
        self.host = host
        super.init()
    }


    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(
            automaticUpdateChecks: true,
            automaticUpdateDownloading: nil,
            sendSystemProfile: false
        ))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        host?.driverDidBeginUserCheck(cancellation: cancellation)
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
        host?.driverDidFindUpdate(
            UpdateMetadata(appcastItem: appcastItem),
            stage: stage,
            userInitiated: state.userInitiated,
            reply: { choice in reply(choice.sparkleValue) }
        )
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        host?.driverDidReceiveReleaseNotes(downloadData.data)
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {
        host?.driverDidFailToDownloadReleaseNotes(error)
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let nsError = error as NSError
        let userInitiated = (nsError.userInfo[SPUNoUpdateFoundUserInitiatedKey] as? NSNumber)?.boolValue ?? false
        host?.driverDidFindNoUpdate(userInitiated: userInitiated, acknowledgement: acknowledgement)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        host?.driverDidEncounterError(error, acknowledgement: acknowledgement)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        host?.driverDidBeginDownload(cancellation: cancellation)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        host?.driverDidReceiveExpectedLength(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        host?.driverDidReceiveData(length)
    }

    func showDownloadDidStartExtractingUpdate() {
        host?.driverDidBeginExtraction()
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        host?.driverDidReceiveExtractionProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        host?.driverDidBecomeReadyToRelaunch(reply: { choice in reply(choice.sparkleValue) })
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        host?.driverDidBeginInstallation(
            applicationTerminated: applicationTerminated,
            retryTermination: retryTerminatingApplication
        )
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        host?.driverDidFinishInstallation(relaunched: relaunched, acknowledgement: acknowledgement)
    }

    func dismissUpdateInstallation() {
        host?.driverDidDismiss()
    }

    func showUpdateInFocus() {
        host?.driverDidRequestFocus()
    }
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
