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
