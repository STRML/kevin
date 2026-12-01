import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxConsoleProjectionTests {
    @Test func onlyListedTerminalSurfacesBecomeRowsAndKeepTheirIDWhenMoved() throws {
        let work = UUID().uuidString
        let other = UUID().uuidString
        let ids = (0..<22).map { _ in UUID().uuidString }
        let terminals: [[String: Any]] = ids.enumerated().map { index, id in
            var terminal: [String: Any] = ["id": id, "title": "Terminal \(index)", "current_directory": "/work/\(index)",
                                           "is_focused": false, "is_ready": true]
            if index == 2 { terminal["agent_source"] = "claude_code"; terminal["agent_state"] = "Running" }
            return terminal
        }
        func rows(_ workID: String, name: String) throws -> ConsolePaneRowBuilder {
            let json: [String: Any] = [
                "groups": [],
                "workspaces": [["id": workID, "window_id": UUID().uuidString, "title": name,
                                "current_directory": "/work", "is_selected": false, "is_pinned": false,
                                "unread_count": 0, "has_unread": false, "terminals": terminals,
                                "surfaces": [["kind": "browser", "surface_id": UUID().uuidString]]]],
                "workers": [["id": UUID().uuidString, "title": "headless worker", "agent_source": "codex"]]
            ]
            let data = try JSONSerialization.data(withJSONObject: json)
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            return ConsolePaneRowBuilder(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                         inventory: CmuxOrganization.snapshot(inventory))
        }
        for (workspace, name) in [(work, "Build"), (other, "Review")] {
            let builder = try rows(workspace, name: name)
            let agents = builder.agentRows(liveChange: { _ in nil })
            let panes = builder.terminalRows(agents: agents, liveChange: { _ in nil })
            #expect(Set(panes.keys) == Set(ids))
            #expect(Set(agents.keys) == [ids[2]])
            #expect(agents[ids[2]]?.workspaceLabel == name)
            #expect(panes[ids[2]]?.pane.cwd == "/work/2")
            #expect(panes[ids[2]]?.displayTitle == "Terminal 2")
            #expect(panes[ids[2]]?.workspaceID == workspace)
        }
    }
}
