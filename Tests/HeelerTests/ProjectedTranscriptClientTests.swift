import Foundation
import HeelerSSH
import Synchronization
import Testing

@testable import Heeler

@Suite("Projected transcript client & swarm consumer")
struct ProjectedTranscriptClientTests {
    private static let root = "/home/dev/.gemini/antigravity-cli"
    private static let coordinatorID = "48193a76-cd29-4463-9c08-1cf07508f016"
    private static let workerAID = "83ccc706-d98a-4c67-86d0-94f0b02dede6"
    private static let workerBID = "85fb0bbd-9028-4126-8326-a282415c0407"
    private static let baseDate = Date(timeIntervalSince1970: 1_780_000_020)

    @Test func tailPageSinceBlobAndGzipOverTransportBridge() async throws {
        let requests = Mutex<[ProjectedTranscriptClient.BridgeRequest]>([])
        let largeBlob = Data(String(repeating: "B", count: 8192).utf8)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                requests.withLock { $0.append(req) }
                switch req.path {
                case "/v1/health":
                    return .init(
                        statusCode: 200,
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"ok":true,"version":1,"pid":4242}"#.utf8)
                    )
                case "/v1/tail":
                    let json = """
                    {
                      "path": "/Users/dev/.claude/projects/demo/session.jsonl",
                      "fileSize": 52428800,
                      "totalRows": 120,
                      "nextSeq": 120,
                      "rows": [
                        {
                          "seq": 118,
                          "byteOff": 50000000,
                          "byteLen": 420,
                          "type": "user",
                          "role": "user",
                          "ts": "2026-12-03T01:00:00Z",
                          "text": "Investigate memory retention",
                          "tools": [],
                          "images": []
                        },
                        {
                          "seq": 119,
                          "byteOff": 50000420,
                          "byteLen": 1310720,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T01:00:05Z",
                          "text": "Found large base64 screenshot and tool output. \(String(repeating: "x", count: 1400))",
                          "tools": [
                            {
                              "name": "bash",
                              "summary": "cat giant.log",
                              "blob": { "offset": 50001000, "length": 8192, "bytes": 8192 }
                            }
                          ],
                          "images": [
                            {
                              "blob": { "offset": 50009192, "length": 1300000, "bytes": 1300000 }
                            }
                          ]
                        }
                      ]
                    }
                    """
                    let gz = try ProjectedGzipCodec.gzip(Data(json.utf8))
                    return .init(
                        statusCode: 200,
                        headers: ["Content-Type": "application/json", "Content-Encoding": "gzip"],
                        body: gz
                    )
                case "/v1/page":
                    let json = """
                    {
                      "path": "/Users/dev/.claude/projects/demo/session.jsonl",
                      "fileSize": 52428800,
                      "totalRows": 120,
                      "before": 118,
                      "hasMore": true,
                      "rows": [
                        {
                          "seq": 117,
                          "byteOff": 49999000,
                          "byteLen": 1000,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T00:59:50Z",
                          "text": "Older page row"
                        }
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let json = """
                    {
                      "path": "/Users/dev/.claude/projects/demo/session.jsonl",
                      "fileSize": 52429200,
                      "totalRows": 121,
                      "nextSeq": 121,
                      "reset": false,
                      "rows": [
                        {
                          "seq": 120,
                          "byteOff": 52428800,
                          "byteLen": 400,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T01:00:10Z",
                          "text": "Incremental append"
                        }
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let gz = try ProjectedGzipCodec.gzip(largeBlob)
                    return .init(
                        statusCode: 200,
                        headers: ["Content-Type": "application/octet-stream", "Content-Encoding": "gzip"],
                        body: gz
                    )
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        #expect(await client.isAvailable())
        let health = try #require(await client.health())
        #expect(health == ProjectedIndexHealth(ok: true, version: 1, pid: 4242))

        let tail = try await client.tail(path: "/Users/dev/.claude/projects/demo/session.jsonl", limit: 50)
        #expect(tail.totalRows == 120)
        #expect(tail.nextSeq == 120)
        #expect(tail.hasMore == true)
        #expect(tail.rows.count == 2)
        #expect(tail.rows[1].tools?.first?.blob == ProjectedBlobRef(offset: 50001000, length: 8192, bytes: 8192))
        #expect(tail.rows[1].images?.first?.blob == ProjectedBlobRef(offset: 50009192, length: 1300000, bytes: 1300000))

        let page = try await client.page(path: "/Users/dev/.claude/projects/demo/session.jsonl", before: 118, limit: 50)
        #expect(page.hasMore == true)
        #expect(page.before == 118)
        #expect(page.rows.map(\.seq) == [117])

        let since = try await client.since(path: "/Users/dev/.claude/projects/demo/session.jsonl", after: 119, limit: 200)
        #expect(since.reset == false)
        #expect(since.nextSeq == 121)
        #expect(since.rows.map(\.seq) == [120])

        let blob = try await client.blob(
            path: "/Users/dev/.claude/projects/demo/session.jsonl",
            offset: 50001000,
            length: 8192
        )
        #expect(blob == largeBlob)

        let captured = requests.withLock { $0 }
        #expect(captured.allSatisfy { $0.headers["Accept-Encoding"] == "gzip" })
    }

    @Test func healthUnavailableTriggersGracefulFallbackAndRecoversAfterInvalidation() async throws {
        let shouldFail = Mutex(true)
        let callCount = Mutex(0)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                callCount.withLock { $0 += 1 }
                if shouldFail.withLock({ $0 }) {
                    return .init(statusCode: 503, body: Data("unavailable".utf8))
                }
                if req.path == "/v1/health" {
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":99}"#.utf8))
                }
                return .init(
                    statusCode: 200,
                    body: Data(#"{"path":"/tmp/a.jsonl","fileSize":10,"totalRows":1,"nextSeq":1,"rows":[]}"#.utf8)
                )
            },
            configuration: .init(negativeHealthTTL: 60)
        )

        #expect(await client.isAvailable() == false)
        #expect(await client.tailIfAvailable(path: "/tmp/a.jsonl") == nil)
        #expect(await client.pageIfAvailable(path: "/tmp/a.jsonl", before: 1) == nil)
        #expect(await client.sinceIfAvailable(path: "/tmp/a.jsonl", after: 0) == nil)
        #expect(await client.blobIfAvailable(path: "/tmp/a.jsonl", offset: 0, length: 10) == nil)
        #expect(await client.swarmIfAvailable(brain: "/tmp/brain", afterRev: 0) == nil)
        // Negative health cache prevents hammering /v1/health while TTL has not elapsed.
        #expect(callCount.withLock { $0 } == 1)

        shouldFail.withLock { $0 = false }
        await client.invalidateHealth()
        let tail = try #require(await client.tailIfAvailable(path: "/tmp/a.jsonl"))
        #expect(tail.totalRows == 1)
    }

    @Test func httpOverSocketBridgeParsesChunkedAndGzippedHTTP1Response() async throws {
        let payloadJSON = """
        {"path":"/tmp/t.jsonl","fileSize":4096,"totalRows":2,"nextSeq":2,"rows":[{"seq":0,"byteOff":0,"byteLen":100,"role":"user","text":"hi \(String(repeating: "z", count: 1200))"}]}
        """
        let gzPayload = try ProjectedGzipCodec.gzip(Data(payloadJSON.utf8))
        let rawRequests = Mutex<[String]>([])

        let client = ProjectedTranscriptClient(
            transport: .httpOverSocketBridge(bearerToken: "tok-123") { raw in
                rawRequests.withLock { $0.append(String(decoding: raw, as: UTF8.self)) }
                let part1 = gzPayload.prefix(40)
                let part2 = gzPayload.dropFirst(40)
                var response = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n"
                        .utf8
                )
                response.append(Data("\(String(part1.count, radix: 16))\r\n".utf8))
                response.append(part1)
                response.append(Data("\r\n\(String(part2.count, radix: 16))\r\n".utf8))
                response.append(part2)
                response.append(Data("\r\n0\r\n\r\n".utf8))
                return response
            }
        )

        let tail = try await client.tail(path: "/tmp/t.jsonl", limit: 25)
        #expect(tail.totalRows == 2)
        #expect(tail.rows.count == 1)
        let sent = try #require(rawRequests.withLock { $0.first })
        #expect(sent.contains("GET /v1/tail?path=/tmp/t.jsonl&limit=25 HTTP/1.1"))
        #expect(sent.contains("Accept-Encoding: gzip"))
        #expect(sent.contains("Authorization: Bearer tok-123"))
    }

    @Test func urlSessionHTTPTransportSendsQueryAndBearerToken() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProjectedHTTPProtocol.self]
        let session = URLSession(configuration: config)
        MockProjectedHTTPProtocol.seenRequests.withLock { $0.removeAll() }

        let baseURL = try #require(URL(string: "http://127.0.0.1:49152"))
        let client = ProjectedTranscriptClient(baseURL: baseURL, session: session, bearerToken: "secret")

        let since = try await client.since(path: "/Users/dev/.claude/a.jsonl", after: 5, limit: 100)
        #expect(since.reset == true)
        #expect(since.nextSeq == 0)

        let recorded = try #require(MockProjectedHTTPProtocol.seenRequests.withLock { $0.first })
        #expect(recorded.url?.path == "/v1/since")
        #expect(recorded.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(recorded.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")
    }

    @Test func blobRejectsRequestsExceedingSixteenMegabytes() async throws {
        let client = ProjectedTranscriptClient(
            transport: .bridge { _ in Issue.record("Should not issue transport request"); return .init(statusCode: 500, body: Data()) }
        )
        do {
            _ = try await client.blob(path: "/tmp/x.jsonl", offset: 0, length: (16 * 1024 * 1024) + 1)
            Issue.record("Expected blobTooLarge")
        } catch let error as ProjectedTranscriptClientError {
            #expect(error == .blobTooLarge((16 * 1024 * 1024) + 1))
        }
    }

    @Test func agySwarmFollowerUsesProjectedEndpointWithZeroSFTPAndFallsBackGracefully() async throws {
        let files = VirtualHostFiles()
        let swarmDir = "\(Self.root)/brain/\(Self.coordinatorID)/.system_generated/swarm"
        await files.write(#"{"title":"SFTP Fallback","members":{}}"#, at: "\(swarmDir)/members.json")

        let pollCallRevs = Mutex<[Int]>([])
        let shouldDropProjected = Mutex(false)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                if shouldDropProjected.withLock({ $0 }) {
                    return .init(statusCode: 503, body: Data())
                }
                if req.path == "/v1/health" {
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":7}"#.utf8))
                }
                guard req.path == "/v1/swarm" else {
                    return .init(statusCode: 404, body: Data())
                }
                let afterRev = URLComponents(string: req.pathAndQuery)?
                    .queryItems?.first(where: { $0.name == "afterRev" })?
                    .value.flatMap(Int.init) ?? 0
                pollCallRevs.withLock { $0.append(afterRev) }

                let payload: String
                if afterRev == 0 {
                    payload = """
                    {
                      "brain": "\(Self.root)/brain/\(Self.coordinatorID)",
                      "swarmDir": "\(swarmDir)",
                      "title": "10x Perf Swarm",
                      "rev": 3,
                      "reset": true,
                      "head": 2,
                      "members": [
                        {
                          "name": "coordinator",
                          "conversationId": "\(Self.coordinatorID)",
                          "role": "coordinator",
                          "model": "gemini-4-neon-high",
                          "workspaceMode": "inherit",
                          "wakeMode": "anything",
                          "status": "waiting",
                          "isKilled": false,
                          "isStuck": false,
                          "steps": 4,
                          "posts": 1,
                          "unread": 0,
                          "lastReadSeq": 2,
                          "lastPostSeq": 1,
                          "channels": ["main"]
                        },
                        {
                          "name": "worker-a",
                          "conversationId": "\(Self.workerAID)",
                          "role": "worker",
                          "model": "gemini-4-hydrogen-high",
                          "workspaceMode": "branch",
                          "wakeMode": "mentions",
                          "status": "working",
                          "isKilled": false,
                          "isStuck": false,
                          "steps": 12,
                          "posts": 1,
                          "unread": 0,
                          "lastReadSeq": 2,
                          "lastPostSeq": 2,
                          "activity": "Indexing transcript",
                          "channels": ["main"]
                        }
                      ],
                      "channels": [{"name": "perf", "topic": "Speedups", "createdBy": "coordinator", "isArchived": false}],
                      "posts": [
                        {"seq": 1, "rev": 1, "agent": "coordinator", "text": "@worker-a Build index.", "time": "2026-12-03 01:00:00", "kind": "brief", "channel": "main"},
                        {"seq": 2, "rev": 3, "agent": "worker-a", "text": "@coordinator [done] Index ready.", "time": "2026-12-03 01:05:00", "channel": "perf"}
                      ],
                      "overview": {"headline": "Index active", "phase": {"label": "Build", "index": 1, "total": 2}}
                    }
                    """
                } else {
                    payload = """
                    {
                      "brain": "\(Self.root)/brain/\(Self.coordinatorID)",
                      "title": "10x Perf Swarm",
                      "rev": 4,
                      "reset": false,
                      "head": 3,
                      "members": [
                        {
                          "name": "coordinator",
                          "conversationId": "\(Self.coordinatorID)",
                          "role": "coordinator",
                          "status": "waiting",
                          "isKilled": false
                        },
                        {
                          "name": "worker-a",
                          "conversationId": "\(Self.workerAID)",
                          "role": "worker",
                          "status": "waiting",
                          "isKilled": false,
                          "steps": 14,
                          "posts": 2
                        }
                      ],
                      "posts": [
                        {"seq": 3, "rev": 4, "agent": "worker-a", "text": "@coordinator Verified.", "time": "2026-12-03 01:06:00", "channel": "main"}
                      ]
                    }
                    """
                }
                return .init(statusCode: 200, body: Data(payload.utf8))
            },
            configuration: .init(negativeHealthTTL: 60)
        )

        var follower = AgySwarmFollower()
        let fetcher = AgySwarmFollower.projectedFetcher(using: client)

        let snap1 = try #require(
            await follower.poll(
                root: Self.root,
                coordinatorID: Self.coordinatorID,
                hasSwarmHint: true,
                files: files.hostFiles(),
                at: Self.baseDate,
                isCancellation: { _ in false },
                projectedSwarm: fetcher
            )
        )
        #expect(snap1.title == "10x Perf Swarm")
        #expect(snap1.postCount == 2)
        #expect(snap1.overview?.headline == "Index active")
        #expect(snap1.members.first(where: { $0.name == "worker-a" })?.activity == "Indexing transcript")
        #expect(await files.statuses.isEmpty)
        #expect(await files.reads.isEmpty)

        let snap2 = try #require(
            await follower.poll(
                root: Self.root,
                coordinatorID: Self.coordinatorID,
                hasSwarmHint: true,
                files: files.hostFiles(),
                at: Self.baseDate.addingTimeInterval(1),
                isCancellation: { _ in false },
                projectedSwarm: fetcher
            )
        )
        #expect(pollCallRevs.withLock { $0 } == [0, 3])
        #expect(snap2.postCount == 3)
        #expect(snap2.boardPosts.map(\.seq) == [1, 2, 3])
        #expect(snap2.boardRevision > snap1.boardRevision)
        #expect(await files.statuses.isEmpty)

        // When projected endpoint becomes unavailable, follower falls back to SFTP cleanly.
        shouldDropProjected.withLock { $0 = true }
        await client.invalidateHealth()
        let fallback = try #require(
            await follower.poll(
                root: Self.root,
                coordinatorID: Self.coordinatorID,
                hasSwarmHint: true,
                files: files.hostFiles(),
                at: Self.baseDate.addingTimeInterval(2),
                isCancellation: { _ in false },
                projectedSwarm: fetcher
            )
        )
        #expect(fallback.title == "SFTP Fallback")
        #expect(!(await files.statuses.isEmpty))
    }

    @Test func agySwarmFollowerDeduplicatesPathsAndPrioritizesActiveMembersOverIdle() async throws {
        let files = VirtualHostFiles()
        let swarmDir = "\(Self.root)/brain/\(Self.coordinatorID)/.system_generated/swarm"
        let sharedTranscript = "\(Self.root)/brain/\(Self.workerAID)/.system_generated/logs/transcript.jsonl"
        let activeTranscript = "\(Self.root)/brain/\(Self.workerBID)/.system_generated/logs/transcript.jsonl"

        // Worker A1 and A2 share conversation_id (duplicate transcript path); Worker B is active.
        await files.write(
            """
            {
              "title": "Dedup Test",
              "members": {
                "worker-a1": { "conversation_id": "\(Self.workerAID)", "role": "worker", "wake_mode": "mentions" },
                "worker-a2": { "conversation_id": "\(Self.workerAID)", "role": "worker", "wake_mode": "mentions" },
                "worker-b": { "conversation_id": "\(Self.workerBID)", "role": "worker", "wake_mode": "mentions" }
              }
            }
            """,
            at: "\(swarmDir)/members.json"
        )
        await files.write(
            #"{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}"# + "\n",
            at: sharedTranscript
        )
        await files.write(
            #"{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/a\""}}]}"# + "\n",
            at: activeTranscript
        )

        var follower = AgySwarmFollower()
        var limits = AgySwarmFollower.Limits()
        limits.membersPerCall = 2
        limits.idleSideFileInterval = 20

        // Poll 1: worker-a1 and worker-b should both be read (deduped so worker-a2 does NOT consume a slot).
        let snap1 = try #require(
            await follower.poll(
                root: Self.root,
                coordinatorID: Self.coordinatorID,
                hasSwarmHint: true,
                files: files.hostFiles(),
                limits: limits,
                at: Self.baseDate,
                isCancellation: { _ in false }
            )
        )
        #expect(snap1.members.count == 3)
        let sharedReadsPoll1 = await files.reads.filter { $0.path == sharedTranscript }.count
        let activeReadsPoll1 = await files.reads.filter { $0.path == activeTranscript }.count
        #expect(sharedReadsPoll1 == 1)
        #expect(activeReadsPoll1 == 1)

        // Poll 2 (1s later): worker-a1/a2 are caught up & idle (backed off 20s), while active worker-b advances.
        await files.write(
            #"{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/a\""}}]}"#
                + "\n"
                + #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/b\""}}]}"#
                + "\n",
            at: activeTranscript
        )
        let snap2 = try #require(
            await follower.poll(
                root: Self.root,
                coordinatorID: Self.coordinatorID,
                hasSwarmHint: true,
                files: files.hostFiles(),
                limits: limits,
                at: Self.baseDate.addingTimeInterval(1),
                isCancellation: { _ in false }
            )
        )
        #expect(snap2.members.first(where: { $0.name == "worker-b" })?.steps == 2)
        // Shared idle transcript stayed backed off (not re-read on poll 2).
        #expect(await files.reads.filter { $0.path == sharedTranscript }.count == 1)
    }

    @Test func truncatedContentLengthThrowsInvalidResponseInsteadOfReturningPartialBody() async throws {
        let client = ProjectedTranscriptClient(
            transport: .httpOverSocketBridge { _ in
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 200\r\n\r\n"
                let truncatedBody = #"{"ok":true"#
                return Data((headers + truncatedBody).utf8)
            }
        )

        do {
            _ = try await client.tail(path: "/tmp/t.jsonl")
            Issue.record("Expected invalidResponse for truncated HTTP body")
        } catch ProjectedTranscriptClientError.invalidResponse {
            // Expected
        }
    }

    @Test func nextAfterCursorAdvancesFromRowsLastSeqOrNextSeqMinusOne() throws {
        let tailWithRows = ProjectedTailResponse(
            path: "/tmp/t.jsonl",
            fileSize: 2048,
            totalRows: 10,
            nextSeq: 10,
            rows: [
                ProjectedTranscriptRow(
                    seq: 8, byteOff: 1000, byteLen: 100,
                    type: "user", role: "user", ts: nil, text: "a", tools: nil, images: nil
                ),
                ProjectedTranscriptRow(
                    seq: 9, byteOff: 1100, byteLen: 100,
                    type: "assistant", role: "assistant", ts: nil, text: "b", tools: nil, images: nil
                )
            ]
        )
        #expect(tailWithRows.nextAfterCursor == 9)

        let emptyTail = ProjectedTailResponse(
            path: "/tmp/t.jsonl",
            fileSize: 0,
            totalRows: 0,
            nextSeq: 0,
            rows: []
        )
        #expect(emptyTail.nextAfterCursor == -1)

        let emptySinceAtTotal = ProjectedSinceResponse(
            path: "/tmp/t.jsonl",
            fileSize: 2048,
            totalRows: 10,
            nextSeq: 10,
            reset: false,
            rows: []
        )
        #expect(emptySinceAtTotal.nextAfterCursor == 9)

        #expect(
            ProjectedTranscriptClient.isCompleteHTTP1Response(
                Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n{".utf8)
            ) == false
        )
        #expect(
            ProjectedTranscriptClient.isCompleteHTTP1Response(
                Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n{ok}".utf8)
            ) == true
        )
        #expect(
            ProjectedTranscriptClient.isCompleteHTTP1Response(
                Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n".utf8)
            ) == false
        )
        #expect(
            ProjectedTranscriptClient.isCompleteHTTP1Response(
                Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n".utf8)
            ) == true
        )
    }

    @Test func swarmMetaHashElisionRehydratesCachedMetadata() async throws {
        let queries = Mutex<[String]>([])
        let client = ProjectedTranscriptClient(
            transport: .bridge { request in
                queries.withLock { $0.append(request.pathAndQuery) }
                if request.pathAndQuery.contains("metaHash=abc123") {
                    let body = Data(
                        #"{"brain":"/b","swarmDir":"/b/s","rev":4,"reset":false,"head":2,"posts":[{"seq":2,"rev":4,"agent":"worker","text":"done"}],"metaHash":"abc123","metaUnchanged":true}"#
                            .utf8
                    )
                    return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: body)
                }
                let body = Data(
                    #"{"brain":"/b","swarmDir":"/b/s","title":"Swarm Title","rev":3,"reset":false,"head":1,"members":[{"name":"worker","conversationId":"conv-1","status":"working"}],"channels":[{"name":"main"}],"posts":[{"seq":1,"rev":3,"agent":"worker","text":"hi"}],"metaHash":"abc123"}"#
                        .utf8
                )
                return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: body)
            }
        )

        let first = try await client.swarm(brain: "/b", afterRev: 0)
        #expect(first.title == "Swarm Title")
        #expect(first.members.map(\.name) == ["worker"])

        let second = try await client.swarm(brain: "/b", afterRev: 3)
        #expect(queries.withLock { $0.last }?.contains("metaHash=abc123") == true)
        #expect(second.title == "Swarm Title")
        #expect(second.members.map(\.name) == ["worker"])
        #expect(second.channels?.map(\.name) == ["main"])
        #expect(second.posts.map(\.seq) == [2])
        #expect(second.metaUnchanged == false)
    }

    @Test func channelPoolReusesKeepAliveChannelAndRetriesOnceOnEOF() async throws {
        final class FakeAPIChannel: HeelerSSHAPIChannel, @unchecked Sendable {
            private let lock = Mutex<(responses: [Data?], writes: Int, closed: Bool)>(([], 0, false))
            init(responses: [Data?]) {
                lock.withLock { $0.responses = responses }
            }
            var writeCount: Int { lock.withLock { $0.writes } }
            func write(_ data: Data, timeout: Duration) async throws {
                lock.withLock { $0.writes += 1 }
            }
            func read(maximumBytes: Int, timeout: Duration) async throws -> Data? {
                lock.withLock { state in
                    guard !state.responses.isEmpty else { return nil }
                    return state.responses.removeFirst()
                }
            }
            func close(timeout: Duration) async throws {
                lock.withLock { $0.closed = true }
            }
        }

        final class FakeSocketHost: TranscriptIndexSocketHost, @unchecked Sendable {
            private let state = Mutex<(opens: Int, queue: [FakeAPIChannel])>((0, []))
            init(channels: [FakeAPIChannel]) {
                state.withLock { $0.queue = channels }
            }
            var openCount: Int { state.withLock { $0.opens } }
            func openTranscriptIndexChannel(socketPath: String) async throws -> any HeelerSSHAPIChannel {
                state.withLock { s in
                    s.opens += 1
                    return s.queue.removeFirst()
                }
            }
        }

        let ok1 = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let ok2 = Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n{ok}".utf8)
        let ok3 = Data("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n[3]".utf8)
        // First channel serves 2 keep-alive responses, then returns EOF on 3rd request.
        let ch1 = FakeAPIChannel(responses: [ok1, ok2, nil])
        let ch2 = FakeAPIChannel(responses: [ok3])
        let host = FakeSocketHost(channels: [ch1, ch2])
        let pool = TranscriptIndexChannelPool()

        let req = Data("GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".utf8)
        let r1 = try await pool.exchange(req, socketPath: "/tmp/t.sock", over: host)
        let r2 = try await pool.exchange(req, socketPath: "/tmp/t.sock", over: host)
        #expect(r1 == ok1)
        #expect(r2 == ok2)
        #expect(host.openCount == 1)
        #expect(ch1.writeCount == 2)

        // Third request hits EOF on ch1 and retries transparently on ch2.
        let r3 = try await pool.exchange(req, socketPath: "/tmp/t.sock", over: host)
        #expect(r3 == ok3)
        #expect(host.openCount == 2)
    }

    @Test func codexProjectedSourceHydratesRolloutLinesWithZeroSFTPReads() async throws {
        let threadID = "0194b1d2-9c2a-7b30-9f4e-123456789abc"
        let rolloutPath = "/tmp/dev/.codex/sessions/2026/12/06/rollout-2026-12-06T01-00-00-\(threadID).jsonl"
        let line0 = #"{"timestamp":"2026-12-06T01:00:00Z","type":"session_meta","payload":{"id":"\#(threadID)","cwd":"/tmp/dev/proj"}}"#
        let line1 = #"{"timestamp":"2026-12-06T01:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"Explain the build"}}"#
        let line2 = #"{"timestamp":"2026-12-06T01:00:02Z","type":"event_msg","payload":{"type":"agent_message","message":"The build uses XcodeGen."}}"#
        let rawText = "\(line0)\n\(line1)\n\(line2)\n"
        let rawData = Data(rawText.utf8)

        let off0 = 0
        let len0 = line0.utf8.count
        let off1 = off0 + len0 + 1
        let len1 = line1.utf8.count
        let off2 = off1 + len1 + 1
        let len2 = line2.utf8.count

        let files = VirtualHostFiles()
        let blobCount = Mutex(0)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":77}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(rolloutPath)",
                      "fileSize": \(rawData.count),
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": \(off0), "byteLen": \(len0), "type": "session_meta", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(off1), "byteLen": \(len1), "type": "event_msg", "role": "system", "ts": "2026-12-06T01:00:01Z", "text": ""},
                        {"seq": 2, "byteOff": \(off2), "byteLen": \(len2), "type": "event_msg", "role": "system", "ts": "2026-12-06T01:00:02Z", "text": ""}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    blobCount.withLock { $0 += 1 }
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                    let length = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    let end = min(rawData.count, offset + length)
                    let slice = offset < end ? Data(rawData[offset..<end]) : Data()
                    return .init(statusCode: 200, body: slice)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .codex,
            sessionID: threadID,
            cachedPathHint: rolloutPath,
            client: client
        )
        let lines = try #require(try await source.open(files.hostFiles()))
        #expect(source.isUsingProjectedIndex)
        #expect(blobCount.withLock { $0 } == 1)
        #expect(await files.reads.isEmpty)
        #expect(await files.statuses.isEmpty)

        var reducer = CodexRolloutReducer(rolloutID: threadID)
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(activity: .idle))
        #expect(transcript.entries.count == 2)
        if case .user(let user) = transcript.entries[0].content {
            #expect(user.text == "Explain the build")
        } else {
            Issue.record("Expected user entry")
        }
        if case .assistant(let assistant) = transcript.entries[1].content {
            #expect(assistant.text == "The build uses XcodeGen.")
        } else {
            Issue.record("Expected assistant entry")
        }
    }

    @Test func ompProjectedSourceHydratesTreeLinesAndFallsBackToSFTPOn403() async throws {
        let sessionID = "11111111-2222-3333-4444-555555555555"
        let sessionPath = "/tmp/dev/.omp/agent/sessions/--tmp-dev-proj--/2026-12-06_\(sessionID).jsonl"
        let line0 = #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-12-06T01:00:00Z","cwd":"/tmp/dev/proj"}"#
        let line1 = #"{"type":"message","id":"m1","parentId":null,"timestamp":"2026-12-06T01:00:01Z","message":{"role":"user","content":[{"type":"text","text":"Check omp"}]}}"#
        let line2 = #"{"type":"message","id":"m2","parentId":"m1","timestamp":"2026-12-06T01:00:02Z","message":{"role":"assistant","content":[{"type":"text","text":"OMP looks good."}],"stopReason":"stop"}}"#
        let rawText = "\(line0)\n\(line1)\n\(line2)\n"
        let rawData = Data(rawText.utf8)

        let off0 = 0
        let len0 = line0.utf8.count
        let off1 = off0 + len0 + 1
        let len1 = line1.utf8.count
        let off2 = off1 + len1 + 1
        let len2 = line2.utf8.count

        // 1. Projected path with helper supporting .omp
        let filesProjected = VirtualHostFiles()
        let projectedClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":88}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(sessionPath)",
                      "fileSize": \(rawData.count),
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": \(off0), "byteLen": \(len0), "type": "session", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(off1), "byteLen": \(len1), "type": "message", "role": "user", "ts": "2026-12-06T01:00:01Z", "text": "Check omp"},
                        {"seq": 2, "byteOff": \(off2), "byteLen": \(len2), "type": "message", "role": "assistant", "ts": "2026-12-06T01:00:02Z", "text": "OMP looks good."}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                    let length = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    let end = min(rawData.count, offset + length)
                    return .init(statusCode: 200, body: offset < end ? Data(rawData[offset..<end]) : Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var projectedSource = ProjectedTranscriptSource(
            program: .omp,
            sessionID: sessionPath,
            explicitPath: sessionPath,
            client: projectedClient
        )
        let projectedLines = try #require(try await projectedSource.open(filesProjected.hostFiles()))
        #expect(projectedSource.isUsingProjectedIndex)
        #expect(PiTranscriptLocator.sessionID(inHead: projectedSource.head ?? Data()) == sessionID)
        #expect(await filesProjected.reads.isEmpty)

        var reducer = PiTranscriptReducer(program: .omp)
        reducer.append(projectedLines)
        let transcript = reducer.transcript(ChatProjectionContext(activity: .idle))
        #expect(transcript.entries.count == 2)
        if case .user(let user) = transcript.entries[0].content {
            #expect(user.text == "Check omp")
        } else {
            Issue.record("Expected user entry")
        }
        if case .assistant(let assistant) = transcript.entries[1].content {
            #expect(assistant.text == "OMP looks good.")
        } else {
            Issue.record("Expected assistant entry")
        }

        // 2. Older helper returning HTTP 403 for ~/.omp gracefully falls back to SFTP
        let filesFallback = VirtualHostFiles()
        await filesFallback.write(rawText, at: sessionPath)
        let legacyHelperClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                if req.path == "/v1/health" {
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":89}"#.utf8))
                }
                return .init(
                    statusCode: 403,
                    body: Data(#"{"error":"path is outside allowed transcript roots"}"#.utf8)
                )
            }
        )

        var fallbackSource = ProjectedTranscriptSource(
            program: .omp,
            sessionID: sessionPath,
            explicitPath: sessionPath,
            client: legacyHelperClient
        )
        let fallbackLines = try #require(try await fallbackSource.open(filesFallback.hostFiles()))
        #expect(!fallbackSource.isUsingProjectedIndex)
        #expect(!(await filesFallback.reads.isEmpty))

        var fallbackReducer = PiTranscriptReducer(program: .omp)
        fallbackReducer.append(fallbackLines)
        let fallbackTranscript = fallbackReducer.transcript(ChatProjectionContext(activity: .idle))
        #expect(fallbackTranscript.entries.count == 2)
    }

    @Test func ompOversizedRowPreservesNativeTreeAncestryViaTruncatedPrefix() async throws {
        let sessionID = "33333333-4444-5555-6666-777777777777"
        let sessionPath = "/tmp/dev/.omp/agent/sessions/--tmp-dev-proj--/2026-12-06_\(sessionID).jsonl"
        let line0 = #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-12-06T01:00:00Z","cwd":"/tmp/dev/proj"}"#
        let line1 = #"{"type":"message","id":"m1","parentId":null,"timestamp":"2026-12-06T01:00:01Z","message":{"role":"user","content":[{"type":"text","text":"First turn question"}]}}"#
        let hugeBlob = String(repeating: "A", count: 600_000)
        let line2 = #"{"type":"message","id":"m2","parentId":"m1","timestamp":"2026-12-06T01:00:02Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(hugeBlob)"}],"stopReason":"stop"}}"#
        let line3 = #"{"type":"message","id":"m3","parentId":"m2","timestamp":"2026-12-06T01:00:03Z","message":{"role":"user","content":[{"type":"text","text":"Follow-up after huge turn"}]}}"#
        let rawData = Data("\(line0)\n\(line1)\n\(line2)\n\(line3)\n".utf8)

        let off0 = 0
        let len0 = line0.utf8.count
        let off1 = off0 + len0 + 1
        let len1 = line1.utf8.count
        let off2 = off1 + len1 + 1
        let len2 = line2.utf8.count
        let off3 = off2 + len2 + 1
        let len3 = line3.utf8.count

        let maxBlobRequested = Mutex(0)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":90}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(sessionPath)",
                      "fileSize": \(rawData.count),
                      "totalRows": 4,
                      "nextSeq": 4,
                      "rows": [
                        {"seq": 0, "byteOff": \(off0), "byteLen": \(len0), "type": "session", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(off1), "byteLen": \(len1), "type": "message", "role": "user", "ts": "2026-12-06T01:00:01Z", "text": "First turn question"},
                        {"seq": 2, "byteOff": \(off2), "byteLen": \(len2), "type": "message", "role": "assistant", "ts": "2026-12-06T01:00:02Z", "text": ""},
                        {"seq": 3, "byteOff": \(off3), "byteLen": \(len3), "type": "message", "role": "user", "ts": "2026-12-06T01:00:03Z", "text": "Follow-up after huge turn"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                    let length = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    maxBlobRequested.withLock { $0 = max($0, length) }
                    let end = min(rawData.count, offset + length)
                    return .init(statusCode: 200, body: offset < end ? Data(rawData[offset..<end]) : Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .omp, sessionID: sessionPath, explicitPath: sessionPath, client: client)
        let lines = try #require(try await source.open(VirtualHostFiles().hostFiles()))
        #expect(source.isUsingProjectedIndex)
        // Never downloaded the full 600 KB oversized line.
        #expect(maxBlobRequested.withLock { $0 } < 64_000)
        #expect(lines[2].isTruncated)

        var reducer = PiTranscriptReducer(program: .omp)
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(activity: .idle))
        let userTexts = transcript.entries.compactMap { entry -> String? in
            if case .user(let user) = entry.content { return user.text }
            return nil
        }
        // Native m2 id/parentId was preserved from prefix so m1 before the huge turn is intact.
        #expect(userTexts == ["First turn question", "Follow-up after huge turn"])
    }

    @Test func codexAndOmpFallBackToSFTPWhenBlobHydrationFails() async throws {
        let codexID = "0194b1d2-9c2a-7b30-9f4e-abcdefabcdef"
        let codexPath = "/tmp/dev/.codex/archived_sessions/rollout-2026-12-06T01-00-00-\(codexID).jsonl"
        let line0 = #"{"timestamp":"2026-12-06T01:00:00Z","type":"session_meta","payload":{"id":"\#(codexID)","cwd":"/tmp/dev/proj"}}"#
        let line1 = #"{"timestamp":"2026-12-06T01:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"Real Codex prompt"}}"#
        let line2 = #"{"timestamp":"2026-12-06T01:00:02Z","type":"event_msg","payload":{"type":"agent_message","message":"Real Codex reply"}}"#
        let rawCodex = "\(line0)\n\(line1)\n\(line2)\n"

        let files = VirtualHostFiles()
        await files.write(rawCodex, at: codexPath)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":91}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(codexPath)",
                      "fileSize": \(rawCodex.utf8.count),
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(line0.utf8.count), "type": "session_meta", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(line0.utf8.count + 1), "byteLen": \(line1.utf8.count), "type": "event_msg", "role": "system", "ts": "2026-12-06T01:00:01Z", "text": ""},
                        {"seq": 2, "byteOff": \(line0.utf8.count + line1.utf8.count + 2), "byteLen": \(line2.utf8.count), "type": "event_msg", "role": "system", "ts": "2026-12-06T01:00:02Z", "text": ""}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    // Blob endpoint unavailable: must fall back to SFTP via CodexTranscriptLocator.
                    return .init(statusCode: 500, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .codex,
            sessionID: codexID,
            transcriptRoot: "/tmp/dev/.codex",
            cachedPathHint: codexPath,
            client: client
        )
        let lines = try #require(try await source.open(files.hostFiles()))
        #expect(!source.isUsingProjectedIndex)
        var reducer = CodexRolloutReducer(rolloutID: codexID)
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(activity: .idle))
        #expect(transcript.entries.count == 2)
        if case .user(let user) = transcript.entries[0].content {
            #expect(user.text == "Real Codex prompt")
        } else {
            Issue.record("Expected real Codex user message from SFTP fallback")
        }
    }

    @Test func loadOlder404SwitchesPathToSFTPWithoutDisablingClientForOtherSessions() async throws {
        let pathA = "/tmp/dev/.claude/projects/demo/session-a.jsonl"
        let pathB = "/tmp/dev/.claude/projects/demo/session-b.jsonl"
        let rawA = """
        {"uuid":"u1","parentUuid":null,"type":"user","message":{"role":"user","content":[{"type":"text","text":"Older msg"}]}}
        {"uuid":"u2","parentUuid":"u1","type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Latest msg"}]}}
        """ + "\n"

        let files = VirtualHostFiles()
        await files.write(rawA, at: pathA)
        let tailCallsA = Mutex(0)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                let pathParam = req.queryItems.first(where: { $0.name == "path" })?.value ?? ""
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":92}"#.utf8))
                case "/v1/tail":
                    if pathParam == pathA {
                        tailCallsA.withLock { $0 += 1 }
                        let json = """
                        {
                          "path": "\(pathA)",
                          "fileSize": \(rawA.utf8.count),
                          "totalRows": 5,
                          "nextSeq": 5,
                          "rows": [
                            {"seq": 4, "byteOff": 120, "byteLen": 100, "type": "assistant", "role": "assistant", "ts": "2026-12-06T01:00:02Z", "text": "Latest msg"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    let json = """
                    {
                      "path": "\(pathB)",
                      "fileSize": 100,
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "ts": "2026-12-06T01:00:00Z", "text": "Session B"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    return .init(statusCode: 404, body: Data(#"{"error":"page missing"}"#.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var sourceA = ProjectedTranscriptSource(
            program: .claude, sessionID: "session-a", explicitPath: pathA, client: client)
        _ = try #require(try await sourceA.open(files.hostFiles()))
        #expect(sourceA.isUsingProjectedIndex)
        #expect(tailCallsA.withLock { $0 } == 1)

        let page = try await sourceA.loadOlder(files.hostFiles(), length: nil, limit: nil)
        #expect(page == .rewritten)
        // Client stays available for other sessions on the same Host.
        #expect(await client.isAvailable())

        var sourceB = ProjectedTranscriptSource(
            program: .claude, sessionID: "session-b", explicitPath: pathB, client: client)
        _ = try #require(try await sourceB.open(VirtualHostFiles().hostFiles()))
        #expect(sourceB.isUsingProjectedIndex)

        // Reopening path A (as ChatConversationEngine does after .rewritten) switches directly to SFTP without calling /v1/tail again.
        var reopenedA = ProjectedTranscriptSource(
            program: .claude, sessionID: "session-a", explicitPath: pathA, client: client)
        _ = try #require(try await reopenedA.open(files.hostFiles()))
        #expect(!reopenedA.isUsingProjectedIndex)
        #expect(tailCallsA.withLock { $0 } == 1)

        // A distinct client has a fresh identity and does not inherit path A's SFTP fallback mark.
        let freshTailCalls = Mutex(0)
        let freshClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":93}"#.utf8))
                case "/v1/tail":
                    freshTailCalls.withLock { $0 += 1 }
                    let json = """
                    {
                      "path": "\(pathA)",
                      "fileSize": \(rawA.utf8.count),
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "ts": "2026-12-06T01:00:00Z", "text": "Fresh client"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        #expect(freshClient.identity != client.identity)
        var freshSource = ProjectedTranscriptSource(
            program: .claude, sessionID: "session-a", explicitPath: pathA, client: freshClient)
        _ = try #require(try await freshSource.open(files.hostFiles()))
        #expect(freshSource.isUsingProjectedIndex)
        #expect(freshTailCalls.withLock { $0 } == 1)
    }

    @Test func markedCachedPathThatMovedRelocatesAfresh() async throws {
        let sessionID = "44444444-5555-6666-7777-888888888888"
        let stalePath = "/tmp/dev/.claude/projects/-tmp-old/\(sessionID).jsonl"
        let movedPath = "/tmp/dev/.claude/projects/-tmp-new/\(sessionID).jsonl"
        let movedContent = """
        {"uuid":"u1","parentUuid":null,"type":"user","message":{"role":"user","content":[{"type":"text","text":"Moved session"}]}}
        """ + "\n"

        let files = VirtualHostFiles()
        await files.write(movedContent, at: movedPath)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                let pathParam = req.queryItems.first(where: { $0.name == "path" })?.value ?? ""
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":93}"#.utf8))
                case "/v1/tail":
                    if pathParam == stalePath {
                        return .init(statusCode: 403, body: Data(#"{"error":"forbidden"}"#.utf8))
                    }
                    let json = """
                    {
                      "path": "\(movedPath)",
                      "fileSize": \(movedContent.utf8.count),
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(movedContent.utf8.count - 1), "type": "user", "role": "user", "ts": "2026-12-06T01:00:00Z", "text": "Moved session"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        // First open marks stalePath on 403; since stalePath is missing on SFTP too,
        // non-explicit cachedPathHint locates movedPath afresh and opens in projected mode.
        var source1 = ProjectedTranscriptSource(
            program: .claude,
            sessionID: sessionID,
            directories: ["/tmp/new"],
            transcriptRoot: "/tmp/dev/.claude",
            cachedPathHint: stalePath,
            client: client
        )
        let lines1 = try #require(try await source1.open(files.hostFiles()))
        #expect(source1.path == movedPath)
        #expect(source1.isUsingProjectedIndex)
        #expect(lines1.count == 1)

        // Second open with the now-marked stalePath still relocates to movedPath instead of returning nil.
        var source2 = ProjectedTranscriptSource(
            program: .claude,
            sessionID: sessionID,
            directories: ["/tmp/new"],
            transcriptRoot: "/tmp/dev/.claude",
            cachedPathHint: stalePath,
            client: client
        )
        let lines2 = try #require(try await source2.open(files.hostFiles()))
        #expect(source2.path == movedPath)
        #expect(source2.isUsingProjectedIndex)
        #expect(lines2.count == 1)
    }

    @Test func cancelledBlobHydrationPropagatesWithoutMarkingSFTPFallback() async throws {
        let sessionID = "55555555-6666-7777-8888-999999999999"
        let sessionPath = "/tmp/dev/.omp/agent/sessions/--tmp-dev-proj--/2026-12-06_\(sessionID).jsonl"
        let line0 = #"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2026-12-06T01:00:00Z","cwd":"/tmp/dev/proj"}"#
        let line1 = #"{"type":"message","id":"m1","parentId":null,"timestamp":"2026-12-06T01:00:01Z","message":{"role":"user","content":[{"type":"text","text":"Cancel safe"}]}}"#
        let rawData = Data("\(line0)\n\(line1)\n".utf8)

        struct BlobGateState {
            var started = false
            var startWaiter: CheckedContinuation<Void, Never>?
            var releaseWaiter: CheckedContinuation<Void, Never>?
        }
        let blobGate = Mutex(BlobGateState())
        let shouldBlockFirstBlob = Mutex(true)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":94}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(sessionPath)",
                      "fileSize": \(rawData.count),
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(line0.utf8.count), "type": "session", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(line0.utf8.count + 1), "byteLen": \(line1.utf8.count), "type": "message", "role": "user", "ts": "2026-12-06T01:00:01Z", "text": "Cancel safe"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    if shouldBlockFirstBlob.withLock({ let was = $0; $0 = false; return was }) {
                        // Simulate production SSH cancellation: Task is cancelled while waiting on
                        // the channel, and the bridge throws a non-CancellationError (like SSHError.cancelled),
                        // which ProjectedTranscriptClient maps to .unavailable.
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            let startWaiter = blobGate.withLock { state -> CheckedContinuation<Void, Never>? in
                                state.started = true
                                state.releaseWaiter = cont
                                let waiter = state.startWaiter
                                state.startWaiter = nil
                                return waiter
                            }
                            startWaiter?.resume()
                        }
                        throw SSHError.cancelled
                    }
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                    let length = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    let end = min(rawData.count, offset + length)
                    return .init(statusCode: 200, body: offset < end ? Data(rawData[offset..<end]) : Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let files = VirtualHostFiles().hostFiles()
        let openTask = Task<[ChatLine]?, any Error> {
            var source1 = ProjectedTranscriptSource(
                program: .omp, sessionID: sessionPath, explicitPath: sessionPath, client: client)
            return try await source1.open(files)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeImmediately = blobGate.withLock { state -> Bool in
                if state.started { return true }
                state.startWaiter = cont
                return false
            }
            if resumeImmediately { cont.resume() }
        }
        openTask.cancel()
        let releaseWaiter = blobGate.withLock { state -> CheckedContinuation<Void, Never>? in
            let waiter = state.releaseWaiter
            state.releaseWaiter = nil
            return waiter
        }
        releaseWaiter?.resume()

        do {
            _ = try await openTask.value
            Issue.record("Expected CancellationError when Task is cancelled during non-CancellationError bridge error")
        } catch is CancellationError {
            // Expected
        }

        // Next open on the same (client, path) stays on the projected index rather than falling back to SFTP.
        var source2 = ProjectedTranscriptSource(
            program: .omp, sessionID: sessionPath, explicitPath: sessionPath, client: client)
        let lines = try #require(try await source2.open(VirtualHostFiles().hostFiles()))
        #expect(source2.isUsingProjectedIndex)
        #expect(lines.count == 2)
    }

    @Test func projectedSourceRejectsUntrustedPathsExternal403OverflowAndBadHeaders() async throws {
        // 1. Untrusted explicitPath (/etc/passwd or traversal) never hits /v1/tail or SFTP.
        let files = VirtualHostFiles()
        await files.write("root:x:0:0\n", at: "/etc/passwd")
        let tailCalled = Mutex(false)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":95}"#.utf8))
                default:
                    tailCalled.withLock { $0 = true }
                    return .init(statusCode: 403, body: Data(#"{"error":"forbidden"}"#.utf8))
                }
            }
        )
        var untrustedSource = ProjectedTranscriptSource(
            program: .omp, sessionID: "/etc/passwd", explicitPath: "/etc/passwd", client: client)
        do {
            _ = try await untrustedSource.open(files.hostFiles())
            Issue.record("Expected untrusted non-jsonl explicitPath to fail locator check")
        } catch let error as ChatSourceUnavailable {
            #expect(error.reason == .mismatched)
        }
        #expect(tailCalled.withLock { $0 } == false)
        #expect(await files.reads.isEmpty)

        // 2. line(at:files:) rejects traversal paths and never fails open to SFTP on 403 for external reference.path.
        let primaryPath = "/tmp/dev/.claude/projects/demo/main.jsonl"
        let externalPath = "/tmp/dev/outside/secret.txt"
        let filesExt = VirtualHostFiles()
        await filesExt.write("SECRET_VALUE", at: externalPath)
        let extClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":96}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(primaryPath)",
                      "fileSize": 100,
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "ts": "2026-12-06T01:00:00Z", "text": "hi"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    return .init(statusCode: 403, body: Data(#"{"error":"outside root"}"#.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var primarySource = ProjectedTranscriptSource(
            program: .claude, sessionID: "main", explicitPath: primaryPath, client: extClient)
        _ = try #require(try await primarySource.open(filesExt.hostFiles()))
        let traversalRef = ChatOutputReference(path: "/tmp/dev/../secret.txt", offset: 0, length: 12)
        #expect(try await primarySource.line(at: traversalRef, files: filesExt.hostFiles()) == nil)
        let external403Ref = ChatOutputReference(path: externalPath, offset: 0, length: 12)
        #expect(try await primarySource.line(at: external403Ref, files: filesExt.hostFiles()) == nil)
        #expect(await filesExt.reads.isEmpty)

        // 3. Unwritten OMP file (fileSize == 0) surfaces .awaitingFirstMessage instead of fake v3 header.
        let emptyPath = "/tmp/dev/.omp/agent/sessions/--tmp-dev--/empty.jsonl"
        let emptyClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":97}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {"path": "\(emptyPath)", "fileSize": 0, "totalRows": 0, "nextSeq": 0, "rows": []}
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var emptySource = ProjectedTranscriptSource(
            program: .omp, sessionID: emptyPath, explicitPath: emptyPath, client: emptyClient)
        do {
            _ = try await emptySource.open(VirtualHostFiles().hostFiles())
            Issue.record("Expected awaitingFirstMessage for zero-byte OMP session")
        } catch let error as ChatSourceUnavailable {
            #expect(error.reason == .awaitingFirstMessage(.omp))
        }

        // 4. OMP v1 header is rejected in openProjected without synthesizing v3.
        let v1SessionID = "66666666-7777-8888-9999-000000000000"
        let v1Path = "/tmp/dev/.omp/agent/sessions/--tmp-dev--/2026-12-06_\(v1SessionID).jsonl"
        let v1Header = #"{"type":"session","version":1,"id":"\#(v1SessionID)"}"#
        let v1Data = Data("\(v1Header)\n".utf8)
        let v1Client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":98}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(v1Path)",
                      "fileSize": \(v1Data.count),
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(v1Header.utf8.count), "type": "session", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    return .init(statusCode: 200, body: v1Data)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var v1Source = ProjectedTranscriptSource(
            program: .omp, sessionID: v1Path, explicitPath: v1Path, client: v1Client)
        do {
            _ = try await v1Source.open(VirtualHostFiles().hostFiles())
            Issue.record("Expected unsupportedFormat for OMP v1 header")
        } catch let error as ChatSourceUnavailable {
            if case .unsupportedFormat = error.reason {
                // Expected
            } else {
                Issue.record("Unexpected reason: \(error.reason)")
            }
        }

        // 5. Wire UInt64.max offset+length fails safely without arithmetic overflow crash.
        let overflowPath = "/tmp/dev/.claude/projects/demo/overflow.jsonl"
        let filesOverflow = VirtualHostFiles()
        await filesOverflow.write(
            #"{"uuid":"u1","parentUuid":null,"type":"user","message":{"role":"user","content":[{"type":"text","text":"safe"}]}}"# + "\n",
            at: overflowPath
        )
        let overflowClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":99}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(overflowPath)",
                      "fileSize": 100,
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 18446744073709551615, "byteLen": 10, "type": "user", "role": "user", "ts": "2026-12-06T01:00:00Z", "text": "boom"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var overflowSource = ProjectedTranscriptSource(
            program: .claude, sessionID: "overflow", explicitPath: overflowPath, client: overflowClient)
        let recovered = try #require(try await overflowSource.open(filesOverflow.hostFiles()))
        #expect(!overflowSource.isUsingProjectedIndex)
        #expect(recovered.count == 1)
    }

    @Test func codexOversizedSessionMetaHeaderValidatesViaExpandedRead() async throws {
        let threadID = "0194b1d2-9c2a-7b30-9f4e-5566778899aa"
        let rolloutPath = "/tmp/dev/.codex/sessions/2026/12/06/rollout-2026-12-06T01-00-00-\(threadID).jsonl"
        let bigInstructions = String(repeating: "X", count: 600_000)
        let line0 = #"{"timestamp":"2026-12-06T01:00:00Z","type":"session_meta","payload":{"id":"\#(threadID)","cwd":"/tmp/dev/proj","instructions":"\#(bigInstructions)"}}"#
        let line1 = #"{"timestamp":"2026-12-06T01:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"Still works with huge meta"}}"#
        let rawData = Data("\(line0)\n\(line1)\n".utf8)

        let off0 = 0
        let len0 = line0.utf8.count
        let off1 = off0 + len0 + 1
        let len1 = line1.utf8.count

        let files = VirtualHostFiles()
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":100}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(rolloutPath)",
                      "fileSize": \(rawData.count),
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": 0, "byteOff": \(off0), "byteLen": \(len0), "type": "session_meta", "role": "system", "ts": "2026-12-06T01:00:00Z", "text": ""},
                        {"seq": 1, "byteOff": \(off1), "byteLen": \(len1), "type": "event_msg", "role": "system", "ts": "2026-12-06T01:00:01Z", "text": ""}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(Int.init) ?? 0
                    let length = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    let end = min(rawData.count, offset + length)
                    return .init(statusCode: 200, body: offset < end ? Data(rawData[offset..<end]) : Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .codex,
            sessionID: threadID,
            cachedPathHint: rolloutPath,
            client: client
        )
        let lines = try #require(try await source.open(files.hostFiles()))
        #expect(source.isUsingProjectedIndex)
        #expect(lines.count == 2)
        #expect(lines[0].isTruncated)
        #expect(await files.reads.isEmpty)

        var reducer = CodexRolloutReducer(rolloutID: threadID)
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(activity: .idle))
        #expect(transcript.entries.count == 1)
        if case .user(let user) = transcript.entries[0].content {
            #expect(user.text == "Still works with huge meta")
        } else {
            Issue.record("Expected user entry after oversized session_meta")
        }
    }
}

private final class MockProjectedHTTPProtocol: URLProtocol, @unchecked Sendable {
    static let seenRequests = Mutex<[URLRequest]>([])

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seenRequests.withLock { $0.append(request) }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(
            self,
            didLoad: Data(#"{"fileSize":0,"totalRows":0,"nextSeq":0,"reset":true,"rows":[]}"#.utf8)
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
