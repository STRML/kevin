import Foundation

// MARK: - HTTP Executor Seam

struct KevindHTTPResponse: Sendable, Equatable {
    let statusCode: Int
    let body: Data
}

protocol KevindHTTPExecutor: Sendable {
    func send(_ request: URLRequest) async throws -> KevindHTTPResponse
}

struct URLSessionKevindHTTPExecutor: KevindHTTPExecutor {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> KevindHTTPResponse {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw KevindClientError.invalidFrame
        }
        return KevindHTTPResponse(statusCode: http.statusCode, body: data)
    }
}

// MARK: - Watermarks

struct KevindUnreadWatermark: Equatable, Sendable {
    let agentID: ConsoleAgent.ID
    let isUnread: Bool
    let updatedAtMs: Int64

    init(agentID: ConsoleAgent.ID, isUnread: Bool, updatedAtMs: Int64) {
        self.agentID = agentID
        self.isUnread = isUnread
        self.updatedAtMs = updatedAtMs
    }

    static func wireID(for id: ConsoleAgent.ID) -> String {
        "\(id.hostID.uuidString.lowercased()):\(id.paneID)"
    }

    static func parseWireID(_ raw: String, defaultHostID: Host.ID?) -> ConsoleAgent.ID? {
        if let colon = raw.firstIndex(of: ":"),
            let uuid = UUID(uuidString: String(raw[..<colon]))
        {
            let pane = String(raw[raw.index(after: colon)...])
            guard !pane.isEmpty else { return nil }
            return ConsoleAgent.ID(hostID: uuid, paneID: pane)
        }
        guard let defaultHostID, !raw.isEmpty else { return nil }
        return ConsoleAgent.ID(hostID: defaultHostID, paneID: raw)
    }
}

private struct KevindRawWatermark: Decodable {
    let agentId: String?
    let hostId: UUID?
    let paneId: String?
    let isUnread: Bool?
    let unread: Bool?
    let state: String?
    let updatedAt: Double?
    let updatedAtMs: Int64?
    let at: Double?

    func resolve(defaultHostID: Host.ID?, fallbackAgentKey: String? = nil) -> KevindUnreadWatermark? {
        let id: ConsoleAgent.ID?
        if let hostId, let paneId, !paneId.isEmpty {
            id = ConsoleAgent.ID(hostID: hostId, paneID: paneId)
        } else if let rawID = agentId ?? fallbackAgentKey {
            id = KevindUnreadWatermark.parseWireID(rawID, defaultHostID: defaultHostID)
        } else if let paneId, let defaultHostID, !paneId.isEmpty {
            id = ConsoleAgent.ID(hostID: defaultHostID, paneID: paneId)
        } else {
            id = nil
        }
        guard let id else { return nil }

        let unreadFlag: Bool
        if let isUnread {
            unreadFlag = isUnread
        } else if let unread {
            unreadFlag = unread
        } else if let state {
            unreadFlag = state.lowercased() == "unread"
        } else {
            return nil
        }

        let ts: Int64
        if let updatedAtMs {
            ts = updatedAtMs
        } else if let updatedAt {
            ts = updatedAt > 1e12 || updatedAt >= 10_000_000_000 ? Int64(updatedAt) : Int64(updatedAt * 1000.0)
        } else if let at {
            ts = at > 1e12 || at >= 10_000_000_000 ? Int64(at) : Int64(at * 1000.0)
        } else {
            ts = 0
        }

        return KevindUnreadWatermark(agentID: id, isUnread: unreadFlag, updatedAtMs: ts)
    }
}

/// Decodes either a JSON array `[RawWatermark]` or a keyed object map `{ "<agentId>": RawWatermark }`.
private struct KevindRawWatermarkCollection: Decodable {
    let entries: [(key: String?, raw: KevindRawWatermark)]

    init(from decoder: any Decoder) throws {
        if let array = try? [KevindRawWatermark](from: decoder) {
            self.entries = array.map { (key: nil, raw: $0) }
            return
        }
        let dict = try [String: KevindRawWatermark](from: decoder)
        self.entries = dict.map { (key: $0.key, raw: $0.value) }
    }
}

private struct KevindUnreadListEnvelope: Decodable {
    let watermarks: KevindRawWatermarkCollection?
    let changed: KevindRawWatermarkCollection?
    let items: KevindRawWatermarkCollection?
    let entries: KevindRawWatermarkCollection?
    let entry: KevindRawWatermark?
}

// MARK: - Sync Coordinator

/// Bridges ``UnreadAgentsStore`` to host-authoritative `/v1/unread` REST and
/// `/v1/ws` `unread.*` events using conflict-free Last-Write-Wins (LWW) timestamp
/// ordering so read/unread marks stay synchronized across iPhone, iPad, and Mac.
@MainActor
final class KevindUnreadSync {
    private let store: UnreadAgentsStore
    private let defaultHostID: Host.ID?
    private let session: KevindSession?
    private let baseHTTPURL: URL?
    private let bearerToken: String?
    private let httpExecutor: any KevindHTTPExecutor
    private let now: @Sendable () -> Date

    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private(set) var watermarks: [ConsoleAgent.ID: KevindUnreadWatermark] = [:]
    private var deltaTask: Task<Void, Never>?

    init(
        store: UnreadAgentsStore,
        defaultHostID: Host.ID? = nil,
        session: KevindSession? = nil,
        baseHTTPURL: URL? = nil,
        bearerToken: String? = nil,
        httpExecutor: any KevindHTTPExecutor = URLSessionKevindHTTPExecutor(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.defaultHostID = defaultHostID
        self.session = session
        self.baseHTTPURL = baseHTTPURL
        self.bearerToken = bearerToken
        self.httpExecutor = httpExecutor
        self.now = now
    }

    deinit {
        deltaTask?.cancel()
    }

    // MARK: - LWW Merge

    /// Applies incoming watermarks using LWW timestamp ordering (`updatedAtMs`).
    /// On identical timestamps, a read mark wins deterministically over a stale unread mark.
    @discardableResult
    func merge(_ incoming: [KevindUnreadWatermark]) -> Int {
        var applied = 0
        for candidate in incoming {
            if let existing = watermarks[candidate.agentID] {
                if candidate.updatedAtMs < existing.updatedAtMs {
                    continue
                }
                if candidate.updatedAtMs == existing.updatedAtMs {
                    if candidate.isUnread == existing.isUnread {
                        continue
                    }
                    // Equal timestamp tie-break: read beats unread so explicit clear wins.
                    if candidate.isUnread && !existing.isUnread {
                        continue
                    }
                }
            }

            watermarks[candidate.agentID] = candidate
            if candidate.isUnread {
                if !store.isUnread(candidate.agentID) {
                    store.markUnread(candidate.agentID)
                }
            } else {
                store.markRead(candidate.agentID)
            }
            applied += 1
        }
        return applied
    }

    // MARK: - Mutations (Optimistic Local + Remote Sync)

    func markRead(_ id: ConsoleAgent.ID, at date: Date? = nil) async throws {
        let ts = max(epochMs(date), (watermarks[id]?.updatedAtMs ?? 0))
        _ = merge([KevindUnreadWatermark(agentID: id, isUnread: false, updatedAtMs: ts)])
        try await sendRemoteMutation(op: "markRead", agentID: id, isUnread: false, atMs: ts)
    }

    func markUnread(_ id: ConsoleAgent.ID, at date: Date? = nil) async throws {
        let ts = max(epochMs(date), (watermarks[id]?.updatedAtMs ?? 0))
        _ = merge([KevindUnreadWatermark(agentID: id, isUnread: true, updatedAtMs: ts)])
        try await sendRemoteMutation(op: "markUnread", agentID: id, isUnread: true, atMs: ts)
    }

    func markAllRead(agentIDs: [ConsoleAgent.ID] = [], at date: Date? = nil) async throws {
        let ts = epochMs(date)
        let targetIDs = Set(watermarks.keys).union(agentIDs)
        for id in targetIDs {
            let effectiveTs = max(ts, watermarks[id]?.updatedAtMs ?? 0)
            watermarks[id] = KevindUnreadWatermark(agentID: id, isUnread: false, updatedAtMs: effectiveTs)
        }
        store.markAllRead()
        try await sendRemoteMutation(op: "markAllRead", agentID: nil, isUnread: false, atMs: ts)
    }

    // MARK: - Initial Fetch & Delta Streaming

    func syncInitial() async throws {
        if let session, await session.state == .connected {
            let value = try await session.client.request(channel: "unread", op: "get", data: nil)
            let data = try encoder.encode(value)
            let decoded = parseWatermarks(from: data)
            _ = merge(decoded)
            return
        }

        guard let url = resolvedUnreadURL() else {
            throw KevindClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let response = try await httpExecutor.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw KevindClientError.httpError(
                response.statusCode,
                body: String(data: response.body, encoding: .utf8)
            )
        }
        let decoded = parseWatermarks(from: response.body)
        _ = merge(decoded)
    }

    func startObservingDeltas() {
        guard deltaTask == nil, let session else { return }
        deltaTask = Task { [weak self] in
            let stream = await session.subscribeUnread()
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.handlePushEvent(event)
            }
        }
    }

    func stopObservingDeltas() {
        deltaTask?.cancel()
        deltaTask = nil
    }

    func handlePushEvent(_ event: KevindPushEvent) {
        guard let data = event.data, let encoded = try? encoder.encode(data) else { return }
        let parsed = parseWatermarks(from: encoded)
        if !parsed.isEmpty {
            _ = merge(parsed)
        }
    }

    // MARK: - Helpers

    private func sendRemoteMutation(
        op: String,
        agentID: ConsoleAgent.ID?,
        isUnread: Bool,
        atMs: Int64
    ) async throws {
        if let session, await session.state == .connected {
            if op == "markAllRead" {
                _ = try await session.client.request(
                    channel: "unread",
                    op: "markAll",
                    data: .object([
                        "op": .string("markAllRead"),
                        "at": .number(Double(atMs)),
                    ])
                )
                return
            }
            if let agentID {
                _ = try await session.client.request(
                    channel: "unread",
                    op: "set",
                    data: .object([
                        "op": .string(op),
                        "agentId": .string(KevindUnreadWatermark.wireID(for: agentID)),
                        "unread": .bool(isUnread),
                        "at": .number(Double(atMs)),
                    ])
                )
                return
            }
        }

        guard let url = resolvedUnreadURL() else {
            return
        }
        var body: [String: JSONValue] = [
            "op": .string(op),
            "at": .number(Double(atMs)),
        ]
        if let agentID {
            body["agentId"] = .string(KevindUnreadWatermark.wireID(for: agentID))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try encoder.encode(JSONValue.object(body))
        let response = try await httpExecutor.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw KevindClientError.httpError(
                response.statusCode,
                body: String(data: response.body, encoding: .utf8)
            )
        }
    }

    private func resolvedUnreadURL() -> URL? {
        guard let base = baseHTTPURL else { return nil }
        return KevindSession.unreadURL(from: base)
    }

    private func parseWatermarks(from data: Data) -> [KevindUnreadWatermark] {
        if let list = try? decoder.decode([KevindRawWatermark].self, from: data) {
            return list.compactMap { $0.resolve(defaultHostID: defaultHostID) }
        }
        if let envelope = try? decoder.decode(KevindUnreadListEnvelope.self, from: data) {
            let collections = [envelope.changed, envelope.watermarks, envelope.items, envelope.entries]
            for collection in collections {
                if let collection {
                    var resolved = collection.entries.compactMap {
                        $0.raw.resolve(defaultHostID: defaultHostID, fallbackAgentKey: $0.key)
                    }
                    if let singleEntry = envelope.entry?.resolve(defaultHostID: defaultHostID), resolved.isEmpty {
                        resolved.append(singleEntry)
                    }
                    return resolved
                }
            }
            if let singleEntry = envelope.entry?.resolve(defaultHostID: defaultHostID) {
                return [singleEntry]
            }
        }
        if let single = try? decoder.decode(KevindRawWatermark.self, from: data),
            let resolved = single.resolve(defaultHostID: defaultHostID)
        {
            return [resolved]
        }
        return []
    }

    private func epochMs(_ date: Date?) -> Int64 {
        Int64(((date ?? now()).timeIntervalSince1970 * 1000.0).rounded())
    }
}
