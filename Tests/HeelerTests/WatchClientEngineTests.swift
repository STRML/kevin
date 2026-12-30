import Foundation
import Testing

@testable import Heeler

@Suite("Watch client engine")
struct WatchClientEngineTests {
    private static let hostID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private static let agentID = WatchAgentID(hostID: hostID, paneID: "w1:p1")

    @Test func fastReplyNeverLosesRaceToCancelledTimeout() async throws {
        let boot = UUID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        var agents: [WatchAgentSummary] = []
        for index in 0..<20 {
            agents.append(WatchAgentSummary(
                id: WatchAgentID(hostID: Self.hostID, paneID: "w1:p\(index)"),
                sessionToken: "claude|id|hook|\(index)",
                status: .working,
                displayTitle: "Agent \(index) working on watchOS companion",
                hostName: "studio",
                workspaceSubtitle: "kevin",
                harnessLabel: "Claude Code",
                isPinned: index == 0,
                isUnread: false,
                lastMessagePreview: String(repeating: "progress ", count: 12),
                canStop: true,
                canSendPrompt: true))
        }
        let snapshot = WatchSnapshot(
            senderBootID: boot,
            sequence: 7,
            generatedAt: now,
            confirmedAt: now,
            hostHealth: WatchHostHealth(totalHosts: 1, connectedHosts: 1, connectingHosts: 0, failedHosts: 0),
            attentionCount: 0,
            counts: WatchSnapshot.Counts(blocked: 0, error: 0, working: 20, done: 0, idle: 0),
            actionItems: [],
            agents: agents,
            usage: nil)

        for iteration in 0..<100 {
            let requestID = UUID()
            let expected = WatchCommandResponse(
                requestID: requestID,
                outcome: .ok,
                message: "ok-\(iteration)",
                snapshot: WatchSnapshotCodec.fitWithinBudget(snapshot))
            let replyData = try WatchSnapshotCodec.encode(expected)

            let result = await WatchCommandRace.run(requestID: requestID, timeout: .seconds(25)) {
                onReply, _ in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(2)) {
                    onReply(replyData)
                }
            }

            guard case .response(let decoded) = result else {
                Issue.record("Iteration \(iteration) returned \(result) instead of .response")
                return
            }
            #expect(decoded.requestID == requestID)
            #expect(decoded.outcome == .ok)
        }
    }

    @Test func timeoutAndTransportErrorReportTransportUncertain() async {
        let timedOutID = UUID()
        let timedOut = await WatchCommandRace.run(requestID: timedOutID, timeout: .milliseconds(30)) { _, _ in }
        #expect(timedOut == .transportUncertain(requestID: timedOutID))

        let erroredID = UUID()
        let errored = await WatchCommandRace.run(requestID: erroredID, timeout: .seconds(5)) { _, onError in
            onError()
        }
        #expect(errored == .transportUncertain(requestID: erroredID))
    }

    @Test func retryTrackerUnlocksAfterPostCommandSnapshotWhileReusingRequestID() {
        var tracker = WatchCommandRetryTracker(retryLifetime: 300)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let command = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "continue")

        let firstID = tracker.requestID(for: command, agentID: Self.agentID, now: t0)
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: firstID, command: command, at: t0)
        #expect(tracker.isUncertain(Self.agentID))

        // A snapshot confirmed BEFORE the uncertain command must NOT clear the lock.
        tracker.didReceiveFullSnapshot(confirmedAt: t0.addingTimeInterval(-1), now: t0.addingTimeInterval(1))
        #expect(tracker.isUncertain(Self.agentID))

        // A snapshot confirmed AT OR AFTER the command unlocks the UI while preserving the requestID.
        tracker.didReceiveFullSnapshot(confirmedAt: t0.addingTimeInterval(2), now: t0.addingTimeInterval(3))
        #expect(!tracker.isUncertain(Self.agentID))

        let retryID = tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        #expect(retryID == firstID)

        // A different command gets a brand new requestID.
        let other = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "different")
        let otherID = tracker.requestID(for: other, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        #expect(otherID != firstID)

        // After TTL expires, even the same command gets a fresh requestID.
        let expiredID = tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(305))
        #expect(expiredID != firstID)
    }

    @Test func retryTrackerClearsPendingIDOnFinalOkOutcome() {
        var tracker = WatchCommandRetryTracker(retryLifetime: 300)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let command = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "ship it")

        let firstID = tracker.requestID(for: command, agentID: Self.agentID, now: t0)
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: firstID, command: command, at: t0)
        tracker.didReceiveFullSnapshot(confirmedAt: t0.addingTimeInterval(1), now: t0.addingTimeInterval(1))
        #expect(tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(2)) == firstID)

        tracker.recordOutcome(
            agentID: Self.agentID, requestID: firstID, command: command,
            outcome: .ok, at: t0.addingTimeInterval(3))
        #expect(!tracker.isUncertain(Self.agentID))
        #expect(tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(4)) != firstID)
    }
}
