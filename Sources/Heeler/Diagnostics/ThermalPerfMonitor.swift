import Darwin
import Foundation
import MachO
import os

/// Ultra-lightweight, lock-protected counters read and reset every 10s by
/// ``ThermalPerfMonitor`` to pinpoint main-thread churn over wireless logs.
enum PerfHotCounters {
    struct Snapshot: Sendable {
        var rebuilds = 0
        var rebuildsSkipped = 0
        var cardBodies = 0
        var rowBuilders = 0
        var cmuxInv = 0
    }

    private static let lock = OSAllocatedUnfairLock(initialState: Snapshot())

    static func recordRebuild() { lock.withLock { $0.rebuilds &+= 1 } }
    static func recordRebuildSkipped() { lock.withLock { $0.rebuildsSkipped &+= 1 } }
    static func recordCardBody() { lock.withLock { $0.cardBodies &+= 1 } }
    static func recordRowBuilder() { lock.withLock { $0.rowBuilders &+= 1 } }
    static func recordCmuxInventory() { lock.withLock { $0.cmuxInv &+= 1 } }

    static func take() -> Snapshot {
        lock.withLock { state in
            let copy = state
            state = Snapshot()
            return copy
        }
    }
}

/// Lightweight foreground thermal + per-thread CPU + memory profiler that
/// writes structured telemetry into ``AppLog`` (and `~/.kevin/logs/` when
/// remote log streaming is enabled) without background wakeups.
@MainActor
final class ThermalPerfMonitor {
    private static let sampleInterval: Duration = .seconds(10)
    private static let baselineLogInterval: TimeInterval = 60
    private static let highCPUPercentThreshold = 30.0
    private static let warnCPUPercentThreshold = 60.0

    private var timerTask: Task<Void, Never>?
    private var thermalObserver: (any NSObjectProtocol)?
    private var mainThreadPort: mach_port_t = mach_thread_self()
    private var lastSampleTime: TimeInterval = 0
    private var lastCPUTime: TimeInterval = 0
    private var lastMainCPUTime: TimeInterval = 0
    private var lastBaselineLogTime: TimeInterval = 0
    private var lastThreadSampleTime: TimeInterval = 0
    private var lastCounterResetTime: TimeInterval = 0
    private var lastThreadCPUTimes: [mach_port_t: TimeInterval] = [:]
    private var isStarted = false
    private var isActive = true
    private let thermalState: () -> ProcessInfo.ThermalState
    private let sampleStack: (@Sendable () -> [UInt]?)?

    convenience init(stackSampler: StallStackSampler?) {
        var sampleStack: (@Sendable () -> [UInt]?)?
        if let stackSampler {
            sampleStack = { stackSampler.sample() }
        }
        self.init(thermalState: { ProcessInfo.processInfo.thermalState }, sampleStack: sampleStack)
    }

    init(thermalState: @escaping () -> ProcessInfo.ThermalState, sampleStack: (@Sendable () -> [UInt]?)?) {
        self.thermalState = thermalState
        self.sampleStack = sampleStack
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let now = ProcessInfo.processInfo.systemUptime
        lastSampleTime = now
        lastThreadSampleTime = now
        lastCPUTime = Self.totalCPUTimeSeconds()
        lastMainCPUTime = Self.threadCPUTimeSeconds(mainThreadPort)
        lastBaselineLogTime = now
        lastCounterResetTime = now
        _ = PerfHotCounters.take()
        _ = Self.snapshotThreads(previous: &lastThreadCPUTimes, dt: 1.0, mainThreadPort: mainThreadPort)

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.logSample(reason: "thermalChanged", force: true)
            }
        }

        if isActive {
            startTimerLoop()
        }
    }

    private func startTimerLoop() {
        guard timerTask == nil else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.sampleInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled, let self, self.isActive else { break }
                self.logSample(reason: "periodic", force: false)
            }
        }
    }

    func setActive(_ active: Bool) {
        isActive = active
        if active {
            let now = ProcessInfo.processInfo.systemUptime
            lastSampleTime = now
            lastThreadSampleTime = now
            lastCounterResetTime = now
            _ = PerfHotCounters.take()
            lastCPUTime = Self.totalCPUTimeSeconds()
            lastMainCPUTime = Self.threadCPUTimeSeconds(mainThreadPort)
            lastThreadCPUTimes.removeAll(keepingCapacity: true)
            _ = Self.snapshotThreads(previous: &lastThreadCPUTimes, dt: 1.0, mainThreadPort: mainThreadPort)
            if isStarted {
                startTimerLoop()
            }
        } else {
            timerTask?.cancel()
            timerTask = nil
        }
    }

    /// The task is the burst of main-thread stacks, when this sample takes one.
    @discardableResult
    func logSample(reason: String, force: Bool) -> Task<Void, Never>? {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(0.001, now - lastSampleTime)
        let cpuNow = Self.totalCPUTimeSeconds()
        let mainNow = Self.threadCPUTimeSeconds(mainThreadPort)
        let cpuPercent = (max(0, cpuNow - lastCPUTime) / dt) * 100.0
        let mainPercent = (max(0, mainNow - lastMainCPUTime) / dt) * 100.0
        let bgPercent = max(0, cpuPercent - mainPercent)
        lastSampleTime = now
        lastCPUTime = cpuNow
        lastMainCPUTime = mainNow

        let thermal = thermalState()
        let shouldLog = force
            || thermal != .nominal
            || cpuPercent >= Self.highCPUPercentThreshold
            || (now - lastBaselineLogTime) >= Self.baselineLogInterval
        guard shouldLog else { return nil }
        lastBaselineLogTime = now
        let threadDt = max(0.001, now - lastThreadSampleTime)
        lastThreadSampleTime = now
        let threadStats = Self.snapshotThreads(previous: &lastThreadCPUTimes, dt: threadDt, mainThreadPort: mainThreadPort)

        let counters = PerfHotCounters.take()
        let counterWindowSec = max(0.1, now - lastCounterResetTime)
        lastCounterResetTime = now
        let loadAddr = _dyld_get_image_header(0).map { String(format: "0x%lx", UInt(bitPattern: $0)) } ?? "nil"
        var fields: [String: String] = [
            "reason": reason,
            "thermal": Self.thermalLabel(thermal),
            "cpuPct": String(format: "%.1f", cpuPercent),
            "mainCpuPct": String(format: "%.1f", mainPercent),
            "bgCpuPct": String(format: "%.1f", bgPercent),
            "threads": "\(threadStats.count)",
            "context": HangContext.get(),
            "rebuilds": "\(counters.rebuilds)",
            "rebSkip": "\(counters.rebuildsSkipped)",
            "cardBodies": "\(counters.cardBodies)",
            "rowBuilders": "\(counters.rowBuilders)",
            "cmuxInv": "\(counters.cmuxInv)",
            "winSec": String(format: "%.0f", counterWindowSec),
            "loadAddr": loadAddr,
        ]
        if let top = threadStats.top {
            fields["topThread"] = top.name
            fields["topThreadCpuPct"] = String(format: "%.1f", top.cpuPercent)
        }
        if let rssMB = Self.footprintMB() {
            fields["rssMB"] = String(format: "%.1f", rssMB)
        }
        let availMB = Double(os_proc_available_memory()) / (1024 * 1024)
        if availMB > 0 {
            fields["availMB"] = String(format: "%.0f", availMB)
        }
        let level: AppLog.Level = (
            thermal == .serious
            || thermal == .critical
            || cpuPercent >= Self.warnCPUPercentThreshold
        ) ? .warn : .info

        // Each stack suspends the main thread, so a busy but healthy one, as
        // while an answer streams, is left alone. On TestFlight `HangWatchdog`
        // samples the stalls themselves.
        if thermal == .serious || thermal == .critical, let sampleStack {
            return Task.detached(priority: .utility) {
                var burst: [String] = []
                var seen: Set<String> = []
                for idx in 0..<5 {
                    if let frames = sampleStack()?.prefix(8), !frames.isEmpty {
                        let sig = frames.map { String(format: "0x%lx", $0) }.joined(separator: ",")
                        if seen.insert(sig).inserted {
                            burst.append(sig)
                        }
                    }
                    if idx < 4 {
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                }
                if !burst.isEmpty {
                    var enriched = fields
                    enriched["mainFrames"] = burst.joined(separator: ";")
                    AppLog.event(level, .app, "Perf sample", fields: enriched)
                } else {
                    AppLog.event(level, .app, "Perf sample", fields: fields)
                }
            }
        }
        AppLog.event(level, .app, "Perf sample", fields: fields)
        return nil
    }

    private struct ThreadSnapshot: Sendable {
        let count: Int
        let top: (name: String, cpuPercent: Double)?
    }

    private static func snapshotThreads(
        previous: inout [mach_port_t: TimeInterval], dt: TimeInterval, mainThreadPort: mach_port_t
    ) -> ThreadSnapshot {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let list = threadList
        else {
            return ThreadSnapshot(count: 0, top: nil)
        }
        defer {
            for index in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, list[index])
            }
            let size = vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), size)
        }

        var next: [mach_port_t: TimeInterval] = [:]
        next.reserveCapacity(Int(threadCount))
        var best: (name: String, cpuPercent: Double)?

        for index in 0..<Int(threadCount) {
            let port = list[index]
            let cpu = threadCPUTimeSeconds(port)
            next[port] = cpu
            guard let prev = previous[port] else { continue }
            let pct = (max(0, cpu - prev) / dt) * 100.0
            if pct >= 1.0, (best == nil || pct > (best?.cpuPercent ?? 0)) {
                best = (threadName(for: port, mainThreadPort: mainThreadPort), pct)
            }
        }
        previous = next
        return ThreadSnapshot(count: Int(threadCount), top: best)
    }

    private static func threadName(for port: mach_port_t, mainThreadPort: mach_port_t) -> String {
        if port == mainThreadPort { return "main" }
        guard let pthread = pthread_from_mach_thread_np(port) else { return "mach:\(port)" }
        var buffer = [CChar](repeating: 0, count: 64)
        if pthread_getname_np(pthread, &buffer, buffer.count) == 0, buffer[0] != 0 {
            let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return name
        }
        return "tid:\(port)"
    }

    private static func threadCPUTimeSeconds(_ port: mach_port_t) -> TimeInterval {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
        let sys = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        return user + sys
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func totalCPUTimeSeconds() -> TimeInterval {
        var threadInfo = task_thread_times_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<integer_t>.size)
        let threadResult = withUnsafeMutablePointer(to: &threadInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &count)
            }
        }
        var total: TimeInterval = 0
        if threadResult == KERN_SUCCESS {
            total += Double(threadInfo.user_time.seconds) + Double(threadInfo.user_time.microseconds) / 1_000_000
            total += Double(threadInfo.system_time.seconds) + Double(threadInfo.system_time.microseconds) / 1_000_000
        }
        var basicInfo = task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(MemoryLayout<task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        if basicResult == KERN_SUCCESS {
            total += Double(basicInfo.user_time.seconds) + Double(basicInfo.user_time.microseconds) / 1_000_000
            total += Double(basicInfo.system_time.seconds) + Double(basicInfo.system_time.microseconds) / 1_000_000
        }
        return total
    }

    private static func footprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024 * 1024)
    }
}
