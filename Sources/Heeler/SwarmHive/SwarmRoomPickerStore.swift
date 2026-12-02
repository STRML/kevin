import Foundation
import Observation

/// The rooms a Host's swarm has, for the Swarms tab's first screen: live rooms newest activity
/// first, and the archived ones when asked. A listing that fails keeps what it last had.
@MainActor
@Observable
final class SwarmRoomPickerStore {
    private(set) var rooms: [SwarmRoom]?
    private(set) var archived: [SwarmArchivedRoom]?
    private(set) var error: String?
    var showsArchived = false

    @ObservationIgnored private let client: @Sendable () async throws -> SwarmRoomsClient?
    @ObservationIgnored private var latest = 0

    init(client: @escaping @Sendable () async throws -> SwarmRoomsClient?) {
        self.client = client
    }

    /// Lists the live rooms, and the archived ones while they are shown. Only the newest
    /// request's answer is kept, so a slow older one cannot overwrite a newer one.
    func refresh() async {
        latest += 1
        let ticket = latest
        let wantsArchived = showsArchived
        do {
            guard let client = try await client() else {
                guard ticket == latest, !Task.isCancelled else { return }
                error = String(localized: "Swarm is unavailable on this Host.")
                return
            }
            let live = try await client.rooms()
            let old = wantsArchived ? try await client.archivedRooms() : nil
            guard ticket == latest, !Task.isCancelled else { return }
            guard let live else {
                error = String(localized: "Swarm is unavailable on this Host.")
                return
            }
            rooms = SwarmRoom.byRecentActivity(live)
            if let old { archived = SwarmArchivedRoom.byRecentArchive(old) }
            error = nil
        } catch {
            guard ticket == latest, !Task.isCancelled else { return }
            self.error = (error as? SwarmRoomsError)?.errorDescription
                ?? String(localized: "Could not load Swarm rooms.")
        }
    }
}
