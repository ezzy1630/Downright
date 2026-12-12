import Foundation

enum UpdateStage: Equatable {
    case notDownloaded
    case downloaded
    case installing
}

struct UpdateStateMachine: Equatable {
    private(set) var phase: UpdatePhase = .idle

    enum UpdatePhase: Equatable {
        case idle
        case checking(userInitiated: Bool)
        case available(UpdateMetadata, stage: UpdateStage)
        case downloading(received: UInt64, expected: UInt64?)
        case extracting(progress: Double?)
        case readyToRelaunch
        case waitingForTermination
        case installing
        case informational(UpdateMetadata)
        case upToDate
        case failed(UpdateFailure, retryable: Bool)
    }

    enum UpdateEvent: Equatable {
        case userInitiatedCheckBegan
        case automaticCheckBegan
        case updateFound(UpdateMetadata, stage: UpdateStage)
        case updateNotFound(userInitiated: Bool)
        case updaterError(UpdateFailure)
        case downloadInitiated
        case expectedLength(UInt64)
        case dataReceived(UInt64)
        case extractionBegan
        case extractionProgress(Double)
        case readyToInstallAndRelaunch
        case installingUpdate(applicationTerminated: Bool)
        case updateInstalled(relaunched: Bool)
        case dismissed
        case checkCancelled
        /// The user cancelled a download.  Sparkle follows a cancelled download
        /// with `dismissUpdateInstallation()`, but the machine transitions
        /// immediately so the UI never renders a stale progress state.
        case downloadCancelled
    }

    mutating func reduce(_ event: UpdateEvent) {
        switch event {
        case .userInitiatedCheckBegan:
            phase = .checking(userInitiated: true)

        case .automaticCheckBegan:
            phase = .checking(userInitiated: false)

        case .updateFound(let metadata, let stage):
            phase = metadata.isInformationOnly
                ? .informational(metadata)
                : .available(metadata, stage: stage)

        case .updateNotFound(let userInitiated):
            phase = userInitiated ? .upToDate : .idle

        case .updaterError(let failure):
            phase = .failed(failure, retryable: failure.retryable)

        case .downloadInitiated:
            phase = .downloading(received: 0, expected: nil)

        case .expectedLength(let length):
            if case .downloading(let received, _) = phase {
                phase = .downloading(received: received, expected: length)
            }

        case .dataReceived(let length):
            if case .downloading(let received, let expected) = phase {
                let total = received &+ length
                if let expected {
                    phase = .downloading(received: min(total, expected), expected: expected)
                } else {
                    phase = .downloading(received: total, expected: nil)
                }
            }

        case .extractionBegan:
            phase = .extracting(progress: nil)

        case .extractionProgress(let progress):
            if case .extracting = phase {
                phase = .extracting(progress: min(max(progress, 0), 1))
            }

        case .readyToInstallAndRelaunch:
            phase = .readyToRelaunch

        case .installingUpdate(let applicationTerminated):
            phase = applicationTerminated ? .installing : .waitingForTermination

        case .updateInstalled:
            phase = .idle

        case .dismissed:
            // A dismissal can arrive from *any* phase (Sparkle aborts cycles);
            // every pending capability is discarded by the coordinator.
            phase = .idle

        case .checkCancelled, .downloadCancelled:
            phase = .idle
        }
    }
}
