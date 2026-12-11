import Testing
@testable import DownrightApp

struct UpdateStatusTests {
    private let update = UpdateMetadata(
        versionString: "31", displayVersionString: "1.0.31", contentLength: 0,
        isInformationOnly: false, isMajorUpgrade: false, isCritical: false
    )

    private func status(
        _ phase: UpdateStateMachine.UpdatePhase, pending: String? = nil, hasChecked: Bool = true
    ) -> UpdateStatus {
        UpdateStatus(phase: phase, pendingVersion: pending, hasChecked: hasChecked)
    }

    @Test func aWaitingUpdateIsNamedAndOffered() {
        let downloaded = status(.idle, pending: "1.0.31")
        #expect(downloaded.message == "Version 1.0.31 is ready to install")
        #expect(downloaded.action == .updateNow)
        #expect(status(.available(update, stage: .notDownloaded)).message == "Version 1.0.31 is available")
        #expect(status(.available(update, stage: .downloaded)).message == "Version 1.0.31 is ready to install")
        #expect(status(.waitingForTermination, pending: "1.0.31").action == .restart)
    }

    /// Between checks Downright can't know a newer version isn't out.
    @Test func upToDateIsOnlyClaimedAfterACheck() {
        #expect(status(.upToDate).message == "Downright is up to date")
        #expect(status(.idle).message == "No update is waiting")
        #expect(status(.idle, hasChecked: false).message == "Downright hasn’t checked for updates yet")
        #expect(status(.idle).action == nil)
    }

    @Test func aBuildWithoutUpdatesSaysSo() {
        let status = UpdateStatus(phase: .idle, pendingVersion: "1.0.31", hasChecked: true, isConfigured: false)
        #expect(status.message == "Updates are off in this build")
        #expect(status.action == nil)
    }

    @Test func aFailedCheckOffersDetails() {
        #expect(status(.failed(.generic, retryable: true)).action == .details)
    }
}
