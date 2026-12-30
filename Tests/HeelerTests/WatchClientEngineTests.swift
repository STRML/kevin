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

    private static func makeSnapshot(
        confirmedAt: Date,
        status: WatchAgentStatus = .idle,
        sessionToken: String? = "tok",
        actionItems: [WatchActionItem] = []
    ) -> WatchSnapshot {
        WatchSnapshot(
            senderBootID: UUID(),
            sequence: 1,
            generatedAt: confirmedAt,
            confirmedAt: confirmedAt,
            hostHealth: WatchHostHealth(totalHosts: 1, connectedHosts: 1, connectingHosts: 0, failedHosts: 0),
            attentionCount: actionItems.count,
            counts: WatchSnapshot.Counts(
                blocked: status == .blocked ? 1 : 0,
                error: status == .error ? 1 : 0,
                working: status == .working ? 1 : 0,
                done: status == .done ? 1 : 0,
                idle: status == .idle ? 1 : 0),
            actionItems: actionItems,
            agents: [
                WatchAgentSummary(
                    id: Self.agentID,
                    sessionToken: sessionToken,
                    status: status,
                    displayTitle: "Agent",
                    hostName: "studio",
                    workspaceSubtitle: "kevin",
                    harnessLabel: "Claude Code",
                    isPinned: false,
                    isUnread: false,
                    lastMessagePreview: nil,
                    canStop: status == .working,
                    canSendPrompt: status != .blocked)
            ],
            usage: nil)
    }

    @Test func retryTrackerUnlocksAfterPostCommandSnapshotWhileReusingRequestIDUntilSettled() {
        var tracker = WatchCommandRetryTracker(retryLifetime: 300)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let command = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "continue")

        let firstID = tracker.requestID(for: command, agentID: Self.agentID, now: t0)
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: firstID, command: command, at: t0)
        #expect(tracker.isUncertain(Self.agentID))

        // A snapshot confirmed BEFORE the uncertain command must NOT clear the lock.
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(-1), status: .idle),
            now: t0.addingTimeInterval(1))
        #expect(tracker.isUncertain(Self.agentID))

        // A post-command snapshot still showing `.idle` unlocks the UI while preserving requestID.
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(2), status: .idle),
            now: t0.addingTimeInterval(3))
        #expect(!tracker.isUncertain(Self.agentID))

        let retryID = tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        #expect(retryID == firstID)

        // A different command gets a brand new requestID.
        let other = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "different")
        let otherID = tracker.requestID(for: other, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        #expect(otherID != firstID)

        // Once a snapshot proves the agent started working, the retry ID is pruned so a future identical prompt runs fresh.
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(15), status: .working),
            now: t0.addingTimeInterval(15))
        let afterWorkID = tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(20))
        #expect(afterWorkID != firstID)
    }

    @Test func retryTrackerDoesNotReuseRequestIDForStopOrAfterDefinitiveOutcomes() {
        var tracker = WatchCommandRetryTracker(retryLifetime: 300)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // 1. stopAgent never caches a retry ID across unlock (avoids replaying cached .ok on a later turn).
        let stop = WatchCommand.stopAgent(agentID: Self.agentID, sessionToken: "tok")
        let stop1 = tracker.requestID(for: stop, agentID: Self.agentID, now: t0)
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: stop1, command: stop, at: t0)
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(2), status: .working),
            now: t0.addingTimeInterval(2))
        #expect(!tracker.isUncertain(Self.agentID))
        #expect(tracker.requestID(for: stop, agentID: Self.agentID, now: t0.addingTimeInterval(3)) != stop1)

        // 2. .sentUncertain locks the agent but clears pendingRetries so retries after unlock do not replay cached .sentUncertain.
        let prompt = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "ship it")
        let prompt1 = tracker.requestID(for: prompt, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: prompt1, command: prompt, at: t0.addingTimeInterval(10))
        tracker.recordOutcome(
            agentID: Self.agentID, requestID: prompt1, command: prompt,
            outcome: .sentUncertain, at: t0.addingTimeInterval(12))
        #expect(tracker.isUncertain(Self.agentID))
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(15), status: .idle),
            now: t0.addingTimeInterval(15))
        #expect(!tracker.isUncertain(Self.agentID))
        #expect(tracker.requestID(for: prompt, agentID: Self.agentID, now: t0.addingTimeInterval(16)) != prompt1)

        // 3. .failed clears pendingRetries so subsequent retries do not replay a cached .failed for 5 minutes.
        let prompt2 = tracker.requestID(for: prompt, agentID: Self.agentID, now: t0.addingTimeInterval(20))
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: prompt2, command: prompt, at: t0.addingTimeInterval(20))
        tracker.recordOutcome(
            agentID: Self.agentID, requestID: prompt2, command: prompt,
            outcome: .failed, at: t0.addingTimeInterval(22))
        #expect(!tracker.isUncertain(Self.agentID))
        #expect(tracker.requestID(for: prompt, agentID: Self.agentID, now: t0.addingTimeInterval(23)) != prompt2)
    }

    @Test func retryTrackerClearsPendingIDOnFinalOkOutcomeAndDismissSettlement() {
        var tracker = WatchCommandRetryTracker(retryLifetime: 300)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let command = WatchCommand.sendPrompt(agentID: Self.agentID, sessionToken: "tok", text: "ship it")

        let firstID = tracker.requestID(for: command, agentID: Self.agentID, now: t0)
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: firstID, command: command, at: t0)
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(1), status: .idle),
            now: t0.addingTimeInterval(1))
        #expect(tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(2)) == firstID)

        tracker.recordOutcome(
            agentID: Self.agentID, requestID: firstID, command: command,
            outcome: .ok, at: t0.addingTimeInterval(3))
        #expect(!tracker.isUncertain(Self.agentID))
        #expect(tracker.requestID(for: command, agentID: Self.agentID, now: t0.addingTimeInterval(4)) != firstID)

        // Dismiss retry ID clears once the action item disappears from a post-command snapshot.
        let dismiss = WatchCommand.dismissActionItem(agentID: Self.agentID, sessionToken: "tok", kind: .done)
        let dismissID = tracker.requestID(for: dismiss, agentID: Self.agentID, now: t0.addingTimeInterval(10))
        tracker.recordTransportUncertain(agentID: Self.agentID, requestID: dismissID, command: dismiss, at: t0.addingTimeInterval(10))
        tracker.didReceiveFullSnapshot(
            Self.makeSnapshot(confirmedAt: t0.addingTimeInterval(12), status: .idle, actionItems: []),
            now: t0.addingTimeInterval(12))
        #expect(tracker.requestID(for: dismiss, agentID: Self.agentID, now: t0.addingTimeInterval(13)) != dismissID)
    }
}
