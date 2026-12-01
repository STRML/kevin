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

    private static let commands: [(String, Int, CmuxCommand)] = [
        ("attach", 1, .attach(surfaceID: surface)),
        ("detach", 2, .detach(surfaceID: surface)),
        ("input", 3, .input(surfaceID: surface, text: "echo héllo 漢字 👩‍💻\r", paste: false)),
        ("paste", 4, .input(surfaceID: surface, text: "one\ntwo", paste: true)),
        ("viewport", 6, .viewport(surfaceID: surface, columns: 50, rows: 30)),
        ("clearViewport", 7, .clearViewport(surfaceID: surface)),
        ("createTerminal", 8, .createTerminal(workspaceID: workspace)),
        (
            "launch", 11,
            .createTerminal(
                workspaceID: workspace, cwd: "/Users/example/project", argv: ["claude", "--model", "it's"],
                environment: ["CLAUDE_CONFIG_DIR": "/Users/example/two", "BLANK": ""])
        ),
        ("closeSurface", 9, .closeSurface(surfaceID: surface, force: true)),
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
            #expect(try object(command.line(id: id, generation: 1)) == expected, "\(name)")
        }
        let key = try #require(CmuxKey.control("c"))
        let expected = try CmuxWireVectors.line("commands", "key") as NSDictionary
        #expect(try object(CmuxCommand.key(surfaceID: Self.surface, key).line(id: 5, generation: 1)) == expected)
        #expect(try object(CmuxCommand.ping) == CmuxWireVectors.line("commands", "ping") as NSDictionary)
    }

    @Test func onlyLettersMakeControlKeys() {
        #expect(CmuxKey.control("C") == CmuxKey.control("c"))
        #expect(CmuxKey.control("é") == nil)
        #expect(CmuxKey.control("1") == nil)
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
        #expect(workspace.terminals[1].foregroundPID == nil)
        #expect(workspace.terminals[1].agentSource == nil)
        #expect(workspace.terminals[1].currentDirectory == nil)
        #expect(!workspace.terminals[1].isReady)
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
                == .detached(generation: 1, surfaceID: Self.surface, reason: .closed))
        #expect(
            try CmuxWireVectors.event("viewportLost")
                == .viewportLost(generation: 1, surfaceID: Self.surface, reason: .takenOver))
        #expect(try CmuxWireVectors.event("alive") == .alive)
        #expect(
            try CmuxWireVectors.event("connected")
                == .connected(generation: 1, socket: "/Users/example/.local/state/cmux/cmux.sock"))
    }

    @Test func resultsDecode() throws {
        #expect(
            try CmuxWireVectors.event("resultOK")
                == .result(id: 8, .success(CmuxReply(surfaceID: CmuxWireVectors.created))))
        #expect(
            try CmuxWireVectors.event("resultError")
                == .result(
                    id: 3, .failure(CmuxCommandError(code: .disconnected, message: "cmux is not connected"))))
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
}
