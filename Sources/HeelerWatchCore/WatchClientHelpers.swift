import Foundation
import os

enum WatchCommandSendResult: Equatable, Sendable {
    case response(WatchCommandResponse)
    case unreachable
    case transportUncertain(requestID: UUID)
    case encodingFailed(String)
}

/// Races a Watch command RPC against a bounded timeout without letting a
/// cancelled timeout task beat reply decoding.
enum WatchCommandRace {
    static func run(
        requestID: UUID,
        timeout: Duration,
        send: @escaping (
            _ onReply: @escaping @Sendable (Data) -> Void,
            _ onError: @escaping @Sendable () -> Void
        ) -> Void
    ) async -> WatchCommandSendResult {
        await withCheckedContinuation { continuation in
            let box = SingleResumeBox(continuation)

            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                box.resume(.transportUncertain(requestID: requestID))
            }

            send(
                { replyData in
                    let result: WatchCommandSendResult
                    do {
                        let response = try WatchSnapshotCodec.decodeCommandResponse(replyData)
                        result = .response(response)
                    } catch {
                        result = .transportUncertain(requestID: requestID)
                    }
                    box.resume(result)
                    timeoutTask.cancel()
                },
                {
                    box.resume(.transportUncertain(requestID: requestID))
                    timeoutTask.cancel()
                })
        }
    }
}

private final class SingleResumeBox<Value: Sendable>: @unchecked Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resume(_ value: Value) {
        let taken = continuation.withLock { slot -> CheckedContinuation<Value, Never>? in
            let current = slot
            slot = nil
            return current
        }
        taken?.resume(returning: value)
    }
}

/// Tracks per-Agent uncertain command locks separately from idempotent retry
/// request IDs so unlocking on a post-command snapshot still preserves the
/// original `requestID` for iPhone replay deduplication.
struct WatchCommandRetryTracker: Sendable {
    struct PendingRetry: Equatable, Sendable {
        let requestID: UUID
        let command: WatchCommand
        let recordedAt: Date
    }

    static let defaultRetryLifetime: TimeInterval = 5 * 60

    let retryLifetime: TimeInterval
    private(set) var uncertainSince: [WatchAgentID: Date] = [:]
    private(set) var pendingRetries: [WatchAgentID: PendingRetry] = [:]

    init(retryLifetime: TimeInterval = defaultRetryLifetime) {
        self.retryLifetime = retryLifetime
    }

    var uncertainAgentIDs: Set<WatchAgentID> {
        Set(uncertainSince.keys)
    }

    func isUncertain(_ agentID: WatchAgentID) -> Bool {
        uncertainSince[agentID] != nil
    }

    mutating func requestID(for command: WatchCommand, agentID: WatchAgentID, now: Date) -> UUID {
        pruneExpiredRetries(now: now)
        if let pending = pendingRetries[agentID], pending.command == command {
            return pending.requestID
        }
        return UUID()
    }

    mutating func recordTransportUncertain(
        agentID: WatchAgentID, requestID: UUID, command: WatchCommand, at now: Date
    ) {
        uncertainSince[agentID] = now
        if Self.reusesRequestIDAfterTransportUncertainty(command) {
            pendingRetries[agentID] = PendingRetry(requestID: requestID, command: command, recordedAt: now)
        } else {
            pendingRetries.removeValue(forKey: agentID)
        }
    }

    mutating func recordOutcome(
        agentID: WatchAgentID, requestID: UUID, command: WatchCommand, outcome: WatchCommandOutcome, at now: Date
    ) {
        switch outcome {
        case .sentUncertain:
            uncertainSince[agentID] = now
            // iPhone cached this `.sentUncertain` response under `requestID`; drop the
            // retry ID so a later action after snapshot unlock gets a fresh requestID.
            pendingRetries.removeValue(forKey: agentID)
        case .ok, .stagedInComposer, .promptChanged, .failed:
            uncertainSince.removeValue(forKey: agentID)
            pendingRetries.removeValue(forKey: agentID)
        case .deviceLocked, .hostUnreachable:
            if pendingRetries[agentID]?.command != command {
                pendingRetries.removeValue(forKey: agentID)
            }
        }
    }

    /// Unlocks uncertain Agents only when a full snapshot confirmed at or after
    /// the uncertain command arrives, and drops pending retry IDs whose target
    /// state in the snapshot proves the previous attempt already settled.
    mutating func didReceiveFullSnapshot(_ snapshot: WatchSnapshot, now: Date) {
        for (agentID, recordedAt) in uncertainSince where snapshot.confirmedAt >= recordedAt {
            uncertainSince.removeValue(forKey: agentID)
        }
        for (agentID, entry) in pendingRetries where snapshot.confirmedAt >= entry.recordedAt {
            if Self.hasSettled(entry.command, in: snapshot) {
                pendingRetries.removeValue(forKey: agentID)
            }
        }
        pruneExpiredRetries(now: now)
    }

    private static func reusesRequestIDAfterTransportUncertainty(_ command: WatchCommand) -> Bool {
        switch command {
        case .performChoice, .sendPrompt, .dismissActionItem:
            return true
        case .stopAgent, .refresh:
            return false
        }
    }

    private static func hasSettled(_ command: WatchCommand, in snapshot: WatchSnapshot) -> Bool {
        switch command {
        case .performChoice(let agentID, _, _, let fingerprint):
            guard let item = snapshot.actionItems.first(where: { $0.id == agentID }),
                case .choices(_, _, _, _, _, let liveFingerprint) = item.promptState
            else { return true }
            return liveFingerprint != fingerprint
        case .dismissActionItem(let agentID, let sessionToken, let kind):
            return !snapshot.actionItems.contains {
                $0.id == agentID && $0.sessionToken == sessionToken && $0.kind == kind
            }
        case .sendPrompt(let agentID, let sessionToken, _):
            guard let agent = snapshot.agents.first(where: { $0.id == agentID }),
                agent.sessionToken == sessionToken
            else { return true }
            return agent.status == .working || agent.status == .blocked
        case .stopAgent, .refresh:
            return true
        }
    }

    private mutating func pruneExpiredRetries(now: Date) {
        pendingRetries = pendingRetries.filter { _, entry in
            now.timeIntervalSince(entry.recordedAt) < retryLifetime
        }
    }
}
