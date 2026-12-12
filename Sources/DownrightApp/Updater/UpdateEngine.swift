import Foundation

@MainActor
protocol UpdateEngine: AnyObject {
    var isRunning: Bool { get }

    func start() throws
    func checkForUpdates()

    var canCheckForUpdates: Bool { get }

    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }

    var onBackgroundUpdateStaged: ((UpdateMetadata) -> Void)? { get set }
}
