import Foundation
import OSLog

/// Best-in-class structured application & crash logger.
///
/// Writes compact NDJSON entries (`kevin-YYYY-MM-DD.jsonl`) to a durable local
/// spool under `Application Support/Diagnostics/app-logs/`, mirrors to `os.Logger`,
/// installs uncaught-exception / abnormal-exit hooks, and can harvest recent
/// `OSLogStore` messages from existing `Logger(subsystem: AppIdentity.bundleID, ...)`
/// call sites across the app. `RemoteLogStreamer` tails the spool to a chosen
/// connected host at `~/.kevin/logs/`.
enum AppLog {
    enum Level: String, Codable, Sendable, Comparable {
        case debug
        case info
        case warn
        case error
        case fault

        private var rank: Int {
            switch self {
            case .debug: 0
            case .info: 1
            case .warn: 2
            case .error: 3
            case .fault: 4
            }
        }

        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rank < rhs.rank }
    }

    enum Category: String, Codable, Sendable, CaseIterable {
        case app
        case crash
        case cmux
        case composer
        case dialog
        case terminal
        case ssh
        case hostHelper
        case sync
        case oslog
    }

    struct Entry: Codable, Sendable, Equatable {
        let ts: String
        let seq: UInt64
        let session: String
        let ver: String
        let lvl: Level
        let cat: Category
        let msg: String
        let src: String?
        let screen: String?
        let fields: [String: String]?
    }

    /// Cursor for a single host's progress through the local NDJSON spool.
    struct StreamCursor: Codable, Sendable, Equatable {
        var fileName: String
        var byteOffset: UInt64
    }

    /// One chunk of bytes ready to append to `~/.kevin/logs/<fileName>`.
    struct PendingChunk: Sendable, Equatable {
        let fileName: String
        let data: Data
        let nextOffset: UInt64
    }

    /// Logs a structured event into the durable local spool and `os.Logger`.
    static func event(
        _ level: Level,
        _ category: Category,
        _ message: String,
        fields: [String: String] = [:],
        file: String = #fileID,
        line: Int = #line,
        to spool: AppLogSpool = .shared
    ) {
        let shortFile = (file as NSString).lastPathComponent
        let src = "\(shortFile):\(line)"
        spool.record(
            level: level,
            category: category,
            message: message,
            fields: fields,
            src: src,
            synchronous: level == .fault)
    }

    /// Formats a bounded, high-signal excerpt of an `ANSIScreen` for dialog /
    /// composer debugging: row numbers, indentation, and reverse/bold/underline
    /// flags so parser and planner bugs can be reproduced directly from logs.
    static func screenExcerpt(_ screen: ANSIScreen, maxRows: Int = 32) -> String {
        let cols = max(screen.columns, screen.reportedColumns ?? 0)
        let rows = screen.rows
        guard !rows.isEmpty else { return "<empty \(cols)x\(rows.count)>" }
        let nonEmptyIndices = rows.indices.filter { !rows[$0].trimmedText.isEmpty }
        guard let lastNonEmpty = nonEmptyIndices.last else {
            return "<blank \(cols)x\(rows.count)>"
        }
        let firstIndex = max(0, lastNonEmpty - maxRows + 1)
        var lines: [String] = ["grid=\(cols)x\(rows.count) rows=\(firstIndex)...\(lastNonEmpty)"]
        for idx in firstIndex...lastNonEmpty {
            let row = rows[idx]
            let text = row.text.replacingOccurrences(of: "\u{0000}", with: "")
            let trimmedRight = text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            var flags = ""
            if row.runs.contains(where: \.style.isReverse) { flags += "R" }
            if row.runs.contains(where: \.style.isBold) { flags += "B" }
            let marker = flags.isEmpty ? "  " : "[\(flags)]"
            let clipped = trimmedRight.count > 180 ? String(trimmedRight.prefix(180)) + "…" : trimmedRight
            lines.append(String(format: "%02d%@|%@", idx, marker, clipped))
        }
        return lines.joined(separator: "\n")
    }

    /// Formats a compact, bounded representation of an error (type + message).
    static func describeError(_ error: any Error) -> String {
        let typeName = String(reflecting: type(of: error))
        let description: String
        if let transport = error as? TransportError {
            description = transport.presentation.message
        } else if let localized = error as? LocalizedError, let text = localized.errorDescription {
            description = text
        } else {
            description = String(describing: error)
        }
        let combined = description.isEmpty ? typeName : "\(typeName): \(description)"
        return combined.count > 600 ? String(combined.prefix(600)) + "…" : combined
    }
}

/// Durable local NDJSON log spool with byte-offset cursors per target host.
///
/// Safe to call from any thread or actor. Normal writes run asynchronously on a
/// serial utility queue; `.fault` writes flush synchronously so crash details
/// survive immediate process termination.
final class AppLogSpool: @unchecked Sendable {
    static let shared = AppLogSpool(directory: AppLogSpool.defaultDirectory)

    static let maxFieldValueLength = 4_096
    static let maxLocalBytes: UInt64 = 5 * 1_024 * 1_024
    static let maxRetainedDays = 5
    static let maxChunkBytes = 64 * 1_024
    private static let pruneEveryWrites = 64
    private static let pruneEveryBytes: UInt64 = 64 * 1_024

    static var defaultDirectory: URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "Diagnostics/app-logs", directoryHint: .isDirectory)
    }

    let directory: URL
    let sessionID: String
    private let queue = DispatchQueue(label: "com.samuelreed.kevin.applog.spool", qos: .utility)
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var cursors: [String: AppLog.StreamCursor] = [:]
    private var onNewEntry: (@Sendable (AppLog.Level) -> Void)?
    private var writesSinceLastPrune = 0
    private var bytesSinceLastPrune: UInt64 = 0
    private var lastPrunedFileName: String?
    private var hasPrunedSinceStart = false
    private let versionLabel: String

    private var cursorsURL: URL { directory.appending(path: "stream-cursors.json") }
    private var activeSessionURL: URL { directory.appending(path: "active-session.json") }

    private static let mirrorLoggers: [AppLog.Category: Logger] = Dictionary(
        uniqueKeysWithValues: AppLog.Category.allCases.map {
            ($0, Logger(subsystem: AppIdentity.bundleID, category: "AppLog.\($0.rawValue)"))
        })

    init(directory: URL, sessionID: String = String(UUID().uuidString.prefix(8)).lowercased()) {
        self.directory = directory
        self.sessionID = sessionID
        let bundle = Bundle.main
        let marketing = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        self.versionLabel = "\(marketing) (\(build))"
        self.cursors = Self.loadCursors(from: directory.appending(path: "stream-cursors.json"))
    }

    func setOnNewEntry(_ handler: (@Sendable (AppLog.Level) -> Void)?) {
        lock.lock()
        onNewEntry = handler
        lock.unlock()
    }

    /// Records app launch, detects an unclean previous termination, and installs
    /// an uncaught NSException hook that flushes crash info synchronously.
    func startLifecycleHooks(isTestFlight: Bool) {
        checkPreviousSession()
        markSessionActive()
        installExceptionHandler()
        record(
            level: .info,
            category: .app,
            message: "App launched",
            fields: [
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "testFlight": isTestFlight ? "true" : "false",
            ],
            src: "AppLog.swift:launch",
            synchronous: false)
    }

    func markCleanBackgroundOrExit(reason: String) {
        queue.async { [self] in
            try? FileManager.default.removeItem(at: activeSessionURL)
        }
        record(
            level: .info,
            category: .app,
            message: "App lifecycle transition",
            fields: ["reason": reason],
            src: "AppLog.swift:lifecycle",
            synchronous: false)
    }

    func markActiveAgain() {
        markSessionActive()
    }

    func record(
        level: AppLog.Level,
        category: AppLog.Category,
        message: String,
        fields: [String: String] = [:],
        src: String? = nil,
        timestamp: Date = Date(),
        synchronous: Bool = false,
        notify: Bool = true
    ) {
        let seq: UInt64
        let callback: (@Sendable (AppLog.Level) -> Void)?
        lock.lock()
        sequence &+= 1
        seq = sequence
        callback = notify ? onNewEntry : nil
        lock.unlock()

        let screen = Self.currentScreenContext()
        let boundedFields: [String: String]? =
            fields.isEmpty
            ? nil
            : Dictionary(
                uniqueKeysWithValues: fields.map { key, value in
                    let trimmed =
                        value.count > Self.maxFieldValueLength
                        ? String(value.prefix(Self.maxFieldValueLength)) + "…"
                        : value
                    return (key, trimmed)
                })

        let entry = AppLog.Entry(
            ts: Self.iso8601(timestamp),
            seq: seq,
            session: sessionID,
            ver: versionLabel,
            lvl: level,
            cat: category,
            msg: message,
            src: src,
            screen: screen,
            fields: boundedFields)

        if category != .oslog {
            Self.mirrorToOSLog(entry)
        }

        guard let lineData = Self.encodeLine(entry) else { return }
        let fileName = Self.logFileName(for: timestamp)

        let writeWork = { [self] in
            append(lineData, toFileNamed: fileName)
            writesSinceLastPrune += 1
            bytesSinceLastPrune &+= UInt64(lineData.count)
            let rotated = lastPrunedFileName != nil && lastPrunedFileName != fileName
            if !hasPrunedSinceStart
                || rotated
                || writesSinceLastPrune >= Self.pruneEveryWrites
                || bytesSinceLastPrune >= Self.pruneEveryBytes
            {
                hasPrunedSinceStart = true
                lastPrunedFileName = fileName
                writesSinceLastPrune = 0
                bytesSinceLastPrune = 0
                pruneOldFilesIfNeeded()
            }
        }
        if synchronous {
            queue.sync(execute: writeWork)
        } else {
            queue.async(execute: writeWork)
        }
        callback?(level)
    }

    /// Reads the next bounded batch of unstreamed bytes for `hostKey`, oldest log
    /// file first. Returns `nil` when caught up.
    func nextPendingChunk(for hostKey: String, maxBytes: Int = AppLogSpool.maxChunkBytes) async -> AppLog.PendingChunk? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: nextPendingChunkLocked(for: hostKey, maxBytes: maxBytes))
            }
        }
    }

    /// Advances the persisted cursor for `hostKey` after a chunk was successfully
    /// appended on the remote host.
    func advanceCursor(for hostKey: String, fileName: String, byteOffset: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                lock.lock()
                cursors[hostKey] = AppLog.StreamCursor(fileName: fileName, byteOffset: byteOffset)
                let snapshot = cursors
                lock.unlock()
                saveCursors(snapshot)
                continuation.resume()
            }
        }
    }

    /// Ensures all queued asynchronous writes have hit disk.
    func flushToDisk() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    /// Reads the most recent `maxBytes` of NDJSON log entries across local spool
    /// files, aligned on a newline boundary when truncated.
    func recentTailData(maxBytes: Int = 256 * 1024) async -> Data {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: recentTailDataLocked(maxBytes: maxBytes))
            }
        }
    }

    /// Current log file URLs sorted oldest first.
    func logFileURLs() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.lastPathComponent.hasPrefix("kevin-") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func logFileName(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "kevin-%04d-%02d-%02d.jsonl", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: - Private

    private func nextPendingChunkLocked(for hostKey: String, maxBytes: Int) -> AppLog.PendingChunk? {
        let files = logFileURLs()
        guard !files.isEmpty else { return nil }

        lock.lock()
        let cursor = cursors[hostKey]
        lock.unlock()

        for fileURL in files {
            let name = fileURL.lastPathComponent
            let startOffset: UInt64
            if let cursor {
                if name < cursor.fileName { continue }
                startOffset = name == cursor.fileName ? cursor.byteOffset : 0
            } else {
                startOffset = 0
            }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
                fileSize > startOffset
            else { continue }

            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: startOffset)
                let remaining = fileSize - startOffset
                let toRead = Int(min(UInt64(maxBytes), remaining))
                guard let raw = try handle.read(upToCount: toRead), !raw.isEmpty else { continue }
                // Split cleanly on the last newline unless a single line exceeds maxBytes.
                let chunk: Data
                if raw.count == toRead, remaining > UInt64(toRead),
                    let lastNewline = raw.lastIndex(of: 0x0A), lastNewline > raw.startIndex
                {
                    chunk = raw.prefix(through: lastNewline)
                } else {
                    chunk = raw
                }
                guard !chunk.isEmpty else { continue }
                return AppLog.PendingChunk(
                    fileName: name,
                    data: chunk,
                    nextOffset: startOffset + UInt64(chunk.count))
            } catch {
                continue
            }
        }
        return nil
    }

    private func recentTailDataLocked(maxBytes: Int) -> Data {
        guard maxBytes > 0 else { return Data() }
        let files = logFileURLs()
        guard !files.isEmpty else { return Data() }

        var slices: [Data] = []
        var remaining = maxBytes
        for fileURL in files.reversed() {
            guard remaining > 0 else { break }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
                fileSize > 0
            else { continue }
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? handle.close() }
            do {
                let toRead = Int(min(UInt64(remaining), fileSize))
                let startOffset = fileSize - UInt64(toRead)
                try handle.seek(toOffset: startOffset)
                guard var raw = try handle.read(upToCount: toRead), !raw.isEmpty else { continue }
                // If we started mid-file, drop the partial first line so the result stays valid NDJSON.
                if startOffset > 0, let firstNewline = raw.firstIndex(of: 0x0A) {
                    let next = raw.index(after: firstNewline)
                    raw = next < raw.endIndex ? Data(raw[next...]) : Data()
                }
                if !raw.isEmpty {
                    slices.append(raw)
                    remaining -= raw.count
                }
            } catch {
                continue
            }
        }
        guard !slices.isEmpty else { return Data() }
        var combined = Data()
        for slice in slices.reversed() {
            combined.append(slice)
        }
        return combined
    }

    private func append(_ data: Data, toFileNamed fileName: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: fileName)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            return
        }
    }

    private func pruneOldFilesIfNeeded() {
        let fm = FileManager.default
        let files = logFileURLs()
        if files.count > Self.maxRetainedDays {
            for old in files.prefix(files.count - Self.maxRetainedDays) {
                try? fm.removeItem(at: old)
            }
        }
        var current = logFileURLs()
        var total: UInt64 = current.reduce(0) { sum, url in
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            return sum + size
        }
        while total > Self.maxLocalBytes, current.count > 1 {
            let oldest = current.removeFirst()
            let size = ((try? fm.attributesOfItem(atPath: oldest.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            try? fm.removeItem(at: oldest)
            total = total >= size ? total - size : 0
        }
        // Cap a single active day's file so it cannot grow unbounded before midnight rotation.
        if total > Self.maxLocalBytes, let active = current.last,
           let handle = try? FileHandle(forReadingFrom: active) {
            let keepBytes = Self.maxLocalBytes / 2
            let offset = total > keepBytes ? total - keepBytes : 0
            try? handle.seek(toOffset: offset)
            let tail = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
            if let newline = tail.firstIndex(of: 0x0A) {
                let trimmed = tail[tail.index(after: newline)...]
                try? Data(trimmed).write(to: active, options: .atomic)
            }
        }
    }

    private func checkPreviousSession() {
        guard let data = try? Data(contentsOf: activeSessionURL),
            let previous = try? JSONDecoder().decode(ActiveSessionMarker.self, from: data)
        else { return }
        record(
            level: .error,
            category: .crash,
            message: "Previous app session terminated unexpectedly (crash, jetsam, or force-quit)",
            fields: [
                "previousSession": previous.session,
                "previousVersion": previous.version,
                "launchedAt": previous.launchedAt,
            ],
            src: "AppLog.swift:uncleanExit",
            synchronous: false)
    }

    private func markSessionActive() {
        let marker = ActiveSessionMarker(
            session: sessionID,
            version: versionLabel,
            launchedAt: Self.iso8601(Date()))
        queue.async { [self] in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(marker) {
                try? data.write(to: activeSessionURL, options: .atomic)
            }
        }
    }

    private func installExceptionHandler() {
        AppLogExceptionBridge.install()
    }

    private static func loadCursors(from url: URL) -> [String: AppLog.StreamCursor] {
        guard let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode([String: AppLog.StreamCursor].self, from: data)
        else { return [:] }
        return decoded
    }

    private func saveCursors(_ cursors: [String: AppLog.StreamCursor]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(cursors) {
            try? data.write(to: cursorsURL, options: .atomic)
        }
    }

    private static func encodeLine(_ entry: AppLog.Entry) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(entry) else { return nil }
        data.append(0x0A)
        return data
    }

    private static func currentScreenContext() -> String? {
        let place = HangContext.get()
        let surface = DiagnosticsBreadcrumbs.surface
        switch (place.isEmpty, surface.isEmpty) {
        case (true, true): return nil
        case (false, true): return place
        case (true, false): return surface
        case (false, false): return "\(place) [\(surface)]"
        }
    }

    private final class ISO8601Box: @unchecked Sendable {
        let formatter: ISO8601DateFormatter

        init() {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.formatter = formatter
        }
    }

    private static let iso8601Formatter = OSAllocatedUnfairLock(initialState: ISO8601Box())

    private static func iso8601(_ date: Date) -> String {
        iso8601Formatter.withLock { $0.formatter.string(from: date) }
    }

    private static func mirrorToOSLog(_ entry: AppLog.Entry) {
        guard let logger = mirrorLoggers[entry.cat] else { return }
        let line =
            if let fields = entry.fields, !fields.isEmpty {
                "\(entry.msg) \(fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.prefix(120))" }.joined(separator: " "))"
            } else {
                entry.msg
            }
        switch entry.lvl {
        case .debug: logger.debug("\(line, privacy: .public)")
        case .info: logger.info("\(line, privacy: .public)")
        case .warn: logger.warning("\(line, privacy: .public)")
        case .error: logger.error("\(line, privacy: .public)")
        case .fault: logger.fault("\(line, privacy: .public)")
        }
    }

    private struct ActiveSessionMarker: Codable {
        let session: String
        let version: String
        let launchedAt: String
    }
}

/// Bridges `NSSetUncaughtExceptionHandler` (C function pointer, no captures) into `AppLogSpool.shared`.
private enum AppLogExceptionBridge {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private static var previousHandler: (@convention(c) (NSException) -> Void)?

    static func install() {
        lock.lock()
        defer { lock.unlock() }
        guard !installed else { return }
        installed = true
        previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            AppLogSpool.shared.record(
                level: .fault,
                category: .crash,
                message: "Uncaught NSException: \(exception.name.rawValue)",
                fields: [
                    "exceptionName": exception.name.rawValue,
                    "reason": exception.reason ?? "",
                    "stack": exception.callStackSymbols.prefix(40).joined(separator: "\n"),
                ],
                src: "AppLog.swift:uncaughtException",
                synchronous: true)
            AppLogExceptionBridge.previousHandler?(exception)
        }
    }
}

/// Harvests recent `os.Logger` entries emitted under `AppIdentity.bundleID` by
/// existing subsystems so they also flow into `~/.kevin/logs/` when enabled.
actor AppOSLogHarvester {
    private var lastDate: Date = Date().addingTimeInterval(-60)

    func harvest(into spool: AppLogSpool) {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let position = store.position(date: lastDate.addingTimeInterval(0.001))
            let predicate = NSPredicate(format: "subsystem == %@", AppIdentity.bundleID)
            let entries = try store.getEntries(at: position, matching: predicate)
            var newest = lastDate
            var count = 0
            for raw in entries {
                guard let entry = raw as? OSLogEntryLog else { continue }
                if entry.category.hasPrefix("AppLog.") { continue }
                if entry.date <= lastDate { continue }
                if entry.date > newest { newest = entry.date }
                let level: AppLog.Level
                switch entry.level {
                case .debug: continue
                case .info: level = .info
                case .notice: level = .info
                case .error: level = .error
                case .fault: level = .fault
                default: level = .info
                }
                spool.record(
                    level: level,
                    category: .oslog,
                    message: entry.composedMessage,
                    fields: ["osCategory": entry.category],
                    src: "oslog:\(entry.category)",
                    timestamp: entry.date,
                    synchronous: false,
                    notify: false)
                count += 1
                if count >= 200 { break }
            }
            lastDate = newest
        } catch {
            // OSLogStore can be unavailable in some simulator/test sandboxes.
        }
    }
}
