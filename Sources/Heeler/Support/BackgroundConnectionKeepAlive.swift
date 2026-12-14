import BackgroundTasks
#if KEVIN_LOCATION_KEEPALIVE
import CoreLocation
#endif
import Foundation
import OSLog
import Observation

/// How Kevin keeps Host SSH/overlay connections alive after you leave the app.
enum BackgroundKeepAliveMode: String, CaseIterable, Identifiable, Sendable {
    case off
    /// iOS 26+ `BGContinuedProcessingTask`: presents a system Live Activity showing
    /// live agent status and remaining time; stopping or dismissing it disconnects immediately.
    case liveActivity
    #if KEVIN_LOCATION_KEEPALIVE
    /// Coarse 3 km cell/Wi-Fi location (`CLLocationManager`, zero GPS): keeps sockets
    /// alive without a Live Activity. Internal builds only; stripped from App Store builds.
    case location
    #endif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:
            String(localized: "Off")
        case .liveActivity:
            String(localized: "Live Activity")
        #if KEVIN_LOCATION_KEEPALIVE
        case .location:
            String(localized: "Location (3 km)")
        #endif
        }
    }

    static var isLiveActivitySupported: Bool {
        if #available(iOS 26.0, *) {
            return true
        }
        return false
    }

    static var isLocationSupported: Bool {
        #if KEVIN_LOCATION_KEEPALIVE
        return true
        #else
        return false
        #endif
    }

    static var availableCases: [BackgroundKeepAliveMode] {
        #if KEVIN_LOCATION_KEEPALIVE
        if isLiveActivitySupported {
            return [.location, .liveActivity, .off]
        }
        return [.location, .off]
        #else
        if isLiveActivitySupported {
            return [.liveActivity, .off]
        }
        return [.off]
        #endif
    }

    static func defaultMode(supportsLiveActivity: Bool = isLiveActivitySupported) -> BackgroundKeepAliveMode {
        #if KEVIN_LOCATION_KEEPALIVE
        return .location
        #else
        return supportsLiveActivity ? .liveActivity : .off
        #endif
    }

    static var defaultMode: BackgroundKeepAliveMode {
        defaultMode()
    }
}

/// Auto-disconnect cap so a forgotten background connection never drains battery overnight.
enum BackgroundKeepAliveDuration: Int, CaseIterable, Identifiable, Sendable {
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case oneHour = 3600
    case twoHours = 7200
    case unlimited = 0

    var id: Int { rawValue }

    var seconds: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }

    var title: String {
        switch self {
        case .fifteenMinutes:
            String(localized: "15 minutes")
        case .thirtyMinutes:
            String(localized: "30 minutes")
        case .oneHour:
            String(localized: "1 hour")
        case .twoHours:
            String(localized: "2 hours")
        case .unlimited:
            String(localized: "Until dismissed")
        }
    }

    static func availableCases(for mode: BackgroundKeepAliveMode) -> [BackgroundKeepAliveDuration] {
        switch mode {
        case .liveActivity:
            // `BGContinuedProcessingTask` reports finite NSProgress toward completion.
            [.fifteenMinutes, .thirtyMinutes, .oneHour, .twoHours]
        #if KEVIN_LOCATION_KEEPALIVE
        case .location:
            [.fifteenMinutes, .thirtyMinutes, .oneHour, .twoHours, .unlimited]
        #endif
        case .off:
            []
        }
    }

    func effectiveSeconds(for mode: BackgroundKeepAliveMode) -> TimeInterval? {
        switch mode {
        case .off:
            nil
        case .liveActivity:
            seconds ?? TimeInterval(Self.twoHours.rawValue)
        #if KEVIN_LOCATION_KEEPALIVE
        case .location:
            seconds
        #endif
        }
    }
}

/// Persisted user preference for keeping Host connections alive in the background.
@MainActor
@Observable
final class BackgroundKeepAliveSettings {
    static let modeKey = "connections.backgroundKeepAlive.mode"
    static let durationKey = "connections.backgroundKeepAlive.durationSeconds"
    static let post89IntroShownKey = "connections.backgroundKeepAlive.post89IntroShown"

    var mode: BackgroundKeepAliveMode {
        didSet {
            guard mode != oldValue else { return }
            defaults.set(mode.rawValue, forKey: Self.modeKey)
            if mode == .liveActivity, duration == .unlimited {
                duration = .thirtyMinutes
            }
        }
    }

    var duration: BackgroundKeepAliveDuration {
        didSet {
            guard duration != oldValue else { return }
            defaults.set(duration.rawValue, forKey: Self.durationKey)
        }
    }

    private(set) var hasSeenPost89Intro: Bool

    var shouldShowPost89Intro: Bool {
        #if KEVIN_LOCATION_KEEPALIVE
        !hasSeenPost89Intro
        #else
        false
        #endif
    }

    func markPost89IntroShown() {
        guard !hasSeenPost89Intro else { return }
        hasSeenPost89Intro = true
        defaults.set(true, forKey: Self.post89IntroShownKey)
    }

    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        supportsLiveActivity: Bool = BackgroundKeepAliveMode.isLiveActivitySupported
    ) {
        self.defaults = defaults
        self.hasSeenPost89Intro = defaults.bool(forKey: Self.post89IntroShownKey)
        let rawMode = defaults.string(forKey: Self.modeKey)
        let parsedMode = rawMode.flatMap(BackgroundKeepAliveMode.init(rawValue:))
            ?? BackgroundKeepAliveMode.defaultMode(supportsLiveActivity: supportsLiveActivity)
        if parsedMode == .liveActivity && !supportsLiveActivity {
            self.mode = .off
        } else {
            self.mode = parsedMode
        }

        if defaults.object(forKey: Self.durationKey) != nil {
            let stored = defaults.integer(forKey: Self.durationKey)
            self.duration = BackgroundKeepAliveDuration(rawValue: stored) ?? .thirtyMinutes
        } else {
            self.duration = .thirtyMinutes
        }
    }
}

/// Live Console summary rendered into the `BGContinuedProcessingTask` Live Activity.
struct BackgroundKeepAliveStatus: Equatable, Sendable {
    let connectedHostCount: Int
    let primaryHostName: String?
    let workingCount: Int
    let blockedCount: Int
    let doneCount: Int
    /// Ordered, deduplicated titles of sessions currently needing the user's attention.
    let attentionSessionTitles: [String]

    var urgentSessionTitle: String? { attentionSessionTitles.first }

    init(
        connectedHostCount: Int,
        primaryHostName: String?,
        workingCount: Int,
        blockedCount: Int,
        doneCount: Int,
        attentionSessionTitles: [String]
    ) {
        self.connectedHostCount = connectedHostCount
        self.primaryHostName = primaryHostName
        self.workingCount = workingCount
        self.blockedCount = blockedCount
        self.doneCount = doneCount
        var seen: Set<String> = []
        var cleaned: [String] = []
        for raw in attentionSessionTitles {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            cleaned.append(trimmed)
        }
        self.attentionSessionTitles = cleaned
    }

    init(
        connectedHostCount: Int,
        primaryHostName: String?,
        workingCount: Int,
        blockedCount: Int,
        doneCount: Int,
        urgentSessionTitle: String?
    ) {
        self.init(
            connectedHostCount: connectedHostCount,
            primaryHostName: primaryHostName,
            workingCount: workingCount,
            blockedCount: blockedCount,
            doneCount: doneCount,
            attentionSessionTitles: urgentSessionTitle.map { [$0] } ?? [])
    }

    var hasActiveConnections: Bool { connectedHostCount > 0 }

    func presentation(remainingSeconds: TimeInterval?) -> (title: String, subtitle: String) {
        let title: String
        var parts: [String] = []
        if blockedCount > 0 {
            parts.append(
                blockedCount == 1
                    ? String(localized: "1 needs you")
                    : String(localized: "\(blockedCount) need you"))
        }
        if workingCount > 0 {
            parts.append(String(localized: "\(workingCount) working"))
        }
        if doneCount > 0, parts.count < 2 {
            parts.append(String(localized: "\(doneCount) done"))
        }
        if !parts.isEmpty {
            title = parts.joined(separator: " · ")
        } else if connectedHostCount == 1, let host = primaryHostName, !host.isEmpty {
            title = String(localized: "Connected · \(host)")
        } else if connectedHostCount > 1 {
            title = String(localized: "Connected · \(connectedHostCount) Hosts")
        } else {
            title = String(localized: "Kevin Connected")
        }

        var subtitleParts: [String] = []
        if blockedCount > 0, !attentionSessionTitles.isEmpty {
            let shown = attentionSessionTitles.prefix(2).joined(separator: ", ")
            let overflow = attentionSessionTitles.count - 2
            if overflow > 0 {
                subtitleParts.append(String(localized: "\(shown) +\(overflow) more"))
            } else {
                subtitleParts.append(shown)
            }
            if let remainingSeconds {
                let minutes = max(1, Int((remainingSeconds / 60).rounded(.up)))
                subtitleParts.append(String(localized: "\(minutes)m left"))
            }
        } else {
            if let remainingSeconds {
                let minutes = max(1, Int((remainingSeconds / 60).rounded(.up)))
                subtitleParts.append(String(localized: "\(minutes)m left"))
            }
            subtitleParts.append(String(localized: "Stop to disconnect"))
        }
        return (title, subtitleParts.joined(separator: " · "))
    }
}

/// Minimal interface `AppActivityCoordinator` calls on foreground/background edges.
@MainActor
protocol BackgroundKeepAliveDriving: AnyObject {
    /// Called when the app is about to leave the foreground (`willResignActive`), while
    /// iOS still considers the app foregrounded (required to submit `BGContinuedProcessingTask`).
    func prepareForBackground(onDisconnectRequested: @escaping @MainActor () -> Void)
    /// Called on `didEnterBackground`; returns true when keepalive is actively holding the
    /// process awake so `AppActivityCoordinator` skips its ~25s teardown timer.
    func beginInBackground(onDisconnectRequested: @escaping @MainActor () -> Void) -> Bool
    /// Called on foreground return (`didBecomeActive`): ends the background assertion/Live
    /// Activity cleanly while keeping Host connections open.
    func endForForeground()
}

/// Manages optional background connection persistence using either:
/// - iOS 26+ `BGContinuedProcessingTask` (system Live Activity with Stop button), or
/// - Coarse 3 km `CLLocationManager` (cell/Wi-Fi only, zero GPS).
@MainActor
@Observable
final class BackgroundConnectionKeepAliveController: NSObject, BackgroundKeepAliveDriving {
    private static let log = Logger(subsystem: AppIdentity.bundleID, category: "BackgroundKeepAlive")
    static let continuedTaskIdentifierPrefix = "\(AppIdentity.bundleID).keepalive."
    static let sessionTaskIdentifier = "\(continuedTaskIdentifierPrefix)session"

    let settings: BackgroundKeepAliveSettings
    private(set) var activeMode: BackgroundKeepAliveMode?
    #if KEVIN_LOCATION_KEEPALIVE
    private(set) var locationAuthorization: CLAuthorizationStatus
    #endif
    private(set) var lastStatusNote: String?

    var isActive: Bool { activeMode != nil }

    @ObservationIgnored private var statusProvider: @MainActor () -> BackgroundKeepAliveStatus
    @ObservationIgnored private var disconnectCallback: (@MainActor () -> Void)?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var continuedTaskBox: ContinuedTaskHolder?
    @ObservationIgnored private var pendingContinuedTaskID: String?
    @ObservationIgnored private var activeDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var activeTotalSeconds: TimeInterval?
    #if KEVIN_LOCATION_KEEPALIVE
    @ObservationIgnored private let locationManager: CLLocationManager
    @ObservationIgnored private var isLocationUpdating = false
    #endif
    @ObservationIgnored private var isInBackground = false

    init(
        settings: BackgroundKeepAliveSettings = BackgroundKeepAliveSettings(),
        statusProvider: @escaping @MainActor () -> BackgroundKeepAliveStatus = {
            BackgroundKeepAliveStatus(
                connectedHostCount: 0, primaryHostName: nil, workingCount: 0,
                blockedCount: 0, doneCount: 0, urgentSessionTitle: nil)
        }
    ) {
        self.settings = settings
        self.statusProvider = statusProvider
        #if KEVIN_LOCATION_KEEPALIVE
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 1000
        manager.pausesLocationUpdatesAutomatically = false
        self.locationManager = manager
        self.locationAuthorization = manager.authorizationStatus
        super.init()
        manager.delegate = self
        #else
        super.init()
        #endif
    }

    func setStatusProvider(_ provider: @escaping @MainActor () -> BackgroundKeepAliveStatus) {
        statusProvider = provider
    }

    /// Refreshes the Live Activity title & subtitle whenever agent statuses change while backgrounded.
    func liveStatusDidChange() {
        guard activeMode == .liveActivity else { return }
        if !statusProvider().hasActiveConnections {
            // All hosts already disconnected — close the Live Activity cleanly.
            endForForeground()
            return
        }
        updateContinuedTaskPresentation()
    }

    #if KEVIN_LOCATION_KEEPALIVE
    /// Called from Settings when the user taps "Allow Background Location".
    func requestLocationPermission() {
        let status = locationManager.authorizationStatus
        locationAuthorization = status
        switch status {
        case .notDetermined, .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    var hasUsableLocationPermission: Bool {
        locationAuthorization == .authorizedAlways || locationAuthorization == .authorizedWhenInUse
    }
    #endif

    // MARK: - BackgroundKeepAliveDriving

    func prepareForBackground(onDisconnectRequested: @escaping @MainActor () -> Void) {
        guard settings.mode == .liveActivity else { return }
        let status = statusProvider()
        guard status.hasActiveConnections else { return }
        disconnectCallback = onDisconnectRequested
        startContinuedProcessingIfAvailable(status: status)
    }

    func beginInBackground(onDisconnectRequested: @escaping @MainActor () -> Void) -> Bool {
        isInBackground = true
        disconnectCallback = onDisconnectRequested
        let status = statusProvider()
        guard status.hasActiveConnections else {
            endForForeground()
            return false
        }

        switch settings.mode {
        case .off:
            endForForeground()
            return false

        case .liveActivity:
            if activeMode == .liveActivity || pendingContinuedTaskID != nil {
                return true
            }
            return startContinuedProcessingIfAvailable(status: status)

        #if KEVIN_LOCATION_KEEPALIVE
        case .location:
            return startCoarseLocationKeepAlive()
        #endif
        }
    }

    func endForForeground() {
        isInBackground = false
        timeoutTask?.cancel()
        timeoutTask = nil
        activeDeadline = nil
        activeTotalSeconds = nil
        disconnectCallback = nil

        if let pendingID = pendingContinuedTaskID {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pendingID)
            pendingContinuedTaskID = nil
        }
        if let holder = continuedTaskBox {
            continuedTaskBox = nil
            // Always complete with `success: true`: on iOS 26/27 calling
            // `setTaskCompleted(success: false)` turns the Dynamic Island pill
            // into a persistent orange `!` "Task failed" alert, which is
            // misleading when the user simply returned to the app.
            let copy = statusProvider().presentation(remainingSeconds: nil)
            holder.update(title: copy.title, subtitle: copy.subtitle)
            holder.markComplete()
            holder.complete(success: true)
        }
        #if KEVIN_LOCATION_KEEPALIVE
        if isLocationUpdating {
            isLocationUpdating = false
            locationManager.stopUpdatingLocation()
        }
        #endif
        if activeMode != nil {
            activeMode = nil
        }
    }

    // MARK: - iOS 26 BGContinuedProcessingTask (Live Activity)

    @discardableResult
    private func startContinuedProcessingIfAvailable(status: BackgroundKeepAliveStatus) -> Bool {
        guard #available(iOS 26.0, *) else {
            lastStatusNote = String(localized: "Requires iOS 26 or later.")
            return false
        }
        if continuedTaskBox != nil || pendingContinuedTaskID != nil {
            return true
        }

        let totalSeconds = settings.duration.effectiveSeconds(for: .liveActivity) ?? 1800
        let copy = status.presentation(remainingSeconds: totalSeconds)
        let identifier = Self.sessionTaskIdentifier

        let registered = ContinuedProcessingScheduler.registerOnce(identifier: identifier) { [weak self] boxed in
            Task { @MainActor [weak self] in
                self?.handleContinuedTaskLaunched(identifier: identifier, boxedTask: boxed, totalSeconds: totalSeconds)
            }
        }
        guard registered else {
            Self.log.error("BGTaskScheduler refused registration for \(identifier, privacy: .public)")
            lastStatusNote = String(localized: "Could not register background Live Activity task.")
            return false
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: copy.title,
            subtitle: copy.subtitle)
        request.strategy = .queue

        pendingContinuedTaskID = identifier
        activeMode = .liveActivity
        activeTotalSeconds = totalSeconds
        activeDeadline = ContinuousClock.now + .seconds(totalSeconds)
        lastStatusNote = nil

        let submitted = ContinuedProcessingScheduler.submit(request) { [weak self] message in
            Task { @MainActor [weak self] in
                self?.handleContinuedSubmissionFailure(identifier: identifier, message: message)
            }
        }
        if !submitted {
            pendingContinuedTaskID = nil
            activeMode = nil
            activeDeadline = nil
            activeTotalSeconds = nil
            return false
        }
        return true
    }

    private func handleContinuedSubmissionFailure(identifier: String, message: String?) {
        guard pendingContinuedTaskID == identifier, let message else { return }
        Self.log.warning("BGContinuedProcessingTask submission failed: \(message, privacy: .public)")
        pendingContinuedTaskID = nil
        if continuedTaskBox == nil {
            activeMode = nil
            activeDeadline = nil
            activeTotalSeconds = nil
            lastStatusNote = message
            if isInBackground {
                triggerDisconnect()
            }
        }
    }

    @available(iOS 26.0, *)
    private func handleContinuedTaskLaunched(
        identifier: String,
        boxedTask: SendableBGTask,
        totalSeconds: TimeInterval
    ) {
        guard let continued = boxedTask.task as? BGContinuedProcessingTask else {
            boxedTask.task.setTaskCompleted(success: false)
            return
        }
        // If foreground returned before launch fired, finish cleanly without
        // surfacing a misleading "Task failed" Live Activity alert.
        guard pendingContinuedTaskID == identifier, activeMode == .liveActivity else {
            continued.progress.totalUnitCount = 1
            continued.progress.completedUnitCount = 1
            continued.setTaskCompleted(success: true)
            return
        }
        pendingContinuedTaskID = nil

        let totalUnits = max(1, Int64(totalSeconds.rounded()))
        continued.progress.totalUnitCount = totalUnits
        continued.progress.completedUnitCount = 1

        let holder = ContinuedTaskHolder(task: continued)
        continuedTaskBox = holder

        ContinuedProcessingScheduler.installExpirationHandler(on: continued) { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleContinuedTaskExpired(holder: holder)
            }
        }

        updateContinuedTaskPresentation()
        startContinuedProgressLoop(holder: holder, totalSeconds: totalSeconds)
    }

    @available(iOS 26.0, *)
    private func startContinuedProgressLoop(holder: ContinuedTaskHolder, totalSeconds: TimeInterval) {
        timeoutTask?.cancel()
        let started = ContinuousClock.now
        let totalUnits = max(1, Int64(totalSeconds.rounded()))
        timeoutTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.continuedTaskBox === holder else { return }
                let elapsed = started.duration(to: ContinuousClock.now)
                let elapsedSeconds = TimeInterval(elapsed.components.seconds)
                    + TimeInterval(elapsed.components.attoseconds) / 1e18
                if elapsedSeconds >= totalSeconds {
                    holder.setProgress(completed: totalUnits, total: totalUnits)
                    self.finishAndDisconnect(holder: holder, success: true)
                    return
                }
                let completed = min(totalUnits - 1, max(1, Int64(elapsedSeconds.rounded())))
                holder.setProgress(completed: completed, total: totalUnits)
                self.updateContinuedTaskPresentation()
            }
        }
    }

    private func updateContinuedTaskPresentation() {
        guard let holder = continuedTaskBox else { return }
        let remaining: TimeInterval? = activeDeadline.map { deadline in
            let diff = ContinuousClock.now.duration(to: deadline)
            let secs = TimeInterval(diff.components.seconds) + TimeInterval(diff.components.attoseconds) / 1e18
            return max(0, secs)
        }
        let copy = statusProvider().presentation(remainingSeconds: remaining)
        holder.update(title: copy.title, subtitle: copy.subtitle)
    }

    private func handleContinuedTaskExpired(holder: ContinuedTaskHolder) {
        guard continuedTaskBox === holder else { return }
        Self.log.notice("Background Live Activity stopped or expired — disconnecting Hosts")
        let copy = statusProvider().presentation(remainingSeconds: nil)
        holder.update(title: copy.title, subtitle: copy.subtitle)
        holder.markComplete()
        // Complete with `success: true` so iOS does not replace the session
        // attention summary with a noisy orange `!` "Task failed" banner.
        finishAndDisconnect(holder: holder, success: true)
    }

    private func finishAndDisconnect(holder: ContinuedTaskHolder, success: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        continuedTaskBox = nil
        activeMode = nil
        activeDeadline = nil
        activeTotalSeconds = nil
        triggerDisconnect()
        holder.complete(success: success)
    }

    #if KEVIN_LOCATION_KEEPALIVE
    // MARK: - Coarse 3 km Location mode

    private func startCoarseLocationKeepAlive() -> Bool {
        locationAuthorization = locationManager.authorizationStatus
        guard hasUsableLocationPermission else {
            lastStatusNote = String(localized: "Allow Always Location access in Settings to keep connections open.")
            return false
        }
        if !isLocationUpdating {
            locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            locationManager.distanceFilter = 1000
            locationManager.pausesLocationUpdatesAutomatically = false
            locationManager.allowsBackgroundLocationUpdates = true
            // With Always Location access, keep background persistence silent
            // (no Live Activity banner and no blue status-bar indicator).
            locationManager.showsBackgroundLocationIndicator = false
            locationManager.startUpdatingLocation()
            isLocationUpdating = true
        }
        activeMode = .location
        lastStatusNote = nil

        timeoutTask?.cancel()
        timeoutTask = nil
        if let seconds = settings.duration.effectiveSeconds(for: .location) {
            activeTotalSeconds = seconds
            activeDeadline = ContinuousClock.now + .seconds(seconds)
            timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.activeMode == .location else { return }
                Self.log.notice("Location background keepalive timeout elapsed — disconnecting Hosts")
                self.stopLocationAndDisconnect()
            }
        }
        return true
    }

    private func stopLocationAndDisconnect() {
        timeoutTask?.cancel()
        timeoutTask = nil
        activeMode = nil
        activeDeadline = nil
        activeTotalSeconds = nil
        if isLocationUpdating {
            isLocationUpdating = false
            locationManager.stopUpdatingLocation()
        }
        triggerDisconnect()
    }
    #endif

    private func triggerDisconnect() {
        let callback = disconnectCallback
        disconnectCallback = nil
        callback?()
    }
}

#if KEVIN_LOCATION_KEEPALIVE
extension BackgroundConnectionKeepAliveController: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.locationAuthorization = status
            if self.activeMode == .location, !self.hasUsableLocationPermission {
                self.stopLocationAndDisconnect()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Coordinates are intentionally discarded — coarse cell/Wi-Fi updates are used solely
        // to keep Host SSH connections awake when the user opts into Location keepalive.
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        // Ignore transient location errors while waiting for cell/Wi-Fi fix.
    }
}
#endif

struct SendableBGTask: @unchecked Sendable {
    let task: BGTask
}

/// Nonisolated bridge for `BGTaskScheduler` / `BGTask` Objective-C callbacks.
/// Defining these closures outside `@MainActor` prevents Swift 6 from inserting
/// a MainActor executor assertion (`_swift_task_reportUnexpectedExecutor`) that
/// traps when iOS invokes `launchHandler`, `submitTaskRequest` completion, or
/// `expirationHandler` on a background queue.
enum ContinuedProcessingScheduler {
    private static let handlers = OSAllocatedUnfairLock<[String: @Sendable (SendableBGTask) -> Void]>(
        initialState: [:])

    /// Registers `identifier` with `BGTaskScheduler` once per process and
    /// routes future launches to the latest `onLaunch` handler so reusing one
    /// stable identifier never triggers duplicate Live Activity rows or a
    /// duplicate-registration abort.
    nonisolated static func registerOnce(
        identifier: String,
        onLaunch: @escaping @Sendable (SendableBGTask) -> Void
    ) -> Bool {
        let needsRegistration = handlers.withLock { state in
            let isNew = state[identifier] == nil
            state[identifier] = onLaunch
            return isNew
        }
        guard needsRegistration else { return true }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            let handler = handlers.withLock { $0[identifier] }
            let boxed = SendableBGTask(task: task)
            if let handler {
                handler(boxed)
            } else {
                task.setTaskCompleted(success: true)
            }
        }
        if !registered {
            handlers.withLock { _ = $0.removeValue(forKey: identifier) }
        }
        return registered
    }

    nonisolated static func register(
        identifier: String,
        onLaunch: @escaping @Sendable (SendableBGTask) -> Void
    ) -> Bool {
        registerOnce(identifier: identifier, onLaunch: onLaunch)
    }

    @available(iOS 26.0, *)
    nonisolated static func submit(
        _ request: BGContinuedProcessingTaskRequest,
        onError: @escaping @Sendable (String) -> Void
    ) -> Bool {
        if #available(iOS 27.0, *) {
            BGTaskScheduler.shared.submitTaskRequest(request) { error in
                if let message = error?.localizedDescription {
                    onError(message)
                }
            }
            return true
        }
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            onError(error.localizedDescription)
            return false
        }
    }

    @available(iOS 26.0, *)
    nonisolated static func installExpirationHandler(
        on task: BGContinuedProcessingTask,
        onExpire: @escaping @Sendable () -> Void
    ) {
        task.expirationHandler = {
            onExpire()
        }
    }
}

/// MainActor-owned wrapper around `BGContinuedProcessingTask` so `setTaskCompleted`
/// is guaranteed to fire at most once.
@MainActor
private final class ContinuedTaskHolder {
    private let updateTitleBlock: (String, String) -> Void
    private let progressBlock: (Int64, Int64) -> Void
    private let markCompleteBlock: () -> Void
    private let completeBlock: (Bool) -> Void
    private var didComplete = false

    @available(iOS 26.0, *)
    init(task: BGContinuedProcessingTask) {
        self.updateTitleBlock = { title, subtitle in
            task.updateTitle(title, subtitle: subtitle)
        }
        self.progressBlock = { completed, total in
            task.progress.totalUnitCount = total
            task.progress.completedUnitCount = completed
        }
        self.markCompleteBlock = {
            let total = max(1, task.progress.totalUnitCount)
            task.progress.totalUnitCount = total
            task.progress.completedUnitCount = total
        }
        self.completeBlock = { success in
            task.setTaskCompleted(success: success)
        }
    }

    func update(title: String, subtitle: String) {
        guard !didComplete else { return }
        updateTitleBlock(title, subtitle)
    }

    func setProgress(completed: Int64, total: Int64) {
        guard !didComplete else { return }
        progressBlock(completed, total)
    }

    func markComplete() {
        guard !didComplete else { return }
        markCompleteBlock()
    }

    func complete(success: Bool) {
        guard !didComplete else { return }
        didComplete = true
        completeBlock(success)
    }
}
