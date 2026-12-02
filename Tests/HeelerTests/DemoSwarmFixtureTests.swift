#if DEBUG && targetEnvironment(simulator)
    import Foundation
    import HeelerSSH
    import Testing

    @testable import Heeler

    @Suite("Demo swarm fixture")
    struct DemoSwarmFixtureTests {
        private var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    guard let reply = DemoSwarmFixture.execute(command: command) else {
                        throw SwarmRoomsError.commandFailed
                    }
                    return reply
                },
                openWatch: { _ in throw SwarmRoomsError.commandFailed })
        }

        @Test func thePickerGetsLiveRoomsWithAStalledOneAndArchivedOnes() async throws {
            let rooms = SwarmRoom.byRecentActivity(try #require(await client.rooms()))
            #expect(rooms.first?.id == DemoSwarmFixture.room)
            #expect(rooms.first?.working == 6 && rooms.first?.blocked == 1)
            #expect(rooms.contains { $0.stalled })
            let archived = try await client.archivedRooms()
            #expect(archived.count == 2 && archived.allSatisfy { $0.archivedAt != nil })
        }

        @Test func theRoomsRosterFillsTheHiveWithAQueenThreeTracksAndEveryState() async throws {
            let members = try await client.roster(room: DemoSwarmFixture.room)
            let hive = SwarmHive(members: members)
            #expect(hive.queen?.id == "coordinator")
            #expect(hive.groups.filter(\.isTrack).map(\.title) == ["predict", "scroll", "swarm"])
            let statuses = Set(hive.groups.flatMap(\.bees).map(\.status))
            #expect(statuses == [.working, .waiting, .blocked, .gone])
        }

        @Test func theMemberSheetGetsPostsAndOtherCommandsAreNotAnswered() async throws {
            let posts = try await client.recent(room: DemoSwarmFixture.room)
            #expect(posts.count == 2)
            #expect(DemoSwarmFixture.execute(command: SwarmRoomsCommand.installed()) == nil)
            #expect(DemoSwarmFixture.execute(command: SwarmRoomsCommand.roster(room: "other")) == nil)
        }
    }
#endif
