import Foundation

/// Keeps automated runs off a screen someone is using.
///
/// A debug build, or any build given a private support folder, was started by a
/// tool rather than by a reader. Those launches must ask to appear, because the
/// window lands on whatever the owner of the Mac is doing.
enum ScreenPermission {
    static let variable = "DOWNRIGHT_SHOW_ON_SCREEN"

    /// Why this launch may not open windows, or nil when it may.
    static func refusal(environment: [String: String], isDebugBuild: Bool) -> String? {
        guard environment[variable] != "1" else { return nil }
        let isIsolated = environment["DOWNRIGHT_SUPPORT_DIRECTORY"]?.isEmpty == false
        guard isDebugBuild || isIsolated else { return nil }
        return """
        Downright did not open: this launch would appear on the screen of whoever is using this Mac.
        Test document behavior with UIDriver in Scripts/test.sh (see Docs/UI-TESTING.md), and packaged \
        behavior on hosted CI with Scripts/verify-downright.sh. Set \(variable)=1 only when the owner \
        asked to watch this run.

        """
    }

    static func exitIfRefused() {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        let environment = ProcessInfo.processInfo.environment
        guard let message = refusal(environment: environment, isDebugBuild: isDebugBuild) else { return }
        FileHandle.standardError.write(Data(message.utf8))
        exit(EX_NOPERM)
    }
}
