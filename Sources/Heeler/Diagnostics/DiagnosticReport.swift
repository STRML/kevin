import CryptoKit
import Foundation

/// One crash, hang, CPU or disk-write diagnostic from MetricKit, or one marker the
/// hang watchdog left, read from the JSON file it is stored and copied as.
struct DiagnosticReport: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case crash, hang, cpu, diskWrite, watchdog, memory
    }

    /// The start of the hash of the diagnostic's own JSON, so the same diagnostic
    /// delivered again is the same report.
    let id: String
    let kind: Kind
    let date: Date
    let headline: String
    /// The innermost call first, along the path with the most samples.
    let frames: [String]
    /// The JSON the report is stored and copied as: `kind`, `date`, `diagnostic`.
    let file: Data

    static let frameLimit = 12

    var hostFileName: String { "\(Self.stamp(date))-\(kind.rawValue)-\(id.prefix(8)).json" }

    private static let payloadKeys: [(key: String, kind: Kind)] = [
        ("crashDiagnostics", .crash), ("hangDiagnostics", .hang),
        ("cpuExceptionDiagnostics", .cpu), ("diskWriteExceptionDiagnostics", .diskWrite),
    ]

    /// Every diagnostic in one `MXDiagnosticPayload.jsonRepresentation()`, dated by the
    /// payload's end.
    static func reports(fromPayload data: Data, end: Date) -> [DiagnosticReport] {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return payloadKeys.flatMap { key, kind in
            ((payload[key] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
                .compactMap { make(kind, date: end, diagnostic: $0) }
        }
    }

    /// A stall of the main thread the watchdog saw, and where the app was.
    static func watchdog(date: Date, stalledSeconds: Double, context: String) -> DiagnosticReport {
        stall(began: date, stalledSeconds: stalledSeconds, context: context, profile: StallProfile(), details: [:])
    }

    /// A stall of the main thread: the same stall keeps one identity as it grows, so each write
    /// of it replaces the one before. `date` is when it began.
    static func stall(
        began: Date, stalledSeconds: Double, context: String, profile: StallProfile,
        details: [String: any Sendable]
    ) -> DiagnosticReport {
        var diagnostic = details
        diagnostic["stalledSeconds"] = stalledSeconds
        diagnostic["context"] = context
        diagnostic["at"] = began.timeIntervalSince1970
        diagnostic["samples"] = profile.total
        diagnostic["missedSamples"] = profile.missed
        diagnostic["stallID"] = hash(of: ["stall": Int(began.timeIntervalSince1970 * 1000)])
        if let first = profile.first {
            let stack: [String: any Sendable] = ["frames": frameJSON(first)]
            diagnostic["firstStack"] = stack
        }
        if let top = profile.top {
            let stack: [String: any Sendable] = ["count": top.count, "frames": frameJSON(top.stack)]
            diagnostic["topStack"] = stack
        }
        return made(.watchdog, date: began, diagnostic: diagnostic)
    }

    /// The footprint crossed a share of the limit the system gives the app.
    static func memory(date: Date, level: Double, details: [String: any Sendable]) -> DiagnosticReport {
        var diagnostic = details
        diagnostic["level"] = level
        diagnostic["at"] = date.timeIntervalSince1970
        diagnostic["context"] = HangContext.get()
        return made(.memory, date: date, diagnostic: diagnostic)
    }

    private static func frameJSON(_ stack: [UInt]) -> [[String: any Sendable]] {
        StallFrame.describe(stack).map(\.json)
    }

    private static func made(_ kind: Kind, date: Date, diagnostic: [String: any Sendable]) -> DiagnosticReport {
        // The diagnostic is made here from known keys, so it always serializes.
        make(kind, date: date, diagnostic: diagnostic as [String: Any])
            ?? DiagnosticReport(id: "", kind: kind, date: date, headline: "", frames: [], file: Data())
    }

    /// Reads a stored or copied file back; nil for anything that is not one.
    init?(file: Data) {
        guard let envelope = (try? JSONSerialization.jsonObject(with: file)) as? [String: Any],
            let kind = (envelope["kind"] as? String).flatMap(Kind.init(rawValue:)),
            let seconds = envelope["date"] as? Double,
            let diagnostic = envelope["diagnostic"] as? [String: Any],
            let id = (diagnostic["stallID"] as? String) ?? Self.hash(of: diagnostic)
        else { return nil }
        self.init(
            id: id, kind: kind, date: Date(timeIntervalSince1970: seconds),
            headline: Self.headline(kind, diagnostic), frames: Self.frames(diagnostic), file: file)
    }

    private init(id: String, kind: Kind, date: Date, headline: String, frames: [String], file: Data) {
        self.id = id
        self.kind = kind
        self.date = date
        self.headline = headline
        self.frames = frames
        self.file = file
    }

    private static func make(_ kind: Kind, date: Date, diagnostic: [String: Any]) -> DiagnosticReport? {
        let envelope: [String: Any] = [
            "kind": kind.rawValue, "date": date.timeIntervalSince1970, "diagnostic": diagnostic,
        ]
        guard let file = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .prettyPrinted]) else {
            return nil
        }
        return DiagnosticReport(file: file)
    }

    private static func hash(of diagnostic: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: .sortedKeys) else {
            return nil
        }
        return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func stamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    // MARK: Reading a diagnostic

    private static func headline(_ kind: Kind, _ diagnostic: [String: Any]) -> String {
        let meta = diagnostic["diagnosticMetaData"] as? [String: Any] ?? [:]
        switch kind {
        case .crash:
            let parts = [
                (meta["exceptionType"] as? Int).flatMap { exceptionNames[$0] },
                (meta["signal"] as? Int).flatMap { signalNames[$0] },
                meta["terminationReason"] as? String,
            ].compactMap { $0 }
            return parts.isEmpty ? "Crash" : parts.joined(separator: " · ")
        case .hang: return labelled("Hang", meta["hangDuration"])
        case .cpu: return labelled("CPU exception", meta["totalCPUTime"])
        case .diskWrite: return labelled("Disk writes", meta["writesCaused"])
        case .watchdog:
            let seconds = diagnostic["stalledSeconds"] as? Double ?? 0
            let context = diagnostic["context"] as? String ?? ""
            let stall = "Main thread stalled \(String(format: "%.1f", seconds)) s"
            return context.isEmpty ? stall : "\(stall) · \(context)"
        case .memory:
            let share = (diagnostic["level"] as? Double).map { "\(Int(($0 * 100).rounded()))% of the limit" } ?? "high"
            let held = (diagnostic["footprintMB"] as? Double).map { " · \(Int($0.rounded())) MB" } ?? ""
            return "Memory \(share)\(held)"
        }
    }

    private static func labelled(_ label: String, _ value: Any?) -> String {
        (value as? String).map { "\(label) \($0)" } ?? label
    }

    /// The call stack of the thread MetricKit attributes the diagnostic to, followed from
    /// its busiest root down its busiest branch, innermost call first.
    private static func frames(_ diagnostic: [String: Any]) -> [String] {
        if let stack = diagnostic["topStack"] as? [String: Any] { return stackLines(stack) }
        let tree = diagnostic["callStackTree"] as? [String: Any]
        let stacks = (tree?["callStacks"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first
        var path: [String] = []
        var level = (stack?["callStackRootFrames"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        while let busiest = level.max(by: { samples($0) < samples($1) }) {
            path.append("\(busiest["binaryName"] as? String ?? "?") +\(busiest["offsetIntoBinaryTextSegment"] as? Int ?? 0)")
            level = (busiest["subFrames"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        }
        return Array(path.reversed().prefix(frameLimit))
    }

    private static func stackLines(_ stack: [String: Any]) -> [String] {
        let frames = (stack["frames"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        return frames.prefix(frameLimit).map { frame in
            let image = frame["image"] as? String ?? "?"
            if let symbol = frame["symbol"] as? String { return "\(image) \(symbol)" }
            guard let offset = frame["offset"] as? Int else { return "\(image) \(frame["pc"] as? String ?? "?")" }
            return "\(image) +\(offset)"
        }
    }

    private static func samples(_ frame: [String: Any]) -> Int { frame["sampleCount"] as? Int ?? 0 }

    private static let exceptionNames = [
        1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION",
        5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT", 7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL",
        9: "EXC_RPC_ALERT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
    ]

    private static let signalNames = [
        1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE",
        9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE", 14: "SIGALRM", 15: "SIGTERM",
    ]
}
