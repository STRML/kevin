import Foundation

/// A Swift-owned ordinal handle and the live metadata behind it. The snapshot
/// never prints any remote-controlled string: handles are generated here and
/// resolved back to live entities before every write.
struct CoordinatorHandleRegistry: Equatable, Sendable {
    struct HostEntry: Equatable, Sendable {
        let handle: String
        let id: Host.ID
        let hostName: String
    }

    struct WorkspaceEntry: Equatable, Sendable {
        let handle: String
        let hostID: Host.ID
        let workspace: ConsoleWorkspace
    }

    struct AgentEntry: Equatable, Sendable {
        let handle: String
        let agentID: ConsoleAgent.ID
        let agentSession: AgentSessionInfo?
        let workspaceLabel: String?
        let repoName: String?
        let hostName: String
        let kindLabel: String
        let displayName: String
        let kindSearchText: String
        let remoteTitleSearchText: String
        let repoSearchText: String
        let workspaceSearchText: String
        let cwdSearchText: String
        let paneID: String
    }

    var hosts: [String: HostEntry] = [:]
    var workspaces: [String: WorkspaceEntry] = [:]
    var agents: [String: AgentEntry] = [:]

    func agentEntry(forHandle handle: String) -> AgentEntry? {
        agents[handle]
    }

    /// Resolves `handle` against the live bridge, rejecting a handle whose
    /// agent disappeared, whose session was replaced, or whose host/workspace
    /// is no longer live.
    @MainActor
    func revalidateAgent(
        handle: String,
        bridge: CoordinatorConsoleBridge
    ) -> ConsoleAgent? {
        guard let entry = agents[handle] else { return nil }
        return Self.liveAgent(id: entry.agentID, expectedSession: entry.agentSession, bridge: bridge)
    }

    /// Resolves a stored agent id and session against the live bridge.
    @MainActor
    func revalidateAgent(
        id: ConsoleAgent.ID,
        expectedSession: AgentSessionInfo?,
        bridge: CoordinatorConsoleBridge
    ) -> ConsoleAgent? {
        Self.liveAgent(id: id, expectedSession: expectedSession, bridge: bridge)
    }

    /// Shared live-agent validation used by untainted and tainted paths.
    @MainActor
    static func liveAgent(
        id: ConsoleAgent.ID,
        expectedSession: AgentSessionInfo?,
        bridge: CoordinatorConsoleBridge
    ) -> ConsoleAgent? {
        guard let live = bridge.agents.first(where: { $0.id == id }),
            live.agent.agentSession == expectedSession,
            bridge.connectedHostIDs.contains(live.hostID),
            CoordinatorWorldSnapshot.mappedAgentStatus(live.agent.status) != "unknown",
            workspaceExists(for: live, bridge: bridge)
        else { return nil }
        return live
    }

    @MainActor
    static func workspaceExists(for agent: ConsoleAgent, bridge: CoordinatorConsoleBridge) -> Bool {
        guard !agent.agent.workspaceID.isEmpty else { return true }
        return bridge.workspacesByHost[agent.hostID]?.contains(where: {
            $0.id == agent.agent.workspaceID
        }) ?? false
    }

    @MainActor
    func revalidateHost(handle: String, bridge: CoordinatorConsoleBridge) -> Host.ID? {
        guard let entry = hosts[handle],
            bridge.hosts.contains(where: { $0.id == entry.id })
        else { return nil }
        return entry.id
    }

    @MainActor
    func revalidateWorkspace(
        handle: String,
        bridge: CoordinatorConsoleBridge
    ) -> (hostID: Host.ID, workspace: ConsoleWorkspace)? {
        guard let entry = workspaces[handle],
            let live = bridge.workspacesByHost[entry.hostID]?.first(where: {
                $0.id == entry.workspace.id
                    && $0.checkoutPath == entry.workspace.checkoutPath
                    && $0.launchDirectory == entry.workspace.launchDirectory
            })
        else { return nil }
        return (entry.hostID, live)
    }

    /// Fuzzy match across all live agents, optionally including saved-only
    /// chat sessions for read/focus tools. Mutating targets use live only.
    func resolveTarget(
        _ query: String,
        includeSaved: Bool,
        savedAgentIDs: Set<ConsoleAgent.ID>
    ) -> CoordinatorTargetResolution {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notFound }

        if let entry = agents[trimmed] {
            return .unique(
                Self.candidate(for: entry, score: Int.max, matchedOnlyRemoteTitle: false, isLive: true))
        }

        let tokens = Self.searchTokens(trimmed)
        guard !tokens.isEmpty else { return .notFound }

        let liveCandidates = agents.values.compactMap { entry -> CoordinatorTargetCandidate? in
            guard let scored = Self.score(tokens: tokens, entry: entry), scored.score > 0 else { return nil }
            return Self.candidate(
                for: entry,
                score: scored.score,
                matchedOnlyRemoteTitle: scored.matchedOnlyRemoteTitle,
                isLive: true)
        }
        if !liveCandidates.isEmpty {
            return Self.resolve(candidates: liveCandidates)
        }

        let savedCandidates = savedCandidates(
            savedAgentIDs: savedAgentIDs,
            tokens: tokens
        )
        guard !savedCandidates.isEmpty else { return .notFound }
        if includeSaved {
            return Self.resolve(candidates: savedCandidates)
        }
        return .savedNotLive(savedCandidates[0])
    }

    private func savedCandidates(
        savedAgentIDs: Set<ConsoleAgent.ID>,
        tokens: [String]
    ) -> [CoordinatorTargetCandidate] {
        let liveIDs = Set(agents.values.map(\.agentID))
        let saved = savedAgentIDs.filter { !liveIDs.contains($0) }
        var scored: [CoordinatorTargetCandidate] = []
        let hostNamesByID = Dictionary(hosts.values.map { ($0.id, $0.hostName) }, uniquingKeysWith: { first, _ in first })
        for id in saved.sorted(by: Self.savedSort) {
            let hostName = hostNamesByID[id.hostID] ?? "that Host"
            let paneTokens = Self.searchTokens(id.paneID)
            let hostTokens = Self.searchTokens(hostName)
            var score = 0
            for token in tokens {
                let paneMatch = Self.matches(token, inTokens: paneTokens, text: id.paneID.lowercased())
                let hostMatch = Self.matches(token, inTokens: hostTokens, text: hostName.lowercased())
                if paneMatch {
                    score += 4
                } else if hostMatch {
                    score += 2
                } else {
                    score = 0
                    break
                }
            }
            guard score > 0 else { continue }
            scored.append(
                CoordinatorTargetCandidate(
                    agentID: id,
                    agentHandle: nil,
                    agentSession: nil,
                    kindLabel: "saved session",
                    hostName: hostName,
                    workspaceLabel: nil,
                    repoName: nil,
                    displayName: "saved session",
                    score: score,
                    matchedOnlyRemoteTitle: false,
                    isLive: false))
        }
        return scored.sorted(by: Self.candidateSort)
    }

    private static func savedSort(_ lhs: ConsoleAgent.ID, _ rhs: ConsoleAgent.ID) -> Bool {
        if lhs.hostID != rhs.hostID {
            return lhs.hostID.uuidString < rhs.hostID.uuidString
        }
        return lhs.paneID < rhs.paneID
    }

    private static func candidate(
        for entry: AgentEntry,
        score: Int,
        matchedOnlyRemoteTitle: Bool,
        isLive: Bool
    ) -> CoordinatorTargetCandidate {
        CoordinatorTargetCandidate(
            agentID: entry.agentID,
            agentHandle: entry.handle,
            agentSession: entry.agentSession,
            kindLabel: entry.kindLabel,
            hostName: entry.hostName,
            workspaceLabel: entry.workspaceLabel,
            repoName: entry.repoName,
            displayName: entry.displayName,
            score: score,
            matchedOnlyRemoteTitle: matchedOnlyRemoteTitle,
            isLive: isLive)
    }

    private static func resolve(candidates: [CoordinatorTargetCandidate]) -> CoordinatorTargetResolution {
        let sorted = candidates.sorted(by: candidateSort)
        guard let best = sorted.first else { return .notFound }
        if sorted.count == 1 {
            return .unique(best)
        }
        let second = sorted[1]
        // Only auto-select one candidate when it decisively outscores every
        // other match; close scores surface the disambiguation picker so a
        // prompt is never silently routed to the wrong session.
        if best.score >= second.score + 4 {
            return .unique(best)
        }
        let close = sorted.filter { best.score - $0.score < 4 }
        return .ambiguous(Array(close.prefix(5)))
    }

    private static func candidateSort(
        _ lhs: CoordinatorTargetCandidate,
        _ rhs: CoordinatorTargetCandidate
    ) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        if lhs.kindLabel != rhs.kindLabel { return lhs.kindLabel < rhs.kindLabel }
        if lhs.hostName != rhs.hostName { return lhs.hostName < rhs.hostName }
        return lhs.agentID.paneID < rhs.agentID.paneID
    }

    private static func searchTokens(_ text: String) -> [String] {
        let stopWords: Set<String> = [
            "the", "a", "an", "in", "on", "at", "of", "to", "for", "with",
            "and", "please", "session", "agent", "that", "this", "my", "it",
        ]
        var tokens: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                if !stopWords.contains(current) { tokens.append(current) }
                current = ""
            }
        }
        if !current.isEmpty, !stopWords.contains(current) {
            tokens.append(current)
        }
        return tokens
    }

    private static func score(
        tokens: [String],
        entry: AgentEntry
    ) -> (score: Int, matchedOnlyRemoteTitle: Bool)? {
        let fields: [(text: String, tokens: [String], weight: Int, remoteTitle: Bool)] = [
            (entry.kindSearchText.lowercased(), searchTokens(entry.kindSearchText), 6, false),
            (entry.repoSearchText.lowercased(), searchTokens(entry.repoSearchText), 5, false),
            (entry.workspaceSearchText.lowercased(), searchTokens(entry.workspaceSearchText), 4, false),
            (entry.remoteTitleSearchText.lowercased(), searchTokens(entry.remoteTitleSearchText), 1, true),
            (entry.cwdSearchText.lowercased(), searchTokens(entry.cwdSearchText), 2, false),
            (entry.hostName.lowercased(), searchTokens(entry.hostName), 2, false),
            (entry.paneID.lowercased(), searchTokens(entry.paneID), 2, false),
        ]
        var total = 0
        var usedRemoteTitle = false
        var usedNonRemote = false
        for token in tokens {
            var best = 0
            for field in fields where matches(token, inTokens: field.tokens, text: field.text) {
                best = max(best, field.weight)
                if field.remoteTitle {
                    usedRemoteTitle = true
                } else {
                    usedNonRemote = true
                }
            }
            guard best > 0 else { return nil }
            total += best
        }
        return (total, usedRemoteTitle && !usedNonRemote)
    }

    private static func matches(_ token: String, inTokens fieldTokens: [String], text: String) -> Bool {
        if fieldTokens.contains(token) { return true }
        guard token.count >= 3 else { return false }
        return text.contains(token)
    }
}

/// One scored live or saved candidate returned by the fuzzy target matcher.
struct CoordinatorTargetCandidate: Equatable, Sendable {
    let agentID: ConsoleAgent.ID
    let agentHandle: String?
    let agentSession: AgentSessionInfo?
    let kindLabel: String
    let hostName: String
    let workspaceLabel: String?
    let repoName: String?
    let displayName: String
    let score: Int
    let matchedOnlyRemoteTitle: Bool
    let isLive: Bool
}

enum CoordinatorTargetResolution: Equatable, Sendable {
    case unique(CoordinatorTargetCandidate)
    case ambiguous([CoordinatorTargetCandidate])
    case savedNotLive(CoordinatorTargetCandidate)
    case notFound
}

/// Sticky per-conversation handle table so `a1`, `host1`, and `ws1` never
/// silently shift to a different session when another session opens, closes,
/// or reorders between turns. Retired handles are never reassigned.
final class CoordinatorHandleTable {
    private var nextHostIndex = 0
    private var nextWorkspaceIndex = 0
    private var nextAgentIndex = 0
    private var hostHandles: [Host.ID: String] = [:]
    private var workspaceHandles: [String: String] = [:]
    private var agentHandles: [String: String] = [:]

    func reset() {
        nextHostIndex = 0
        nextWorkspaceIndex = 0
        nextAgentIndex = 0
        hostHandles.removeAll()
        workspaceHandles.removeAll()
        agentHandles.removeAll()
    }

    func handle(for hostID: Host.ID) -> String {
        if let existing = hostHandles[hostID] { return existing }
        nextHostIndex += 1
        let allocated = "host\(nextHostIndex)"
        hostHandles[hostID] = allocated
        return allocated
    }

    func handle(forWorkspaceID workspaceID: String, hostID: Host.ID) -> String {
        let key = "\(hostID.uuidString)::\(workspaceID)"
        if let existing = workspaceHandles[key] { return existing }
        nextWorkspaceIndex += 1
        let allocated = "ws\(nextWorkspaceIndex)"
        workspaceHandles[key] = allocated
        return allocated
    }

    func handle(for agent: ConsoleAgent) -> String {
        let sessionTag = agent.agent.agentSession.map { "\($0.agent):\($0.kind.rawValue):\($0.value)" } ?? ""
        let key = "\(agent.id.hostID.uuidString)::\(agent.id.paneID)::\(sessionTag)"
        if let existing = agentHandles[key] { return existing }
        nextAgentIndex += 1
        let allocated = "a\(nextAgentIndex)"
        agentHandles[key] = allocated
        return allocated
    }
}

/// Zero-injection structural snapshot. Every line is derived from Swift
/// ordinals, mapped harness kinds, status enums, and the user-entered Host
/// name. Remote workspace ids, agent titles, kinds, and summaries never enter
/// the text.
struct CoordinatorWorldSnapshot: Equatable, Sendable {
    let text: String
    let registry: CoordinatorHandleRegistry

    @MainActor
    static func build(
        from bridge: CoordinatorConsoleBridge,
        handleTable: CoordinatorHandleTable? = nil
    ) -> CoordinatorWorldSnapshot {
        var registry = CoordinatorHandleRegistry()
        var hostLines: [(handle: String, lines: [String])] = []
        var agentsByHostHandle: [String: [String]] = [:]
        var workspacesByHostHandle: [String: [String]] = [:]
        var hostHandlesByID: [Host.ID: String] = [:]
        var kindCounts: [String: Int] = [:]

        var hostCounter = 0
        for host in bridge.hosts {
            hostCounter += 1
            let handle = handleTable?.handle(for: host.id) ?? "host\(hostCounter)"
            let connected = bridge.connectedHostIDs.contains(host.id)
            let hostName = sanitizedLine(host.hostName)
            let entry = CoordinatorHandleRegistry.HostEntry(
                handle: handle,
                id: host.id,
                hostName: hostName)
            registry.hosts[handle] = entry
            hostHandlesByID[host.id] = handle
            hostLines.append(
                (
                    handle: handle,
                    lines: [
                        "- \(handle): \"\(sanitizedQuoted(host.hostName))\" | connection: \(connected ? "connected" : "disconnected") | server: \(host.serverKind.rawValue)"
                    ]
                ))
            workspacesByHostHandle[handle] = []
            agentsByHostHandle[handle] = []
        }

        var workspaceCounter = 0
        for host in bridge.hosts {
            guard let hostHandle = hostHandlesByID[host.id] else { continue }
            for workspace in bridge.workspacesByHost[host.id] ?? [] {
                workspaceCounter += 1
                let handle = handleTable?.handle(forWorkspaceID: workspace.id, hostID: host.id) ?? "ws\(workspaceCounter)"
                let entry = CoordinatorHandleRegistry.WorkspaceEntry(
                    handle: handle,
                    hostID: host.id,
                    workspace: workspace)
                registry.workspaces[handle] = entry
                workspacesByHostHandle[hostHandle, default: []].append(handle)
            }
        }

        var agentCounter = 0
        for agent in bridge.agents {
            guard let hostHandle = hostHandlesByID[agent.hostID],
                let hostEntry = registry.hosts[hostHandle]
            else { continue }
            agentCounter += 1
            let handle = handleTable?.handle(for: agent) ?? "a\(agentCounter)"
            let mappedKind = mappedAgentKind(for: agent.agent.kind)
            let ordinal = (kindCounts[mappedKind] ?? 0) + 1
            kindCounts[mappedKind] = ordinal
            let kindLabel = "\(mappedKind) \(ordinal)"
            let workspace = bridge.workspacesByHost[agent.hostID]?.first(where: {
                $0.id == agent.agent.workspaceID
            })
            let workspaceLabel = workspace?.label ?? agent.workspaceLabel
            let workspaceHandle = workspace.flatMap { matching in
                registry.workspaces.values.first(where: {
                    $0.hostID == agent.hostID && $0.workspace.id == matching.id
                })?.handle
            }
            let repoName = agent.repositoryCheckout?.repoName
            let hostName = hostEntry.hostName
            let entry = CoordinatorHandleRegistry.AgentEntry(
                handle: handle,
                agentID: agent.id,
                agentSession: agent.agent.agentSession,
                workspaceLabel: workspaceLabel,
                repoName: repoName,
                hostName: hostName,
                kindLabel: kindLabel,
                displayName: preferredSessionTitle(for: agent),
                kindSearchText: kindSearchText(kindLabel: kindLabel, mappedKind: mappedKind),
                remoteTitleSearchText: remoteTitleSearchText(agent: agent),
                repoSearchText: repoSearchText(agent: agent),
                workspaceSearchText: workspaceSearchText(agent: agent, workspace: workspace),
                cwdSearchText: cwdSearchText(agent: agent),
                paneID: agent.agent.paneID)
            registry.agents[handle] = entry

            var line = "  - \(handle): \(mappedKind) | status: \(mappedAgentStatus(agent.agent.status))"
            if let workspaceHandle {
                line += " | workspace: \(workspaceHandle)"
            }
            agentsByHostHandle[hostHandle, default: []].append(line)
        }

        var textLines: [String] = ["Hosts:"]
        if hostLines.isEmpty {
            textLines.append("- none")
        }
        for hostLine in hostLines {
            textLines.append(contentsOf: hostLine.lines)
            let workspaceHandles = workspacesByHostHandle[hostLine.handle] ?? []
            if workspaceHandles.isEmpty {
                textLines.append("  Workspaces: none")
            } else {
                textLines.append("  Workspaces: \(workspaceHandles.joined(separator: ", "))")
            }
            let agentLines = agentsByHostHandle[hostLine.handle] ?? []
            if agentLines.isEmpty {
                textLines.append("  Agents: none")
            } else {
                textLines.append("  Agents:")
                textLines.append(contentsOf: agentLines)
            }
        }

        return CoordinatorWorldSnapshot(text: textLines.joined(separator: "\n"), registry: registry)
    }

    /// Maps a remote harness kind onto the canonical Swift enum raw value, or
    /// `"agent"` when it is not a known harness.
    static func mappedAgentKind(for rawKind: String) -> String {
        let normalized = normalizedKind(rawKind)
        if let kind = SupportedAgentKind(rawValue: normalized) { return kind.rawValue }
        if let program = ChatProgram(rawValue: normalized) { return program.rawValue }
        return "agent"
    }

    static func supportedAgentKind(for rawKind: String) -> SupportedAgentKind? {
        SupportedAgentKind(rawValue: normalizedKind(rawKind))
    }

    /// Closed allowlist mapping for remote status strings.
    static func mappedAgentStatus(_ status: AgentStatus) -> String {
        switch status {
        case .idle: return "idle"
        case .working: return "working"
        case .blocked: return "blocked"
        case .done: return "done"
        case .error: return "error"
        default: return "unknown"
        }
    }

    static func normalizedKind(_ rawKind: String) -> String {
        let lowered = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "claude-code", "claudecode", "claude_code": return "claude"
        case "antigravity_cli", "antigravity": return "agy"
        case "oh-my-pi", "oh_my_pi": return "omp"
        case "cursor-agent": return "cursor"
        case "kiro-cli": return "kiro"
        case "github-copilot", "githubcopilot": return "copilot"
        default: return lowered
        }
    }

    private static func kindSearchText(kindLabel: String, mappedKind: String) -> String {
        var parts = [kindLabel, mappedKind]
        if let kind = SupportedAgentKind(rawValue: mappedKind) {
            parts.append(kind.displayName)
        }
        return parts.joined(separator: " ")
    }

    static func preferredSessionTitle(for agent: ConsoleAgent) -> String {
        let candidates: [String?] = [
            agent.agent.title,
            agent.agent.terminalTitleStripped,
            agent.tabLabel,
            agent.paneLabel,
            agent.agent.displayName,
        ]
        for raw in candidates {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { continue }
            return value
        }
        return mappedAgentKind(for: agent.agent.kind)
    }

    private static func remoteTitleSearchText(agent: ConsoleAgent) -> String {
        let values: [String?] = [
            agent.agent.title,
            agent.agent.terminalTitle,
            agent.agent.terminalTitleStripped,
            agent.agent.paneTitle,
            agent.tabLabel,
            agent.paneLabel,
            agent.agent.name,
            agent.agent.displayName,
        ]
        return values.compactMap { $0 }.joined(separator: " ")
    }

    private static func repoSearchText(agent: ConsoleAgent) -> String {
        guard let checkout = agent.repositoryCheckout else { return "" }
        return [checkout.repoName, checkout.repoKey, checkout.checkoutPath].joined(separator: " ")
    }

    private static func workspaceSearchText(agent: ConsoleAgent, workspace: ConsoleWorkspace?) -> String {
        let values: [String?] = [
            agent.workspaceLabel,
            workspace?.label,
            workspace?.id,
            workspace?.checkoutPath,
            workspace?.launchDirectory,
        ]
        return values.compactMap { $0 }.joined(separator: " ")
    }

    private static func cwdSearchText(agent: ConsoleAgent) -> String {
        let values: [String?] = [
            agent.agent.cwd,
            agent.agent.foregroundCwd,
            agent.directory,
            agent.repositoryCheckout?.checkoutPath,
        ]
        return values.compactMap { $0 }.joined(separator: " ")
    }

    private static func sanitizedLine(_ text: String, limit: Int = 80) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return String(collapsed.prefix(limit))
    }

    private static func sanitizedQuoted(_ text: String, limit: Int = 80) -> String {
        sanitizedLine(text, limit: limit).replacingOccurrences(of: "\"", with: "'")
    }
}

/// Strips lightweight credential shapes from text that leaves the device for
/// an external model endpoint.
enum CoordinatorSecretRedactor {
    private struct CompiledRule {
        let regex: NSRegularExpression
        let escapedTemplate: String
    }

    private static let compiledRules: [CompiledRule] = {
        let patterns: [(pattern: String, replacement: String, options: NSRegularExpression.Options)] = [
            (
                "-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)",
                "[redacted private key]",
                [.dotMatchesLineSeparators]
            ),
            ("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]+", "Bearer [redacted]", []),
            ("\\bsk-[A-Za-z0-9_-]{8,}\\b", "[redacted]", []),
            ("\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{8,}\\b", "[redacted]", []),
            ("\\bAKIA[0-9A-Z]{16}\\b", "[redacted]", []),
            ("\\bASIA[0-9A-Z]{16}\\b", "[redacted]", []),
            ("(?i)\\bX-Heeler-Tunnel-Token\\s*[:=]\\s*[^\\s]+", "X-Heeler-Tunnel-Token: [redacted]", []),
            ("(?i)\\bx-api-key\\s*[:=]\\s*[^\\s]+", "x-api-key: [redacted]", []),
            ("(?i)\\bAuthorization\\s*:\\s*Basic\\s+[A-Za-z0-9+/=]+", "Authorization: Basic [redacted]", []),
            ("\\bgithub_pat_[A-Za-z0-9_]{8,}\\b", "[redacted]", []),
        ]
        return patterns.compactMap { entry in
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: entry.options) else {
                return nil
            }
            return CompiledRule(
                regex: regex,
                escapedTemplate: NSRegularExpression.escapedTemplate(for: entry.replacement))
        }
    }()

    /// Cheap literal pre-scan so ordinary prose skips all 10 regex passes completely.
    private static func mightContainSecret(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("sk-")
            || lower.contains("ghp_")
            || lower.contains("gho_")
            || lower.contains("ghu_")
            || lower.contains("ghs_")
            || lower.contains("ghr_")
            || lower.contains("github_pat_")
            || lower.contains("akia")
            || lower.contains("asia")
            || lower.contains("bearer")
            || lower.contains("private key")
            || lower.contains("x-heeler-tunnel-token")
            || lower.contains("x-api-key")
            || lower.contains("authorization")
    }

    static func redact(_ text: String) -> String {
        guard !text.isEmpty, mightContainSecret(text) else { return text }
        var result = text
        for rule in compiledRules {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: rule.escapedTemplate)
        }
        return result
    }
}
