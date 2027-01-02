import Foundation

/// What the blocked Agents widget shows. It renders on the Lock Screen, so it
/// has nowhere to hold a title, command, path or Transcript text.
struct ActionQueueWidgetSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = Self.currentVersion
    let blockedCount: Int
    /// Product names of the blocked Agents' programs, each once.
    let agentKinds: [String]
    let asOf: Date
}

/// The snapshot's file in the app group the widget extension shares.
struct ActionQueueWidgetSnapshotStore: Sendable {
    enum Failure: Error { case noAppGroup }

    /// The widget kind the app asks WidgetKit to reload after a write.
    static let kind = AppIdentity.qualified("action-queue")

    var containerURL: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: HeelerIntentsCore.appGroupIdentifier)

    /// nil before the app's first write and for another build's version.
    /// Throws between a restart and the first unlock, which the file is
    /// protected until: the Lock Screen widget reads it while locked.
    func read() throws -> ActionQueueWidgetSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL())
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        struct Envelope: Decodable { let version: Int }
        let decoder = JSONDecoder()
        guard try decoder.decode(Envelope.self, from: data).version == ActionQueueWidgetSnapshot.currentVersion
        else { return nil }
        return try decoder.decode(ActionQueueWidgetSnapshot.self, from: data)
    }

    func write(_ snapshot: ActionQueueWidgetSnapshot) throws {
        var url = try fileURL()
        try JSONEncoder().encode(snapshot)
            .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func fileURL() throws -> URL {
        guard let containerURL else { throw Failure.noAppGroup }
        return containerURL.appendingPathComponent("action-queue-widget.json")
    }
}

/// `kevin://queue`, which the widget opens: the blocked Agents. No
/// `kevin://` link starts Drive Mode, since any app or page can open one.
enum ActionQueueWidgetLink {
    private static let host = "queue"

    static var url: URL? { URL(string: "\(AppIdentity.urlScheme)://\(host)") }

    static func matches(_ url: URL) -> Bool {
        url.scheme == AppIdentity.urlScheme && url.host() == host && ["", "/"].contains(url.path())
    }
}
