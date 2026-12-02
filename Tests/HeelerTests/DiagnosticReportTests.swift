import Foundation
import Testing

@testable import Heeler

/// What MetricKit's `MXDiagnosticPayload.jsonRepresentation()` carries, read into reports.
@Suite("Diagnostic reports")
struct DiagnosticReportTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)

    /// A frame of a call stack tree: outermost callers at the root, the innermost call deepest.
    private static func frame(_ binary: String, _ offset: Int, samples: Int = 1, _ children: [[String: Any]] = [])
        -> [String: Any]
    {
        [
            "binaryName": binary, "offsetIntoBinaryTextSegment": offset, "sampleCount": samples,
            "binaryUUID": "UUID-\(binary)", "address": offset + 4096, "subFrames": children,
        ]
    }

    private static func tree(_ roots: [[String: Any]], attributed: Bool = true) -> [String: Any] {
        ["callStackPerThread": true, "callStacks": [["threadAttributed": attributed, "callStackRootFrames": roots]]]
    }

    private static func payload(_ parts: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: parts.merging(["version": "1.0.0", "timeStampBegin": "2026-12-01 09:00:00"]) { a, _ in a })
    }

    private static var crash: [String: Any] {
        [
            "version": "1.0.0",
            "diagnosticMetaData": [
                "exceptionType": 1, "signal": 11, "exceptionCode": 0, "appVersion": "3.0", "appBuildVersion": "47",
            ],
            "callStackTree": tree([
                frame("dyld", 100, samples: 1, [
                    frame("Heeler", 2000, samples: 1, [
                        frame("Heeler", 3000, samples: 1, [frame("libswiftCore.dylib", 40)])
                    ])
                ])
            ]),
        ]
    }

    private static var hang: [String: Any] {
        [
            "version": "1.0.0",
            "diagnosticMetaData": ["hangDuration": "2.1 sec", "appBuildVersion": "47"],
            "callStackTree": tree([
                frame("dyld", 100, samples: 2, [
                    frame("Heeler", 5000, samples: 2, [frame("libsystem_kernel.dylib", 9, samples: 2)]),
                ]),
                frame("other", 1, samples: 1),
            ]),
        ]
    }

    @Test func aPayloadYieldsOneReportPerDiagnosticOfEachKind() throws {
        let data = try Self.payload([
            "crashDiagnostics": [Self.crash],
            "hangDiagnostics": [Self.hang, Self.hang.merging(["version": "2"]) { _, b in b }],
            "cpuExceptionDiagnostics": [["diagnosticMetaData": ["totalCPUTime": "90 sec"]]],
            "diskWriteExceptionDiagnostics": [["diagnosticMetaData": ["writesCaused": "1 GB"]]],
        ])
        let reports = DiagnosticReport.reports(fromPayload: data, end: end)
        #expect(reports.map(\.kind) == [.crash, .hang, .hang, .cpu, .diskWrite])
        #expect(Set(reports.map(\.id)).count == 5)
        #expect(reports.allSatisfy { $0.date == end })
    }

    @Test func aCrashNamesItsExceptionAndSignalAndShowsTheInnermostFramesFirst() throws {
        let data = try Self.payload(["crashDiagnostics": [Self.crash]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        #expect(report.headline == "EXC_BAD_ACCESS · SIGSEGV")
        #expect(report.frames == ["libswiftCore.dylib +40", "Heeler +3000", "Heeler +2000", "dyld +100"])
    }

    @Test func aHangNamesItsDurationAndFollowsTheHeaviestPathDown() throws {
        let data = try Self.payload(["hangDiagnostics": [Self.hang]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        #expect(report.headline == "Hang 2.1 sec")
        #expect(report.frames == ["libsystem_kernel.dylib +9", "Heeler +5000", "dyld +100"])
    }

    @Test func aWatchdogKillWithoutASignalShowsItsTerminationReason() throws {
        let diagnostic: [String: Any] = [
            "diagnosticMetaData": ["terminationReason": "Namespace SPRINGBOARD, Code 0x8badf00d"],
            "callStackTree": Self.tree([Self.frame("Heeler", 7)]),
        ]
        let data = try Self.payload(["crashDiagnostics": [diagnostic]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        #expect(report.headline == "Namespace SPRINGBOARD, Code 0x8badf00d")
    }

    @Test func aDiagnosticWithNoMetaDataOrTreeStillMakesAReport() throws {
        let data = try Self.payload(["crashDiagnostics": [[String: Any]()]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        #expect(report.headline == "Crash")
        #expect(report.frames.isEmpty)
    }

    @Test func theSameDiagnosticHasTheSameIDWhateverTheKeyOrderAndAnotherOneDoesNot() throws {
        let first = try Self.payload(["crashDiagnostics": [Self.crash]])
        let again = try Self.payload(["crashDiagnostics": [Self.crash]])
        let other = try Self.payload(["crashDiagnostics": [Self.crash.merging(["version": "9"]) { _, b in b }]])
        #expect(
            DiagnosticReport.reports(fromPayload: first, end: end).first?.id
                == DiagnosticReport.reports(fromPayload: again, end: end.addingTimeInterval(86_400)).first?.id)
        #expect(
            DiagnosticReport.reports(fromPayload: first, end: end).first?.id
                != DiagnosticReport.reports(fromPayload: other, end: end).first?.id)
    }

    @Test func notJSONOrNotAPayloadMakesNothing() {
        #expect(DiagnosticReport.reports(fromPayload: Data("nope".utf8), end: end).isEmpty)
        #expect(DiagnosticReport.reports(fromPayload: Data("[1,2]".utf8), end: end).isEmpty)
        #expect(DiagnosticReport.reports(fromPayload: Data("{}".utf8), end: end).isEmpty)
    }

    @Test func aReportReadsBackFromTheFileItIsStoredAndCopiedAs() throws {
        let data = try Self.payload(["hangDiagnostics": [Self.hang]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        let back = try #require(DiagnosticReport(file: report.file))
        #expect(back == report)
        #expect(DiagnosticReport(file: Data("{}".utf8)) == nil)
        #expect(DiagnosticReport(file: Data("garbage".utf8)) == nil)
    }

    @Test func theHostFileNameCarriesTheDateTheTypeAndTheStartOfTheID() throws {
        let data = try Self.payload(["hangDiagnostics": [Self.hang]])
        let report = try #require(DiagnosticReport.reports(fromPayload: data, end: end).first)
        // 1_796_100_000 is 2026-12-01 04:40:00 UTC.
        #expect(report.hostFileName == "20261201-044000-hang-\(report.id.prefix(8)).json")
    }

    @Test func aWatchdogMarkerNamesTheStallAndWhereTheAppWas() throws {
        let marker = DiagnosticReport.watchdog(date: end, stalledSeconds: 2.4, context: "Swarms › my-room")
        #expect(marker.kind == .watchdog)
        #expect(marker.headline == "Main thread stalled 2.4 s · Swarms › my-room")
        #expect(marker.frames.isEmpty)
        let later = DiagnosticReport.watchdog(date: end.addingTimeInterval(1), stalledSeconds: 2.4, context: "Swarms › my-room")
        #expect(marker.id != later.id)
        #expect(DiagnosticReport(file: marker.file) == marker)
    }
}
