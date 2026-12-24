import Foundation
import Testing

@testable import Heeler

/// The lines of `plugin/test-vectors/cmux-wire-v1.json`, which
/// `scripts/cmux-host-loop-test.py` holds the Host's program to.
enum CmuxWireVectors {
    static let surface = "11111111-1111-4111-8111-111111111111"
    static let created = "33333333-3333-4333-8333-333333333333"
    static let workspace = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"

    private final class Token {}

    /// The copy in the test bundle; the source tree's where the build bundles
    /// none, as `scripts/cmux-swift-test.py` does.
    static func root() throws -> [String: Any] {
        let url =
            Bundle(for: Token.self).url(forResource: "cmux-wire-v1", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("plugin/test-vectors/cmux-wire-v1.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try #require(object as? [String: Any])
    }

    static func line(_ list: String, _ name: String) throws -> [String: Any] {
        let entries = try #require(try root()[list] as? [[String: Any]])
        let entry = try #require(entries.first { $0["name"] as? String == name })
        return try #require(entry["line"] as? [String: Any])
    }

    static func data(_ name: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: line("events", name))
    }

    static func event(_ name: String) throws -> CmuxEvent {
        try #require(CmuxEvent(line: data(name)))
    }
}

@Suite struct CmuxWireTests {
    private static let surface = CmuxWireVectors.surface
    private static let workspace = CmuxWireVectors.workspace

    private static let attachment = CmuxAttachment(surfaceID: surface, id: "0123456789abcdef0123456789abcdef")

    private static let commands: [(String, Int, CmuxCommand)] = [
        ("attach", 1, .attach(surfaceID: surface)),
        ("detach", 2, .detach(attachment)),
        ("input", 3, .input(attachment, text: "echo héllo 漢字 👩‍💻\r", paste: false)),
        ("paste", 4, .input(attachment, text: "one\ntwo", paste: true)),
        ("viewport", 6, .viewport(attachment, columns: 50, rows: 30)),
        ("viewportTake", 16, .viewport(attachment, columns: 50, rows: 30, take: true)),
        ("scroll", 17, .scroll(attachment, lines: -3, column: 7, row: 4)),
        ("click", 18, .click(attachment, column: 12, row: 8)),
        ("wheel", 19, .wheel(attachment, up: true, column: 7, row: 4)),
        ("wheelDown", 20, .wheel(attachment, up: false, column: 0, row: 0)),
        ("clearViewport", 7, .clearViewport(attachment)),
        ("settle", 12, .settle(attachment)),
        ("reopen", 13, .attach(surfaceID: surface, reopen: true)),
        ("createTerminal", 8, .createTerminal(workspaceID: workspace)),
        (
            "launch", 11,
            .createTerminal(
                workspaceID: workspace, cwd: "/Users/example/project", argv: ["claude", "--model", "it's"],
                environment: ["CLAUDE_CONFIG_DIR": "/Users/example/two", "BLANK": ""])
        ),
        ("closeSurface", 9, .closeSurface(attachment, force: true)),
        ("closeWorkspace", 10, .closeWorkspace(workspaceID: workspace, force: false)),
    ]

    private func object(_ line: Data) throws -> NSDictionary {
        #expect(line.last == UInt8(ascii: "\n"))
        #expect(line.filter { $0 == UInt8(ascii: "\n") }.count == 1)
        return try #require(try JSONSerialization.jsonObject(with: line) as? NSDictionary)
    }

    @Test func commandsAreTheSharedLines() throws {
        for (name, id, command) in Self.commands {
            let expected = try CmuxWireVectors.line("commands", name) as NSDictionary
            #expect(try object(command.line(id: id, generation: 1, deadline: 1000.5)) == expected, "\(name)")
        }
        let key = try #require(CmuxKey.control("c"))
        let expected = try CmuxWireVectors.line("commands", "key") as NSDictionary
        let line = try CmuxCommand.key(Self.attachment, key).line(id: 5, generation: 1, deadline: 1000.5)
        #expect(try object(line) == expected)
        #expect(try object(CmuxCommand.ping) == CmuxWireVectors.line("commands", "ping") as NSDictionary)
    }

    @Test func namesTheKeysTheHostCanPressAndNoOthers() throws {
        let keys = try #require(try CmuxWireVectors.root()["keys"] as? [String: Any])
        let pressed = try #require(keys["pressed"] as? [String: String])
        let typed = try #require(keys["typed"] as? [String: String])
        let refused = try #require(keys["refused"] as? [String])
        #expect(pressed.count > 20)
        for name in Array(pressed.keys) + Array(typed.keys) {
            #expect(CmuxKey(named: name)?.name == name, "\(name)")
        }
        for name in refused {
            #expect(CmuxKey(named: name) == nil, "\(name)")
        }
        let spelled: [CmuxKey] = [
            .enter, .escape, .tab, .shiftTab, .shiftEnter, .altEnter, .backspace, .delete, .up, .down, .left,
            .right, .home, .end, .pageUp, .pageDown,
        ]
        for key in spelled + [CmuxKey.control("z")].compactMap({ $0 }) {
            #expect(CmuxKey(named: key.name) == key, "\(key.name)")
        }
    }

    @Test func onlyLettersMakeControlKeys() {
        #expect(CmuxKey.control("C") == CmuxKey.control("c"))
        #expect(CmuxKey.control("é") == nil)
        #expect(CmuxKey.control("1") == nil)
    }

    @Test func onlyTheOptionalSummaryIsLostWhenItsShapeIsBad() throws {
        let stamp = 1_796_155_000_123
        func terminal(_ summary: Any) throws -> CmuxInventory.Terminal {
            let data = try JSONSerialization.data(withJSONObject: ["id": "pane", "agent_state": "blocked", "summary": summary])
            return try JSONDecoder().decode(CmuxInventory.Terminal.self, from: data)
        }
        let good = try terminal(["k": "ask", "text": "Which database?", "at": stamp] as [String: Any])
        #expect(good.summary?.kind == .ask)
        #expect(good.summary?.text == "Which database?")
        #expect(good.summary?.at == stamp)
        let invalid: [Any] = [NSNull(), 3, ["k": "new", "text": "old", "at": stamp] as [String: Any],
            ["k": "said", "text": 7, "at": stamp] as [String: Any], ["k": "ask", "text": "where", "at": -1] as [String: Any],
            ["k": "said", "text": "  ", "at": stamp] as [String: Any]]
        for unsafe in ["bidi\u{202E}", "two\nlines", String(repeating: "a", count: 241), String(repeating: "🍎", count: 176)] {
            let row = try terminal(["k": "said", "text": unsafe, "at": stamp] as [String: Any])
            #expect(row.summary == nil)
        }
        let joined = "👩‍💻 می‌نویسم"
        let joinedRow = try terminal(["k": "said", "text": joined, "at": stamp] as [String: Any])
        #expect(joinedRow.summary?.text == joined)
        for input in invalid {
            let row = try terminal(input)
            #expect(row.id == "pane" && row.agentState == "blocked")
            #expect(row.summary == nil)
        }
    }

    @Test func optionalSummariesDecodeFromTheSharedInventory() throws {
        guard case .inventory(_, let inventory) = try CmuxWireVectors.event("inventoryWithSummaries") else {
            Issue.record("not an inventory")
            return
        }
        let workspace = try #require(inventory.workspaces.first)
        #expect(workspace.terminals.count == 2)
        let line = try #require(workspace.terminals.first?.summary)
        #expect(line.kind == .said)
        #expect(line.text == "Screened 2% slower on build-host, reverting")
        #expect(line.at == 1_796_100_000_500)
        #expect(workspace.terminals.last?.summary == nil)
    }

    @Test func inventoryDecodes() throws {
        guard case .inventory(let generation, let inventory) = try CmuxWireVectors.event("inventory") else {
            Issue.record("not an inventory")
            return
        }
        #expect(generation == 1)
        #expect(inventory.groups.map(\.name) == ["side"])
        let workspace = try #require(inventory.workspaces.first)
        #expect(workspace.id == Self.workspace)
        #expect(workspace.groupID == inventory.groups.first?.id)
        #expect(workspace.isPinned)
        #expect(workspace.unreadCount == 2)
        #expect(workspace.preview == "Needs input")
        #expect(workspace.lastActivityAt == 1_796_100_000.5)
        #expect(workspace.terminals.map(\.id) == [Self.surface, "22222222-2222-4222-8222-222222222222"])
        #expect(workspace.terminals[0].agentSource == "claude_code")
        #expect(workspace.terminals[0].agentState == "Running")
        #expect(workspace.terminals[0].tty == "ttys001")
        #expect(workspace.terminals[0].foregroundPID == 4242)
        #expect(workspace.terminals[0].foregroundExecutable == "/opt/homebrew/bin/claude")
        #expect(workspace.terminals[0].foregroundStart == "Wed Apr  8 12:00:00 2026")
        #expect(workspace.terminals[1].foregroundPID == nil)
        #expect(workspace.terminals[1].foregroundStart == nil)
        #expect(workspace.terminals[1].agentSource == nil)
        #expect(workspace.terminals[1].currentDirectory == nil)
        #expect(!workspace.terminals[1].isReady)
    }

    @Test func theInventoryTellsWhetherRawWheelIsOnAndAbsentMeansOff() throws {
        guard case .inventory(_, let off) = try CmuxWireVectors.event("inventory") else {
            Issue.record("not an inventory")
            return
        }
        #expect(!off.wheel)
        let on = Data(#"{"t":"inventory","gen":1,"wheel":true,"groups":[],"workspaces":[]}"#.utf8)
        guard case .inventory(_, let enabled) = CmuxEvent(line: on) else {
            Issue.record("not an inventory")
            return
        }
        #expect(enabled.wheel)
        let bare = Data(#"{"t":"inventory","gen":1,"groups":[],"workspaces":[]}"#.utf8)
        guard case .inventory(_, let absent) = CmuxEvent(line: bare) else {
            Issue.record("not an inventory")
            return
        }
        #expect(!absent.wheel)
    }

    @Test func aScrollOrWheelReplyCarriesHowItWentAndTheFence() throws {
        let line = Data(
            (#"{"t":"result","id":2,"ok":true,"surface_id":"\#(Self.surface)","delivery":"queued","queued":true,"#
                + #""after_seq":4}"#).utf8)
        guard case .result(_, .success(let reply)) = CmuxEvent(line: line) else {
            Issue.record("not a reply")
            return
        }
        #expect(reply.queued)
        #expect(reply.afterSeq == 4)
        let plain = Data(#"{"t":"result","id":3,"ok":true}"#.utf8)
        guard case .result(_, .success(let bare)) = CmuxEvent(line: plain) else {
            Issue.record("not a reply")
            return
        }
        #expect(bare.afterSeq == nil)
    }

    @Test func anAttachReplyNamesWhatTheScriptCanDo() throws {
        let line = Data(
            (#"{"t":"result","id":1,"ok":true,"surface_id":"\#(Self.surface)","attachment":"abc","#
                + #""features":["typed_fence","future_thing"]}"#).utf8)
        guard case .result(_, .success(let reply)) = CmuxEvent(line: line) else {
            Issue.record("not a reply")
            return
        }
        #expect(reply.features == ["typed_fence", "future_thing"])
        #expect(reply.names(.typedFence))
        let older = Data(#"{"t":"result","id":1,"ok":true,"surface_id":"\#(Self.surface)","attachment":"abc"}"#.utf8)
        guard case .result(_, .success(let bare)) = CmuxEvent(line: older) else {
            Issue.record("not a reply")
            return
        }
        #expect(bare.features.isEmpty)
        #expect(!bare.names(.typedFence))
    }

    @Test func theWheelCodesAreTheLoopsOwn() {
        #expect(CmuxCommandError.Code.noSgr.rawValue == "no_sgr")
        #expect(CmuxCommandError.Code.paced.rawValue == "paced")
        #expect(CmuxCommandError.Code.unavailable.rawValue == "unavailable")
    }

    @Test func missingInventoryFieldsDoNotDropTheList() throws {
        let line = Data(
            #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"w","title":null,"terminals":[{"id":"s"}]}]}"#
                .utf8)
        guard case .inventory(_, let inventory) = CmuxEvent(line: line) else {
            Issue.record("not an inventory")
            return
        }
        #expect(inventory.workspaces.first?.title == "")
        #expect(inventory.workspaces.first?.terminals.first?.isReady == false)
    }

    @Test func aGridCarriesItsLineForTheEncoder() throws {
        guard case .grid(let frame) = try CmuxWireVectors.event("grid") else {
            Issue.record("not a grid")
            return
        }
        #expect(frame.surfaceID == Self.surface)
        #expect(frame.attachment == Self.attachment)
        #expect(frame.sequence == 3)
        #expect(frame.generation == 1)
        struct Size: Decodable, Equatable {
            let columns: Int
            let rows: Int
        }
        #expect(try frame.decodeGrid(Size.self) == Size(columns: 2, rows: 1))
    }

    @Test func attachmentEventsDecode() throws {
        #expect(
            try CmuxWireVectors.event("detached")
                == .detached(generation: 1, attachment: Self.attachment, reason: .closed))
        #expect(
            try CmuxWireVectors.event("viewportLost")
                == .viewportLost(generation: 1, attachment: Self.attachment, reason: .takenOver))
        #expect(try CmuxWireVectors.event("alive") == .alive)
        #expect(
            try CmuxWireVectors.event("connected")
                == .connected(generation: 1, socket: "/Users/example/.local/state/cmux/cmux.sock"))
    }

    @Test func resultsDecode() throws {
        let attached = CmuxAttachment(surfaceID: CmuxWireVectors.created, id: Self.attachment.id)
        #expect(
            try CmuxWireVectors.event("resultOK")
                == .result(id: 8, .success(CmuxReply(surfaceID: CmuxWireVectors.created, attachment: attached))))
        #expect(
            try CmuxWireVectors.event("resultError")
                == .result(
                    id: 3, .failure(CmuxCommandError(code: .disconnected, message: "cmux is not connected"))))
    }

    @Test func aScreenWithoutANumberCountsAsOlderThanAnySettle() throws {
        let line = Data(#"{"t":"grid","gen":1,"surface_id":"s","attachment":"a","grid":{}}"#.utf8)
        guard case .grid(let frame) = CmuxEvent(line: line) else {
            Issue.record("not a grid")
            return
        }
        #expect(frame.sequence == 0)
    }

    @Test func aSettleNamesTheScreenToWaitFor() throws {
        let reply = CmuxReply(surfaceID: Self.surface, gridSequence: 4)
        #expect(try CmuxWireVectors.event("resultSettled") == .result(id: 12, .success(reply)))
    }

    @Test func aRevokedAttachmentSaysTheMacDisconnectedIt() throws {
        let line = Data(
            #"{"t":"detached","gen":1,"surface_id":"s","attachment":"a","reason":"revoked"}"#.utf8)
        let attachment = CmuxAttachment(surfaceID: "s", id: "a")
        #expect(CmuxEvent(line: line) == .detached(generation: 1, attachment: attachment, reason: .revoked))
        let failure = CmuxFailure.command(CmuxCommandError(code: .revoked, message: ""))
        #expect(failure.errorDescription?.contains("on the Mac") == true)
    }

    @Test func aStoppedCmuxReadsAsNotRunning() throws {
        guard case .unavailable(let unavailable) = try CmuxWireVectors.event("notRunning") else {
            Issue.record("not unavailable")
            return
        }
        #expect(unavailable.reason == .notRunning)
        #expect(unavailable.message.contains("not running"))
    }

    @Test func aRefusalNamesTheModeToSet() throws {
        guard case .unavailable(let unavailable) = try CmuxWireVectors.event("refused") else {
            Issue.record("not unavailable")
            return
        }
        #expect(unavailable.reason == .refused)
        #expect(unavailable.message.contains("Socket Control Mode to Automation mode"))
        let password = CmuxUnavailable(reason: .authRequired, detail: "")
        #expect(password.message.contains("Automation"))
    }

    @Test func aMissingPythonNeedsNoDetail() throws {
        guard case .unavailable(let unavailable) = try CmuxWireVectors.event("pythonMissing") else {
            Issue.record("not unavailable")
            return
        }
        #expect(unavailable.reason == .pythonMissing)
        #expect(unavailable.message.contains("Python"))
    }

    @Test func linesThatAreNotEventsAreNothing() {
        for line in ["", "Last login: today", "{\"t\":\"later\"}", "{\"t\":\"grid\"}", "[1]"] {
            #expect(CmuxEvent(line: Data(line.utf8)) == nil, "\(line)")
        }
    }

    @Test func hasSameRowsIgnoresWorkspaceLastActivityAndPreviewUpdates() throws {
        let firstLine = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"11111111-1111-1111-1111-111111111111","title":"dev","has_unread":false,"unread_count":0,"preview":"old","preview_at":100.0,"last_activity_at":1000.0,"terminals":[{"id":"22222222-2222-2222-2222-222222222222","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"working","output_at_ms":1000000}]}]}"#
        let secondLine = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"11111111-1111-1111-1111-111111111111","title":"dev","has_unread":true,"unread_count":3,"preview":"new","preview_at":200.0,"last_activity_at":1001.5,"terminals":[{"id":"22222222-2222-2222-2222-222222222222","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"working","output_at_ms":1001500}]}]}"#
        guard case .inventory(_, let first) = CmuxEvent(line: Data(firstLine.utf8)),
              case .inventory(_, let second) = CmuxEvent(line: Data(secondLine.utf8))
        else {
            Issue.record("expected inventory events")
            return
        }
        #expect(second.hasSameRows(as: first))
    }

    @Test func hasSameRowsIgnoresVerboseAgentStateTransitionsWithSameEffectiveStatus() throws {
        func inventory(state: String) throws -> CmuxInventory {
            let line = """
                {"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"11111111-1111-1111-1111-111111111111","title":"dev","has_unread":false,"unread_count":0,"terminals":[{"id":"22222222-2222-2222-2222-222222222222","title":"claude","is_ready":true,"agent_source":"claude_code","agent_state":"\(state)"}]}]}
                """
            guard case .inventory(_, let inv) = CmuxEvent(line: Data(line.utf8)) else {
                Issue.record("expected inventory event")
                throw CancellationError()
            }
            return inv
        }
        let reading = try inventory(state: "Reading main.swift")
        let editing = try inventory(state: "Editing CmuxWire.swift")
        let running = try inventory(state: "Running swift test")
        let idle = try inventory(state: "Idle")
        let blocked = try inventory(state: "Claude Code needs input")

        #expect(editing.hasSameRows(as: reading))
        #expect(running.hasSameRows(as: editing))
        #expect(!idle.hasSameRows(as: running))
        #expect(!blocked.hasSameRows(as: running))
    }
}
