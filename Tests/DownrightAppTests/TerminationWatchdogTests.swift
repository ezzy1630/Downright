import AppKit
import Dispatch
import Testing
@testable import DownrightApp

struct TerminationWatchdogTests {
    @Test func choosingSaveProtectsAStalledQuit() {
        let forcedQuit = DispatchSemaphore(value: 0)
        let watchdog = TerminationWatchdog(timeout: .milliseconds(40)) { forcedQuit.signal() }
        #expect(watchdog.beginRequest())

        let response = watchdog.withQuitPrompt { NSApplication.ModalResponse.alertFirstButtonReturn }
        #expect(response == .alertFirstButtonReturn)
        #expect(forcedQuit.wait(timeout: .now() + .milliseconds(300)) == .timedOut)
        watchdog.finishRequest()
    }

    @Test func unresponsiveQuitRequestStillTimesOut() {
        let forcedQuit = DispatchSemaphore(value: 0)
        let watchdog = TerminationWatchdog(timeout: .milliseconds(40)) { forcedQuit.signal() }
        #expect(watchdog.beginRequest())
        #expect(forcedQuit.wait(timeout: .now() + .seconds(2)) == .success)
        watchdog.finishRequest()
    }

    @Test func cancellationRestoresTheWatchdogForTheNextRequest() {
        let forcedQuit = DispatchSemaphore(value: 0)
        let watchdog = TerminationWatchdog(timeout: .milliseconds(40)) { forcedQuit.signal() }
        #expect(watchdog.beginRequest())
        watchdog.withQuitPrompt {}
        watchdog.quitWasCancelled()
        watchdog.finishRequest()

        #expect(watchdog.beginRequest())
        #expect(forcedQuit.wait(timeout: .now() + .seconds(2)) == .success)
        watchdog.finishRequest()
    }

    @Test func signalDuringAManualQuitDoesNotInterruptSave() {
        let forcedQuit = DispatchSemaphore(value: 0)
        let watchdog = TerminationWatchdog(timeout: .milliseconds(40)) { forcedQuit.signal() }
        watchdog.withQuitPrompt {}

        #expect(watchdog.beginRequest())
        #expect(forcedQuit.wait(timeout: .now() + .milliseconds(300)) == .timedOut)
        watchdog.finishRequest()
    }
}
