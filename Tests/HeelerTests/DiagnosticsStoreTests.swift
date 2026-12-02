import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// Fixtures for the diagnostics tests: MetricKit payload JSON and a folder to keep it in.
enum DiagnosticsFixtures {
    static func payload(hangSeconds: String = "2.1 sec", crashSignal: Int = 11) throws -> Data {
        let tree: [String: Any] = [
            "callStacks": [
                [
                    "threadAttributed": true,
                    "callStackRootFrames": [
                        [
                            "binaryName": "dyld", "offsetIntoBinaryTextSegment": 100, "sampleCount": 1,
                            "subFrames": [
                                [
                                    "binaryName": "Heeler", "offsetIntoBinaryTextSegment": 3000, "sampleCount": 1,
                                    "subFrames": [],
                                ]
                            ],
                        ]
                    ],
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: [
            "crashDiagnostics": [
                ["diagnosticMetaData": ["exceptionType": 1, "signal": crashSignal], "callStackTree": tree]
            ],
            "hangDiagnostics": [["diagnosticMetaData": ["hangDuration": hangSeconds], "callStackTree": tree]],
        ])
    }

    static func temporaryFolder() -> DiagnosticsFolder {
        DiagnosticsFolder(
            directory: FileManager.default.temporaryDirectory.appending(path: "diagnostics-\(UUID().uuidString)"))
    }
}

@MainActor
@Suite("Diagnostics store")
struct DiagnosticsStoreTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)

    @Test func aPayloadIsStoredAndComesBackAfterARelaunch() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        let stored = store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        #expect(stored.map(\.kind) == [.crash, .hang])
        #expect(store.reports.count == 2)

        let relaunched = DiagnosticsStore(folder: folder)
        #expect(Set(relaunched.reports.map(\.id)) == Set(stored.map(\.id)))
        #expect(relaunched.reports.first(where: { $0.kind == .hang })?.headline == "Hang 2.1 sec")
    }

    @Test func theSamePayloadDeliveredAgainIsStoredOnce() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        let data = try DiagnosticsFixtures.payload()
        #expect(store.ingest(payload: data, end: end).count == 2)
        #expect(store.ingest(payload: data, end: end).isEmpty)
        #expect(store.ingest(payload: data, end: end.addingTimeInterval(3_600)).isEmpty)
        #expect(store.reports.count == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.directory.path).filter { $0.hasSuffix(".json") }
        #expect(files.count == 2)
    }

    @Test func aDifferentDiagnosticIsAddedBesideTheFirst() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        let added = store.ingest(payload: try DiagnosticsFixtures.payload(hangSeconds: "9 sec"), end: end)
        #expect(added.map(\.kind) == [.hang])
        #expect(store.reports.count == 3)
    }

    @Test func reportsRunNewestFirst() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        store.add([.watchdog(date: end, stalledSeconds: 2, context: "old")])
        store.add([.watchdog(date: end.addingTimeInterval(60), stalledSeconds: 2, context: "new")])
        #expect(store.reports.map(\.date) == [end.addingTimeInterval(60), end])
        #expect(DiagnosticsStore(folder: folder).reports.map(\.date) == [end.addingTimeInterval(60), end])
    }

    @Test func aFileThatIsNotAReportIsLeftAloneAndSkipped() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        let stray = folder.directory.appending(path: "stray.json")
        try Data("not a report".utf8).write(to: stray)
        let relaunched = DiagnosticsStore(folder: folder)
        #expect(relaunched.reports.count == 2)
        #expect(FileManager.default.fileExists(atPath: stray.path))
    }

    @Test func onlyTheNewestReportsAreKept() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        let marks = (0..<(DiagnosticsStore.limit + 5)).map {
            DiagnosticReport.watchdog(date: end.addingTimeInterval(Double($0)), stalledSeconds: 2, context: "m\($0)")
        }
        store.add(marks)
        #expect(store.reports.count == DiagnosticsStore.limit)
        #expect(store.reports.last?.date == end.addingTimeInterval(5))
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.directory.path).filter { $0.hasSuffix(".json") }
        #expect(files.count == DiagnosticsStore.limit)
    }

    @Test func aMarkerTheWatchdogWroteInTheBackgroundShowsAfterAReload() {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        #expect(store.reports.isEmpty)
        folder.write(.watchdog(date: end, stalledSeconds: 2.2, context: "Swarms"))
        store.reload()
        #expect(store.reports.map(\.kind) == [.watchdog])
    }

    @Test func whatWasCopiedToAHostIsRememberedAcrossLaunchesForThatHostOnly() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        let stored = store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        #expect(store.pending(for: "mac").count == 2)
        store.markCopied(stored[0], to: "mac")
        #expect(store.pending(for: "mac").map(\.id) == [stored[1].id])
        #expect(store.pending(for: "other").count == 2)

        let relaunched = DiagnosticsStore(folder: folder)
        #expect(relaunched.pending(for: "mac").map(\.id) == [stored[1].id])
    }
}

/// The list in Settings, drawn by the real view and read through its accessibility elements.
@MainActor
@Suite("Diagnostics settings", .serialized)
struct DiagnosticsSettingsViewTests {
    private func labels(of store: DiagnosticsStore) async throws -> Set<String> {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { DiagnosticsSettingsView(store: store) })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        var found: Set<String> = []
        func visit(_ element: NSObject) {
            if element.isAccessibilityElement, let label = element.accessibilityLabel { found.insert(label) }
            for child in element.accessibilityElements ?? [] {
                if let child = child as? NSObject { visit(child) }
            }
            (element as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    @Test func eachReportShowsItsTypeSignalTopFramesAndAShareButton() async throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        store.ingest(payload: try DiagnosticsFixtures.payload(), end: Date(timeIntervalSince1970: 1_796_100_000))
        let shown = try await labels(of: store)
        #expect(shown.contains("EXC_BAD_ACCESS · SIGSEGV"))
        #expect(shown.contains("Hang 2.1 sec"))
        #expect(shown.contains("Heeler +3000"))
        #expect(shown.contains("Share Crash"))
        #expect(shown.contains("Share Hang"))
    }

    @Test func anEmptyStoreSaysSoInsteadOfShowingAnEmptyList() async throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let shown = try await labels(of: DiagnosticsStore(folder: folder))
        #expect(shown.contains { $0.hasPrefix("No crashes or hangs reported yet") })
        #expect(!shown.contains { $0.hasPrefix("Share ") })
    }
}
