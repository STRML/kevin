import Foundation
import Observation

/// Streams local NDJSON application logs and crash/hang/stall/memory reports
/// to the user's chosen connected host at `~/.kevin/logs/`.
///
/// - App logs append incrementally to `~/.kevin/logs/kevin-YYYY-MM-DD.jsonl`
///   so `tail -f ~/.kevin/logs/kevin-*.jsonl` works live without re-uploading
///   earlier bytes.
/// - Crash, hang, stall, and memory diagnostics copy once each to
///   `~/.kevin/logs/crashes/<report.hostFileName>` (on any Unix host, macOS or Linux).
@MainActor
@Observable
final class RemoteLogStreamer {
    static let logsFolderComponents = [".kevin", "logs"]
    static let crashesFolderComponents = [".kevin", "logs", "crashes"]

    enum Status: Equatable, Sendable {
        case disabled
        case noHostSelected
        case waitingForHost
        case streaming
        case failed(String)
    }

    private(set) var status: Status = .disabled
    private(set) var lastSyncedAt: Date?
    private(set) var bytesSent: UInt64 = 0
    private(set) var crashReportsSent: Int = 0

    @ObservationIgnored let settings: RemoteLogStreamSettings
    @ObservationIgnored private let spool: AppLogSpool
    @ObservationIgnored private let diagnostics: DiagnosticsStore
    @ObservationIgnored private let osLogHarvester = AppOSLogHarvester()
    @ObservationIgnored private let urgentDelay: Duration
    @ObservationIgnored private let normalDelay: Duration
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var flushTaskID: UUID?
    @ObservationIgnored private var flushEpoch: UInt64 = 0
    @ObservationIgnored private var scheduledFlush: Task<Void, Never>?
    @ObservationIgnored private var scheduledFlushDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var pendingFlushAfterCurrent = false
    @ObservationIgnored private var pendingUrgentAfterCurrent = false
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var connectedGenerations: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var lastOSLogHarvestAt: Date?
    @ObservationIgnored private var resolvedCrashFolderByKey: [String: String] = [:]
    private static let osLogHarvestInterval: TimeInterval = 60

    /// Resolves `HostServices` for a currently connected target host and runs
    /// `operation`, returning `nil` if the host is not connected right now.
    @ObservationIgnored var withConnectedHostServices:
        (@MainActor (Host.ID, @escaping @Sendable (any HostServices) async throws -> Bool) async throws -> Bool?)?

    init(
        settings: RemoteLogStreamSettings = .shared,
        spool: AppLogSpool = .shared,
        diagnostics: DiagnosticsStore = .shared,
        urgentDelay: Duration = .milliseconds(400),
        normalDelay: Duration = .seconds(3)
    ) {
        self.settings = settings
        self.spool = spool
        self.diagnostics = diagnostics
        self.urgentDelay = urgentDelay
        self.normalDelay = normalDelay
        refreshIdleStatus()
        spool.setOnNewEntry { [weak self] level in
            Task { @MainActor [weak self] in
                self?.scheduleFlush(urgent: level >= .error)
            }
        }
    }

    func settingsDidChange() {
        flushEpoch &+= 1
        consecutiveFailures = 0
        connectedGenerations.removeAll()
        retryTask?.cancel()
        retryTask = nil
        scheduledFlush?.cancel()
        scheduledFlush = nil
        scheduledFlushDeadline = nil
        pendingFlushAfterCurrent = false
        pendingUrgentAfterCurrent = false
        refreshIdleStatus()
        guard settings.isEnabled, settings.targetHostID != nil else { return }
        scheduleFlush(urgent: true)
    }

    func hostConnected(_ hostID: Host.ID, generation: UInt64? = nil, matchesSelectedMachine: Bool = false) {
        guard settings.isEnabled, let targetHostID = settings.targetHostID else { return }
        guard hostID == targetHostID || matchesSelectedMachine else { return }
        if let generation, connectedGenerations[hostID] == generation {
            // Already notified for this exact transport generation; avoid
            // cancelling retries, resetting backoff, or starving pending flushes.
            if status == .waitingForHost {
                scheduleFlush(urgent: true)
            }
            return
        }
        if let generation {
            connectedGenerations[hostID] = generation
        }
        flushEpoch &+= 1
        consecutiveFailures = 0
        retryTask?.cancel()
        retryTask = nil
        scheduleFlush(urgent: true)
    }

    func diagnosticsDidGainReports() {
        guard settings.isEnabled, settings.targetHostID != nil else { return }
        scheduleFlush(urgent: true)
    }

    /// Nudges a normal flush when the app returns to foreground so any logs
    /// recorded around suspension drain promptly even if connections stayed up.
    func scheduleFlushIfEnabled() {
        guard settings.isEnabled, settings.targetHostID != nil else { return }
        scheduleFlush(urgent: false)
    }

    /// Triggers an immediate flush (e.g. from Settings › Diagnostics "Flush Now").
    func flushNow() async {
        flushEpoch &+= 1
        scheduledFlush?.cancel()
        scheduledFlush = nil
        scheduledFlushDeadline = nil
        retryTask?.cancel()
        retryTask = nil
        while let existing = flushTask {
            await existing.value
        }
        scheduledFlush?.cancel()
        scheduledFlush = nil
        scheduledFlushDeadline = nil
        retryTask?.cancel()
        retryTask = nil
        await performFlush()
    }

    /// Streams pending logs and crash reports directly to `services` (used both
    /// in production and directly by unit tests).
    @discardableResult
    func flush(hostID: Host.ID, services: any HostServices) async -> Bool {
        let hostKey = "remote-logs:\(hostID.uuidString)"
        if settings.includeOSLog {
            let now = Date()
            if lastOSLogHarvestAt.map({ now.timeIntervalSince($0) >= Self.osLogHarvestInterval }) ?? true {
                lastOSLogHarvestAt = now
                await osLogHarvester.harvest(into: spool)
            }
        }
        await spool.flushToDisk()

        var anyError: (any Error)?

        // 1. Stream incremental NDJSON app log chunks.
        while let chunk = await spool.nextPendingChunk(for: hostKey) {
            do {
                try await services.appendHostLog(relativePath: chunk.fileName, contents: chunk.data)
                await spool.advanceCursor(for: hostKey, fileName: chunk.fileName, byteOffset: chunk.nextOffset)
                bytesSent &+= UInt64(chunk.data.count)
                lastSyncedAt = Date()
            } catch {
                anyError = error
                break
            }
        }

        // 2. Copy pending crash/hang/stall/memory reports to ~/.kevin/logs/crashes/.
        if anyError == nil {
            let pendingReports = diagnostics.pending(for: hostKey)
            if !pendingReports.isEmpty {
                do {
                    let crashFolder = try await ensureCrashFolder(hostKey: hostKey, services: services)
                    for report in pendingReports {
                        do {
                            try await services.replaceHostTextFile(
                                path: "\(crashFolder)/\(report.hostFileName)",
                                expected: nil,
                                contents: report.file)
                        } catch HostTextFileError.changedSinceRead {
                            // Already present on the host.
                        }
                        diagnostics.markCopied(report, to: hostKey)
                        crashReportsSent += 1
                        lastSyncedAt = Date()
                    }
                } catch {
                    anyError = error
                }
            }
        }

        if let anyError {
            consecutiveFailures += 1
            resolvedCrashFolderByKey.removeValue(forKey: hostKey)
            status = .failed(Self.errorSummary(anyError))
            return false
        }
        consecutiveFailures = 0
        status = .streaming
        return true
    }

    // MARK: - Private

    private func refreshIdleStatus() {
        guard settings.isEnabled else {
            status = .disabled
            return
        }
        guard settings.targetHostID != nil else {
            status = .noHostSelected
            return
        }
        if case .disabled = status {
            status = .waitingForHost
        } else if case .noHostSelected = status {
            status = .waitingForHost
        }
    }

    private func scheduleFlush(urgent: Bool) {
        guard settings.isEnabled, settings.targetHostID != nil else { return }
        if flushTask != nil {
            pendingFlushAfterCurrent = true
            if urgent { pendingUrgentAfterCurrent = true }
            return
        }
        let delay = urgent ? urgentDelay : normalDelay
        let targetDeadline = ContinuousClock.now + delay
        if scheduledFlush != nil,
            let currentDeadline = scheduledFlushDeadline,
            currentDeadline <= targetDeadline
        {
            // Never push an already-scheduled earlier flush further into the future.
            return
        }
        scheduledFlush?.cancel()
        scheduledFlushDeadline = targetDeadline
        scheduledFlush = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.scheduledFlush = nil
            self.scheduledFlushDeadline = nil
            await self.performFlush()
        }
    }

    private func performFlush() async {
        guard settings.isEnabled else {
            status = .disabled
            return
        }
        guard let hostID = settings.targetHostID else {
            status = .noHostSelected
            return
        }
        guard flushTask == nil else {
            pendingFlushAfterCurrent = true
            return
        }
        guard let provider = withConnectedHostServices else {
            status = .waitingForHost
            return
        }
        pendingFlushAfterCurrent = false
        pendingUrgentAfterCurrent = false
        let startEpoch = flushEpoch
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.flushTaskID == taskID {
                    self.flushTask = nil
                    self.flushTaskID = nil
                }
            }
            do {
                let result = try await provider(hostID) { services in
                    await self.flush(hostID: hostID, services: services)
                }
                guard self.flushEpoch == startEpoch else {
                    self.refreshIdleStatus()
                    return
                }
                guard let succeeded = result else {
                    self.status = .waitingForHost
                    return
                }
                if !succeeded {
                    self.scheduleRetry()
                }
            } catch {
                guard self.flushEpoch == startEpoch else {
                    self.refreshIdleStatus()
                    return
                }
                self.consecutiveFailures += 1
                self.status = .failed(Self.errorSummary(error))
                self.scheduleRetry()
            }
        }
        flushTask = task
        flushTaskID = taskID
        await task.value
        let epochSuperseded = flushEpoch != startEpoch
        let shouldRedrain = pendingFlushAfterCurrent || epochSuperseded
        let urgent = pendingUrgentAfterCurrent || epochSuperseded
        pendingFlushAfterCurrent = false
        pendingUrgentAfterCurrent = false
        if shouldRedrain, settings.isEnabled, settings.targetHostID != nil {
            if epochSuperseded {
                consecutiveFailures = 0
                scheduleFlush(urgent: true)
            } else if status == .streaming {
                scheduleFlush(urgent: urgent)
            }
        }
    }

    private func scheduleRetry() {
        guard settings.isEnabled, settings.targetHostID != nil, retryTask == nil else { return }
        let seconds = min(60, 15 * max(1, consecutiveFailures))
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            await self.performFlush()
        }
    }

    private func ensureCrashFolder(hostKey: String, services: any HostServices) async throws -> String {
        if let cached = resolvedCrashFolderByKey[hostKey] {
            return cached
        }
        let home = try await services.hostHomeDirectory()
        var current = home
        for component in Self.crashesFolderComponents {
            current += "/\(component)"
            try await services.createHostFolder(path: current)
        }
        resolvedCrashFolderByKey[hostKey] = current
        return current
    }

    private static func errorSummary(_ error: any Error) -> String {
        if let transport = error as? TransportError {
            return transport.presentation.message
        }
        if let localized = error as? LocalizedError, let text = localized.errorDescription {
            return text
        }
        return String(describing: error)
    }
}
