import Foundation

/// The last snapshot, in the app group the Watch app shares with its
/// complications.
struct WatchSnapshotStore: Sendable {
    /// Injectable for tests; the production value is the Watch's app group
    /// container.
    var containerURL: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: AppIdentity.watchAppGroup)

    private var fileURL: URL? {
        containerURL?.appendingPathComponent("watch-snapshot.json")
    }

    /// nil when none was written, or it no longer decodes.
    func read() -> WatchSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? WatchSnapshotCodec.decodeSnapshot(data)
    }

    /// Best-effort: a failure leaves the previous snapshot in place.
    func write(_ snapshot: WatchSnapshot) {
        guard var url = fileURL, let data = try? WatchSnapshotCodec.encode(snapshot) else { return }
        do {
            // Complications render on a locked Watch, after the first unlock.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        } catch {
            // The complications keep the last snapshot until the next one.
        }
    }
}
