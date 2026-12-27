import Foundation
import Testing

@testable import Heeler

@Suite("cmux-next (v2) compatibility")
struct CmuxNextTests {
    @Test("cmuxNextTerminalUUID matches Swift, Python, and Node RFC 4122 UUIDv5 vector")
    func terminalUUIDv5Vector() {
        let mapped = HerdrCoreTerminalProcesses.cmuxNextTerminalUUID("term_abc123")
        #expect(mapped.uuidString == "37B5070B-676D-5BB3-BFE6-A6D2F17FF17E")

        let direct = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        #expect(HerdrCoreTerminalProcesses.cmuxNextTerminalUUID(direct.uuidString.lowercased()) == direct)
    }

    @Test("HerdrCoreTerminalProcesses.sharesScope accepts CMUX_TUI_TERMINAL_ID on cmux-next")
    func binderSharesScopeWithCmuxTuiTerminalID() {
        let surface = HerdrCoreTerminalProcesses.cmuxNextTerminalUUID("term_abc123")
        let facts = HostProcessReader.Facts(
            start: .value("Mon Dec 27 12:00:00 2026"),
            variables: [
                HerdrCoreTerminalProcesses.cmuxSurfaceVariable: .unset,
                HerdrCoreTerminalProcesses.cmuxTuiTerminalVariable: .value("term_abc123"),
            ],
            nonEmptyNames: .value([]),
            parent: "100",
            name: "claude",
            descendants: .value([]))
        let tree = HerdrCoreTerminalProcesses(
            facts: ["200": facts],
            root: "200",
            scope: .cmux(surface))
        #expect(tree.sharesScope("200"))
        #expect(!tree.scopeIsUnavailable("200"))
    }

    @Test("ServerKindDetectionScript cmuxPart probes cmux-next sockets and apps")
    func detectionScriptIncludesCmuxNext() {
        let script = ServerKindDetectionScript.cmuxPart(nonce: "nonce123")
        #expect(script.contains(".local/state/cmux-next"))
        #expect(script.contains("CMUX_TUI_SOCKET"))
        #expect(script.contains("CMUX_NEXT_SOCKET_PATH"))
        #expect(script.contains("cmux-tui-"))
        #expect(script.contains("cmux NEXT.app"))
    }

    @Test("CmuxWire decodes cmux-next acpmux terminals, feed dialogs, and acpmux/feed replies")
    func cmuxWireDecodesNextFields() throws {
        let inventoryLine = Data(#"""
        {
          "t": "inventory",
          "gen": 3,
          "groups": [],
          "workspaces": [{
            "id": "11111111-2222-3333-4444-555555555555",
            "title": "Kevin",
            "terminals": [{
              "id": "C218D765-E791-5F2F-96E1-9F604523A4A4",
              "title": "ACP Chat",
              "is_focused": true,
              "is_ready": true,
              "agent_source": "claude",
              "agent_state": "blocked",
              "surface_kind": "acpmux",
              "acpmux_session_id": "acp-sess-1",
              "acpmux_harness": "claude",
              "pending_dialog": {
                "id": "dlg-1",
                "request_id": "req-1",
                "source": "acpmux",
                "kind": "question",
                "title": "Pick target",
                "questions": [{
                  "id": "q1",
                  "header": "Target",
                  "prompt": "Where should we deploy?",
                  "multi_select": false,
                  "allows_other": true,
                  "options": [{"id": "o1", "label": "Staging"}]
                }]
              }
            }]
          }]
        }
        """#.utf8)
        let event = CmuxEvent(line: inventoryLine)
        guard case .inventory(let gen, let inv)? = event else {
            Issue.record("Expected inventory event")
            return
        }
        #expect(gen == 3)
        let term = try #require(inv.workspaces.first?.terminals.first)
        #expect(term.isAcpmux)
        #expect(term.acpmuxSessionID == "acp-sess-1")
        #expect(term.acpmuxHarness == "claude")
        #expect(term.pendingDialog?.requestID == "req-1")
        #expect(term.pendingDialog?.isQuestion == true)
        #expect(term.pendingDialog?.questions.first?.options.first?.label == "Staging")

        // Command wire encoding
        let readLine = try CmuxCommand.acpmuxRead(sessionID: "acp-sess-1", afterSeq: 5).line(id: 1, generation: 3, deadline: 100)
        let readJSON = try #require(try JSONSerialization.jsonObject(with: readLine) as? [String: Any])
        #expect(readJSON["cmd"] as? String == "acpmux_read")
        #expect(readJSON["session_id"] as? String == "acp-sess-1")
        #expect(readJSON["after_seq"] as? Int == 5)

        let replyLine = Data(#"""
        {"t":"result","id":9,"ok":false,"error":{"code":"person_required","message":"Confirm on Mac"}}
        """#.utf8)
        guard case .result(9, .failure(let err))? = CmuxEvent(line: replyLine) else {
            Issue.record("Expected person_required failure")
            return
        }
        #expect(err.code == .personRequired)
    }

    @Test("AcpmuxReadPage and AcpmuxTranscriptReducer coalesce chunks and track tool updates")
    func acpmuxTranscriptReduction() throws {
        let raw = Data(#"""
        {
          "lastSeq": 6,
          "events": [
            {"seq": 1, "at": "2026-12-27T12:00:00Z", "kind": "user_message", "msg": {"text": "Check status"}},
            {"seq": 2, "kind": "agent_thought_chunk", "msg": {"text": "Thinking"}},
            {"seq": 3, "kind": "agent_thought_chunk", "msg": {"text": " hard"}},
            {"seq": 4, "kind": "tool_call", "msg": {"toolCallId": "c1", "kind": "Bash", "title": "git status", "status": "running"}},
            {"seq": 5, "kind": "tool_call_update", "msg": {"toolCallId": "c1", "status": "completed", "text": "clean"}},
            {"seq": 6, "kind": "agent_message_chunk", "msg": {"text": "All clean!"}},
            {"seq": 7, "kind": "turn_end", "msg": {"stopReason": "end_turn"}}
          ]
        }
        """#.utf8)
        let page = AcpmuxReadPage.decode(from: raw)
        #expect(page.events.count == 7)

        let encoder = JSONEncoder()
        let lines = try page.events.map { ChatLine(offset: UInt64($0.seq), data: try encoder.encode($0)) }
        var reducer = AcpmuxTranscriptReducer()
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(windowStart: 0))

        #expect(transcript.turns.count == 1)
        #expect(transcript.turns.first?.ending == .completed)
        #expect(transcript.entries.count == 4) // user, coalesced reasoning, tool, assistant
        if case .reasoning(let thought) = transcript.entries[1].content {
            #expect(thought.text == "Thinking hard")
        } else {
            Issue.record("Expected coalesced reasoning entry")
        }
        if case .tool(let tool) = transcript.entries[2].content {
            #expect(tool.status == .succeeded)
            #expect(tool.preview?.text == "clean")
        } else {
            Issue.record("Expected succeeded tool entry")
        }
        if case .assistant(let reply) = transcript.entries[3].content {
            #expect(reply.text == "All clean!")
        } else {
            Issue.record("Expected assistant entry")
        }
    }
}
