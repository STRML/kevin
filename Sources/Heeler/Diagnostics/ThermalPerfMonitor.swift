import Darwin
import Foundation
import os

/// Lightweight foreground thermal + CPU sampler that records transitions and
/// elevated-load samples into ``AppLog`` (and therefore `~/.kevin/logs/` when
/// remote log streaming is enabled) without adding background wakeups.
@MainActor
final class ThermalPerfMonitor {
    private static let sampleInterval: Duration = .seconds(15)
    private static let baselineLogInterval: TimeInterval = 60
    private static let highCPUPercentThreshold = 35.0

    private var timerTask: Task<Void, Never>?
    private var thermalObserver: (any NSObjectProtocol)?
    private var lastSampleTime: TimeInterval = 0
    private var lastCPUTime: TimeInterval = 0
    private var lastBaselineLogTime: TimeInterval = 0
    private var isActive = true

    func start() {
        guard timerTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastSampleTime = now
        lastCPUTime = Self.totalCPUTimeSeconds()
        lastBaselineLogTime = now

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logSample(reason: "thermalChanged", force: true)
            }
        }

        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.sampleInterval)
                guard !Task.isCancelled, let self else { break }
                guard self.isActive else { continue }
                self.logSample(reason: "periodic", force: false)
            }
        }
    }

    func setActive(_ active: Bool) {
        isActive = active
        if active {
            lastSampleTime = ProcessInfo.processInfo.systemUptime
            lastCPUTime = Self.totalCPUTimeSeconds()
        }
    }

    private func logSample(reason: String, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let cpuNow = Self.totalCPUTimeSeconds()
        let dt = max(0.001, now - lastSampleTime)
        let dCPU = max(0, cpuNow - lastCPUTime)
        let cpuPercent = (dCPU / dt) * 100.0
        lastSampleTime = now
        lastCPUTime = cpuNow

        let thermal = ProcessInfo.processInfo.thermalState
        let shouldLog = force
            || thermal != .nominal
            || cpuPercent >= Self.highCPUPercentThreshold
            || (now - lastBaselineLogTime) >= Self.baselineLogInterval
        guard shouldLog else { return }
        lastBaselineLogTime = now

        var fields: [String: String] = [
            "reason": reason,
            "thermal": Self.thermalLabel(thermal),
            "cpuPct": String(format: "%.1f", cpuPercent),
            "context": HangContext.get(),
        ]
        if let rssMB = Self.footprintMB() {
            fields["rssMB"] = String(format: "%.1f", rssMB)
        }
        let level: AppLog.Level = (thermal == .serious || thermal == .critical || cpuPercent >= 80)
            ? .warning : .info
        AppLog.event(level, .app, "Perf sample", fields: fields)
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
