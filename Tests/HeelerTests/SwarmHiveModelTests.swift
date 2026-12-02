import CoreGraphics
import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Swarm native hive")
struct SwarmHiveModelTests {
    private func member(
        _ id: String, present: Bool = true, state: String? = nil, role: String? = nil, track: String? = nil,
        verified: Bool = false
    ) -> SwarmRoomMember {
        SwarmRoomMember(id: id, present: present, state: state, role: role, track: track, verified: verified)
    }

    @Test func theCoordinatorIsTheQueenAndTheRestGroupByTrackThenByRoleForThoseWithNone() {
        let hive = SwarmHive(members: [
            member("coordinator", state: "working", role: "coordinator"),
            member("wiring", state: "working", role: "worker", track: "predict"),
            member("push", role: "worker", track: "scroll"),
            member("sol", role: "verifier"),
            member("phone"),
            member("scroll2", role: "worker", track: "scroll"),
        ])

        #expect(hive.queen?.id == "coordinator")
        #expect(hive.groups.map(\.title) == ["predict", "scroll", "guests", "verifier"])
        #expect(hive.groups.map(\.isTrack) == [true, true, false, false])
        #expect(hive.groups[1].bees.map(\.id) == ["push", "scroll2"])
    }

    @Test func aRetiredMemberStaysOnlyOnceVerified() {
        let hive = SwarmHive(members: [
            member("done", state: "retired", role: "worker", verified: true),
            member("dropped", state: "retired", role: "worker"),
            member("live", state: "working", role: "worker"),
        ])
        #expect(hive.groups.flatMap(\.bees).map(\.id) == ["done", "live"])
    }

    @Test func statusReadsPresenceBeforeStateAndRetiredBeforeBoth() {
        func status(_ member: SwarmRoomMember) -> SwarmHiveStatus { SwarmHiveStatus(member) }
        #expect(status(member("a", state: "working")) == .working)
        #expect(status(member("a", state: "blocked")) == .blocked)
        #expect(status(member("a", state: "waiting")) == .waiting)
        #expect(status(member("a")) == .waiting)
        #expect(status(member("a", present: false, state: "working")) == .gone)
        #expect(status(member("a", present: false, state: "retired")) == .retired)
    }

    @Test func aRoomWithNoMembersIsAnEmptyHive() {
        #expect(SwarmHive(members: []).isEmpty)
        #expect(!SwarmHive(members: [member("a")]).isEmpty)
    }

    @Test func everyHexagonIsAtLeastAFingertipWideAndTallAtAnyWidthAndRequestedSize() {
        for width: CGFloat in [120, 320, 390, 768, 1024] {
            for radius: CGFloat in [1, 10, 25, 36, 60] {
                let grid = SwarmHexGrid(width: width, radius: radius)
                #expect(grid.hexWidth >= SwarmHexGrid.fingertip)
                #expect(grid.hexHeight >= SwarmHexGrid.fingertip)
                #expect(grid.columns >= 1)
            }
        }
    }

    @Test func theHexagonsFitTheWidthDoNotOverlapAndKeepTheirCount() {
        for width: CGFloat in [200, 358, 700] {
            let grid = SwarmHexGrid(width: width)
            for count in [1, 2, 5, 6, 7, 13, 30] {
                let size = grid.size(for: count)
                let centers = (0..<count).map(grid.center(of:))
                #expect(centers.count == count)
                do {
                    #expect(size.width <= width)
                }
                for center in centers {
                    #expect(center.x - grid.hexWidth / 2 >= -0.001 && center.x + grid.hexWidth / 2 <= size.width + 0.001)
                    #expect(center.y - grid.radius >= -0.001 && center.y + grid.radius <= size.height + 0.001)
                }
                for (left, first) in centers.enumerated() {
                    for second in centers[(left + 1)...] {
                        let distance = hypot(first.x - second.x, first.y - second.y)
                        #expect(distance >= grid.hexWidth - 0.001)
                    }
                }
            }
        }
    }

    @Test func noMembersTakeNoSpace() {
        let grid = SwarmHexGrid(width: 300)
        #expect(grid.size(for: 0) == .zero)
        #expect(grid.rows(for: 0) == 0)
    }

    @Test func aMembersPostsAreThoseItSentOrWasSentDirectlyOrByHandle() {
        func post(_ sender: String, _ to: String) -> SwarmRoomMessage {
            let json = #"{"id":"1","from":"\#(sender)","to":"\#(to)","body":"x"}"#
            return try! JSONDecoder().decode(SwarmRoomMessage.self, from: Data(json.utf8))
        }
        #expect(SwarmHiveStore.involves(post("notify", "all"), member: "notify"))
        #expect(SwarmHiveStore.involves(post("coordinator", "notify,hostloop"), member: "notify"))
        #expect(SwarmHiveStore.involves(post("coordinator", "@coordinator,@notify"), member: "notify"))
        #expect(!SwarmHiveStore.involves(post("coordinator", "all"), member: "notify"))
        #expect(!SwarmHiveStore.involves(post("coordinator", "@notifyx"), member: "notify"))
    }
}
