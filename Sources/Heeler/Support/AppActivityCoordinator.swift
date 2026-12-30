import Foundation
import Observation
import UIKit

/// The app's *effective* activity, which is deliberately not `scenePhase`.
///
/// Backgrounding opens a grace period: the app keeps running under a UIKit
/// background-execution assertion and holds its Host connections, so glancing
/// at another app, pulling down the notification shade, or answering a
/// message costs nothing on return. Only when the grace period elapses — or
/// the system reclaims its time — does the app consider itself suspended and
/// tear the connections down (the deliberate teardown of ADR 0011; iOS
/// freezes the sockets anyway once the process is suspended).
enum AppActivityPhase: Sendable, Equatable {
    case active
    case suspended
}

/// What the coordinator hands whoever drives the Host connections.
///
/// Deliberately a stream of events rather than an observation of `phase`.
/// The suspension is produced by a timer *while the app is in the background
/// and drawing nothing*, and the foreground return that follows can land in
/// the same update cycle, so a consumer that only compares the value it last
/// saw can miss the round trip entirely — and with it both the teardown and
/// the resume. That is #142: the app came back holding a connection nothing
/// had torn down and nothing had asked whether it was still alive, so a
/// session whose link died while the app was away kept rendering as
/// connected — no reconnect, no error — until the keepalive got round to
/// noticing, up to its interval plus a request timeout later.
///
/// `activated` is reported on *every* return to the foreground, not only
/// after a suspension: a connection frozen along with the process may have
/// died in the meantime without anything having asked it.
enum AppActivityEvent: Sendable, Equatable {
    case activated
    case suspended
}

/// A UIKit background-execution assertion, reduced to what the coordinator
/// needs so it can be tested without a running `UIApplication`.
struct BackgroundExecutionToken: Hashable, Sendable {
    let rawValue: Int
}

@MainActor
protocol BackgroundExecutionGranting: AnyObject {
    /// Asks the system for background execution time. Returns nil when the
    /// request is refused, in which case there is no grace period to be had.
    /// `onExpiration` runs on the main actor shortly before the system takes
    /// the time back; the assertion must be ended from it or the app is
    /// killed.
    func begin(
        onExpiration: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundExecutionToken?

    func end(_ token: BackgroundExecutionToken)

    /// Remaining background execution time reported by the OS, if available.
    /// Returning `nil` falls back to the fixed `gracePeriod` (used by unit tests).
    func remainingTime() -> TimeInterval?
}

extension BackgroundExecutionGranting {
    func remainingTime() -> TimeInterval? { nil }
}

@MainActor
final class UIKitBackgroundExecutionGranter: BackgroundExecutionGranting {
    func begin(
        onExpiration: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundExecutionToken? {
        let identifier = UIApplication.shared.beginBackgroundTask(
            withName: AppIdentity.qualified("background-grace")
        ) {
            // UIKit calls this synchronously on the main thread and kills the
            // app unless the task has ended by the time it returns, so end
            // it here rather than after a hop to the main actor (#472).
            MainActor.assumeIsolated { onExpiration() }
        }
        guard identifier != .invalid else { return nil }
        return BackgroundExecutionToken(rawValue: identifier.rawValue)
    }

    func end(_ token: BackgroundExecutionToken) {
        UIApplication.shared.endBackgroundTask(
            UIBackgroundTaskIdentifier(rawValue: token.rawValue))
    }

    func remainingTime() -> TimeInterval? {
        UIApplication.shared.backgroundTimeRemaining
    }
}

/// Turns scene-phase edges into `AppActivityPhase`, holding a background
/// execution assertion for the length of the grace period.
///
/// The assertion outlives the phase change on purpose: it is released only
/// once the observer reports its teardown finished (`didFinishSuspending()`),
/// so the SSH connections close cleanly instead of being frozen mid-close.
/// The one exception is expiration, where the system wants its time back
/// immediately and holding on any longer would kill the app.
@MainActor
@Observable
final class AppActivityCoordinator {
    /// iOS grants a background-execution assertion on the order of 30
    /// seconds, and on device it has expired as early as 25.5 seconds in.
    /// Stopping well short of that keeps the deliberate teardown inside our
    /// own budget rather than racing the expiration handler. 20 seconds left
    /// it 5 to 6: on a weak network the SSH and overlay teardown overran
    /// that, and the process froze mid-close (#474).
    static let defaultGracePeriod: Duration = .seconds(15)
    /// Seconds reserved before UIKit's background-execution deadline so SSH
    /// and overlay teardown complete cleanly without racing the OS freeze.
    static let backgroundTeardownReserve: TimeInterval = 6.0
    /// Poll interval while dynamically riding UIKit's `backgroundTimeRemaining`.
    static let backgroundPollInterval: Duration = .seconds(2)

    private(set) var phase: AppActivityPhase = .active
    private(set) var isSuspending = false
    @ObservationIgnored private var suspendWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Increments on every foreground return, whether or not the grace period
    /// ever reached `.suspended`.
    ///
    /// `phase` cannot carry that signal. A background→foreground round trip
    /// the grace period absorbs never leaves `.active`, so a SwiftUI
    /// `onChange` on the phase observes nothing and the return goes unnoticed
    /// — the same coalescing `events` exists to defeat. `events` has a single
    /// consumer by construction; screens that come and go need a value they
    /// can observe instead, and a monotonic counter is one no `onChange` can
    /// miss.
    private(set) var activationCount: UInt64 = 0

    /// Whether a window is on screen. False from launch until the first
    /// activation, so a process woken in the background reads as background.
    private(set) var isForegroundActive = false

    /// Whether the most recent absence crossed a boundary where iOS could have
    /// suspended the process. This does not claim that suspension occurred or
    /// that any particular layer failed; it identifies when foreground-only
    /// resources can no longer be assumed to have survived (#141).
    ///
    /// An observed `.suspended` transition is conclusive for this policy. The
    /// duration is the fallback for the other real path: iOS freezes the
    /// process before the grace task runs, then the monotonic clock shows on
    /// return that the Background Grace Period elapsed while no Swift task ran.
    private(set) var lastAbsenceMayHaveSuspended = false

    #if DEBUG
    /// Retained only for the on-device recovery diagnostic. Release behavior
    /// consumes `lastAbsenceMayHaveSuspended`, not this presentation detail.
    private(set) var lastAbsenceDuration: Duration?
    #endif

    /// Every transition, in order and exactly once each. Buffered rather than
    /// latest-value: a background→foreground round trip that completes before
    /// the consumer gets to run must still produce both the teardown and the
    /// activation.
    @ObservationIgnored nonisolated let events: AsyncStream<AppActivityEvent>
    @ObservationIgnored
    private nonisolated let eventsContinuation: AsyncStream<AppActivityEvent>.Continuation
    @ObservationIgnored private let gracePeriod: Duration
    @ObservationIgnored private let granter: any BackgroundExecutionGranting
    /// Injected so a test can state an absence instead of sleeping one.
    /// `ContinuousClock` on purpose: it keeps counting while the process is
    /// suspended, which `SuspendingClock` does not.
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var token: BackgroundExecutionToken?
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var leftForegroundAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastBackgroundTickAt: ContinuousClock.Instant?
    @ObservationIgnored private var observedSuspensionDuringAbsence = false
    @ObservationIgnored private let backgroundPollInterval: Duration
    @ObservationIgnored var backgroundKeepAlive: (any BackgroundKeepAliveDriving)?
    @ObservationIgnored private var isHoldingExtendedBackground = false
    /// Background work with no window behind it, such as a Watch command.
    /// While any is held, nothing tears the connections down.
    @ObservationIgnored private var headlessHolders: Set<UUID> = []
    @ObservationIgnored private var headlessToken: BackgroundExecutionToken?
    @ObservationIgnored private var pendingDidEnterBackground = false

    init(
        gracePeriod: Duration = AppActivityCoordinator.defaultGracePeriod,
        granter: any BackgroundExecutionGranting = UIKitBackgroundExecutionGranter(),
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        backgroundPollInterval: Duration = AppActivityCoordinator.backgroundPollInterval
    ) {
        self.gracePeriod = gracePeriod
        self.granter = granter
        self.now = now
        self.backgroundPollInterval = backgroundPollInterval
        (events, eventsContinuation) = AsyncStream.makeStream(
            of: AppActivityEvent.self, bufferingPolicy: .unbounded)
    }

    func didBecomeActive() {
        isForegroundActive = true
        pendingDidEnterBackground = false
        graceTask?.cancel()
        graceTask = nil
        isHoldingExtendedBackground = false
        backgroundKeepAlive?.endForForeground()
        releaseBackgroundExecution()
        phase = .active
        // Reported before `activationCount`, which is what observers key off.
        let current = now()
        let absenceDuration = leftForegroundAt.map { current - $0 }
        let unfrozenReference = lastBackgroundTickAt ?? leftForegroundAt
        let unfrozenGap = unfrozenReference.map { current - $0 }
        lastAbsenceMayHaveSuspended = observedSuspensionDuringAbsence
            || unfrozenGap.map { $0 >= gracePeriod } == true
        #if DEBUG
        lastAbsenceDuration = absenceDuration
        #endif
        leftForegroundAt = nil
        lastBackgroundTickAt = nil
        observedSuspensionDuringAbsence = false
        activationCount &+= 1
        eventsContinuation.yield(.activated)
    }

    func willResignActive() {
        guard phase == .active else { return }
        backgroundKeepAlive?.prepareForBackground { [weak self] in
            self?.keepAliveDidEnd()
        }
    }

    /// Waits for an in-flight `.suspended` teardown (`ConsoleStore.suspend()`)
    /// to report `didFinishSuspending()`, bounded by `timeout`, so a rapid
    /// back-to-back headless command never runs against connections mid-teardown.
    func waitForPendingSuspendToFinish(timeout: Duration = .seconds(3)) async {
        guard isSuspending else { return }
        @MainActor final class TokenSlot {
            var token: BackgroundExecutionToken?
        }
        let slot = TokenSlot()
        let waiterID = UUID()
        slot.token = granter.begin { [weak self] in
            if let token = slot.token {
                slot.token = nil
                self?.granter.end(token)
            }
            if let pending = self?.suspendWaiters.removeValue(forKey: waiterID) {
                pending.resume()
            }
        }
        defer {
            if let token = slot.token {
                slot.token = nil
                granter.end(token)
            }
        }
        await withCheckedContinuation { continuation in
            guard isSuspending else {
                continuation.resume()
                return
            }
            suspendWaiters[waiterID] = continuation
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                if let pending = self?.suspendWaiters.removeValue(forKey: waiterID) {
                    pending.resume()
                }
            }
        }
    }

    /// Keeps the connections up, or brings them back, until the matching
    /// `endHeadlessActivity(_:)`.
    func beginHeadlessActivity() -> UUID {
        let holder = UUID()
        headlessHolders.insert(holder)
        if headlessToken == nil {
            headlessToken = granter.begin { [weak self] in self?.headlessTimeDidExpire() }
        }
        // Extended background already holds live connections; its heartbeat stays.
        guard !isHoldingExtendedBackground else { return holder }
        if graceTask != nil {
            // Preserve the Background Grace Period rather than dropping straight to suspend on release.
            graceTask?.cancel()
            graceTask = nil
            releaseBackgroundExecution()
            pendingDidEnterBackground = true
            return holder
        }
        guard phase == .suspended else { return holder }
        phase = .active
        eventsContinuation.yield(.activated)
        return holder
    }

    func endHeadlessActivity(_ holder: UUID) {
        guard headlessHolders.remove(holder) != nil, headlessHolders.isEmpty else { return }
        var held = headlessToken
        headlessToken = nil
        if pendingDidEnterBackground {
            pendingDidEnterBackground = false
            didEnterBackground()
        } else if !isForegroundActive, !isHoldingExtendedBackground {
            // The teardown keeps the assertion until `didFinishSuspending()`.
            if token == nil {
                token = held
                held = nil
            }
            suspend()
        }
        if let held { granter.end(held) }
    }

    func didEnterBackground() {
        isForegroundActive = false
        guard headlessHolders.isEmpty else {
            pendingDidEnterBackground = true
            return
        }
        guard phase == .active, graceTask == nil, !isHoldingExtendedBackground else { return }
        leftForegroundAt = now()
        lastBackgroundTickAt = nil
        if backgroundKeepAlive?.beginInBackground(onDisconnectRequested: { [weak self] in
            self?.keepAliveDidEnd()
        }) == true {
            isHoldingExtendedBackground = true
            startExtendedBackgroundHeartbeat()
            return
        }
        token = granter.begin { [weak self] in self?.backgroundTimeDidExpire() }
        guard token != nil else {
            // Without background time the process is about to freeze, so a
            // later teardown would never run. Tear down now instead.
            suspend()
            return
        }
        graceTask = Task { [weak self] in
            guard let self else { return }
            if let initialRemaining = granter.remainingTime() {
                await waitForDynamicBackgroundGrace(initialRemaining: initialRemaining)
            } else {
                do {
                    try await Task.sleep(for: gracePeriod)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            suspend()
        }
    }

    /// Holds live connections for the full background budget iOS actually
    /// grants, stopping `backgroundTeardownReserve` seconds before expiration
    /// so teardown finishes cleanly before freeze.
    private func waitForDynamicBackgroundGrace(initialRemaining: TimeInterval) async {
        let start = now()
        var remaining = initialRemaining
        while !Task.isCancelled {
            let tick = now()
            lastBackgroundTickAt = tick
            if remaining.isFinite, remaining < 3_600 {
                let budget = remaining - Self.backgroundTeardownReserve
                if budget <= 0 { return }
                let budgetStep = Duration.milliseconds(max(100, Int((budget * 1000).rounded(.down))))
                let step = min(backgroundPollInterval, budgetStep)
                do { try await Task.sleep(for: step) } catch { return }
            } else {
                // UIKit can briefly report `.greatestFiniteMagnitude` right as
                // the app enters background (or indefinitely in Simulator).
                let elapsed = tick - start
                if elapsed >= gracePeriod { return }
                let left = gracePeriod - elapsed
                let step = min(min(backgroundPollInterval, .seconds(1)), max(.milliseconds(100), left))
                do { try await Task.sleep(for: step) } catch { return }
            }
            guard !Task.isCancelled, let next = granter.remainingTime() else { return }
            remaining = next
        }
    }

    /// The teardown that `.suspended` asked for has finished; the app no
    /// longer needs to stay awake. No-op after a foreground bounce beat the
    /// teardown home, or when expiration already took the assertion back.
    func didFinishSuspending() {
        isSuspending = false
        let waiters = suspendWaiters.values
        suspendWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard phase == .suspended else { return }
        releaseBackgroundExecution()
    }

    /// Keeps `lastBackgroundTickAt` fresh while Live Activity or Location
    /// keepalive holds the process awake, so foreground return distinguishes
    /// genuine continuous execution from an unexpected OS freeze.
    private func startExtendedBackgroundHeartbeat() {
        graceTask?.cancel()
        let interval = min(backgroundPollInterval, max(.milliseconds(5), gracePeriod / 2))
        lastBackgroundTickAt = now()
        graceTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isHoldingExtendedBackground else { return }
                self.lastBackgroundTickAt = self.now()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    private func keepAliveDidEnd() {
        guard isHoldingExtendedBackground || phase == .active else { return }
        graceTask?.cancel()
        graceTask = nil
        isHoldingExtendedBackground = false
        if token == nil {
            token = granter.begin { [weak self] in self?.backgroundTimeDidExpire() }
        }
        suspend()
    }

    private func suspend() {
        graceTask = nil
        isHoldingExtendedBackground = false
        guard headlessHolders.isEmpty, phase != .suspended else { return }
        observedSuspensionDuringAbsence = true
        phase = .suspended
        isSuspending = true
        eventsContinuation.yield(.suspended)
    }

    private func backgroundTimeDidExpire() {
        // Give the assertion back before anything else: the teardown then
        // races the process being frozen, which is the best outcome
        // available — the Host sees the TCP connection drop either way.
        graceTask?.cancel()
        releaseBackgroundExecution()
        suspend()
    }

    /// The system wants its time back, so held work no longer defers the
    /// teardown. Also expires the assertion handed to `token` on the way out.
    private func headlessTimeDidExpire() {
        if let headlessToken {
            self.headlessToken = nil
            granter.end(headlessToken)
        }
        guard !isHoldingExtendedBackground else { return }
        releaseBackgroundExecution()
        guard !isForegroundActive else { return }
        headlessHolders.removeAll()
        pendingDidEnterBackground = false
        graceTask?.cancel()
        suspend()
    }

    private func releaseBackgroundExecution() {
        guard let token else { return }
        self.token = nil
        granter.end(token)
    }
}
