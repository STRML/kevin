import Foundation
import Observation

/// The diagnostic files in one folder of the app's container, and which Hosts they
/// were copied to. Plain file work, so the hang watchdog can write a marker from a
/// background thread while the main thread is stuck.
struct DiagnosticsFolder: Sendable {
    let directory: URL

    private var copiedRecord: URL { directory.appending(path: "copied-to-hosts.json") }

    static var standard: DiagnosticsFolder {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return DiagnosticsFolder(directory: base.appending(path: "Diagnostics", directoryHint: .isDirectory))
    }

    func url(for report: DiagnosticReport) -> URL { directory.appending(path: report.hostFileName) }

    /// Where a stall's report waits while the stall goes on: the list and the Mac copy do not read it,
    /// so neither takes a version that is about to change.
    private func partialURL(for report: DiagnosticReport) -> URL {
        url(for: report).appendingPathExtension(Self.partialExtension)
    }

    static let partialExtension = "partial"

    /// Writes a report. One not yet settled stays out of sight, and a settled one takes its place.
    @discardableResult
    func write(_ report: DiagnosticReport, isSettled: Bool = true) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try report.file.write(to: isSettled ? url(for: report) : partialURL(for: report), options: .atomic)
            if isSettled { try? FileManager.default.removeItem(at: partialURL(for: report)) }
            return true
        } catch {
            return false
        }
    }

    /// Reports a killed process left unsettled become the reports they last were, unless a settled
    /// one is already there. Only for a process that has no stall of its own going.
    func settlePartials() {
        let files = FileManager.default
        let urls = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for partial in urls where partial.pathExtension == Self.partialExtension {
            let settled = partial.deletingPathExtension()
            if files.fileExists(atPath: settled.path) {
                try? files.removeItem(at: partial)
            } else {
                try? files.moveItem(at: partial, to: settled)
            }
        }
    }

    /// Every readable report, newest first. A file that is not one is left alone.
    func load() -> [DiagnosticReport] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap(DiagnosticReport.init(file:)) }
            .sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    func remove(_ report: DiagnosticReport) {
        try? FileManager.default.removeItem(at: url(for: report))
    }

    func loadCopied() -> [String: Set<String>] {
        let record = (try? Data(contentsOf: copiedRecord)).flatMap {
            try? JSONDecoder().decode([String: Set<String>].self, from: $0)
        }
        return record ?? [:]
    }

    func saveCopied(_ copied: [String: Set<String>]) {
        guard let data = try? JSONEncoder().encode(copied) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: copiedRecord, options: .atomic)
    }
}

/// The crash and hang diagnostics Kevin has collected, newest first, each one stored
/// once however many times MetricKit delivers it.
@MainActor
@Observable
final class DiagnosticsStore {
    static let shared = DiagnosticsStore(folder: .standard)

    /// The most reports kept; the oldest go first.
    static let limit = 100

    private(set) var reports: [DiagnosticReport] = []
    @ObservationIgnored let folder: DiagnosticsFolder
    @ObservationIgnored private var copied: [String: Set<String>]
    /// Runs when a report this store did not hold arrives, from MetricKit or the watchdog.
    @ObservationIgnored var didGainReports: (@MainActor () -> Void)?

    init(folder: DiagnosticsFolder) {
        self.folder = folder
        folder.settlePartials()
        copied = folder.loadCopied()
        reports = folder.load()
        prune()
    }

    /// Picks up what is on disk, such as a marker the watchdog wrote while the main thread was stuck.
    func reload() {
        applyLoaded(folder.load())
    }

    /// Applies reports loaded on a background queue without doing synchronous disk I/O on `@MainActor`.
    func applyLoaded(_ loaded: [DiagnosticReport]) {
        let known = Set(reports.map(\.id))
        reports = loaded
        prune()
        if reports.contains(where: { !known.contains($0.id) }) { didGainReports?() }
    }

    /// Stores each report of one MetricKit payload that is not already held, and returns those.
    @discardableResult
    func ingest(payload: Data, end: Date) -> [DiagnosticReport] {
        add(DiagnosticReport.reports(fromPayload: payload, end: end))
    }

    @discardableResult
    func add(_ new: [DiagnosticReport]) -> [DiagnosticReport] {
        let known = Set(reports.map(\.id))
        let fresh = new.filter { !known.contains($0.id) && folder.write($0) }
        guard !fresh.isEmpty else { return [] }
        reports = (reports + fresh).sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        prune()
        let kept = Set(reports.map(\.id))
        let gained = fresh.filter { kept.contains($0.id) }
        if !gained.isEmpty { didGainReports?() }
        return gained
    }

    func url(for report: DiagnosticReport) -> URL { folder.url(for: report) }

    /// The reports a Host has not been sent, oldest first.
    func pending(for hostKey: String) -> [DiagnosticReport] {
        let done = copied[hostKey] ?? []
        return reports.filter { !done.contains($0.id) }.reversed()
    }

    func markCopied(_ report: DiagnosticReport, to hostKey: String) {
        copied[hostKey, default: []].insert(report.id)
        folder.saveCopied(copied)
    }

    private func prune() {
        guard reports.count > Self.limit else { return }
        reports.suffix(from: Self.limit).forEach(folder.remove)
        reports = Array(reports.prefix(Self.limit))
    }
}
