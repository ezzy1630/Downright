import AppKit
import Foundation

import Sparkle

@MainActor
protocol UpdateEngine: AnyObject {
    var isRunning: Bool { get }

    func start() throws
    func checkForUpdates()
    func checkForUpdatesInBackground()

    var canCheckForUpdates: Bool { get }

    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var allowsAutomaticUpdates: Bool { get }
    var updateCheckInterval: TimeInterval { get set }
    var lastUpdateCheckDate: Date? { get }

    var onBackgroundDownloadCompleted: ((UpdateMetadata) -> Void)? { get set }
}


final class SparkleUpdateEngine: UpdateEngine {
    private let updater: SPUUpdater
    private let driver: DownrightUpdateDriver
    private let notifier = BackgroundDownloadNotifier()
    private(set) var isRunning = false

    var onBackgroundDownloadCompleted: ((UpdateMetadata) -> Void)? {
        get { notifier.handler }
        set { notifier.handler = newValue }
    }

    init?(userDriver: DownrightUpdateDriver) {
        self.driver = userDriver
        let host = Bundle.main
        guard UpdateConfiguration.isValid(infoDictionary: host.infoDictionary ?? [:]) else {
            return nil
        }
        self.updater = SPUUpdater(
            hostBundle: host,
            applicationBundle: host,
            userDriver: userDriver,
            delegate: notifier
        )
    }

    func start() throws {
        guard !isRunning else { return }
        updater.clearFeedURLFromUserDefaults()
        try updater.start()
        isRunning = true
    }

    func checkForUpdates() {
        guard isRunning else { return }
        updater.checkForUpdates()
    }

    func checkForUpdatesInBackground() {
        guard isRunning else { return }
        updater.checkForUpdatesInBackground()
    }

    var canCheckForUpdates: Bool { updater.canCheckForUpdates }

    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    var allowsAutomaticUpdates: Bool { updater.allowsAutomaticUpdates }

    var updateCheckInterval: TimeInterval {
        get { updater.updateCheckInterval }
        set { updater.updateCheckInterval = newValue }
    }

    var lastUpdateCheckDate: Date? { updater.lastUpdateCheckDate }
}

@MainActor
final class BackgroundDownloadNotifier: NSObject, SPUUpdaterDelegate {
    var handler: ((UpdateMetadata) -> Void)?

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        handler?(UpdateMetadata(appcastItem: item))
    }
}

enum UpdateStartError: Error {
    case updaterRefusedToStart
}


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


    func completeBackgroundDownload(_ update: UpdateMetadata) {
        onBackgroundDownloadCompleted?(update)
    }
}
