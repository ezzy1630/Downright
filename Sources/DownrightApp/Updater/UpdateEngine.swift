import Foundation

/// The updater behind the coordinator, reduced to what the coordinator and
/// its tests actually use.  Production has no separate engine object: the
/// coordinator owns its `SPUUpdater` directly and reaches it through private
/// helpers.  Tests inject `FakeUpdateEngine` (defined in the test target —
/// no fake ships in the app) so every state transition, exactly-once reply,
/// and settings write-through runs without the framework or the network.
///
/// Deliberately absent: `checkForUpdatesInBackground` (nothing calls it once
/// the release watch is gone — Sparkle's automatic schedule owns timing),
/// `updateCheckInterval` and `allowsAutomaticUpdates` (zero callers).
@MainActor
protocol UpdateEngine: AnyObject {
    /// True once `start()` has succeeded and the engine is live.
    var isRunning: Bool { get }

    func start() throws
    func checkForUpdates()

    /// Whether a user-initiated check is currently allowed (menu validation).
    var canCheckForUpdates: Bool { get }

    // Settings.  Production reads/writes Sparkle's own persisted properties —
    // Downright's JSON preferences never duplicate them.
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }

    /// A background (automatic) download finished.  Carries the full appcast
    /// item so the "Restart to Update" pill can show its release notes.
    var onBackgroundDownloadCompleted: ((UpdateMetadata) -> Void)? { get set }
}
