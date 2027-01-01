import Foundation
import os

/// A watchdog's repeating timer, suspended while the app is not running. A
/// suspended `DispatchSource` must be resumed before it is cancelled.
final class WatchdogTimer: Sendable {
    private struct State {
        var timer: (any DispatchSourceTimer)?
        var isSuspended = false
        var active = true
    }

    private let interval: TimeInterval
    private let leeway: DispatchTimeInterval
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(label: String, interval: TimeInterval, leeway: DispatchTimeInterval) {
        self.interval = interval
        self.leeway = leeway
        queue = DispatchQueue(label: label, qos: .utility)
    }

    var isSuspended: Bool {
        state.withLock { $0.isSuspended }
    }

    func setActive(_ active: Bool) {
        state.withLock { state in
            state.active = active
            guard let timer = state.timer else { return }
            if active, state.isSuspended {
                state.isSuspended = false
                timer.resume()
            } else if !active, !state.isSuspended {
                state.isSuspended = true
                timer.suspend()
            }
        }
    }

    func start(_ fire: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler(handler: fire)
        state.withLock { state in
            Self.cancel(&state)
            state.timer = timer
            if state.active {
                timer.resume()
            } else {
                state.isSuspended = true
            }
        }
    }

    func stop() {
        state.withLock { Self.cancel(&$0) }
    }

    private static func cancel(_ state: inout State) {
        guard let timer = state.timer else { return }
        state.timer = nil
        if state.isSuspended {
            state.isSuspended = false
            timer.resume()
        }
        timer.cancel()
    }

    deinit {
        stop()
    }
}
