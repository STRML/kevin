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

    private let now: @Sendable () -> Date
    private let read: @Sendable () -> MemoryReading.Sample
    private let details: @Sendable (MemoryReading.Sample) -> [String: any Sendable]
    private let record: @Sendable (DiagnosticReport) -> Void
    private let crossed = OSAllocatedUnfairLock(initialState: 0)
    private let timer: WatchdogTimer

    init(
        interval: TimeInterval = MemoryWatchdog.interval,
        now: @escaping @Sendable () -> Date = { Date() },
        read: @escaping @Sendable () -> MemoryReading.Sample = { MemoryReading.read() },
        details: @escaping @Sendable (MemoryReading.Sample) -> [String: any Sendable] = { _ in [:] },
        record: @escaping @Sendable (DiagnosticReport) -> Void
    ) {
        timer = WatchdogTimer(label: "heeler.memory-watchdog", interval: interval, leeway: .milliseconds(200))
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
        timer.setActive(active)
    }

    var isTimerSuspended: Bool {
        timer.isSuspended
    }

    func start() {
        timer.start { [weak self] in
            self?.check()
        }
    }

    func stop() {
        timer.stop()
    }
}
