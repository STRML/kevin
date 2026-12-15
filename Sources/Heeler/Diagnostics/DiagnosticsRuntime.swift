import Foundation
import MetricKit
import UIKit
import os

/// Where the app is, for a watchdog marker: set on the main thread, read from the watchdog's.
/// The open tab, and a sheet or room shown over it, each fill a layer.
enum HangContext {
    enum Layer: Int, CaseIterable {
        case tab, sheet
    }

    private static let layers = OSAllocatedUnfairLock(initialState: [Layer: String]())

    static func set(_ layer: Layer, _ place: String?) {
        layers.withLock { $0[layer] = place }
    }

    static func get() -> String {
        layers.withLock { held in Layer.allCases.compactMap { held[$0] }.joined(separator: " › ") }
    }
}

/// Takes MetricKit's crash, hang, CPU and disk-write diagnostics into the store.
final class DiagnosticsCollector: NSObject, MXMetricManagerSubscriber {
    private let store: DiagnosticsStore

    init(store: DiagnosticsStore) {
        self.store = store
    }

    /// Subscribes, and takes what MetricKit kept from the last day or two.
    @MainActor
    func start() {
        MXMetricManager.shared.add(self)
        deliver(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        deliver(payloads)
    }

    private func deliver(_ payloads: [MXDiagnosticPayload]) {
        let received = payloads.map { ($0.jsonRepresentation(), $0.timeStampEnd) }
        let store = store
        Task { @MainActor in
            for (json, end) in received { store.ingest(payload: json, end: end) }
        }
    }
}

/// Starts the collector everywhere, and the hang and memory watchdogs on TestFlight builds.
@MainActor
enum DiagnosticsRuntime {
    private static var collector: DiagnosticsCollector?
    private static var watchdog: HangWatchdog?
    private static var memoryWatchdog: MemoryWatchdog?

    static var isTestFlight: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    static func start() {
        AppLogSpool.shared.startLifecycleHooks(isTestFlight: isTestFlight)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            AppLogSpool.shared.markCleanBackgroundOrExit(reason: "didEnterBackground")
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            AppLogSpool.shared.markCleanBackgroundOrExit(reason: "willTerminate")
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            AppLogSpool.shared.markActiveAgain()
        }
        let store = DiagnosticsStore.shared
        let collector = DiagnosticsCollector(store: store)
        collector.start()
        Self.collector = collector
        guard isTestFlight else { return }
        startWatchdogs(store: store)
    }

    /// Each report is on disk before the call returns, because the app may be killed next. A stall
    /// that is still going is kept out of the list and the Mac copy until it ends, or until the next
    /// launch finds it, so neither takes a version that is about to change.
    private static func startWatchdogs(store: DiagnosticsStore) {
        let folder = store.folder
        let reload: @Sendable () -> Void = {
            let loaded = folder.load()
            Task { @MainActor in store.applyLoaded(loaded) }
        }
        let sampler = StallStackSampler()
        let watchdog = HangWatchdog(
            context: { HangContext.get() },
            details: { DiagnosticsContext.snapshot() },
            sampler: { sampler?.sample() },
            record: { report, isSettled in
                folder.write(report, isSettled: isSettled)
                if isSettled { reload() }
            })
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            watchdog.setActive(true)
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            watchdog.setActive(false)
        }
        watchdog.start()
        Self.watchdog = watchdog

        let memory = MemoryWatchdog(
            details: { DiagnosticsContext.snapshot(memory: $0) },
            record: { report in
                folder.write(report)
                reload()
            })
        memory.start()
        Self.memoryWatchdog = memory
    }
}
