import Foundation
import HeelerSSH
import Testing

@testable import Heeler

@MainActor
@Suite("Swarm room picker")
struct SwarmRoomPickerStoreTests {
    private final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var rooms: String
        private var archived: String
        private var failing = false
        private var failingArchive = false
        private var commands: [String] = []

        init(rooms: String = "[]", archived: String = "[]") {
            self.rooms = rooms
            self.archived = archived
        }

        var asked: [String] { lock.withLock { commands } }
        func fail(_ value: Bool) { lock.withLock { failing = value } }
        func failArchive(_ value: Bool) { lock.withLock { failingArchive = value } }
        func setRooms(_ json: String) { lock.withLock { rooms = json } }

        var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    let reply = self.lock.withLock { () -> (String, Bool) in
                        self.commands.append(command)
                        let isArchive = command.hasSuffix("--archived")
                        return (isArchive ? self.archived : self.rooms, isArchive ? self.failingArchive : self.failing)
                    }
                    return SSHExecResult(
                        stdout: Data(reply.0.utf8), stderr: Data(), exitStatus: reply.1 ? 3 : 0, reachedEOF: true)
                },
                openWatch: { _ in throw SwarmRoomsError.notStarted })
        }
    }

    private static let rooms = """
        [{"room":"quiet","title":"","messages":3,"last_activity_ms":100,"present":0,"working":0,"blocked":0,"stalled":false},
         {"room":"busy","title":"Busy room","messages":90,"last_activity_ms":900,"present":9,"working":6,"blocked":1,"stalled":false},
         {"room":"stuck","title":"","messages":12,"last_activity_ms":500,"present":2,"working":0,"blocked":0,"stalled":true}]
        """

    private func store(_ host: Host) -> SwarmRoomPickerStore {
        SwarmRoomPickerStore(client: { host.client })
    }

    @Test func roomsAreListedNewestActivityFirstWithTheirCounts() async throws {
        let picker = store(Host(rooms: Self.rooms))
        #expect(picker.rooms == nil)
        await picker.refresh()
        #expect(picker.rooms?.map(\.id) == ["busy", "stuck", "quiet"])
        let busy = try #require(picker.rooms?.first)
        #expect(busy.working == 6 && busy.blocked == 1 && busy.present == 9)
        #expect(picker.rooms?[1].stalled == true)
        #expect(picker.error == nil)
    }

    @Test func noRoomsIsAnEmptyListAndNotAnError() async {
        let picker = store(Host())
        await picker.refresh()
        #expect(picker.rooms?.isEmpty == true)
        #expect(picker.error == nil)
    }

    @Test func archivedRoomsAreOnlyAskedForWhileTheyAreShown() async {
        let host = Host(
            rooms: Self.rooms,
            archived: #"[{"archive_id":"a:1","room":"a","archived_ms":1,"title":"","messages":1},{"archive_id":"b:2","room":"b","archived_ms":2,"title":"","messages":1}]"#)
        let picker = store(host)
        await picker.refresh()
        #expect(picker.archived == nil)
        #expect(!host.asked.contains { $0.hasSuffix("--archived") })
        picker.showsArchived = true
        await picker.refresh()
        #expect(picker.archived?.map(\.id) == ["b:2", "a:1"])
    }

    @Test func aFailedListingKeepsTheRoomsItHadAndSaysSo() async {
        let host = Host(rooms: Self.rooms)
        let picker = store(host)
        await picker.refresh()
        host.fail(true)
        await picker.refresh()
        #expect(picker.rooms?.count == 3)
        #expect(picker.error != nil)
        host.fail(false)
        await picker.refresh()
        #expect(picker.error == nil)
    }

    @Test func aHostWithoutSwarmIsReportedUnavailableAndShowsNoRooms() async {
        let picker = SwarmRoomPickerStore(client: { nil })
        await picker.refresh()
        #expect(picker.rooms == nil)
        #expect(picker.error != nil)
    }

    @Test func aRefreshSeesARoomThatAppearedAndOneThatWentQuiet() async {
        let host = Host(rooms: Self.rooms)
        let picker = store(host)
        await picker.refresh()
        host.setRooms(#"[{"room":"quiet","last_activity_ms":1000,"present":0},{"room":"new","last_activity_ms":2000,"present":1}]"#)
        await picker.refresh()
        #expect(picker.rooms?.map(\.id) == ["new", "quiet"])
    }

    @Test func aCLIThatCannotListArchivesKeepsTheLiveRoomsAndNamesTheArchiveError() async {
        let host = Host(rooms: Self.rooms)
        host.failArchive(true)
        let picker = store(host)
        picker.showsArchived = true
        await picker.refresh()
        #expect(picker.rooms?.map(\.id) == ["busy", "stuck", "quiet"])
        #expect(picker.error == nil)
        #expect(picker.archived == nil)
        #expect(picker.archivedError != nil)
        host.failArchive(false)
        await picker.refresh()
        #expect(picker.archivedError == nil)
        #expect(picker.archived != nil)
    }

    @Test func aFailedLiveListingDoesNotAskForArchivesAndAFailedArchiveDoesNotChangeTheLiveError() async {
        let host = Host(rooms: Self.rooms)
        host.fail(true)
        let picker = store(host)
        picker.showsArchived = true
        await picker.refresh()
        #expect(picker.error != nil)
        #expect(!host.asked.contains { $0.hasSuffix("--archived") })
    }
}
