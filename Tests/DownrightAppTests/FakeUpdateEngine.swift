import Foundation
@testable import DownrightApp

/// Deterministic stand-in for Sparkle.  The coordinator is tested against this:
/// scripts emit driver callbacks and settings reads/writes exactly like the
/// framework would, with no network and no binary framework in the loop.
@MainActor
final class FakeUpdateEngine: UpdateEngine {
    private(set) var isRunning = false
    var startThrows = false

    var onBackgroundDownloadCompleted: ((UpdateMetadata) -> Void)?

    var _canCheckForUpdates = true
    var canCheckForUpdates: Bool { _canCheckForUpdates }

    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = true
    var allowsAutomaticUpdates = true
    var updateCheckInterval: TimeInterval = 86_400
    var lastUpdateCheckDate: Date?

    private(set) var backgroundCheckCount = 0
    private(set) var foregroundCheckCount = 0

    func start() throws {
        if startThrows { throw UpdateStartError.updaterRefusedToStart }
        isRunning = true
    }

    func checkForUpdates() {
        guard isRunning else { return }
        foregroundCheckCount += 1
    }

    func checkForUpdatesInBackground() {
        guard isRunning else { return }
        backgroundCheckCount += 1
    }

    // Test scripting helpers.

    func completeBackgroundDownload(_ update: UpdateMetadata) {
        onBackgroundDownloadCompleted?(update)
    }
}
