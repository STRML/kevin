import Foundation
import WatchConnectivity
import os

/// The paired Watch, as `Data` only: nothing non-`Sendable` crosses an actor.
protocol WatchConnectivityTransport: AnyObject, Sendable {
    var isSupported: Bool { get }
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }
    var isReachable: Bool { get }
    var remainingComplicationUserInfoTransfers: Int { get }

    /// Set before `activate()`, so a command that woke the app is delivered.
    func setHandlers(
        onReachabilityChange: @escaping @Sendable () -> Void,
        onCommandData: @escaping @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void)
    func activate()
    func updateApplicationContextData(_ data: Data) throws
    func transferComplicationData(_ data: Data)
    func sendLiveSnapshotData(_ data: Data)
}

/// For previews, tests and Demo mode: no Watch is ever there.
final class InertWatchConnectivityTransport: WatchConnectivityTransport {
    var isSupported: Bool { false }
    var isPaired: Bool { false }
    var isWatchAppInstalled: Bool { false }
    var isReachable: Bool { false }
    var remainingComplicationUserInfoTransfers: Int { 0 }

    func setHandlers(
        onReachabilityChange _: @escaping @Sendable () -> Void,
        onCommandData _: @escaping @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void
    ) {}
    func activate() {}
    func updateApplicationContextData(_: Data) throws {}
    func transferComplicationData(_: Data) {}
    func sendLiveSnapshotData(_: Data) {}
}

/// A command's reply handler, called exactly once: a Watch left waiting reports
/// an error, so dropping the box answers with `fallback`.
final class WatchReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ((Data) -> Void)?
    private let fallback: Data

    init(fallback: Data, reply: @escaping (Data) -> Void) {
        self.fallback = fallback
        self.reply = reply
    }

    func send(_ data: Data) {
        take()?(data)
    }

    deinit {
        reply?(fallback)
    }

    private func take() -> ((Data) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let taken = reply
        reply = nil
        return taken
    }
}

enum WatchTransportError: Error {
    case inactive
}

final class LiveWatchConnectivityTransport: NSObject, WatchConnectivityTransport, WCSessionDelegate {
    static let shared = LiveWatchConnectivityTransport()

    /// The key of the snapshot in an application context or complication transfer.
    static let snapshotKey = WatchWireConstants.snapshotContextKey

    private struct Handlers: Sendable {
        var onReachabilityChange: @Sendable () -> Void = {}
        var onCommandData: (@Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void)?
    }

    private let handlers = OSAllocatedUnfairLock(initialState: Handlers())

    private var session: WCSession? {
        WCSession.isSupported() ? .default : nil
    }

    /// The pairing properties read as garbage before activation completes.
    private var activeSession: WCSession? {
        session.flatMap { $0.activationState == .activated ? $0 : nil }
    }

    var isSupported: Bool { WCSession.isSupported() }
    var isPaired: Bool { activeSession?.isPaired == true }
    var isWatchAppInstalled: Bool { activeSession?.isWatchAppInstalled == true }
    var isReachable: Bool { activeSession?.isReachable == true }
    var remainingComplicationUserInfoTransfers: Int {
        activeSession?.remainingComplicationUserInfoTransfers ?? 0
    }

    func setHandlers(
        onReachabilityChange: @escaping @Sendable () -> Void,
        onCommandData: @escaping @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void
    ) {
        handlers.withLock {
            $0.onReachabilityChange = onReachabilityChange
            $0.onCommandData = onCommandData
        }
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    func updateApplicationContextData(_ data: Data) throws {
        guard let session = activeSession else { throw WatchTransportError.inactive }
        try session.updateApplicationContext([Self.snapshotKey: data])
    }

    func transferComplicationData(_ data: Data) {
        _ = activeSession?.transferCurrentComplicationUserInfo([Self.snapshotKey: data])
    }

    func sendLiveSnapshotData(_ data: Data) {
        // A push that misses is covered by the application context.
        activeSession?.sendMessageData(data, replyHandler: nil, errorHandler: nil)
    }

    // MARK: WCSessionDelegate

    func session(
        _: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: (any Error)?
    ) {
        stateDidChange()
    }

    func sessionDidBecomeInactive(_: WCSession) {}

    /// The user switched Watches; the new one needs a session of its own.
    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func sessionReachabilityDidChange(_: WCSession) {
        stateDidChange()
    }

    func sessionWatchStateDidChange(_: WCSession) {
        stateDidChange()
    }

    func session(_: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        let box = WatchReplyBox(fallback: WatchBridge.unansweredReply(to: messageData), reply: replyHandler)
        handlers.withLock { $0.onCommandData }?(messageData) { box.send($0) }
    }

    private func stateDidChange() {
        handlers.withLock { $0.onReachabilityChange }()
    }
}
