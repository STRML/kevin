import Foundation
import os
import WatchConnectivity

/// Data-only `WCSession` transport for the watchOS app. All delegate callbacks
/// run off the main actor and deliver raw `Data` across `@Sendable` closures.
final class WatchSessionClient: NSObject, WCSessionDelegate, @unchecked Sendable {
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
            let contextData = session.receivedApplicationContext[WatchWireConstants.snapshotContextKey] as? Data
            deliverReachability(reachability)
            if let contextData {
                deliverData(contextData, channel: .snapshot)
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
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                break
            }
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

        return await WatchCommandRace.run(requestID: request.requestID, timeout: Self.commandTimeout) {
            onReply, onError in
            session.sendMessageData(
                payload,
                replyHandler: { replyData in onReply(replyData) },
                errorHandler: { _ in onError() })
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
            if let data = session.receivedApplicationContext[WatchWireConstants.snapshotContextKey] as? Data {
                deliverData(data, channel: .snapshot)
            }
        } else {
            deliverReachability(false)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        deliverReachability(session.isReachable)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext[WatchWireConstants.snapshotContextKey] as? Data else { return }
        deliverData(data, channel: .snapshot)
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let data = userInfo[WatchWireConstants.snapshotContextKey] as? Data else { return }
        deliverData(data, channel: .snapshot)
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        deliverData(messageData, channel: .push)
    }

    // MARK: Dispatch

    private enum DeliveryChannel: Sendable {
        case snapshot
        case push
    }

    private nonisolated func deliverReachability(_ reachable: Bool) {
        let handler = state.withLock { $0.onReachabilityChange }
        handler?(reachable)
    }

    private nonisolated func deliverData(_ data: Data, channel: DeliveryChannel) {
        let handler = state.withLock { state -> (@Sendable (Data) async -> Void)? in
            let picked = channel == .snapshot ? state.onSnapshotData : state.onPushMessageData
            guard let picked else { return nil }
            state.inFlightDeliveries += 1
            return picked
        }
        guard let handler else { return }
        Task {
            await handler(data)
            self.state.withLock { $0.inFlightDeliveries = max(0, $0.inFlightDeliveries - 1) }
        }
    }
}
