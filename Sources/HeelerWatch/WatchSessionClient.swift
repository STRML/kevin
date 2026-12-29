import Foundation
import os
import WatchConnectivity

enum WatchCommandSendResult: Sendable {
    case response(WatchCommandResponse)
    case unreachable
    case transportUncertain(requestID: UUID, reason: String)
    case encodingFailed(String)
}

/// Data-only `WCSession` transport for the watchOS app. All delegate callbacks
/// run off the main actor and deliver raw `Data` across `@Sendable` closures.
final class WatchSessionClient: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let snapshotContextKey = "watch_snapshot_v1"
    static let commandTimeout: Duration = .seconds(25)
    static let drainTimeout: Duration = .seconds(8)

    private struct State {
        var onReachabilityChange: (@Sendable (Bool) -> Void)?
        var onSnapshotData: (@Sendable (Data) async -> Void)?
        var onPushMessageData: (@Sendable (Data) async -> Void)?
        var inFlightDeliveries = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var isSupported: Bool {
        WCSession.isSupported()
    }

    var isReachable: Bool {
        session?.isReachable ?? false
    }

    func setHandlers(
        onReachabilityChange: @escaping @Sendable (Bool) -> Void,
        onSnapshotData: @escaping @Sendable (Data) async -> Void,
        onPushMessageData: @escaping @Sendable (Data) async -> Void
    ) {
        state.withLock { state in
            state.onReachabilityChange = onReachabilityChange
            state.onSnapshotData = onSnapshotData
            state.onPushMessageData = onPushMessageData
        }
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        if session.activationState != .activated {
            session.activate()
        } else {
            let reachability = session.isReachable
            let contextData = session.receivedApplicationContext[Self.snapshotContextKey] as? Data
            deliverReachability(reachability)
            if let contextData {
                deliverSnapshotData(contextData)
            }
        }
    }

    /// Waits until `WCSession` is activated, has no pending background
    /// content, and all delivered snapshots have finished persisting, capped
    /// at `timeout`.
    func drainPendingContent(timeout: Duration = WatchSessionClient.drainTimeout) async {
        guard let session else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let inFlight = state.withLock { $0.inFlightDeliveries }
            if session.activationState == .activated && !session.hasContentPending && inFlight == 0 {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Sends a command RPC over `sendMessageData` with a 25-second timeout.
    /// Any error or timeout after invoking `sendMessageData` reports
    /// `.transportUncertain` so callers never blindly retry an action whose
    /// execution outcome on iPhone is unknown.
    func sendCommand(_ request: WatchCommandRequest) async -> WatchCommandSendResult {
        guard let session, session.activationState == .activated, session.isReachable else {
            return .unreachable
        }
        let payload: Data
        do {
            payload = try WatchSnapshotCodec.encode(request)
        } catch {
            return .encodingFailed(String(localized: "Could not encode command."))
        }

        return await withCheckedContinuation { continuation in
            let box = SingleResumeBox(continuation)

            let timeoutTask = Task {
                try? await Task.sleep(for: Self.commandTimeout)
                box.resume(
                    .transportUncertain(
                        requestID: request.requestID,
                        reason: String(localized: "Timed out waiting for iPhone.")))
            }

            session.sendMessageData(
                payload,
                replyHandler: { replyData in
                    timeoutTask.cancel()
                    do {
                        let response = try WatchSnapshotCodec.decodeCommandResponse(replyData)
                        box.resume(.response(response))
                    } catch {
                        box.resume(
                            .transportUncertain(
                                requestID: request.requestID,
                                reason: String(localized: "Could not read iPhone reply.")))
                    }
                },
                errorHandler: { _ in
                    timeoutTask.cancel()
                    box.resume(
                        .transportUncertain(
                            requestID: request.requestID,
                            reason: String(localized: "Connection to iPhone interrupted.")))
                })
        }
    }

    // MARK: WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        if activationState == .activated {
            deliverReachability(session.isReachable)
            if let data = session.receivedApplicationContext[Self.snapshotContextKey] as? Data {
                deliverSnapshotData(data)
            }
        } else {
            deliverReachability(false)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        deliverReachability(session.isReachable)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext[Self.snapshotContextKey] as? Data else { return }
        deliverSnapshotData(data)
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let data = userInfo[Self.snapshotContextKey] as? Data else { return }
        deliverSnapshotData(data)
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        deliverPushMessageData(messageData)
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        deliverPushMessageData(messageData)
        replyHandler(Data())
    }

    // MARK: Dispatch

    private nonisolated func deliverReachability(_ reachable: Bool) {
        let handler = state.withLock { $0.onReachabilityChange }
        handler?(reachable)
    }

    private nonisolated func deliverSnapshotData(_ data: Data) {
        let handler = state.withLock { state -> (@Sendable (Data) async -> Void)? in
            guard let handler = state.onSnapshotData else { return nil }
            state.inFlightDeliveries += 1
            return handler
        }
        guard let handler else { return }
        Task {
            await handler(data)
            self.state.withLock { $0.inFlightDeliveries = max(0, $0.inFlightDeliveries - 1) }
        }
    }

    private nonisolated func deliverPushMessageData(_ data: Data) {
        let handler = state.withLock { state -> (@Sendable (Data) async -> Void)? in
            guard let handler = state.onPushMessageData else { return nil }
            state.inFlightDeliveries += 1
            return handler
        }
        guard let handler else { return }
        Task {
            await handler(data)
            self.state.withLock { $0.inFlightDeliveries = max(0, $0.inFlightDeliveries - 1) }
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
