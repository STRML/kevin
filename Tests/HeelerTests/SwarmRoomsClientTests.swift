import Foundation
import HeelerSSH
import Testing

@testable import Heeler

@Suite("Swarm rooms over SSH")
struct SwarmRoomsClientTests {
    @Test func listingDisablesTheCLIsAutomaticArchive() async throws {
        let ssh = ScriptedSSH(stdout: """
            [{"room":"active","title":"","messages":4,"present":2},
             {"room":"idle","title":"Old Work","messages":1,"present":0}]
            """)

        let rooms = try #require(await ssh.client.rooms())

        #expect(rooms.map(\.id) == ["active", "idle"])
        #expect(rooms.map(\.title) == ["", "Old Work"])
        #expect(await ssh.calls.first?.command.hasSuffix("SWARM_ARCHIVE_IDLE_HOURS=0 swarm --json rooms") == true)
    }

    @Test func onlyMissingCLIProducesAnUnavailableListing() async throws {
        let absent = ScriptedSSH(exitStatus: 127)
        let unavailableRedis = ScriptedSSH(exitStatus: 3)

        #expect(try await absent.client.rooms() == nil)
        await #expect(throws: SwarmRoomsError.commandFailed) {
            try await unavailableRedis.client.rooms()
        }
    }

    @Test func theCLIBeingInstalledIsAskedOnPathThenInLocalBinAndNeverTouchesRedis() async throws {
        let present = ScriptedSSH(exitStatus: 0)
        #expect(try await present.client.isInstalled())
        let command = try #require(await present.calls.first?.command)
        #expect(command.contains("command -v swarm"))
        #expect(command.contains("$HOME/.local/bin/swarm"))
        #expect(!command.contains("--json"))
        #expect(try await ScriptedSSH(exitStatus: 1).client.isInstalled() == false)
        #expect(try await ScriptedSSH(exitStatus: 127).client.isInstalled() == false)
    }

    @Test func anExecThatFailedOrEndedWithoutAStatusIsNoAnswerAboutTheCLI() async {
        let failed = ScriptedSSH(execError: SwarmRoomsError.notStarted)
        await #expect(throws: SwarmRoomsError.notStarted) { try await failed.client.isInstalled() }
        let cut = ScriptedSSH(replies: [SSHExecResult(stdout: Data(), stderr: Data(), exitStatus: 0, reachedEOF: false)])
        await #expect(throws: SwarmRoomsError.commandFailed) { try await cut.client.isInstalled() }
    }

    @Test func rosterShowsStateAndDoingAndAcceptsPresenceOnlyMembers() async throws {
        let ssh = ScriptedSSH(stdout: """
            [{"agent":"offline","present":false,"state":"working","doing":"Earlier task"},
             {"agent":"phone","present":true},
             {"agent":"worker","present":true,"state":"working","doing":"Checking tests"}]
            """)

        let members = try await ssh.client.roster(room: "test.room")

        #expect(members.map(\.id) == ["offline", "phone", "worker"])
        #expect(members.map(\.present) == [false, true, true])
        #expect(members.map(\.state) == ["working", nil, "working"])
        #expect(members.last?.doing == "Checking tests")
        #expect(await ssh.calls.first?.command.hasSuffix("swarm --room='test.room' --json roster") == true)
    }

    @Test func watchPreservesPlainBodyAcrossEveryByteBoundaryAfterAnIdleRead() async throws {
        let body = "![image](https://example.invalid/a)\n🚲 [link](https://example.invalid/b)"
        let first = #"{"id":"42-0","from":"worker","to":"phone","body":"![image](https://example.invalid/a)\n🚲 [link](https://example.invalid/b)"}"#
        let second = #"{"id":"43-0","from":"phone","to":"@worker","body":"Reply"}"#
        let bytes = Data("\(first)\n\(second)\n".utf8)

        for offset in 1..<bytes.count {
            let ssh = ScriptedSSH(chunks: [Data(bytes.prefix(offset)), Data(bytes.dropFirst(offset))], idleFirst: true)
            await #expect(throws: SwarmRoomsError.watchEnded) {
                try await ssh.client.watch(room: "test-room") { await ssh.record($0) }
            }
            let messages = await ssh.messages
            #expect(messages.map(\.id) == ["42-0", "43-0"], "chunk offset \(offset)")
            #expect(messages.map(\.body) == [body, "Reply"], "chunk offset \(offset)")
            #expect(messages.first?.sender == "worker")
            #expect(await ssh.channel.closed)
        }
    }

    @Test func watchDiscardsATruncatedRecordAndClosesItsChannel() async throws {
        let ssh = ScriptedSSH(chunks: [Data(#"{"id":"42-0"#.utf8)])

        await #expect(throws: SwarmRoomsError.watchEnded) {
            try await ssh.client.watch(room: "test-room") { await ssh.record($0) }
        }

        #expect(await ssh.messages.isEmpty)
        #expect(await ssh.channel.closed)
    }

    @Test func watchSkipsNoiseAndAnOversizedRecordThenResumes() async {
        let first = Data("shell banner\n".utf8)
        let oversized = Data(repeating: 0x61, count: 16_384)
        let last = Data("\n".utf8) + Data(#"{"id":"43-0","from":"phone","to":"@worker","body":"Reply"}"#.utf8) + Data("\n".utf8)
        let ssh = ScriptedSSH(chunks: [first] + Array(repeating: oversized, count: 65) + [last])

        await #expect(throws: SwarmRoomsError.watchEnded) {
            try await ssh.client.watch(room: "test-room") { await ssh.record($0) }
        }

        #expect(await ssh.messages.map(\.id) == ["43-0"])
        #expect(await ssh.channel.closed)
    }

    @Test func presentationKeepsLiteralMarkdownAndBoundsLongBodies() throws {
        let literal = "[link](https://example.invalid) ![image](https://example.invalid/a)"
        let raw = literal + "\n" + String(repeating: "\u{0301}", count: 25_000)
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "42-0", "from": "worker", "to": literal, "body": raw,
        ])
        let message = try JSONDecoder().decode(SwarmRoomMessage.self, from: data)

        let displayed = message.plainBody
        let text = String(displayed.characters)
        #expect(text.hasPrefix(literal))
        #expect(text.hasSuffix("…"))
        #expect(text.unicodeScalars.count < raw.unicodeScalars.count)
        #expect(displayed.runs.allSatisfy { $0.link == nil })
    }

    @Test func capabilityRequiresAValidListingAndRetriesAnInitialFailure() async {
        let failure = SSHExecResult(stdout: Data("rc noise".utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
        let available = SSHExecResult(stdout: Data("[]".utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
        let unavailable = ScriptedSSH(replies: [failure])
        let transient = ScriptedSSH(replies: [failure, available])

        #expect(await unavailable.client.waitForAvailability(sleep: { _ in }) == false)
        #expect(await transient.client.waitForAvailability(sleep: { _ in }) == true)
        #expect(await transient.calls.count == 2)
    }

    @Test func postPassesTheOriginalMessageOnlyThroughStdin() async throws {
        let ssh = ScriptedSSH(replies: [Self.listing("-test-room")])
        let body = "A message with a quote ' and $(echo unsafe)\n🚲"

        try await ssh.client.post(room: "-test-room", recipients: "@worker,peer", body: body)

        let calls = await ssh.calls
        #expect(calls.count == 2)
        #expect(calls.last?.command.hasSuffix("swarm --room='-test-room' send --from phone --to='@worker,peer' -") == true)
        #expect(calls.last?.stdin == Data(body.utf8))
    }

    @Test func archivedRoomDoesNotReceiveAPost() async {
        let ssh = ScriptedSSH(stdout: "[]")

        await #expect(throws: SwarmRoomsError.roomUnavailable) {
            try await ssh.client.post(room: "archived", recipients: "all", body: "Hello")
        }

        #expect(await ssh.calls.count == 1)
        #expect(await ssh.calls.first?.command.hasSuffix("swarm --json rooms") == true)
    }

    @Test func lifecycleBodiesAndInvalidTargetsNeverReachSSH() async {
        let ssh = ScriptedSSH()
        let forbidden = [
            ("test-room", "all", " \n__SHUTDOWN__\n"),
            ("test-room", "all", "\u{001C}__SHUTDOWN__\u{0085}"),
            ("test-room", "all", "\t\n"),
            ("test-room", "--kind=done", "Hello"),
            ("test-room", "@worker,,peer", "Hello"),
            ("test-room' ; swarm stop worker", "all", "Hello"),
            (".", "all", "Hello"),
        ]

        for (room, recipients, body) in forbidden {
            await #expect(throws: SwarmRoomsError.invalidPost) {
                try await ssh.client.post(room: room, recipients: recipients, body: body)
            }
        }

        #expect(await ssh.calls.isEmpty)
    }

    @Test func postAfterLostReceiptReportsUncertaintyAndNeverRetries() async {
        let ssh = ScriptedSSH(replies: [Self.listing("test-room")], execError: SSHError.timedOut)

        await #expect(throws: SwarmRoomsError.postOutcomeUnknown) {
            try await ssh.client.post(room: "test-room", recipients: "@worker", body: "Hello")
        }

        #expect(await ssh.calls.count == 2)
    }

    @Test func postChecksTheRoomAndSendsOnlyThroughImmediateAdmission() async throws {
        let ssh = ScriptedSSH(replies: [Self.listing("test-room"), Self.listing("test-room"), Self.listing("test-room")])

        try await ssh.client.post(room: "test-room", recipients: "all", body: "Hello")
        _ = try await ssh.client.rooms()

        #expect(await ssh.calls.map(\.waitsForSlot) == [false, false, true])
    }

    @Test func aDeclinedRoomCheckReportsThatNothingWasSent() async {
        let ssh = ScriptedSSH(execError: SwarmRoomsError.notStarted)

        await #expect(throws: SwarmRoomsError.postNotSent) {
            try await ssh.client.post(room: "test-room", recipients: "@worker", body: "Hello")
        }

        #expect(await ssh.calls.count == 1)
    }

    @Test func aDeclinedSendReportsThatNothingWasSent() async {
        let ssh = ScriptedSSH(replies: [Self.listing("test-room")], execError: SwarmRoomsError.notStarted)

        await #expect(throws: SwarmRoomsError.postNotSent) {
            try await ssh.client.post(room: "test-room", recipients: "@worker", body: "Hello")
        }

        #expect(await ssh.calls.count == 2)
    }

    @Test func theListingCarriesActivityCountsAndTheStalledFlagAndOlderCLIsStillParse() async throws {
        let ssh = ScriptedSSH(stdout: """
            [{"room":"busy","title":"Busy","messages":9,"last_activity_ms":1796182106345,
              "present":9,"working":6,"blocked":1,"stalled":true},
             {"room":"bare","present":2}]
            """)

        let rooms = try #require(await ssh.client.rooms())

        #expect(rooms[0] == SwarmRoom(
            id: "busy", title: "Busy", present: 9, messages: 9, working: 6, blocked: 1, stalled: true,
            lastActivityMs: 1796182106345))
        #expect(rooms[0].lastActivity == Date(timeIntervalSince1970: 1796182106.345))
        #expect(rooms[1] == SwarmRoom(id: "bare", present: 2))
        #expect(rooms[1].lastActivity == nil)
    }

    @Test func anEmptyListingIsNoRoomsAndNotAnError() async throws {
        let rooms = try #require(await ScriptedSSH(stdout: "[]").client.rooms())
        #expect(rooms.isEmpty)
    }

    @Test func roomsAreSortedNewestActivityFirstWithQuietOnesLastAndTiesByName() {
        let sorted = SwarmRoom.byRecentActivity([
            SwarmRoom(id: "never"),
            SwarmRoom(id: "b", lastActivityMs: 20),
            SwarmRoom(id: "old", lastActivityMs: 5),
            SwarmRoom(id: "a", lastActivityMs: 20),
            SwarmRoom(id: "new", lastActivityMs: 90),
        ])
        #expect(sorted.map(\.id) == ["new", "a", "b", "old", "never"])
    }

    @Test func archivedRoomsAreListedByTheirArchiveIdAndSortedNewestFirst() async throws {
        let ssh = ScriptedSSH(stdout: """
            [{"archive_id":"widget-api:100","room":"widget-api","archived_ms":100,"title":"","messages":1},
             {"archive_id":"bench:300","room":"bench","archived_ms":300,"title":"bench run","messages":979}]
            """)

        let archived = SwarmArchivedRoom.byRecentArchive(try await ssh.client.archivedRooms())

        #expect(archived.map(\.id) == ["bench:300", "widget-api:100"])
        #expect(archived.map(\.displayName) == ["bench run", "widget-api"])
        #expect(archived[0].room == "bench" && archived[0].messages == 979)
        #expect(await ssh.calls.first?.command.hasSuffix("swarm --json rooms --archived") == true)
    }

    @Test func noArchivedRoomsIsAnEmptyListNotAnError() async throws {
        #expect(try await ScriptedSSH(stdout: "[]").client.archivedRooms().isEmpty)
    }

    @Test func rosterMembersCarryRoleTrackAndModelForTheHiveAndStayValidWithoutThem() async throws {
        let ssh = ScriptedSSH(stdout: """
            [{"agent":"coordinator","present":true,"state":"working","role":"coordinator","model":"claude-opus-5-5"},
             {"agent":"wiring","present":true,"track":"predict","role":"worker","harness":"codex","verified":true},
             {"agent":"bare","present":false}]
            """)

        let members = try await ssh.client.roster(room: "r")

        #expect(members[0].role == "coordinator" && members[0].model == "claude-opus-5-5")
        #expect(members[1].track == "predict" && members[1].harness == "codex" && members[1].verified)
        #expect(members[2] == SwarmRoomMember(id: "bare", present: false))
    }

    @Test func recentPostsAreReadFromOneTailExecAndSkipAnyLineThatIsNotAPost() async throws {
        let ssh = ScriptedSSH(stdout: """
            {"id":"1-0","from":"a","to":"all","body":"first"}
            not json
            {"id":"2-0","from":"b","to":"@a","body":"second"}

            """)

        let posts = try await ssh.client.recent(room: "heeler-cmux", count: 50)

        #expect(posts.map(\.id) == ["1-0", "2-0"])
        let command = try #require(await ssh.calls.first?.command)
        #expect(command.hasSuffix("swarm --room='heeler-cmux' --json tail -n 50"))
        await #expect(throws: SwarmRoomsError.invalidResponse) {
            try await ssh.client.recent(room: "bad room'")
        }
    }

    private static func listing(_ room: String) -> SSHExecResult {
        let output = Data(#"[{"room":"\#(room)","title":"","present":1}]"#.utf8)
        return SSHExecResult(stdout: output, stderr: Data(), exitStatus: 0, reachedEOF: true)
    }
}

private actor ScriptedSSH {
    struct Call: Equatable {
        let command: String
        let stdin: Data
        let waitsForSlot: Bool

        init(_ command: String, stdin: Data = Data(), waitsForSlot: Bool = true) {
            self.command = command
            self.stdin = stdin
            self.waitsForSlot = waitsForSlot
        }
    }

    let channel: ScriptedWatchChannel
    private let result: SSHExecResult
    private let execError: (any Error)?
    private var replies: [SSHExecResult]
    private(set) var calls: [Call] = []
    private(set) var messages: [SwarmRoomMessage] = []

    init(
        stdout: String = "", exitStatus: Int32 = 0, chunks: [Data] = [], idleFirst: Bool = false,
        replies: [SSHExecResult] = [], execError: (any Error)? = nil
    ) {
        result = SSHExecResult(stdout: Data(stdout.utf8), stderr: Data(), exitStatus: exitStatus, reachedEOF: true)
        self.replies = replies
        self.execError = execError
        channel = ScriptedWatchChannel(chunks: chunks, idleFirst: idleFirst)
    }

    nonisolated var client: SwarmRoomsClient {
        SwarmRoomsClient(
            execute: { try await self.execute($0, $1, waitsForSlot: $2) },
            openWatch: { await self.openWatch($0) })
    }

    func record(_ message: SwarmRoomMessage) {
        messages.append(message)
    }

    private func execute(_ command: String, _ input: Data, waitsForSlot: Bool) throws -> SSHExecResult {
        calls.append(Call(command, stdin: input, waitsForSlot: waitsForSlot))
        if !replies.isEmpty { return replies.removeFirst() }
        if let execError { throw execError }
        return result
    }

    private func openWatch(_ command: String) -> any WindowsTerminalExecChannel {
        calls.append(Call(command))
        return channel
    }
}

private actor ScriptedWatchChannel: WindowsTerminalExecChannel {
    private var chunks: ArraySlice<Data>
    private var idleFirst: Bool
    private(set) var closed = false

    init(chunks: [Data], idleFirst: Bool) {
        self.chunks = chunks[...]
        self.idleFirst = idleFirst
    }

    func write(_ data: Data, timeout: Duration) {}

    func read(maximumBytes: Int, timeout: Duration) throws -> Data? {
        if idleFirst {
            idleFirst = false
            throw SSHError.timedOut
        }
        return chunks.popFirst()
    }

    func exitStatus(timeout: Duration) -> Int32 { 0 }

    func close(timeout: Duration) { closed = true }
}
