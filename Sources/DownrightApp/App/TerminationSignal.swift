import Darwin
import Dispatch
import os

/// Converts SIGTERM into a quit request and bounds time spent on a stalled main thread.
final class TerminationSignal: Sendable {
    let watchdog: TerminationWatchdog
    private let source: DispatchSourceSignal

    init(requestQuit: @escaping @MainActor () -> Void) {
        let watchdog = TerminationWatchdog()
        self.watchdog = watchdog
        // A caught disposition is reset when a subprocess execs. SIG_IGN would
        // cause programs launched by Downright to ignore their own SIGTERM.
        signal(SIGTERM) { _ in }
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak watchdog] in
            guard let watchdog, watchdog.beginRequest() else { return }
            DispatchQueue.main.async {
                defer { watchdog.finishRequest() }
                requestQuit()
            }
        }
        source.resume()
    }
}

final class TerminationWatchdog: Sendable {
    private struct State: Sendable {
        var requestPending = false
        var quitProtected = false
        var deadline: DispatchTime?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timeout: DispatchTimeInterval
    private let forceQuit: @Sendable () -> Void

    init(
        timeout: DispatchTimeInterval = .seconds(30),
        forceQuit: @escaping @Sendable () -> Void = { kill(getpid(), SIGKILL) }
    ) {
        self.timeout = timeout
        self.forceQuit = forceQuit
    }

    func beginRequest() -> Bool {
        state.withLock { state in
            guard !state.requestPending else { return false }
            state.requestPending = true
            if !state.quitProtected { armDeadline(&state) }
            return true
        }
    }

    func finishRequest() {
        state.withLock { state in
            state.requestPending = false
            state.deadline = nil
        }
    }

    func withQuitPrompt<T>(_ prompt: () -> T) -> T {
        protectQuit()
        return prompt()
    }

    func protectQuit() {
        state.withLock { state in
            state.quitProtected = true
            state.deadline = nil
        }
    }

    func quitWasCancelled() {
        state.withLock { $0.quitProtected = false }
    }

    private func armDeadline(_ state: inout State) {
        let deadline = DispatchTime.now() + timeout
        state.deadline = deadline
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.state.withLock { state in
                if state.deadline == deadline { self.forceQuit() }
            }
        }
    }
}
