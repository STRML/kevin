import Testing

@testable import Heeler

@Suite("Chat open timeline")
struct ChatOpenTimelineTests {
    private let agent = ConsoleAgent.ID(hostID: Host.ID(), paneID: "1:1")
    private let other = ConsoleAgent.ID(hostID: Host.ID(), paneID: "2:1")

    @Test func marksReadAsMillisecondsSinceTheTap() {
        var timeline = ChatOpenTimeline()
        timeline.tap(agent, at: 10)
        #expect(timeline.mark(.hostUsable, agent: agent, at: 10.35) == 350)
        #expect(timeline.mark(.firstLayout, agent: agent, at: 12) == 2000)
        #expect(timeline.stages == [.hostUsable, .firstLayout])
    }

    @Test func aStageIsRecordedOnceForOneTap() {
        var timeline = ChatOpenTimeline()
        timeline.tap(agent, at: 0)
        #expect(timeline.mark(.read, agent: agent, at: 1) == 1000)
        #expect(timeline.mark(.read, agent: agent, at: 2) == nil)
    }

    @Test func aMarkBeforeAnyTapIsIgnored() {
        var timeline = ChatOpenTimeline()
        #expect(timeline.mark(.shown, agent: agent, at: 1) == nil)
        #expect(timeline.stages.isEmpty)
    }

    @Test func aMarkForAnotherAgentIsIgnored() {
        var timeline = ChatOpenTimeline()
        timeline.tap(agent, at: 0)
        #expect(timeline.mark(.shown, agent: other, at: 1) == nil)
    }

    @Test func aNewTapStartsAFreshOpen() {
        var timeline = ChatOpenTimeline()
        timeline.tap(agent, at: 0)
        _ = timeline.mark(.shown, agent: agent, at: 1)
        timeline.tap(other, at: 5)
        #expect(timeline.stages.isEmpty)
        #expect(timeline.mark(.shown, agent: other, at: 5.1).map { Int($0.rounded()) } == 100)
    }

    @Test func theOpenEndsWhenContentIsCurrent() {
        var timeline = ChatOpenTimeline()
        timeline.tap(agent, at: 0)
        _ = timeline.mark(.current, agent: agent, at: 1)
        #expect(timeline.mark(.shown, agent: agent, at: 2) == nil)
    }
}
