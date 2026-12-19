import Foundation
import Testing

@testable import Heeler

@Suite struct CmuxHostLoopTests {
    private func lines(_ names: [String]) throws -> Data {
        var data = Data()
        for name in names {
            data.append(try CmuxWireVectors.data(name))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    @Test func readsEventsFromPiecesOfAnySize() throws {
        let output = try lines(["connected", "inventory", "grid", "alive"])
        for size in [1, 7, 64, output.count] {
            var reader = CmuxHostLoop.Reader()
            var events: [CmuxEvent] = []
            var offset = 0
            while offset < output.count {
                let end = min(offset + size, output.count)
                events += reader.read(output.subdata(in: offset..<end))
                offset = end
            }
            #expect(events.count == 4, "\(size)")
            #expect(events.last == .alive)
        }
    }

    @Test func attachEmbedsViewportOnlyWhenRequested() throws {
        func object(_ command: CmuxCommand) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: command.line(id: 1, generation: 2, deadline: 3)) as? [String: Any])
        }
        let plain = try object(.attach(surfaceID: "pane"))
        #expect(plain["columns"] == nil && plain["rows"] == nil && plain["take"] == nil)
        let sized = try object(.attachWithViewport(surfaceID: "pane", reopen: true, columns: 41, rows: 18, take: true))
        #expect(sized["cmd"] as? String == "attach")
        #expect(sized["surface_id"] as? String == "pane")
        #expect(sized["columns"] as? Int == 41 && sized["rows"] as? Int == 18)
        #expect(sized["take"] as? Bool == true && sized["reopen"] as? Bool == true)
    }

    @Test func unchangedScrollbackAfterCoalescingUsesTheDecodedPredecessor() throws {
        func decode(_ fields: [String: Any], after previous: CmuxGrid? = nil) throws -> CmuxGrid {
            let grid: [String: Any] = ["format": CmuxGrid.format, "columns": 40, "rows": 4, "scrollback_rows": 1]
            return try CmuxGrid.decodeWire(from: JSONSerialization.data(withJSONObject: grid.merging(fields) { _, new in new }),
                                           previous: previous)
        }
        let original = try decode(["scrollback_spans": [["row": 0, "column": 0, "text": "before edit"]]])
        let replacement = try decode(["scrollback_spans": [["row": 0, "column": 0, "text": "after edit"]]], after: original)
        let steady = try decode(["scrollback_unchanged": true], after: replacement)
        #expect(steady.scrollbackUnchanged)
        var encoder = CmuxGridEncoder()
        _ = encoder.encode(original)
        let paint = encoder.encode(steady)
        #expect(paint.kind == .full)
        #expect(String(decoding: paint.bytes, as: UTF8.self).contains("after edit"))
        #expect(encoder.encode(steady).kind == .unchanged)
    }

    @Test func shorterPollBudgetPreservesSeededHistoryButAClearResetsIt() throws {
        for screen in ["primary", "alternate"] {
            func frame(_ words: [String], budget: Int) throws -> CmuxGrid {
                let grid: [String: Any] = [
                    "format": CmuxGrid.format, "columns": 40, "rows": 4, "active_screen": screen,
                    "scrollback_rows": words.count, "max_scrollback_rows": budget,
                    "scrollback_spans": words.enumerated().map { ["row": $0.offset, "column": 0, "text": $0.element] }
                ]
                return try CmuxGrid.decodeWire(from: JSONSerialization.data(withJSONObject: grid), previous: nil)
            }
            var encoder = CmuxGridEncoder()
            _ = encoder.encode(try frame(["one", "two", "three"], budget: 4))
            #expect(encoder.encode(try frame(["two", "three"], budget: 2)).kind == .unchanged)
            #expect(encoder.encode(try frame(["three"], budget: 2)).kind == .full)
        }
    }

    @Test func slowEncoderRecoversAllOpeningHistoryFromTheLatestPollOnly() throws {
        let trace = try CmuxOpeningHistoryTrace()
        var encoder = CmuxGridEncoder()
        let terminal = CmuxVTModel(columns: 32, rows: 4)
        terminal.feed(encoder.encode(trace.latest).bytes)
        #expect(terminal.history.map { $0.map(\.text).joined() } == trace.history)
        #expect(terminal.screen[0].map(\.text).joined() == "latest")
        #expect(encoder.encode(trace.latest).kind == .unchanged)
        var lateViewer = CmuxGridEncoder()
        let cleared = CmuxVTModel(columns: 32, rows: 4)
        cleared.feed(lateViewer.encode(trace.cleared).bytes)
        #expect(cleared.history.isEmpty)
    }

    @Test func keepsTheLatestReadingOfTheHostsClock() throws {
        var reader = CmuxHostLoop.Reader()
        #expect(reader.takeHostTime() == nil)
        _ = reader.read(try lines(["connected", "alive", "inventory"]))
        #expect(reader.takeHostTime() == 500.25)
        #expect(reader.takeHostTime() == nil)
    }

    @Test func skipsWhatAShellPrintsAroundTheEvents() throws {
        var reader = CmuxHostLoop.Reader()
        var output = Data("motd\n".utf8)
        output.append(try lines(["alive"]))
        #expect(reader.read(output) == [.alive])
    }

    @Test func dropsALineTooLongToBeAnEventAndReadsOn() throws {
        var reader = CmuxHostLoop.Reader()
        #expect(reader.read(Data(repeating: UInt8(ascii: "x"), count: CmuxHostLoop.Reader.lineLimit + 1)).isEmpty)
        #expect(reader.read(Data(#"{"t":"alive"}"#.utf8 + [10])).isEmpty)
        #expect(reader.read(try lines(["alive"])) == [.alive])
    }

    @Test func theScriptHandsItsInputToPython() {
        let script = CmuxHostLoop.script(.loop, client: "phone")
        #expect(script.hasPrefix("{\n"))
        #expect(script.hasSuffix("loop 'phone'\n}\n"))
        #expect(script.contains("exec \"$p\" -I -u -c '"))
        #expect(CmuxHostLoop.script(.probe, client: "p").hasSuffix("probe 'p'\n}\n"))
    }

    @Test func theSystemPythonRunsOnlyWithTheDeveloperTools() {
        let script = CmuxHostLoop.script(.loop, client: "phone")
        #expect(script.contains("/usr/bin/xcode-select -p"))
        #expect(!CmuxHostLoop.otherPythons.contains(CmuxHostLoop.systemPython))
    }

    @Test func theProgramNeverWritesASettingOrAStickyViewport() {
        let program = CmuxHostLoop.program
        #expect(!program.contains("socketControlMode"))
        #expect(!program.contains("defaults write"))
        #expect(!program.contains("settings."))
    }

    @Test func theProgramPromotesHelperWorkingStatusWhenCmuxReportsNoneOrIdle() {
        let program = CmuxHostLoop.program
        #expect(program.contains("def is_cmux_attention_state(state):"))
        #expect(program.contains(#"elif (helper_status == "working""#))
        let askRange = program.range(of: #"summary.get("k") == "ask""#)
        let workingRange = program.range(of: #"elif (helper_status == "working""#)
        #expect(askRange != nil && workingRange != nil && askRange!.lowerBound < workingRange!.lowerBound)
    }

    @Test func readerReassemblesGridWireDeltaOffMainActor() throws {
        var reader = CmuxHostLoop.Reader(gridDecoder: { line, previous in
            try? CmuxGrid.decodeWireEnvelope(from: line, previous: previous as? CmuxGrid)
        })
        let fullLine = Data(
            ##"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":1,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","columns":80,"rows":3,"full":true,"active_screen":"primary","cursor":{"row":0,"column":0,"visible":true},"modes":[{"code":2004,"ansi":false,"on":true}],"styles":[{"id":1,"bold":true}],"row_spans":[{"row":0,"column":0,"text":"keep-row-0","style_id":1},{"row":1,"column":0,"text":"old-row-1","style_id":1},{"row":2,"column":0,"text":"clear-me","style_id":1}],"scrollback_rows":1,"scrollback_spans":[{"row":0,"column":0,"text":"sb-line","style_id":1}],"terminal_theme":{"foreground":"#ffffff","background":"#000000","palette":["#000000"]}}}"##
                .utf8
        ) + Data([10])
        let deltaLine = Data(
            #"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":2,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","columns":80,"rows":3,"full":true,"active_screen":"primary","cursor":{"row":1,"column":9,"visible":true},"styles":[{"id":2,"italic":true}],"row_spans":[{"row":1,"column":0,"text":"new-row-1","style_id":2}],"row_spans_delta":true,"dirty_rows":[1,2],"scrollback_rows":1,"scrollback_unchanged":true,"theme_unchanged":true,"modes_unchanged":true}}"#
                .utf8
        ) + Data([10])

        let firstEvents = reader.read(fullLine)
        let secondEvents = reader.read(deltaLine)
        guard case .grid(let secondFrame) = secondEvents.first else {
            Issue.record("Expected second grid event")
            return
        }
        #expect(firstEvents.count == 1)
        #expect(secondFrame.decodedGrid != nil)
        let resolved = try secondFrame.decodeGrid(CmuxGrid.self)
        #expect(resolved.modes == [CmuxGrid.Mode(code: 2004, ansi: false, on: true)])
        #expect(resolved.theme?.foreground == CmuxGrid.RGB(255, 255, 255))
        #expect(resolved.scrollbackSpans.map(\.text) == ["sb-line"])
        #expect(resolved.rowSpans.map { "\($0.row):\($0.text)" } == ["0:keep-row-0", "1:new-row-1"])
        #expect(resolved.rowSpans[0].style.flags.contains(.bold))
        #expect(resolved.rowSpans[1].style.flags.contains(.italic))
        #expect(resolved.cursor?.row == 1 && resolved.cursor?.column == 9)
    }

    @Test func readerReassemblesInventoryWorkspaceDelta() throws {
        var reader = CmuxHostLoop.Reader()
        let full = Data(
            #"{"t":"inventory","gen":1,"wheel":true,"groups":[{"id":"g1","name":"Main","is_collapsed":false,"is_pinned":true}],"workspaces":[{"id":"w1","title":"One","terminals":[{"id":"11111111-1111-4111-8111-111111111111","title":"t1","is_ready":true}]},{"id":"w2","title":"Two","terminals":[{"id":"22222222-2222-4222-8222-222222222222","title":"t2","is_ready":true}]}]}"#
                .utf8
        ) + Data([10])
        let delta = Data(
            #"{"t":"inventory","gen":1,"wheel":true,"delta":true,"workspace_ids":["w1","w2"],"workspaces":[{"id":"w2","title":"Two Updated","terminals":[{"id":"22222222-2222-4222-8222-222222222222","title":"t2-new","is_ready":true}]}]}"#
                .utf8
        ) + Data([10])

        _ = reader.read(full)
        let events = reader.read(delta)
        guard case .inventory(_, let merged) = events.first else {
            Issue.record("Expected merged inventory event")
            return
        }
        #expect(merged.groups.map(\.name) == ["Main"])
        #expect(merged.workspaces.map(\.title) == ["One", "Two Updated"])
        #expect(merged.workspaces[0].terminals.first?.title == "t1")
        #expect(merged.workspaces[1].terminals.first?.title == "t2-new")
    }

    @Test func foregroundByTtyPrefersLaunchedAgentOverLoginLeader() {
        #expect(CmuxHostLoop.program.contains(#"is_login = os.path.basename(command.strip()) == "login""#))
        #expect(CmuxHostLoop.program.contains("candidate = (is_login, pid != group, int(pid), command,"))
    }

    @Test func promoteMobileSizePolicyReassertsOnCarriedPriorityAndMissingParticipant() {
        let program = CmuxHostLoop.program
        #expect(program.contains("if now - attachment.size_changed_at < 6.0:"))
        #expect(program.contains("attachment.renew_at = min(attachment.renew_at, now + 0.15)"))
        #expect(program.contains("was_policy_set = attachment.policy_set"))
        #expect(program.contains("if not was_policy_set:"))
        #expect(program.contains("attachment.mismatch_nudges"))
        #expect(program.contains("attachment.nudge_deadline = max(attachment.nudge_deadline, attachment.nudge_restore_at + 0.5)"))
        #expect(program.contains("and got_cols == want_cols"))
        #expect(program.contains("and target[1] > prev_size[1]"))
        #expect(program.contains("if was_asserting and attachment.size == target and (now - attachment.size_changed_at) < 6.0:"))
    }

    @Test func hostLoopNormalizesSpinnerTitlesAndTracksLiveProgramStatusAndOmpOutput() {
        let program = CmuxHostLoop.program
        #expect(program.contains("def strip_title_spinners("))
        #expect(program.contains("def title_has_spinner("))
        #expect(program.contains("def note_program_status_event("))
        #expect(program.contains("def track_omp_output_working("))
        #expect(program.contains(#""codex", "claude""#))
        #expect(program.contains(#"OUTPUT_ACTIVITY_PROGRAMS = OMP_PROGRAMS | frozenset({"codex"})"#))
    }

    @Test func readerReassemblesScrollbackAppendDeltaAndWindowShrink() throws {
        var reader = CmuxHostLoop.Reader(gridDecoder: { line, previous in
            try? CmuxGrid.decodeWireEnvelope(from: line, previous: previous as? CmuxGrid)
        })
        let fullLine = Data(
            ##"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":1,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","columns":80,"rows":2,"full":true,"active_screen":"primary","render_epoch":"e1","row_space_revision":1,"history_rows":4,"scrollback_rows":4,"styles":[{"id":1,"bold":true}],"row_spans":[{"row":0,"column":0,"text":"screen-0","style_id":1}],"scrollback_spans":[{"row":0,"column":0,"text":"sb-0","style_id":1},{"row":1,"column":0,"text":"sb-1","style_id":1},{"row":2,"column":0,"text":"sb-2","style_id":1},{"row":3,"column":0,"text":"sb-3","style_id":1}]}}"##
                .utf8
        ) + Data([10])
        // Streaming primary screen appends 1 new row onto a 4-row rolling window (drops sb-0, appends sb-4).
        let appendDeltaLine = Data(
            #"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":2,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","columns":80,"rows":2,"full":true,"active_screen":"primary","render_epoch":"e1","row_space_revision":1,"history_rows":5,"scrollback_rows":4,"styles":[{"id":2,"italic":true}],"row_spans":[{"row":0,"column":0,"text":"screen-1","style_id":2}],"row_spans_delta":true,"dirty_rows":[0],"scrollback_spans":[{"row":3,"column":0,"text":"sb-4","style_id":2}],"scrollback_spans_delta":true,"scrollback_pushed":1,"theme_unchanged":true,"modes_unchanged":true}}"#
                .utf8
        ) + Data([10])
        // Backfill-to-live shrink (4 -> 2 rows, 0 pushed): keeps last 2 rows without re-sending them.
        let shrinkDeltaLine = Data(
            #"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":3,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","columns":80,"rows":2,"full":true,"active_screen":"primary","render_epoch":"e1","row_space_revision":1,"history_rows":5,"scrollback_rows":2,"styles":[],"row_spans":[],"row_spans_delta":true,"dirty_rows":[],"scrollback_spans":[],"scrollback_spans_delta":true,"scrollback_pushed":0,"theme_unchanged":true,"modes_unchanged":true}}"#
                .utf8
        ) + Data([10])

        _ = reader.read(fullLine)
        let secondEvents = reader.read(appendDeltaLine)
        guard case .grid(let secondFrame) = secondEvents.first else {
            Issue.record("Expected append delta grid event")
            return
        }
        let appended = try secondFrame.decodeGrid(CmuxGrid.self)
        #expect(appended.scrollbackSpans.map { "\($0.row):\($0.text)" } == ["0:sb-1", "1:sb-2", "2:sb-3", "3:sb-4"])
        #expect(appended.scrollbackSpans[0].style.flags.contains(.bold))
        #expect(appended.scrollbackSpans[3].style.flags.contains(.italic))

        let thirdEvents = reader.read(shrinkDeltaLine)
        guard case .grid(let thirdFrame) = thirdEvents.first else {
            Issue.record("Expected shrink delta grid event")
            return
        }
        let shrunk = try thirdFrame.decodeGrid(CmuxGrid.self)
        #expect(shrunk.scrollbackSpans.map { "\($0.row):\($0.text)" } == ["0:sb-3", "1:sb-4"])
    }

    @Test func cachedBootstrapScriptStaysUnder2KBAndSignalsNeedScriptOnce() {
        let cached = CmuxHostLoop.cachedScript(.loop, client: "phone")
        #expect(cached.utf8.count < 2_000, "Cached bootstrap should fit in 1-2 TCP segments, got \(cached.utf8.count) bytes")
        #expect(cached.contains("cmux_loop_\(CmuxHostLoop.programHash)"))
        #expect(cached.contains("/opt/homebrew/bin/python3"))
        #expect(cached.contains("/usr/bin/xcode-select -p"))

        var reader = CmuxHostLoop.Reader()
        let events = reader.read(Data("{\"t\":\"need_script\",\"hash\":\"\(CmuxHostLoop.programHash)\"}\n".utf8))
        #expect(events.isEmpty)
        #expect(reader.takeNeedsScriptPayload() == true)
        #expect(reader.takeNeedsScriptPayload() == false)
    }

    @Test func hostLoopBoostsPollingOnTypedInputAndKeys() {
        let program = CmuxHostLoop.program
        #expect(program.contains(#"self.send(attachment, "mobile.terminal.input", params, fence=True, boost=True)"#))
        #expect(program.contains(#"self.send(attachment, "mobile.terminal.paste", dict(params, submit_key="none"), fence=True, boost=True)"#))
        #expect(program.contains(#"self.send(attachment, "surface.send_key", {"surface_id": attachment.surface, "key": pressed}, fence=True, boost=True)"#))
    }
}

/// The reader can decode all these frames before a consumer takes a single one.
struct CmuxOpeningHistoryTrace {
    let viewport: CmuxGrid
    let deep: CmuxGrid
    let latest: CmuxGrid
    let cleared: CmuxGrid
    let history = (0..<2_000).map { "history-\($0)" }

    init() throws {
        func frame(_ text: String, words: [String], budget: Int, previous: CmuxGrid?) throws -> CmuxGrid {
            let object: [String: Any] = [
                "format": CmuxGrid.format, "surface_id": "p", "columns": 32, "rows": 4,
                "row_spans": [["row": 0, "column": 0, "text": text]],
                "max_scrollback_rows": budget, "scrollback_rows": words.count,
                "scrollback_spans": words.enumerated().map { ["row": $0.offset, "column": 0, "text": $0.element] }
            ]
            return try CmuxGrid.decodeWire(from: JSONSerialization.data(withJSONObject: object), previous: previous)
        }
        viewport = try frame("opening", words: [], budget: 0, previous: nil)
        deep = try frame("backfill", words: history, budget: 2_000, previous: viewport)
        latest = try frame("latest", words: Array(history.suffix(240)), budget: 240, previous: deep)
        cleared = try frame("cleared", words: [], budget: 240, previous: latest)
    }
}
