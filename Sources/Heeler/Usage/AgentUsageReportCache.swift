import Foundation

/// Each Host's last settled Usage report, so Usage shows figures at launch
/// instead of waiting on the Host. A report names directories, so its file is
/// protected while the device is locked and never leaves the device in a backup.
struct AgentUsageReportCache: Sendable {
    struct Reading: Codable, Equatable, Sendable {
        let report: AgentUsageReport
        let readAt: Date
        /// The limits the report's query asked for.
        let limits: AgentUsageLimitsChoice
    }

    private struct File: Codable {
        static let currentVersion = 1
        let version: Int
        let reading: Reading
    }

    /// Older figures say nothing about today, and a Host removed while its
    /// reading was not loaded leaves nothing behind for longer.
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60

    static let standard = Self(
        directory: URL.cachesDirectory.appending(path: "usage-reports", directoryHint: .isDirectory))

    let directory: URL

    /// nil without one, or when it is too old or another build's.
    func reading(for hostID: Host.ID, now: Date = .now) throws -> Reading? {
        let data: Data
        do {
            data = try Data(contentsOf: url(for: hostID))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        struct Envelope: Decodable { let version: Int }
        let decoder = JSONDecoder()
        guard try decoder.decode(Envelope.self, from: data).version == File.currentVersion else { return nil }
        let reading = try decoder.decode(File.self, from: data).reading
        let age = now.timeIntervalSince(reading.readAt)
        return age >= 0 && age < Self.maximumAge ? reading : nil
    }

    func save(_ reading: Reading, for hostID: Host.ID, now: Date = .now) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(File(version: File.currentVersion, reading: reading))
            .write(to: url(for: hostID), options: [.atomic, .completeFileProtectionUnlessOpen])
        try removeExpired(now: now)
    }

    func remove(_ hostID: Host.ID) throws {
        try Self.remove(url(for: hostID))
    }

    func removeAll() throws {
        try Self.remove(directory)
    }

    private func removeExpired(now: Date) throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files {
            let written = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let written, now.timeIntervalSince(written) >= Self.maximumAge { try Self.remove(file) }
        }
    }

    private static func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private func url(for hostID: Host.ID) -> URL {
        directory.appendingPathComponent("\(hostID.uuidString).json")
    }
}
