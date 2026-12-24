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
                let kind = detectedAgentKind(for: terminal)
                let status = effectiveStatus(for: terminal, kind: kind)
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

    static func detectedAgentKind(for terminal: CmuxInventory.Terminal) -> String? {
        agentKind(terminal.agentSource) ?? terminal.foregroundExecutable.flatMap { path in
            agentKind((path as NSString).lastPathComponent)
        }
    }

    static func effectiveStatus(
        for terminal: CmuxInventory.Terminal, kind: String? = nil
    ) -> AgentStatus {
        let resolvedKind = kind ?? detectedAgentKind(for: terminal)
        let parsed = agentStatus(terminal.agentState, holdsAgent: resolvedKind != nil)
        let rawStatus: AgentStatus =
            parsed == .idle && terminal.agentState == nil && TerminalTitleGlyphs.hasSpinner(terminal.title)
            ? .working : parsed
        return terminal.summary?.kind == .ask && rawStatus != .error ? .blocked : rawStatus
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

    /// What cmux's hooks write before a tool's own text: Claude's verbose
    /// status is "Reading <file>", "Editing <file>", "Writing <file>",
    /// "Running <command>", "Searching <pattern>", "Grep <pattern>",
    /// "Fetching URL", "Search: <query>" or "Web search", and its stock ones
    /// are "Running", "Running subagents" and "Waiting" (cmux CLI
    /// `describeToolUse` and the claude-hook `pre-tool-use` case).
    private static let workPrefixes = [
        "running", "waiting", "reading", "editing", "writing", "searching", "search", "grep", "fetching", "web search",
        "thinking",
    ]
    /// The agent names cmux puts before "needs input" and "error" (its agent
    /// catalog's display names), lowercased.
    private static let producerNames: Set<String> = [
        "claude code", "claude teams", "codex", "opencode", "grok", "pi", "omp", "campfire", "amp", "cursor",
        "gemini", "kiro", "antigravity", "rovo dev", "hermes agent", "copilot", "codebuddy", "factory",
        "cmux omo", "cmux omx", "cmux omc",
    ]
    private static let attention: [String: AgentStatus] = [
        "needs input": .blocked, "error": .error, "rate limit": .error, "auth error": .error, "network error": .error,
    ]

    /// `state` is the text of the pane's sidebar status entry in cmux's own
    /// wording, and null once the agent's session ended or cmux restarted.
    /// Only wording cmux's hooks are known to write is read: the stock
    /// statuses, a tool's "Reading <file>" and its kind, and "<Agent> needs
    /// input" or "<Agent> error" for a named Agent. What follows a tool's
    /// verb is never read for attention, so "Running error.log" is work.
    /// Text no hook is known to write (a subagent's description, a bare tool
    /// name, another language's wording) says nothing readable, and a pane
    /// that holds an Agent and says nothing readable is Idle; one that holds
    /// none stays unknown. Telling those apart needs structured evidence,
    /// not this text.
    private static func agentStatus(_ state: String?, holdsAgent: Bool) -> AgentStatus {
        let words = (state ?? "").lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        switch words {
        case "blocked", "awaiting approval", "waiting for input": return .blocked
        case "done", "completed": return .done
        case "idle": return .idle
        case "working": return .working
        case "failed": return .error
        default: break
        }
        if workPrefixes.contains(where: { words == $0 || words.hasPrefix($0 + " ") }) { return .working }
        if let named = attentionNamed(words) { return named }
        return holdsAgent ? .idle : .unknown
    }

    private static func attentionNamed(_ words: String) -> AgentStatus? {
        if let bare = attention[words] { return bare }
        for name in producerNames where words.hasPrefix(name + " ") {
            if let status = attention[String(words.dropFirst(name.count + 1))] { return status }
        }
        return nil
    }
}
