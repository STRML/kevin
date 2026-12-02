import Foundation
import os

/// Notes when the main thread stops answering for a couple of seconds, and where the app was,
/// so a hang that ends in a kill can be lined up with MetricKit's hang diagnostic. It keeps no
/// stack: the hang diagnostic has that, and a signal-safe stack from here is not possible.
final class HangWatchdog: Sendable {
    static let threshold: TimeInterval = 2
    static let interval: TimeInterval = 0.5

    private struct State {
        var lastTick: Date
        var reported = false
        var active = true
    }

    private let state: OSAllocatedUnfairLock<State>
    private let now: @Sendable () -> Date
    private let context: @Sendable () -> String
    private let record: @Sendable (DiagnosticReport) -> Void
    private let timerQueue = DispatchQueue(label: "heeler.hang-watchdog", qos: .utility)
    private let runningTimer = OSAllocatedUnfairLock<(any DispatchSourceTimer)?>(initialState: nil)

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        context: @escaping @Sendable () -> String,
        record: @escaping @Sendable (DiagnosticReport) -> Void
    ) {
        state = OSAllocatedUnfairLock(initialState: State(lastTick: now()))
        self.now = now
        self.context = context
        self.record = record
    }

    /// The main thread answered.
    func mainTicked() {
        state.withLock { $0.lastTick = now() }
    }

    /// Pauses while the app is not running, then counts from the moment it runs again.
    func setActive(_ active: Bool) {
        state.withLock {
            $0.active = active
            $0.lastTick = now()
            $0.reported = false
        }
    }

    /// Records one marker per stall, when it reaches the threshold.
    func check() {
        let stalled: TimeInterval? = state.withLock { state in
            let elapsed = now().timeIntervalSince(state.lastTick)
            guard state.active, elapsed >= Self.threshold else {
                if elapsed < Self.threshold { state.reported = false }
                return nil
            }
            guard !state.reported else { return nil }
            state.reported = true
            return elapsed
        }
        guard let stalled else { return }
        record(.watchdog(date: now(), stalledSeconds: stalled, context: context()))
    }

    /// Asks the main thread to tick every half second, and checks that it has.
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval)
        timer.setEventHandler { [self] in
            DispatchQueue.main.async { [self] in mainTicked() }
            check()
        }
        timer.resume()
        runningTimer.withLock { $0 = timer }
    }
}
