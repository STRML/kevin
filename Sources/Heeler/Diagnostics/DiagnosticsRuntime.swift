import Foundation
import MetricKit
import UIKit
import os

/// Where the app is, for a watchdog marker: set on the main thread, read from the watchdog's.
enum HangContext {
    private static let current = OSAllocatedUnfairLock(initialState: "")

    static func set(_ screen: String) { current.withLock { $0 = screen } }
    static func get() -> String { current.withLock { $0 } }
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

/// Starts the collector everywhere, and the hang watchdog on TestFlight builds.
@MainActor
enum DiagnosticsRuntime {
    private static var collector: DiagnosticsCollector?
    private static var watchdog: HangWatchdog?

    static var isTestFlight: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    static func start() {
        let store = DiagnosticsStore.shared
        let collector = DiagnosticsCollector(store: store)
        collector.start()
        Self.collector = collector
        guard isTestFlight else { return }
        let folder = store.folder
        let watchdog = HangWatchdog(
            context: { HangContext.get() },
            record: { report in
                folder.write(report)
                Task { @MainActor in store.reload() }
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
    }
}
