import Foundation
import os

/// Writes a report when the app's footprint crosses half and then three quarters of what the
/// system lets it hold, so a kill for memory leaves a trail of where the app was as it grew.
final class MemoryWatchdog: Sendable {
    static let levels: [Double] = [0.5, 0.75]
    /// A level stays crossed until the footprint falls this far under it, so a footprint that
    /// hovers on a level reports once.
    static let hysteresis = 0.05
    static let interval: TimeInterval = 1

    private struct TimerState {
        var timer: (any DispatchSourceTimer)?
        var isSuspended = false
        var active = true
    }

    private let timerInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let read: @Sendable () -> MemoryReading.Sample
    private let details: @Sendable (MemoryReading.Sample) -> [String: any Sendable]
    private let record: @Sendable (DiagnosticReport) -> Void
    private let crossed = OSAllocatedUnfairLock(initialState: 0)
    private let timerQueue = DispatchQueue(label: "heeler.memory-watchdog", qos: .utility)
    private let runningTimer = OSAllocatedUnfairLock<TimerState>(initialState: TimerState())

    init(
        interval: TimeInterval = MemoryWatchdog.interval,
        now: @escaping @Sendable () -> Date = { Date() },
        read: @escaping @Sendable () -> MemoryReading.Sample = { MemoryReading.read() },
        details: @escaping @Sendable (MemoryReading.Sample) -> [String: any Sendable] = { _ in [:] },
        record: @escaping @Sendable (DiagnosticReport) -> Void
    ) {
        self.timerInterval = interval
        self.now = now
        self.read = read
        self.details = details
        self.record = record
    }

    /// One reading.
    func check() {
        let sample = read()
        guard let share = sample.share, let level = newlyCrossed(share) else { return }
        record(.memory(date: now(), level: level, details: details(sample)))
    }

    private func newlyCrossed(_ share: Double) -> Double? {
        crossed.withLock { held in
            let reached = Self.levels.filter { share >= $0 }.count
            if reached > held {
                held = reached
                return Self.levels[reached - 1]
            }
            held = min(held, Self.levels.filter { share >= $0 - Self.hysteresis }.count)
            return nil
        }
    }

    func setActive(_ active: Bool) {
        runningTimer.withLock { timerState in
            timerState.active = active
            guard let timer = timerState.timer else { return }
            if active, timerState.isSuspended {
                timerState.isSuspended = false
                timer.resume()
            } else if !active, !timerState.isSuspended {
                timerState.isSuspended = true
                timer.suspend()
            }
        }
    }

    var isTimerSuspended: Bool {
        runningTimer.withLock { $0.isSuspended }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + timerInterval, repeating: timerInterval, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            self?.check()
        }
        runningTimer.withLock { timerState in
            if let existing = timerState.timer {
                if timerState.isSuspended {
                    existing.resume()
                }
                existing.cancel()
            }
            timerState.timer = timer
            if timerState.active {
                timerState.isSuspended = false
                timer.resume()
            } else {
                timerState.isSuspended = true
            }
        }
    }

    func stop() {
        runningTimer.withLock { timerState in
            guard let timer = timerState.timer else { return }
            timerState.timer = nil
            if timerState.isSuspended {
                timerState.isSuspended = false
                timer.resume()
            }
            timer.cancel()
        }
    }

    deinit {
        stop()
    }
}
