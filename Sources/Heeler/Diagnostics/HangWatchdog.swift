import Foundation
import os

/// Notes when the main thread stops answering and, from half a second on, takes its stack every
/// 100 ms until it answers again or ten seconds have gone, so a hang that ends in a kill leaves
/// the code that held it. A stall writes its report as soon as the first stack is taken and again
/// every second, in place: the app may be killed before the main thread recovers.
final class HangWatchdog: Sendable {
    /// How long the main thread is silent before its stack is taken.
    static let sampleThreshold: TimeInterval = 0.5
    /// A stall that no stack could be taken of is still noted once it is this long.
    static let markerThreshold: TimeInterval = 2
    static let interval: TimeInterval = 0.1
    /// Ten seconds of attempts at a stack, successful or not.
    static let mostSamples = 100
    /// A stall is sampled only this long, whatever the attempts say.
    static let sampleWindow: TimeInterval = 11
    /// Stacks taken between writes of the report.
    static let samplesPerWrite = 10

    private struct Stall {
        var began: Date
        /// Set by the main thread when it answers, so that the watchdog's thread writes the end.
        var endedAt: Date?
        var profile = StallProfile()
        /// Stacks tried for, whether or not the thread could be read.
        var attempts = 0
        var unsaved = 0
        var wrote = false
    }

    private struct State {
        var lastTick: Date
        var active = true
        var stall: Stall?
    }

    private enum Step {
        case idle
        case sample
        case finish(Stall)
    }

    private struct TimerState {
        var timer: (any DispatchSourceTimer)?
        var isSuspended = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let timerInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let context: @Sendable () -> String
    private let details: @Sendable () -> [String: any Sendable]
    private let sampler: @Sendable () -> [UInt]?
    /// The report, and whether it is the last of its stall.
    private let record: @Sendable (DiagnosticReport, _ isSettled: Bool) -> Void
    private let timerQueue = DispatchQueue(label: "heeler.hang-watchdog", qos: .utility)
    private let runningTimer = OSAllocatedUnfairLock<TimerState>(initialState: TimerState())
    private let tickPending = OSAllocatedUnfairLock(initialState: false)

    /// Elapsed time must not jump with the wall clock, so this runs on the uptime clock from a
    /// wall-clock origin; the dates it gives are for names and reports.
    static let monotonicNow: @Sendable () -> Date = {
        origin.wall.addingTimeInterval(ProcessInfo.processInfo.systemUptime - origin.uptime)
    }

    private static let origin = (wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)

    init(
        interval: TimeInterval = HangWatchdog.interval,
        now: @escaping @Sendable () -> Date = HangWatchdog.monotonicNow,
        context: @escaping @Sendable () -> String,
        details: @escaping @Sendable () -> [String: any Sendable] = { [:] },
        sampler: @escaping @Sendable () -> [UInt]? = { nil },
        record: @escaping @Sendable (DiagnosticReport, _ isSettled: Bool) -> Void
    ) {
        state = OSAllocatedUnfairLock(initialState: State(lastTick: now()))
        self.timerInterval = interval
        self.now = now
        self.context = context
        self.details = details
        self.sampler = sampler
        self.record = record
    }

    /// The main thread answered.
    func mainTicked() {
        state.withLock {
            let time = now()
            $0.lastTick = time
            if $0.stall?.endedAt == nil { $0.stall?.endedAt = time }
        }
    }

    /// Pauses while the app is not running, then counts from the moment it runs again.
    func setActive(_ active: Bool) {
        state.withLock {
            let time = now()
            $0.active = active
            $0.lastTick = time
            if $0.stall?.endedAt == nil { $0.stall?.endedAt = time }
        }
        runningTimer.withLock { timerState in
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

    /// Takes a stack of a main thread that has been silent for half a second, and writes what a
    /// stall has so far. Runs on the watchdog's thread.
    func check() {
        let step = state.withLock { state -> Step in
            if let stall = state.stall, stall.endedAt != nil {
                state.stall = nil
                return .finish(stall)
            }
            guard state.active, now().timeIntervalSince(state.lastTick) >= Self.sampleThreshold else { return .idle }
            let began = state.lastTick
            if state.stall == nil { state.stall = Stall(began: began) }
            let attempts = state.stall?.attempts ?? 0
            let elapsed = now().timeIntervalSince(began)
            return attempts < Self.mostSamples && elapsed < Self.sampleWindow ? .sample : .idle
        }
        switch step {
        case .idle: break
        case .sample: sampleStall()
        case .finish(let stall): finish(stall)
        }
    }

    private func sampleStall() {
        let stack = sampler()
        let time = now()
        let toWrite = state.withLock { state -> Stall? in
            guard var stall = state.stall, stall.endedAt == nil else { return nil }
            stall.attempts += 1
            if let stack {
                stall.profile.add(stack)
                stall.unsaved += 1
            } else {
                stall.profile.miss()
            }
            let seconds = time.timeIntervalSince(stall.began)
            // The first stack is written at once, even after a marker that had none.
            let firstStack = stack != nil && stall.profile.total == 1
            let due = firstStack
                || (stall.wrote ? stall.unsaved >= Self.samplesPerWrite
                    : stall.profile.total > 0 || seconds >= Self.markerThreshold)
            let full = stall.attempts >= Self.mostSamples && stall.unsaved > 0
            guard due || full else {
                state.stall = stall
                return nil
            }
            stall.wrote = true
            stall.unsaved = 0
            state.stall = stall
            return stall
        }
        guard let toWrite else { return }
        write(toWrite, seconds: time.timeIntervalSince(toWrite.began), isSettled: false)
    }

    /// The main thread answered: the stall's last report, which replaces the ones written while it
    /// went on. A stall too short to have been written, and too short to be noted, leaves nothing.
    private func finish(_ stall: Stall) {
        let seconds = (stall.endedAt ?? now()).timeIntervalSince(stall.began)
        guard stall.wrote || seconds >= Self.markerThreshold else { return }
        write(stall, seconds: seconds, isSettled: true)
    }

    private func write(_ stall: Stall, seconds: TimeInterval, isSettled: Bool) {
        let report = DiagnosticReport.stall(
            began: stall.began, stalledSeconds: seconds, context: context(), profile: stall.profile,
            details: details())
        record(report, isSettled)
    }

    /// Asks the main thread to answer, if it is not still being asked, and checks on it.
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + timerInterval, repeating: timerInterval, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, self.state.withLock({ $0.active }) else { return }
            let ask = self.tickPending.withLock { pending in
                defer { pending = true }
                return !pending
            }
            if ask {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.tickPending.withLock { $0 = false }
                    self.mainTicked()
                }
            }
            self.check()
        }
        let isActive = state.withLock { $0.active }
        runningTimer.withLock { timerState in
            if let existing = timerState.timer {
                if timerState.isSuspended {
                    existing.resume()
                }
                existing.cancel()
            }
            timerState.timer = timer
            if isActive {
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
