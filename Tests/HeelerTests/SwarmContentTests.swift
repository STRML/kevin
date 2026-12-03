import Foundation
import Testing

@testable import Heeler

/// Step 2 of the swarm unification: whichever source a room comes from, a view reads one `SwarmContent`. These cover
/// the Antigravity mapping.
@MainActor
@Suite("Swarm content")
struct SwarmContentTests {
    private func post(
        _ seq: Int, by agent: String, _ text: String, channel: String = "main", cites: [Int] = []
    ) -> AgySwarmSnapshot.BoardMessage {
        AgySwarmSnapshot.BoardMessage(
            seq: seq, agent: agent, text: text, time: "2026-12-02 08:00:00", timestamp: nil, channel: channel,
            isBrief: false, isControl: false, mentions: ["coordinator"], channelMentions: [], mentionsAll: false,
            rawCitedSeqs: cites)
    }

    private func member(
        _ name: String, role: String, status: AgySwarmSnapshot.MemberStatus, killed: Bool = false,
        lastPostSeq: Int = 0, activity: String? = nil, unread: Int = 0, conversationID: String? = nil,
        failure: AgySwarmSnapshot.Failure? = nil
    ) -> AgySwarmSnapshot.Member {
        AgySwarmSnapshot.Member(
            name: name, conversationID: conversationID ?? "conv-\(name)", role: role, model: name == "worker" ? "sonnet" : "", workspaceMode: "share",
            wakeMode: "mentions", status: status, isKilled: killed, isStuck: false, steps: 7, posts: 0, unread: unread,
            lastReadSeq: 0, lastPostSeq: lastPostSeq, activity: activity, failure: failure, channels: ["main"])
    }

    private func snapshot() -> AgySwarmSnapshot {
        AgySwarmSnapshot(
            id: "swarm-1", title: "  Round 5  ", head: 3,
            members: [
                member("coordinator", role: "coordinator", status: .waiting),
                member("worker", role: "worker", status: .working, lastPostSeq: 3, activity: "Reading the log", unread: 2),
                member("broken", role: "worker", status: .error, failure: .init(kind: .quota, detail: "Out of quota")),
                member("done", role: "worker", status: .killed, killed: true),
            ],
            messages: [
                post(1, by: "coordinator", "Plan"),
                post(2, by: "worker", "[done] Finished #1", channel: "", cites: [1]),
                post(3, by: "worker", "[stall] Waiting on #2", cites: [2]),
            ],
            boardRevision: 1, channels: [], systemAlerts: [], overview: nil, isLive: true)
    }

    @Test func postsKeepTheirSeqChannelAndCitationsAndTheDoneAndStallMarks() {
        let content = SwarmContent(agy: snapshot())

        #expect(content.posts.map(\.id) == [.seq(1), .seq(2), .seq(3)])
        #expect(content.posts[1].isDone && !content.posts[1].isStall)
        #expect(content.posts[2].isStall && !content.posts[2].isDone)
        #expect(content.posts[1].cited == [.seq(1)])
        #expect(content.posts[0].channel == "main")
        #expect(content.posts[1].channel == nil, "an empty channel is no channel")
        #expect(content.posts[0].author == "coordinator")
    }

    @Test func membersMapToTheHiveStatusesAndCarryTheirTaskAndLastPost() throws {
        let content = SwarmContent(agy: snapshot())
        let byName = Dictionary(uniqueKeysWithValues: content.members.map { ($0.name, $0) })

        #expect(byName["coordinator"]?.isCoordinator == true)
        #expect(byName["worker"]?.id == "worker")
        #expect(byName["worker"]?.conversationID == "conv-worker", "the conversation id stays apart from the roster key")
        #expect(byName["coordinator"]?.status == .waiting)
        #expect(byName["worker"]?.status == .working)
        #expect(byName["worker"]?.task == "Reading the log")
        #expect(byName["worker"]?.model == "sonnet")
        #expect(byName["worker"]?.lastPost?.contains("Waiting on #2") == true)
        #expect(byName["broken"]?.status == .blocked)
        #expect(byName["done"]?.status == .gone)
        #expect(byName["coordinator"]?.model == nil, "an empty model is no model")
        let facts = try #require(byName["worker"]?.facts)
        #expect(facts.contains(SwarmMemberFact(label: "Steps", value: "7")))
        #expect(facts.contains(SwarmMemberFact(label: "Unread", value: "2")))
        #expect(byName["broken"]?.facts.contains(SwarmMemberFact(label: "Failure", value: "Out of quota")) == true)
        #expect(byName["coordinator"]?.facts == [SwarmMemberFact(label: "Steps", value: "7")])
    }

    @Test func theTitleIsTrimmedAndTheCapabilitiesAreTheAgyOnes() {
        let content = SwarmContent(agy: snapshot())

        #expect(content.title == "Round 5")
        #expect(content.capabilities.isSuperset(of: [.overview, .memberPeek, .citations, .filters]))
        #expect(content.capabilities.isDisjoint(with: [.posting, .terminal, .olderPosts, .liveTail]))
    }

    @Test func theHiveIsBuiltFromTheCardsWithTheCoordinatorAsQueen() {
        let hive = SwarmContent(agy: snapshot()).hive

        #expect(hive.queen?.id == "coordinator", "the hive shows and speaks the member name, not the conversation id")
        #expect(hive.groups.flatMap(\.bees).map(\.id).sorted() == ["broken", "done", "worker"])
        #expect(hive.groups.flatMap(\.bees).first { $0.id == "done" }?.status == .gone)
        #expect(hive.groups.flatMap(\.bees).first { $0.id == "broken" }?.status == .blocked)
    }

    @Test func membersWithoutAConversationYetKeepUniqueIdsAndNoConversation() {
        func blank(_ name: String) -> AgySwarmSnapshot.Member {
            member(name, role: "worker", status: .waiting, conversationID: "")
        }
        var late = snapshot()
        late.members = [blank("late-a"), blank("late-b")]
        let content = SwarmContent(agy: late)

        #expect(content.members.map(\.id) == ["late-a", "late-b"])
        #expect(content.members.allSatisfy { $0.conversationID == nil })
        #expect(content.hive.bees.map(\.id) == ["late-a", "late-b"])
    }

    @Test func postIdsFromDifferentSourcesNeverCompareEqual() {
        #expect(SwarmPostID.seq(1) != SwarmPostID.stream("1"))
        #expect(SwarmPostID.stream("1-0") == SwarmPostID.stream("1-0"))
    }
}
