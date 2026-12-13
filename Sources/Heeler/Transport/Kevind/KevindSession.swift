import Foundation

// MARK: - Session Payloads (kevind /v1/ws)

struct KevindChatRowsDelta: Codable, Equatable, Sendable {
    let path: String?
    let fileSize: UInt64?
    let totalRows: Int?
    let nextSeq: Int?
    let reset: Bool?
    let rows: [ProjectedTranscriptRow]

    init(
        path: String? = nil,
        fileSize: UInt64? = nil,
        totalRows: Int? = nil,
        nextSeq: Int? = nil,
        reset: Bool? = nil,
        rows: [ProjectedTranscriptRow] = []
    ) {
        self.path = path
        self.fileSize = fileSize
        self.totalRows = totalRows
        self.nextSeq = nextSeq
        self.reset = reset
        self.rows = rows
    }
}

private struct KevindBlobPayload: Decodable {
    let base64: String?
    let data: String?
}

/// High-level multiplexed RPC and streaming session over ``KevindWebSocketClient``.
/// One session multiplexes transcript RPCs/subscriptions, swarm deltas, inventory
/// deltas, and host-authoritative unread watermark synchronization over a single socket.
actor KevindSession {
    let client: KevindWebSocketClient
    let baseHTTPURL: URL?
    let bearerToken: String?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        client: KevindWebSocketClient,
        baseHTTPURL: URL? = nil,
        bearerToken: String? = nil
    ) {
        self.client = client
        self.baseHTTPURL = baseHTTPURL
        self.bearerToken = bearerToken
    }

    init(
        baseURL: URL,
        bearerToken: String? = nil,
        factory: any KevindWebSocketFactory = URLSessionKevindWebSocketFactory()
    ) throws {
        guard let wsURL = Self.webSocketURL(from: baseURL) else {
            throw KevindClientError.invalidURL
        }
        self.client = KevindWebSocketClient(
            configuration: .init(
                url: wsURL,
                bearerToken: bearerToken,
                reconnectJitterFraction: KevindWebSocketClient.Configuration.defaultReconnectJitterFraction
            ),
            factory: factory
        )
        self.baseHTTPURL = baseURL
        self.bearerToken = bearerToken
    }

    static func webSocketURL(from baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "http": components.scheme = "ws"
        case "https": components.scheme = "wss"
        case "ws", "wss": break
        default: return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath.hasSuffix("/v1/ws") ? basePath : basePath + "/v1/ws"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func unreadURL(from baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "ws": components.scheme = "http"
        case "wss": components.scheme = "https"
        case "http", "https": break
        default: return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath.hasSuffix("/v1/unread") ? basePath : basePath + "/v1/unread"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    var state: KevindWebSocketClient.State {
        get async { await client.state }
    }

    func connect() async throws {
        try await client.connect()
    }

    func disconnect() async {
        await client.disconnect()
    }

    func close() async {
        await client.close()
    }

    func revalidate(timeout: Duration = .seconds(3)) async {
        await client.revalidate(timeout: timeout)
    }

    func ping() async throws -> TimeInterval {
        let start = ContinuousClock.now
        _ = try await client.request(channel: "ping", op: "ping", data: nil)
        let elapsed = start.duration(to: .now)
        let comps = elapsed.components
        return Double(comps.seconds) + Double(comps.attoseconds) / 1e18
    }

    // MARK: - Projected Transcript Multiplexing

    func chatTail(path: String, limit: Int = 50) async throws -> ProjectedTailResponse {
        try await client.request(
            channel: "chat",
            op: "tail",
            data: .object([
                "path": .string(path),
                "limit": .number(Double(max(1, limit))),
            ]),
            as: ProjectedTailResponse.self
        )
    }

    func chatPage(path: String, before: Int, limit: Int = 50) async throws -> ProjectedPageResponse {
        try await client.request(
            channel: "chat",
            op: "page",
            data: .object([
                "path": .string(path),
                "before": .number(Double(before)),
                "limit": .number(Double(max(1, limit))),
            ]),
            as: ProjectedPageResponse.self
        )
    }

    func chatSince(path: String, after: Int, limit: Int = 200) async throws -> ProjectedSinceResponse {
        try await client.request(
            channel: "chat",
            op: "since",
            data: .object([
                "path": .string(path),
                "after": .number(Double(after)),
                "limit": .number(Double(max(1, limit))),
            ]),
            as: ProjectedSinceResponse.self
        )
    }

    func chatBlob(path: String, offset: UInt64, length: UInt64) async throws -> Data {
        guard length <= ProjectedGzipCodec.maxBlobBytes else {
            throw ProjectedTranscriptClientError.blobTooLarge(length)
        }
        let value = try await client.request(
            channel: "chat",
            op: "blob",
            data: .object([
                "path": .string(path),
                "offset": .number(Double(offset)),
                "length": .number(Double(length)),
            ])
        )
        if case .string(let rawString) = value {
            return Data(base64Encoded: rawString) ?? Data(rawString.utf8)
        }
        let raw = try encoder.encode(value)
        if let payload = try? decoder.decode(KevindBlobPayload.self, from: raw) {
            if let b64 = payload.base64, let decoded = Data(base64Encoded: b64) {
                return decoded
            }
            if let text = payload.data {
                return Data(base64Encoded: text) ?? Data(text.utf8)
            }
        }
        throw KevindClientError.invalidFrame
    }

    // MARK: - Live Subscriptions

    func subscribeChatRows(path: String, afterSeq: Int? = nil) async -> AsyncStream<KevindChatRowsDelta> {
        var payload: [String: JSONValue] = ["path": .string(path)]
        if let afterSeq {
            payload["after"] = .number(Double(afterSeq))
        }
        let events = await client.subscribe(
            channel: "chat",
            eventChannels: ["chat.rows"],
            op: "subscribe",
            unsubscribeChannel: "chat",
            unsubscribeOp: "unsubscribe",
            data: .object(payload),
            advanceSubscriptionData: { event, currentData in
                Self.advanceChatSubscriptionData(event: event, currentData: currentData, path: path)
            }
        )
        return mappedStream(events) { event in
            Self.decode(event.data, as: KevindChatRowsDelta.self)
        }
    }

    func subscribeSwarm(brain: String, afterRev: Int = 0) async -> AsyncStream<ProjectedSwarmResponse> {
        let events = await client.subscribe(
            channel: "swarm",
            eventChannels: ["swarm.delta"],
            op: "subscribe",
            unsubscribeChannel: "swarm",
            unsubscribeOp: "unsubscribe",
            data: .object([
                "brain": .string(brain),
                "afterRev": .number(Double(afterRev)),
            ]),
            advanceSubscriptionData: { event, currentData in
                Self.advanceSwarmSubscriptionData(event: event, currentData: currentData, brain: brain)
            }
        )
        return mappedStream(events) { event in
            Self.decode(event.data, as: ProjectedSwarmResponse.self)
        }
    }

    func subscribeInventory() async -> AsyncStream<KevindPushEvent> {
        await client.subscribe(
            channel: "inventory",
            eventChannels: ["inventory.delta"],
            op: "subscribe",
            unsubscribeChannel: "inventory",
            unsubscribeOp: "unsubscribe",
            data: nil
        )
    }

    /// Listens passively for `unread.delta` broadcasts (`kevind` broadcasts unread
    /// deltas to every connected WS client automatically without an `unread.subscribe` op).
    func subscribeUnread() async -> AsyncStream<KevindPushEvent> {
        await client.listen(eventChannels: ["unread.delta"])
    }

    private nonisolated static func advanceChatSubscriptionData(
        event: KevindPushEvent,
        currentData: JSONValue?,
        path: String
    ) -> JSONValue? {
        guard let payload = event.data else { return currentData }
        if case .string(let eventPath)? = payload["path"], eventPath != path {
            return currentData
        }
        let isReset: Bool
        if case .bool(let flag)? = payload["reset"] {
            isReset = flag
        } else {
            isReset = false
        }
        var maxRowSeq: Int?
        if case .array(let rows)? = payload["rows"] {
            for row in rows {
                if case .number(let rawSeq)? = row["seq"] {
                    let seq = Int(rawSeq)
                    if let currentMax = maxRowSeq {
                        if seq > currentMax { maxRowSeq = seq }
                    } else {
                        maxRowSeq = seq
                    }
                }
            }
        }
        let nextSeqCursor: Int?
        if case .number(let rawNextSeq)? = payload["nextSeq"] {
            let nextSeq = Int(rawNextSeq)
            if nextSeq > 0 {
                nextSeqCursor = nextSeq - 1
            } else if isReset {
                nextSeqCursor = -1
            } else {
                nextSeqCursor = nil
            }
        } else {
            nextSeqCursor = nil
        }
        let directSeq: Int?
        if case .number(let rawSeq)? = payload["seq"] {
            directSeq = Int(rawSeq)
        } else {
            directSeq = nil
        }
        guard let candidate = maxRowSeq ?? nextSeqCursor ?? directSeq else {
            return currentData
        }
        var object: [String: JSONValue]
        if case .object(let existing) = currentData {
            object = existing
        } else {
            object = ["path": .string(path)]
        }
        let existingAfter: Int?
        if case .number(let rawExisting)? = object["after"] {
            existingAfter = Int(rawExisting)
        } else {
            existingAfter = nil
        }
        if isReset || existingAfter.map({ candidate > $0 }) ?? true {
            object["after"] = .number(Double(candidate))
            return .object(object)
        }
        return currentData
    }

    private nonisolated static func advanceSwarmSubscriptionData(
        event: KevindPushEvent,
        currentData: JSONValue?,
        brain: String
    ) -> JSONValue? {
        guard let payload = event.data else { return currentData }
        if case .string(let eventBrain)? = payload["brain"], eventBrain != brain {
            return currentData
        }
        guard case .number(let rawRev)? = payload["rev"] else {
            return currentData
        }
        let rev = Int(rawRev)
        let isReset: Bool
        if case .bool(let flag)? = payload["reset"] {
            isReset = flag
        } else {
            isReset = false
        }
        var object: [String: JSONValue]
        if case .object(let existing) = currentData {
            object = existing
        } else {
            object = ["brain": .string(brain)]
        }
        let existingRev: Int?
        if case .number(let rawExisting)? = object["afterRev"] {
            existingRev = Int(rawExisting)
        } else {
            existingRev = nil
        }
        if isReset || existingRev.map({ rev > $0 }) ?? true {
            object["afterRev"] = .number(Double(rev))
            return .object(object)
        }
        return currentData
    }

    private nonisolated static func decode<T: Decodable>(_ value: JSONValue?, as type: T.Type) -> T? {
        guard let value,
            let raw = try? JSONEncoder().encode(value)
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: raw)
    }

    private func mappedStream<Output: Sendable>(
        _ source: AsyncStream<KevindPushEvent>,
        transform: @escaping @Sendable (KevindPushEvent) -> Output?
    ) -> AsyncStream<Output> {
        AsyncStream { continuation in
            let task = Task {
                for await event in source {
                    if let mapped = transform(event) {
                        continuation.yield(mapped)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
