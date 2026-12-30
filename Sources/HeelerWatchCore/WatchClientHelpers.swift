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
        pendingRetries[agentID] = PendingRetry(requestID: requestID, command: command, recordedAt: now)
    }

    mutating func recordOutcome(
        agentID: WatchAgentID, requestID: UUID, command: WatchCommand, outcome: WatchCommandOutcome, at now: Date
    ) {
        switch outcome {
        case .sentUncertain:
            uncertainSince[agentID] = now
            pendingRetries[agentID] = PendingRetry(requestID: requestID, command: command, recordedAt: now)
        case .ok, .stagedInComposer, .promptChanged:
            uncertainSince.removeValue(forKey: agentID)
            pendingRetries.removeValue(forKey: agentID)
        case .deviceLocked, .hostUnreachable, .failed:
            // Preserve any existing pending retry ID only if it matches; otherwise clear.
            if pendingRetries[agentID]?.command != command {
                pendingRetries.removeValue(forKey: agentID)
            }
        }
    }

    /// Unlocks uncertain Agents only when a full snapshot confirmed at or after
    /// the uncertain command arrives, while keeping unexpired `pendingRetries`
    /// so an explicit user retry reuses the same `requestID`.
    mutating func didReceiveFullSnapshot(confirmedAt: Date, now: Date) {
        for (agentID, recordedAt) in uncertainSince where confirmedAt >= recordedAt {
            uncertainSince.removeValue(forKey: agentID)
        }
        pruneExpiredRetries(now: now)
    }

    private mutating func pruneExpiredRetries(now: Date) {
        pendingRetries = pendingRetries.filter { _, entry in
            now.timeIntervalSince(entry.recordedAt) < retryLifetime
        }
    }
}
