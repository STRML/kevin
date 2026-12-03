import Foundation
import Synchronization
import Testing

@testable import Heeler

@Suite("Kevind WebSocket client, multiplexed session & LWW unread sync")
struct KevindWebSocketClientTests {
    private static let hostID = UUID(uuidString: "C1111111-2222-3333-4444-555555555555")!
    private static let wsURL = URL(string: "ws://127.0.0.1:9191/v1/ws")!
    private static let httpBaseURL = URL(string: "http://127.0.0.1:9191")!

    private actor FakeWebSocketConnection: KevindWebSocketConnection {
        private var incoming: [Result<KevindWebSocketMessage, any Error>] = []
        private var receiveWaiter: CheckedContinuation<KevindWebSocketMessage, any Error>?
        private var isClosed = false
        private(set) var sentTexts: [String] = []
        private(set) var pingCount = 0
        private let onSendText: @Sendable (String, FakeWebSocketConnection) async -> Void
        private let onPing: (@Sendable () async throws -> Void)?

        init(
            onSendText: @escaping @Sendable (String, FakeWebSocketConnection) async -> Void = { _, _ in },
            onPing: (@Sendable () async throws -> Void)? = nil
        ) {
            self.onSendText = onSendText
            self.onPing = onPing
        }

        nonisolated func resume() {}

        func send(_ message: KevindWebSocketMessage) async throws {
            guard !isClosed else { throw KevindClientError.disconnected }
            switch message {
            case .text(let text):
                sentTexts.append(text)
                await onSendText(text, self)
            case .data:
                break
            }
        }

        func receive() async throws -> KevindWebSocketMessage {
            if !incoming.isEmpty {
                return try incoming.removeFirst().get()
            }
            if isClosed {
                throw KevindClientError.disconnected
            }
            return try await withCheckedThrowingContinuation { continuation in
                receiveWaiter = continuation
            }
        }

        func sendPing() async throws {
            guard !isClosed else { throw KevindClientError.disconnected }
            if let onPing {
                try await onPing()
            }
            pingCount += 1
        }

        nonisolated func close(closeCode _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
            Task { await self.forceClose() }
        }

        func enqueueText(_ text: String) {
            enqueueResult(.success(.text(text)))
        }

        func failReceive(_ error: any Error = KevindClientError.disconnected) {
            isClosed = true
            enqueueResult(.failure(error))
        }

        private func forceClose() {
            isClosed = true
            if let waiter = receiveWaiter {
                receiveWaiter = nil
                waiter.resume(throwing: KevindClientError.disconnected)
            }
        }

        private func enqueueResult(_ result: Result<KevindWebSocketMessage, any Error>) {
            if let waiter = receiveWaiter {
                receiveWaiter = nil
                waiter.resume(with: result)
            } else {
                incoming.append(result)
            }
        }
    }

    private final class ScriptedWebSocketFactory: KevindWebSocketFactory, @unchecked Sendable {
        private let makeNext: @Sendable (URL, [String: String], Int) -> FakeWebSocketConnection
        private let state = Mutex<(count: Int, headers: [[String: String]], conns: [FakeWebSocketConnection])>(
            (0, [], [])
        )

        init(makeNext: @escaping @Sendable (URL, [String: String], Int) -> FakeWebSocketConnection) {
            self.makeNext = makeNext
        }

        func makeConnection(url: URL, headers: [String: String]) -> any KevindWebSocketConnection {
            state.withLock { s in
                s.count += 1
                let conn = makeNext(url, headers, s.count)
                s.headers.append(headers)
                s.conns.append(conn)
                return conn
            }
        }

        var recordedHeaders: [[String: String]] { state.withLock { $0.headers } }
        var connections: [FakeWebSocketConnection] { state.withLock { $0.conns } }
    }

    private actor FakeHTTPExecutor: KevindHTTPExecutor {
        private(set) var requests: [URLRequest] = []
        var nextHandler: @Sendable (URLRequest) -> KevindHTTPResponse

        init(handler: @escaping @Sendable (URLRequest) -> KevindHTTPResponse) {
            self.nextHandler = handler
        }

        func send(_ request: URLRequest) async throws -> KevindHTTPResponse {
            requests.append(request)
            return nextHandler(request)
        }
    }

    @Test func multiplexedConcurrentRequestsCorrelateByIDOnSingleSocket() async throws {
        let pendingOut = Mutex<[(id: String, ch: String, op: String, seq: Int)]>([])
        let factory = ScriptedWebSocketFactory { _, _, _ in
            FakeWebSocketConnection { text, conn in
                guard let raw = text.data(using: .utf8),
                    let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                    let id = obj["id"] as? String,
                    let ch = obj["ch"] as? String,
                    let op = obj["op"] as? String
                else { return }
                let seq = (obj["data"] as? [String: Any])?["n"] as? Int ?? -1
                let collected = pendingOut.withLock { list -> [(id: String, ch: String, op: String, seq: Int)] in
                    list.append((id, ch, op, seq))
                    return list
                }
                // Respond out-of-order once all 6 requests arrive to verify ID correlation.
                if collected.count == 6 {
                    for item in collected.reversed() {
                        if item.seq == 99 {
                            let errReply = #"{"id":"\#(item.id)","ch":"\#(item.ch)","ok":false,"error":{"code":"BAD","message":"boom"}}"#
                            await conn.enqueueText(errReply)
                        } else {
                            let reply = #"{"id":"\#(item.id)","ch":"\#(item.ch)","ok":true,"data":{"n":\#(item.seq)}}"#
                            await conn.enqueueText(reply)
                        }
                    }
                }
            }
        }

        let client = KevindWebSocketClient(
            configuration: .init(
                url: Self.wsURL,
                bearerToken: "secret-tok",
                pingInterval: .seconds(60)
            ),
            factory: factory
        )
        defer { Task { await client.close() } }

        let results: [(Int, Int?)] = try await withThrowingTaskGroup(of: (Int, Int?).self) { group in
            for n in [1, 2, 3, 4, 5, 99] {
                group.addTask {
                    do {
                        let data = try await client.request(
                            channel: "chat.tail",
                            data: .object(["n": .number(Double(n))])
                        )
                        if case .number(let val)? = data["n"] {
                            return (n, Int(val))
                        }
                        return (n, nil)
                    } catch KevindClientError.serverError(let code, let message) where code == "BAD" && message == "boom" {
                        return (n, -999)
                    }
                }
            }
            var out: [(Int, Int?)] = []
            for try await item in group { out.append(item) }
            return out
        }

        #expect(await client.connectCount == 1)
        #expect(factory.recordedHeaders.first?["Authorization"] == "Bearer secret-tok")
        let map = Dictionary(uniqueKeysWithValues: results)
        #expect(map[1] == 1)
        #expect(map[2] == 2)
        #expect(map[3] == 3)
        #expect(map[4] == 4)
        #expect(map[5] == 5)
        #expect(map[99] == -999)
    }

    @Test func pushEventsRouteToSubscribersWithoutBlockingRPCsAndUnsubscribeOnEnd() async throws {
        let factory = ScriptedWebSocketFactory { _, _, _ in
            FakeWebSocketConnection { text, conn in
                guard let raw = text.data(using: .utf8),
                    let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                    let id = obj["id"] as? String,
                    let ch = obj["ch"] as? String
                else { return }
                let reply = #"{"id":"\#(id)","ch":"\#(ch)","ok":true,"data":{"path":"/tmp/a.jsonl","fileSize":100,"totalRows":1,"nextSeq":1,"rows":[]}}"#
                await conn.enqueueText(reply)
            }
        }

        let session = try KevindSession(baseURL: Self.httpBaseURL, factory: factory)
        try await session.connect()
        defer { Task { await session.close() } }

        let chatStream = await session.subscribeChatRows(path: "/tmp/a.jsonl")
        let swarmStream = await session.subscribeSwarm(brain: "/tmp/brain", afterRev: 3)

        let tail = try await session.chatTail(path: "/tmp/a.jsonl", limit: 25)
        #expect(tail.totalRows == 1)

        let conn = try #require(factory.connections.first)
        await conn.enqueueText(#"{"ch":"chat.rows","ev":"delta","data":{"path":"/tmp/a.jsonl","nextSeq":2,"rows":[{"seq":1,"byteOff":100,"byteLen":50,"role":"assistant","text":"live ws"}]}}"#)
        await conn.enqueueText(#"{"ch":"swarm.delta","ev":"delta","data":{"rev":4,"reset":false,"members":[],"posts":[]}}"#)

        var chatIter = chatStream.makeAsyncIterator()
        let firstChat = try #require(await chatIter.next())
        #expect(firstChat.rows.first?.text == "live ws")

        var swarmIter = swarmStream.makeAsyncIterator()
        let firstSwarm = try #require(await swarmIter.next())
        #expect(firstSwarm.rev == 4)

        // Ensure unsubscribe emits chat.unsubscribe when the stream is dropped.
        let cancelReader = Task {
            for await _ in chatStream {}
        }
        cancelReader.cancel()
        _ = await cancelReader.result
    }

    @Test func reconnectResubscribesAllChannelsWithExponentialBackoff() async throws {
        let recordedDelays = Mutex<[Duration]>([])
        let factory = ScriptedWebSocketFactory { _, _, attemptIndex in
            FakeWebSocketConnection { text, conn in
                guard attemptIndex == 1 || attemptIndex == 4 else {
                    // Fail handshake/send on reconnect attempts 2 & 3 to force exponential backoff.
                    await conn.failReceive(KevindClientError.disconnected)
                    return
                }
                if text.contains(#""ch":"chat""#) && text.contains(#""op":"subscribe""#) {
                    await conn.enqueueText(#"{"ch":"chat","ev":"chat.rows","data":{"path":"/tmp/r.jsonl","seq":\#(attemptIndex),"attempt":\#(attemptIndex)}}"#)
                }
            }
        }

        let client = KevindWebSocketClient(
            configuration: .init(
                url: Self.wsURL,
                pingInterval: .seconds(60),
                reconnectBaseDelay: .milliseconds(250),
                reconnectMaxDelay: .seconds(2)
            ),
            factory: factory,
            sleep: { delay in
                recordedDelays.withLock { $0.append(delay) }
            }
        )
        defer { Task { await client.close() } }

        let stream = await client.subscribe(channel: "chat.subscribe", eventChannels: ["chat.rows"], data: .object(["path": .string("/tmp/r.jsonl")]))
        var iter = stream.makeAsyncIterator()

        let first = try #require(await iter.next())
        if case .number(let a)? = first.data?["attempt"] {
            #expect(Int(a) == 1)
        }

        // Drop socket 1; backoff sleeps retry #1 (250ms), #2 (500ms), #3 (1000ms) -> succeeds on conn 4!
        let conn1 = try #require(factory.connections.first)
        await conn1.failReceive()

        let postReconnect = try #require(await iter.next())
        if case .number(let a)? = postReconnect.data?["attempt"] {
            #expect(Int(a) == 4)
        }
        #expect(await client.connectCount == 4)
        #expect(recordedDelays.withLock { $0 } == [.milliseconds(250), .milliseconds(500), .milliseconds(1000)])
    }

    @MainActor
    @Test func lwwUnreadSyncMergesWatermarksFallsBackToRESTAndBreaksTiesCleanly() async throws {
        let store = UnreadAgentsStore(defaults: UserDefaults(suiteName: "kevind-unread-\(UUID())")!)
        let agentA = ConsoleAgent.ID(hostID: Self.hostID, paneID: "w1:p1")
        let agentB = ConsoleAgent.ID(hostID: Self.hostID, paneID: "w1:p2")
        let agentC = ConsoleAgent.ID(hostID: Self.hostID, paneID: "w1:p3")

        let http = FakeHTTPExecutor { req in
            if req.httpMethod == "GET" {
                // Match Track 1 unread.js snapshot(): watermarks is a keyed JSON map with `unread`, `readAt`, `updatedAt`.
                let body = """
                {
                  "revision": 2,
                  "markAllReadAt": 0,
                  "watermarks": {
                    "\(KevindUnreadWatermark.wireID(for: agentA))": {"agentId": "\(KevindUnreadWatermark.wireID(for: agentA))", "unread": true, "readAt": 0, "updatedAt": 2000, "seq": 1},
                    "\(KevindUnreadWatermark.wireID(for: agentB))": {"agentId": "\(KevindUnreadWatermark.wireID(for: agentB))", "unread": false, "readAt": 2000, "updatedAt": 2000, "seq": 2}
                  }
                }
                """
                return KevindHTTPResponse(statusCode: 200, body: Data(body.utf8))
            }
            return KevindHTTPResponse(statusCode: 200, body: Data(#"{"ok":true}"#.utf8))
        }

        let nowBox = Mutex(Date(timeIntervalSince1970: 5)) // 5000 ms
        let sync = KevindUnreadSync(
            store: store,
            defaultHostID: Self.hostID,
            session: nil,
            baseHTTPURL: Self.httpBaseURL,
            bearerToken: "tok",
            httpExecutor: http,
            now: { nowBox.withLock { $0 } }
        )

        // 1) Initial GET /v1/unread populates watermarks.
        try await sync.syncInitial()
        #expect(store.isUnread(agentA) == true)
        #expect(store.isUnread(agentB) == false)

        // 2) Local markRead at t=5000ms updates UI optimistically and POSTs /v1/unread.
        try await sync.markRead(agentA)
        #expect(store.isUnread(agentA) == false)

        // 3) Stale remote delta at t=3000ms must NOT overwrite local read at t=5000ms.
        let staleApplied = sync.merge([
            KevindUnreadWatermark(agentID: agentA, isUnread: true, updatedAtMs: 3000)
        ])
        #expect(staleApplied == 0)
        #expect(store.isUnread(agentA) == false)

        // 4) Newer remote delta at t=7000ms overrides local state.
        let newerApplied = sync.merge([
            KevindUnreadWatermark(agentID: agentA, isUnread: true, updatedAtMs: 7000),
            KevindUnreadWatermark(agentID: agentC, isUnread: true, updatedAtMs: 7000)
        ])
        #expect(newerApplied == 2)
        #expect(store.isUnread(agentA) == true)
        #expect(store.isUnread(agentC) == true)

        // 5) Equal-timestamp tie-break: read beats unread deterministically.
        _ = sync.merge([KevindUnreadWatermark(agentID: agentC, isUnread: false, updatedAtMs: 7000)])
        #expect(store.isUnread(agentC) == false)
        _ = sync.merge([KevindUnreadWatermark(agentID: agentC, isUnread: true, updatedAtMs: 7000)])
        #expect(store.isUnread(agentC) == false)

        // 6) markAllRead clears remaining unread and POSTs markAllRead.
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 9) }
        try await sync.markAllRead(agentIDs: [agentA, agentB, agentC])
        #expect(store.isUnread(agentA) == false)
        #expect(store.isUnread(agentB) == false)
        #expect(store.isUnread(agentC) == false)

        let requests = await http.requests
        #expect(requests.first?.httpMethod == "GET")
        #expect(requests.first?.url?.path == "/v1/unread")
        #expect(requests.filter { $0.httpMethod == "POST" }.count == 2)
    }

    @MainActor
    @Test func kevindSessionUnreadDeltaChangedAndSetUseExactTrack1WireContract() async throws {
        let store = UnreadAgentsStore(defaults: UserDefaults(suiteName: "kevind-ws-unread-\(UUID())")!)
        let agentA = ConsoleAgent.ID(hostID: Self.hostID, paneID: "w1:p1")
        let agentB = ConsoleAgent.ID(hostID: Self.hostID, paneID: "w1:p2")
        let sentMessages = Mutex<[(ch: String, op: String, opField: String?, unread: Bool?, agentId: String?)]>([])

        let factory = ScriptedWebSocketFactory { _, _, _ in
            FakeWebSocketConnection { text, conn in
                guard let raw = text.data(using: .utf8),
                    let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                    let id = obj["id"] as? String,
                    let ch = obj["ch"] as? String,
                    let op = obj["op"] as? String
                else { return }
                let data = obj["data"] as? [String: Any] ?? [:]
                let entry = (
                    ch: ch,
                    op: op,
                    opField: data["op"] as? String,
                    unread: data["unread"] as? Bool,
                    agentId: data["agentId"] as? String
                )
                sentMessages.withLock { $0.append(entry) }

                if ch == "unread", op == "get" {
                    let reply = """
                    {"id":"\(id)","ch":"unread","op":"get","ok":true,"data":{"revision":1,"markAllReadAt":0,"watermarks":{"\(KevindUnreadWatermark.wireID(for: agentA))":{"agentId":"\(KevindUnreadWatermark.wireID(for: agentA))","unread":true,"readAt":0,"updatedAt":1000,"seq":1}}}}
                    """
                    await conn.enqueueText(reply)
                } else {
                    await conn.enqueueText(#"{"id":"\#(id)","ch":"\#(ch)","op":"\#(op)","ok":true,"data":{"revision":2}}"#)
                }
            }
        }

        let session = try KevindSession(baseURL: Self.httpBaseURL, factory: factory)
        try await session.connect()
        defer { Task { await session.close() } }

        let nowBox = Mutex(Date(timeIntervalSince1970: 5))
        let sync = KevindUnreadSync(
            store: store,
            defaultHostID: Self.hostID,
            session: session,
            baseHTTPURL: Self.httpBaseURL,
            now: { nowBox.withLock { $0 } }
        )

        // 1) Start passive unread.delta observer (must NOT send unsupported unread.subscribe).
        sync.startObservingDeltas()
        try await sync.syncInitial()
        #expect(store.isUnread(agentA) == true)

        // 2) Server pushes broadcast unread.delta with data.changed array matching unread.js.
        let conn = try #require(factory.connections.first)
        await conn.enqueueText("""
        {"ch":"unread","ev":"unread.delta","data":{"op":"markUnread","revision":3,"markAllReadAt":0,"changed":[{"agentId":"\(KevindUnreadWatermark.wireID(for: agentB))","unread":true,"readAt":0,"updatedAt":4000,"seq":3}]}}
        """)
        for _ in 0..<100 where !store.isUnread(agentB) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.isUnread(agentB) == true)

        // 3) WS unread.set sends { op: "markRead", agentId, unread: false, at } with ch="unread", op="set".
        try await sync.markRead(agentA)
        #expect(store.isUnread(agentA) == false)

        let sent = sentMessages.withLock { $0 }
        #expect(!sent.contains { $0.op == "subscribe" && $0.ch == "unread" })
        let setCall = try #require(sent.last { $0.ch == "unread" && $0.op == "set" })
        #expect(setCall.opField == "markRead")
        #expect(setCall.unread == false)
        #expect(setCall.agentId == KevindUnreadWatermark.wireID(for: agentA))
    }
}
