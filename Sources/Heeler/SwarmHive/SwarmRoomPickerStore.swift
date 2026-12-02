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
    /// Why the archived rooms could not be listed, apart from the live ones.
    private(set) var archivedError: String?
    var showsArchived = false

    @ObservationIgnored private let client: @Sendable () async throws -> SwarmRoomsClient?
    @ObservationIgnored private var latest = 0

    init(client: @escaping @Sendable () async throws -> SwarmRoomsClient?) {
        self.client = client
    }

    /// Lists the live rooms, and the archived ones while they are shown. The two are read apart: a
    /// CLI that cannot list archives costs the archive section its rooms and nothing else. Only the
    /// newest request's answer is kept, so a slow older one cannot overwrite a newer one.
    func refresh() async {
        latest += 1
        let ticket = latest
        let wantsArchived = showsArchived
        let client: SwarmRoomsClient
        do {
            guard let found = try await self.client() else {
                guard ticket == latest, !Task.isCancelled else { return }
                error = String(localized: "Swarm is unavailable on this Host.")
                return
            }
            client = found
            let live = try await client.rooms()
            guard ticket == latest, !Task.isCancelled else { return }
            guard let live else {
                error = String(localized: "Swarm is unavailable on this Host.")
                return
            }
            rooms = SwarmRoom.byRecentActivity(live)
            error = nil
        } catch {
            guard ticket == latest, !Task.isCancelled else { return }
            self.error = Self.message(error, fallback: String(localized: "Could not load Swarm rooms."))
            return
        }
        guard wantsArchived else { return }
        do {
            let old = try await client.archivedRooms()
            guard ticket == latest, !Task.isCancelled else { return }
            archived = SwarmArchivedRoom.byRecentArchive(old)
            archivedError = nil
        } catch {
            guard ticket == latest, !Task.isCancelled else { return }
            archivedError = Self.message(error, fallback: String(localized: "Could not load archived rooms."))
        }
    }

    private static func message(_ error: any Error, fallback: String) -> String {
        (error as? SwarmRoomsError)?.errorDescription ?? fallback
    }
}
