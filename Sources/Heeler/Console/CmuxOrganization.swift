import Foundation

enum CmuxOrganization {
    static func snapshot(_ inventory: CmuxInventory) -> SessionSnapshot {
        var workspaces: [WorkspaceInfo] = []
        var tabs: [TabInfo] = []
        var panes: [PaneInfo] = []
        var agents: [AgentInfo] = []
        var spaces: Set<UUID> = []
        var surfaces: Set<UUID> = []
        for space in inventory.workspaces {
            guard let workspace = UUID(uuidString: space.id), spaces.insert(workspace).inserted else { continue }
            let terminals = space.terminals.filter {
                guard let id = UUID(uuidString: $0.id) else { return false }
                return surfaces.insert(id).inserted
            }
            workspaces.append(WorkspaceInfo(
                activeTabID: terminals.first(where: \.isFocused)?.id ?? terminals.first?.id ?? "",
                agentStatus: .unknown, focused: space.isSelected, label: space.title,
                number: workspaces.count + 1, paneCount: terminals.count, tabCount: terminals.count, workspaceID: space.id))
            for (index, terminal) in terminals.enumerated() {
                let id = terminal.id
                let cwd = terminal.currentDirectory ?? space.currentDirectory ?? ""
                let title = terminal.title
                let stripped = TerminalTitleGlyphs.strip(title)
                let kind = agentKind(terminal.agentSource) ?? terminal.foregroundExecutable.flatMap { path in
                    agentKind((path as NSString).lastPathComponent)
                }
                let status = agentStatus(terminal.agentState, holdsAgent: kind != nil)
                tabs.append(TabInfo(agentStatus: status, focused: terminal.isFocused, label: title,
                                    number: index + 1, paneCount: 1, tabID: id, workspaceID: space.id))
                panes.append(PaneInfo(
                    agentStatus: status, focused: terminal.isFocused, paneID: id, revision: 0,
                    tabID: id, terminalID: id, workspaceID: space.id, agent: kind,
                    cwd: cwd, foregroundCwd: terminal.currentDirectory, terminalTitle: title,
                    terminalTitleStripped: stripped, title: title))
                if let kind {
                    agents.append(AgentInfo(
                        agentStatus: status, focused: terminal.isFocused, paneID: id, revision: 0,
                        tabID: id, terminalID: id, workspaceID: space.id, agent: kind, cwd: cwd,
                        foregroundCwd: terminal.currentDirectory, terminalTitle: title,
                        terminalTitleStripped: stripped, tokens: [:]))
                }
            }
        }
        return SessionSnapshot(agents: agents, layouts: [], panes: panes, protocolVersion: 0, tabs: tabs,
                               version: "", workspaces: workspaces)
    }

    static func agentKind(_ source: String?) -> String? {
        guard let source else { return nil }
        switch source.lowercased() {
        case "claude_code", "claude-code": return "claude"
        case "cursor-agent": return "cursor"
        case "kiro-cli": return "kiro"
        case "antigravity": return "agy"
        case "oh-my-pi", "oh_my_pi": return "omp"
        default: return SupportedAgentKind(rawValue: source.lowercased())?.rawValue
        }
    }

    /// `state` is the text of the pane's sidebar status entry in cmux's own
    /// wording, such as "Running", "Idle", "Claude Code needs input", "Codex
    /// error" or "Running subagents", and null once the agent's session ended
    /// or cmux restarted. A pane that holds an Agent and says nothing
    /// readable is Idle; one that holds none stays unknown.
    private static func agentStatus(_ state: String?, holdsAgent: Bool) -> AgentStatus {
        let words = (state ?? "").lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        switch words {
        case "blocked", "awaiting approval", "waiting for input": return .blocked
        case "done", "completed": return .done
        case "idle": return .idle
        case "working", "waiting": return .working
        case "failed": return .error
        default: break
        }
        if words.hasSuffix("needs input") { return .blocked }
        if words.hasSuffix("error") || words.hasSuffix("rate limit") { return .error }
        if words.hasPrefix("running") { return .working }
        return holdsAgent ? .idle : .unknown
    }
}
