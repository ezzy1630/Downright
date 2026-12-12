import Foundation

enum ScreenPermission {
    static let variable = "DOWNRIGHT_SHOW_ON_SCREEN"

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
