import Foundation

// MARK: - Wire Frames (/v1/ws)

struct KevindOutboundEnvelope: Codable, Equatable, Sendable {
    let id: String?
    let ch: String
    let op: String
    let data: JSONValue?
}

struct KevindErrorPayload: Equatable, Sendable {
    let status: Int?
    let code: String?
    let message: String

    init(status: Int? = nil, code: String? = nil, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }
}

extension KevindErrorPayload: Codable {
    private enum CodingKeys: String, CodingKey {
        case status
        case code
        case message
        case error
    }

    init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
            let text = try? single.decode(String.self)
        {
            self.status = nil
            self.code = nil
            self.message = text
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try container.decodeIfPresent(Int.self, forKey: .status)
        self.code = try container.decodeIfPresent(String.self, forKey: .code)
        if let msg = try container.decodeIfPresent(String.self, forKey: .message) {
            self.message = msg
        } else if let err = try container.decodeIfPresent(String.self, forKey: .error) {
            self.message = err
        } else {
            self.message = "Unknown server error"
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(code, forKey: .code)
        try container.encode(message, forKey: .message)
    }
}

struct KevindInboundEnvelope: Codable, Equatable, Sendable {
    let id: String?
    let ch: String?
    let op: String?
    let ev: String?
    let ok: Bool?
    let data: JSONValue?
    let error: KevindErrorPayload?
}

struct KevindPushEvent: Equatable, Sendable {
    let channel: String
    let event: String
    let data: JSONValue?
}

enum KevindClientError: Error, Equatable, Sendable {
    case invalidURL
    case disconnected
    case closed
    case timedOut
    case invalidFrame
    case serverError(code: String?, message: String)
    case httpError(Int, body: String?)
}

// MARK: - Pluggable WebSocket Connection

enum KevindWebSocketMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

protocol KevindWebSocketConnection: AnyObject, Sendable {
    func resume()
    func send(_ message: KevindWebSocketMessage) async throws
    func receive() async throws -> KevindWebSocketMessage
    func sendPing() async throws
    func close(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

protocol KevindWebSocketFactory: Sendable {
    func makeConnection(url: URL, headers: [String: String]) -> any KevindWebSocketConnection
}

final class URLSessionKevindWebSocketConnection: KevindWebSocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func resume() {
        task.resume()
    }

    func send(_ message: KevindWebSocketMessage) async throws {
        let native: URLSessionWebSocketTask.Message = switch message {
        case .text(let text): .string(text)
        case .data(let data): .data(data)
        }
        try await task.send(native)
    }

    func receive() async throws -> KevindWebSocketMessage {
        switch try await task.receive() {
        case .string(let text): .text(text)
        case .data(let data): .data(data)
        @unknown default:
            throw KevindClientError.invalidFrame
        }
    }

    func sendPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func close(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }
}

struct URLSessionKevindWebSocketFactory: KevindWebSocketFactory {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func makeConnection(url: URL, headers: [String: String]) -> any KevindWebSocketConnection {
        var request = URLRequest(url: url)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return URLSessionKevindWebSocketConnection(task: session.webSocketTask(with: request))
    }
}

// MARK: - Client Actor

/// Native iOS WebSocket client speaking `kevind` `/v1/ws` JSON envelopes
/// (`{ id, ch, op, data }` / `{ ch, ev, data }`) with request/response correlation,
/// multiplexed channel subscriptions, automatic exponential-backoff reconnect, and
/// heartbeat ping/pong.
actor KevindWebSocketClient {
    enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case reconnecting(attempt: Int)
        case closed
    }

    struct Configuration: Sendable {
        let url: URL
        var bearerToken: String?
        var additionalHeaders: [String: String]
        var requestTimeout: Duration
        var pingInterval: Duration?
        /// Upper bound on waiting for a WebSocket pong before dropping the socket.
        /// When `nil`, adapts from smoothed RTT (`clamp(4 * sRTT, 3s, 8s)`, default `5s`).
        var pingTimeout: Duration?
        var reconnectBaseDelay: Duration
        var reconnectMaxDelay: Duration
        var reconnectJitterFraction: Double

        static let defaultReconnectJitterFraction: Double = 0.25

        init(
            url: URL,
            bearerToken: String? = nil,
            additionalHeaders: [String: String] = [:],
            requestTimeout: Duration = .seconds(10),
            pingInterval: Duration? = .seconds(12),
            pingTimeout: Duration? = nil,
            reconnectBaseDelay: Duration = .milliseconds(250),
            reconnectMaxDelay: Duration = .seconds(15),
            reconnectJitterFraction: Double = 0
        ) {
            self.url = url
            self.bearerToken = bearerToken
            self.additionalHeaders = additionalHeaders
            self.requestTimeout = requestTimeout
            self.pingInterval = pingInterval
            self.pingTimeout = pingTimeout
            self.reconnectBaseDelay = reconnectBaseDelay
            self.reconnectMaxDelay = reconnectMaxDelay
            self.reconnectJitterFraction = reconnectJitterFraction
        }
    }

    private struct PendingRequest {
        let continuation: CheckedContinuation<JSONValue, any Error>
        let timeoutTask: Task<Void, Never>?
    }

    private struct ActiveSubscription {
        let token: UUID
        let subscribeChannel: String
        let eventChannels: Set<String>
        let subscribeOp: String?
        let unsubscribeChannel: String?
        let unsubscribeOp: String?
        var data: JSONValue?
        let continuation: AsyncStream<KevindPushEvent>.Continuation
        let advanceSubscriptionData: (@Sendable (KevindPushEvent, JSONValue?) -> JSONValue?)?
    }

    private static let defaultPingTimeout: Duration = .seconds(5)
    private static let minAdaptivePingTimeout: Duration = .seconds(3)
    private static let maxAdaptivePingTimeout: Duration = .seconds(8)
    private static let maxRTTSample: Duration = .seconds(60)

    private let config: Configuration
    private let factory: any KevindWebSocketFactory
    private let sleep: @Sendable (Duration) async throws -> Void
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private(set) var state: State = .disconnected
    private(set) var connectCount = 0
    private(set) var pingsSent = 0
    private(set) var smoothedRTT: Duration?

    private var connection: (any KevindWebSocketConnection)?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var probeTask: Task<Bool, Never>?
    private var probeID: UUID?
    private var probeConnection: (any KevindWebSocketConnection)?
    private var probeDeadline: ContinuousClock.Instant?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectTaskID: UUID?
    private var immediateReconnectOnProbeDrop = false
    private var connectTask: Task<Void, any Error>?

    private var nextRequestSeq: UInt64 = 0
    private var reconnectAttempt = 0
    private var pendingRequests: [String: PendingRequest] = [:]
    private var subscriptions: [UUID: ActiveSubscription] = [:]

    init(
        configuration: Configuration,
        factory: any KevindWebSocketFactory = URLSessionKevindWebSocketFactory(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.config = configuration
        self.factory = factory
        self.sleep = sleep
    }

    deinit {
        receiveTask?.cancel()
        pingTask?.cancel()
        probeTask?.cancel()
        reconnectTask?.cancel()
        connectTask?.cancel()
    }

    // MARK: - Lifecycle

    func connect() async throws {
        guard state != .closed else { throw KevindClientError.closed }
        if state == .connected, connection != nil {
            return
        }
        if let connectTask {
            try await connectTask.value
            return
        }

        let task = Task<Void, any Error> {
            try await self.performConnect()
        }
        connectTask = task
        defer { connectTask = nil }
        do {
            try await task.value
            if state == .connected {
                await sendActiveSubscriptions()
            }
        } catch {
            if case .connecting = state {
                state = .disconnected
            }
            throw error
        }
    }

    private func performConnect() async throws {
        guard state != .closed else { throw KevindClientError.closed }
        state = .connecting
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        cancelProbe()

        var headers = config.additionalHeaders
        if let token = config.bearerToken, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }

        let conn = factory.makeConnection(url: config.url, headers: headers)
        conn.resume()

        guard state != .closed else {
            conn.close(closeCode: .normalClosure, reason: nil)
            throw KevindClientError.closed
        }

        connection = conn
        state = .connected
        connectCount += 1
        startLoops(for: conn)
    }

    func disconnect() {
        guard state != .closed else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        reconnectAttempt = 0
        immediateReconnectOnProbeDrop = false
        connectTask?.cancel()
        connectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        cancelProbe()
        connection?.close(closeCode: .normalClosure, reason: nil)
        connection = nil
        state = .disconnected
        failAllPendingRequests(with: KevindClientError.disconnected)
    }

    /// Probes a `.connected` socket with a bounded ping (tearing down and reconnecting
    /// immediately if dead) or wakes a `.reconnecting` loop out of backoff immediately.
    func revalidate(timeout: Duration = .seconds(3)) async {
        switch state {
        case .closed, .connecting:
            return
        case .connected:
            immediateReconnectOnProbeDrop = true
            let alive = await triggerFastProbe(timeout: timeout)?.value ?? false
            if alive {
                immediateReconnectOnProbeDrop = false
                return
            }
            if let pendingReconnect = reconnectTask {
                await pendingReconnect.value
            }
        case .reconnecting:
            reconnectTask?.cancel()
            reconnectTask = nil
            reconnectTaskID = nil
            reconnectAttempt = 0
            immediateReconnectOnProbeDrop = false
            await clearReconnectTaskAndConnect(id: nil)
        case .disconnected:
            guard !subscriptions.isEmpty else { return }
            do {
                try await connect()
            } catch {
                scheduleReconnectIfNeeded()
            }
        }
    }

    func close() {
        guard state != .closed else { return }
        disconnect()
        state = .closed
        failAllPendingRequests(with: KevindClientError.closed)
        let active = subscriptions
        subscriptions.removeAll()
        for (_, sub) in active {
            sub.continuation.finish()
        }
    }

    // MARK: - Multiplexed RPC Requests

    func request(
        channel: String,
        op: String = "req",
        data: JSONValue? = nil,
        timeout: Duration? = nil
    ) async throws -> JSONValue {
        guard state != .closed else { throw KevindClientError.closed }
        try await connect()
        guard let conn = connection, state == .connected else {
            throw KevindClientError.disconnected
        }

        let route = Self.normalizedRoute(channel: channel, op: op)
        nextRequestSeq &+= 1
        let requestID = "k-\(nextRequestSeq)"
        let envelope = KevindOutboundEnvelope(id: requestID, ch: route.ch, op: route.op, data: data)
        let encoded = try encoder.encode(envelope)
        let payloadText = String(decoding: encoded, as: UTF8.self)
        let effectiveTimeout = timeout ?? config.requestTimeout

        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let sleep = self.sleep
                let timeoutTask: Task<Void, Never>?
                if effectiveTimeout > .zero {
                    timeoutTask = Task { [weak self] in
                        do {
                            try await sleep(effectiveTimeout)
                        } catch {
                            return
                        }
                        await self?.timeoutRequest(id: requestID)
                    }
                } else {
                    timeoutTask = nil
                }

                pendingRequests[requestID] = PendingRequest(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )

                Task { [weak self] in
                    do {
                        try await conn.send(.text(payloadText))
                    } catch {
                        await self?.handleSendFailure(requestID: requestID, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelRequest(id: requestID)
            }
        }
    }

    func request<Response: Decodable>(
        channel: String,
        op: String = "req",
        data: JSONValue? = nil,
        timeout: Duration? = nil,
        as responseType: Response.Type
    ) async throws -> Response {
        let value = try await request(channel: channel, op: op, data: data, timeout: timeout)
        let raw = try encoder.encode(value)
        return try decoder.decode(Response.self, from: raw)
    }

    // MARK: - Channel Subscriptions

    func subscribe(
        channel subscribeChannel: String,
        eventChannels: Set<String> = [],
        op subscribeOp: String? = "subscribe",
        unsubscribeChannel: String? = nil,
        unsubscribeOp: String? = "unsubscribe",
        data: JSONValue? = nil,
        advanceSubscriptionData: (@Sendable (KevindPushEvent, JSONValue?) -> JSONValue?)? = nil
    ) -> AsyncStream<KevindPushEvent> {
        subscribeWithToken(
            channel: subscribeChannel,
            eventChannels: eventChannels,
            op: subscribeOp,
            unsubscribeChannel: unsubscribeChannel,
            unsubscribeOp: unsubscribeOp,
            data: data,
            advanceSubscriptionData: advanceSubscriptionData
        ).stream
    }

    func subscribeWithToken(
        channel subscribeChannel: String,
        eventChannels: Set<String> = [],
        op subscribeOp: String? = "subscribe",
        unsubscribeChannel: String? = nil,
        unsubscribeOp: String? = "unsubscribe",
        data: JSONValue? = nil,
        advanceSubscriptionData: (@Sendable (KevindPushEvent, JSONValue?) -> JSONValue?)? = nil
    ) -> (token: UUID, stream: AsyncStream<KevindPushEvent>) {
        let token = UUID()
        let streamPair = AsyncStream<KevindPushEvent>.makeStream()
        let acceptedChannels = eventChannels.isEmpty ? [subscribeChannel] : eventChannels
        let sub = ActiveSubscription(
            token: token,
            subscribeChannel: subscribeChannel,
            eventChannels: acceptedChannels,
            subscribeOp: subscribeOp,
            unsubscribeChannel: unsubscribeChannel,
            unsubscribeOp: unsubscribeOp,
            data: data,
            continuation: streamPair.continuation,
            advanceSubscriptionData: advanceSubscriptionData
        )

        guard state != .closed else {
            streamPair.continuation.finish()
            return (token, streamPair.stream)
        }

        subscriptions[token] = sub
        streamPair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscription(token: token) }
        }

        if state == .connected, let conn = connection {
            Task {
                await self.sendSubscriptionFrame(sub, over: conn)
            }
        } else if state == .disconnected {
            Task {
                do {
                    try await self.connect()
                } catch {
                    await self.scheduleReconnectIfNeeded()
                }
            }
        }

        return (token, streamPair.stream)
    }

    /// Replaces the stored subscription payload for `token`, used when re-subscribing on reconnect.
    func updateSubscriptionData(token: UUID, data: JSONValue?) {
        guard var sub = subscriptions[token] else { return }
        sub.data = data
        subscriptions[token] = sub
    }

    /// Updates a numeric cursor field (e.g. `after` or `afterRev`) on matching active
    /// subscriptions so reconnects resume from the exact last received sequence/revision.
    func updateCursor(
        channel: String,
        key: String,
        value: Int,
        matchField: String? = nil,
        matchValue: String? = nil,
        allowReset: Bool = false
    ) {
        let tokens = Array(subscriptions.keys)
        for token in tokens {
            guard var sub = subscriptions[token] else { continue }
            guard sub.subscribeChannel == channel || sub.eventChannels.contains(channel) else {
                continue
            }
            var object: [String: JSONValue]
            if case .object(let existing) = sub.data {
                object = existing
            } else {
                object = [:]
            }
            if let matchField, let matchValue {
                guard case .string(let stored)? = object[matchField], stored == matchValue else {
                    continue
                }
            }
            let existingValue: Int?
            if case .number(let raw)? = object[key] {
                existingValue = Int(raw)
            } else {
                existingValue = nil
            }
            if allowReset || existingValue.map({ value > $0 }) ?? true {
                object[key] = .number(Double(value))
                sub.data = .object(object)
                subscriptions[token] = sub
            }
        }
    }

    /// Passively listens for server-broadcast push events (e.g. `unread.delta`) without
    /// sending a `subscribe` or `unsubscribe` control frame.
    func listen(eventChannels: Set<String>) -> AsyncStream<KevindPushEvent> {
        let channel = eventChannels.sorted().first ?? ""
        return subscribe(
            channel: channel,
            eventChannels: eventChannels,
            op: nil,
            unsubscribeChannel: nil,
            unsubscribeOp: nil,
            data: nil
        )
    }

    private func removeSubscription(token: UUID) async {
        guard let removed = subscriptions.removeValue(forKey: token) else { return }
        guard removed.subscribeOp != nil else { return }
        if state == .connected,
            let conn = connection,
            let unsubRoute = resolvedUnsubscribeRoute(for: removed)
        {
            nextRequestSeq &+= 1
            let envelope = KevindOutboundEnvelope(
                id: "k-\(nextRequestSeq)",
                ch: unsubRoute.ch,
                op: unsubRoute.op,
                data: removed.data
            )
            if let encoded = try? encoder.encode(envelope) {
                try? await conn.send(.text(String(decoding: encoded, as: UTF8.self)))
            }
        }
    }

    private func resolvedUnsubscribeRoute(for sub: ActiveSubscription) -> (ch: String, op: String)? {
        if let unsubChannel = sub.unsubscribeChannel {
            return Self.normalizedRoute(channel: unsubChannel, op: sub.unsubscribeOp ?? "unsubscribe")
        }
        if sub.subscribeChannel.hasSuffix(".subscribe") {
            let prefix = String(sub.subscribeChannel.dropLast(".subscribe".count))
            return (ch: prefix, op: "unsubscribe")
        }
        if sub.subscribeOp == "subscribe" {
            let route = Self.normalizedRoute(channel: sub.subscribeChannel, op: sub.subscribeOp)
            return (ch: route.ch, op: "unsubscribe")
        }
        return nil
    }

    private static func normalizedRoute(channel: String, op: String?) -> (ch: String, op: String) {
        let trimmedCh = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOp = op?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedCh.contains("."), let dot = trimmedCh.firstIndex(of: ".") {
            let ch = String(trimmedCh[..<dot])
            let suffix = String(trimmedCh[trimmedCh.index(after: dot)...])
            if trimmedOp.isEmpty || trimmedOp == "req" || trimmedOp == "sub" || trimmedOp == "unsub" {
                return (ch: ch, op: suffix)
            }
            return (ch: ch, op: trimmedOp)
        }
        if trimmedOp == "sub" { return (ch: trimmedCh, op: "subscribe") }
        if trimmedOp == "unsub" { return (ch: trimmedCh, op: "unsubscribe") }
        return (ch: trimmedCh, op: trimmedOp.isEmpty ? "req" : trimmedOp)
    }

    private func sendActiveSubscriptions() async {
        guard state == .connected, let conn = connection else { return }
        let currentSubs = Array(subscriptions.values)
        for sub in currentSubs {
            await sendSubscriptionFrame(sub, over: conn)
        }
    }

    private func sendSubscriptionFrame(_ sub: ActiveSubscription, over conn: any KevindWebSocketConnection) async {
        guard let rawOp = sub.subscribeOp else { return }
        let route = Self.normalizedRoute(channel: sub.subscribeChannel, op: rawOp)
        nextRequestSeq &+= 1
        let envelope = KevindOutboundEnvelope(
            id: "k-\(nextRequestSeq)",
            ch: route.ch,
            op: route.op,
            data: sub.data
        )
        guard let encoded = try? encoder.encode(envelope) else { return }
        do {
            try await conn.send(.text(String(decoding: encoded, as: UTF8.self)))
        } catch {
            handleConnectionDrop(from: conn)
        }
    }

    // MARK: - Reader / Heartbeat / Reconnect

    private func startLoops(for conn: any KevindWebSocketConnection) {
        receiveTask?.cancel()
        pingTask?.cancel()

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await conn.receive()
                    await self?.handleMessage(message)
                } catch is CancellationError {
                    break
                } catch {
                    await self?.handleConnectionDrop(from: conn)
                    break
                }
            }
        }

        if let interval = config.pingInterval, interval > .zero {
            let sleep = self.sleep
            pingTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await sleep(interval)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled, let self else { break }
                    let timeout = await self.effectivePingTimeout()
                    let alive = await self.performBoundedPing(on: conn, timeout: timeout)
                    if !alive { break }
                }
            }
        }
    }

    private func effectivePingTimeout(override: Duration? = nil) -> Duration {
        if let override, override > .zero { return override }
        if let configured = config.pingTimeout, configured > .zero { return configured }
        guard let rtt = smoothedRTT else { return Self.defaultPingTimeout }
        return min(Self.maxAdaptivePingTimeout, max(Self.minAdaptivePingTimeout, rtt * 4))
    }

    private func performBoundedPing(
        on conn: any KevindWebSocketConnection,
        timeout: Duration
    ) async -> Bool {
        let startedAt = ContinuousClock.now
        do {
            try await AsyncDeadline.run(for: timeout) {
                try await conn.sendPing()
            }
            guard connection === conn, state == .connected else { return false }
            recordPingSucceeded(rtt: startedAt.duration(to: .now))
            return true
        } catch is CancellationError {
            return false
        } catch {
            handleConnectionDrop(from: conn)
            return false
        }
    }

    private func recordPingSucceeded(rtt: Duration) {
        pingsSent += 1
        reconnectAttempt = 0
        let clamped = min(max(rtt, .zero), Self.maxRTTSample)
        if let existing = smoothedRTT {
            smoothedRTT = (existing * 3 + clamped) / 4
        } else {
            smoothedRTT = clamped
        }
    }

    @discardableResult
    private func triggerFastProbe(timeout: Duration? = nil) -> Task<Bool, Never>? {
        guard state == .connected, let conn = connection else { return nil }
        let probeTimeout = effectivePingTimeout(override: timeout)
        let deadline = ContinuousClock.now.advanced(by: probeTimeout)
        if let existing = probeTask,
            probeConnection === conn,
            let existingDeadline = probeDeadline,
            existingDeadline <= deadline
        {
            return existing
        }
        cancelProbe()
        let id = UUID()
        probeID = id
        probeConnection = conn
        probeDeadline = deadline
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let alive = await self.performBoundedPing(on: conn, timeout: probeTimeout)
            await self.clearProbeIfCurrent(id: id)
            return alive
        }
        probeTask = task
        return task
    }

    private func clearProbeIfCurrent(id: UUID) {
        guard probeID == id else { return }
        probeTask = nil
        probeID = nil
        probeConnection = nil
        probeDeadline = nil
    }

    private func cancelProbe() {
        probeTask?.cancel()
        probeTask = nil
        probeID = nil
        probeConnection = nil
        probeDeadline = nil
    }

    private func handleMessage(_ message: KevindWebSocketMessage) {
        let payloadData: Data
        switch message {
        case .text(let text): payloadData = Data(text.utf8)
        case .data(let data): payloadData = data
        }
        guard let frame = try? decoder.decode(KevindInboundEnvelope.self, from: payloadData) else {
            return
        }
        reconnectAttempt = 0

        if let requestID = frame.id {
            guard let pending = pendingRequests.removeValue(forKey: requestID) else {
                return
            }
            pending.timeoutTask?.cancel()
            if frame.ok == false || frame.error != nil {
                let err = KevindClientError.serverError(
                    code: frame.error?.code,
                    message: frame.error?.message ?? "Request failed"
                )
                pending.continuation.resume(throwing: err)
            } else {
                pending.continuation.resume(returning: frame.data ?? .null)
            }
            return
        }

        let channel = frame.ch ?? ""
        let event = frame.ev ?? frame.op ?? channel
        guard !channel.isEmpty || !event.isEmpty else { return }
        let push = KevindPushEvent(channel: channel, event: event, data: frame.data)
        let tokens = Array(subscriptions.keys)
        for token in tokens {
            guard var sub = subscriptions[token] else { continue }
            if sub.eventChannels.contains(channel)
                || sub.eventChannels.contains(event)
                || sub.subscribeChannel == channel
            {
                if let advance = sub.advanceSubscriptionData {
                    let updated = advance(push, sub.data)
                    if updated != sub.data {
                        sub.data = updated
                        subscriptions[token] = sub
                    }
                }
                sub.continuation.yield(push)
            }
        }
    }

    private func timeoutRequest(id: String) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        pending.timeoutTask?.cancel()
        pending.continuation.resume(throwing: KevindClientError.timedOut)
        _ = triggerFastProbe()
    }

    private func cancelRequest(id: String) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        pending.timeoutTask?.cancel()
        pending.continuation.resume(throwing: CancellationError())
    }

    private func handleSendFailure(requestID: String, error: any Error) {
        if let pending = pendingRequests.removeValue(forKey: requestID) {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }
        if let conn = connection {
            handleConnectionDrop(from: conn)
        }
    }

    private func handleConnectionDrop(from dropped: any KevindWebSocketConnection) {
        guard state != .closed, connection === dropped else { return }

        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        cancelProbe()
        dropped.close(closeCode: .goingAway, reason: nil)
        connection = nil
        failAllPendingRequests(with: KevindClientError.disconnected)
        scheduleReconnectIfNeeded()
    }

    private func failAllPendingRequests(with error: any Error) {
        let all = pendingRequests
        pendingRequests.removeAll()
        for (_, pending) in all {
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    private func scheduleReconnectIfNeeded() {
        guard state != .closed, !subscriptions.isEmpty else {
            immediateReconnectOnProbeDrop = false
            if state != .closed {
                state = .disconnected
            }
            return
        }
        guard reconnectTask == nil else { return }

        let token = UUID()
        reconnectTaskID = token

        if immediateReconnectOnProbeDrop {
            immediateReconnectOnProbeDrop = false
            reconnectAttempt = 1
            state = .reconnecting(attempt: 1)
            reconnectTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.clearReconnectTaskAndConnect(id: token)
            }
            return
        }

        reconnectAttempt += 1
        let attempt = reconnectAttempt
        state = .reconnecting(attempt: attempt)
        let delay = backoffDelay(forAttempt: attempt)

        reconnectTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(delay)
                guard !Task.isCancelled else { return }
                await self.clearReconnectTaskAndConnect(id: token)
            } catch {
                await self.clearReconnectTaskOnly(id: token)
            }
        }
    }

    private func clearReconnectTaskOnly(id: UUID) {
        guard reconnectTaskID == id else { return }
        reconnectTask = nil
        reconnectTaskID = nil
    }

    private func clearReconnectTaskAndConnect(id: UUID?) async {
        if let id {
            guard reconnectTaskID == id else { return }
            reconnectTask = nil
            reconnectTaskID = nil
        }
        guard state != .closed, !subscriptions.isEmpty else {
            if state != .closed { state = .disconnected }
            return
        }
        do {
            try await performConnect()
            await sendActiveSubscriptions()
        } catch {
            scheduleReconnectIfNeeded()
        }
    }

    private func backoffDelay(forAttempt attempt: Int) -> Duration {
        let baseMs = max(1, Self.milliseconds(from: config.reconnectBaseDelay))
        let maxMs = max(baseMs, Self.milliseconds(from: config.reconnectMaxDelay))
        let shift = min(max(0, attempt - 1), 16)
        let scaled = baseMs <= (Int64.max >> shift) ? (baseMs << shift) : maxMs
        let cappedMs = min(maxMs, scaled)
        let jitter = min(max(config.reconnectJitterFraction, 0), 1)
        guard jitter > 0 else {
            return .milliseconds(cappedMs)
        }
        let unit = Double.random(in: -jitter ... jitter)
        let jitteredMs = Int64((Double(cappedMs) * (1.0 + unit)).rounded())
        return .milliseconds(min(maxMs, max(1, jitteredMs)))
    }

    private static func milliseconds(from duration: Duration) -> Int64 {
        let comps = duration.components
        return comps.seconds * 1_000 + comps.attoseconds / 1_000_000_000_000_000
    }
}
