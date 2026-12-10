import Darwin
import Dispatch
import os

/// Converts SIGTERM into a quit request and bounds time spent on a stalled main thread.
final class TerminationSignal: Sendable {
    private struct State: Sendable {
        var requestPending = false
        var awaitingDecision = false
        var deadline: DispatchTime?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: DispatchSourceSignal
    private let timeout: DispatchTimeInterval

    init(timeout: DispatchTimeInterval = .seconds(30), requestQuit: @escaping @MainActor () -> Void) {
        self.timeout = timeout
        // A caught disposition is reset when a subprocess execs. SIG_IGN would
        // cause programs launched by Downright to ignore their own SIGTERM.
        signal(SIGTERM) { _ in }
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in
            guard let self, self.beginRequest() else { return }
            DispatchQueue.main.async {
                defer { self.finishRequest() }
                requestQuit()
            }
        }
        source.resume()
    }

    private func beginRequest() -> Bool {
        state.withLock { state in
            guard !state.requestPending else { return false }
            state.requestPending = true
            updateDeadline(&state)
            return true
        }
    }

    private func finishRequest() {
        state.withLock { state in
            state.requestPending = false
            state.deadline = nil
        }
    }

    func setAwaitingDecision(_ awaiting: Bool) {
        state.withLock { state in
            state.awaitingDecision = awaiting
            updateDeadline(&state)
        }
    }

    private func updateDeadline(_ state: inout State) {
        guard state.requestPending, !state.awaitingDecision else {
            state.deadline = nil
            return
        }
        let deadline = DispatchTime.now() + timeout
        state.deadline = deadline
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { [weak self] in
            self?.state.withLock { state in
                if state.deadline == deadline { kill(getpid(), SIGKILL) }
            }
        }
    }
}
