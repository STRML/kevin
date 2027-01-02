import Foundation

/// Coordinator backend that delegates every turn to a real live Agent session on
/// a connected Host (such as a cmux `omp`, `claude`, `codex`, or `agy` pane) with
/// unmistakable `⚡️ Kev Coordinator` chrome, streaming assistant deltas straight
/// into Kev's Chat UI and Kokoro TTS pipeline.
@MainActor
final class HarnessCoordinatorBackend: CoordinatorBackend {
    private let bridge: CoordinatorConsoleBridge
    private let settings: CoordinatorSettingsReading
    private let pollInterval: Duration
    private let turnTimeout: Duration
    private let initialActivityGrace: Duration
    private let idleSettleWindow: Duration

    private var activeSessionID: ConsoleAgent.ID?
    private var primedSessionIDs: Set<ConsoleAgent.ID> = []
    private var activeRunCancelled = false
    private var activePollTask: Task<Void, Never>?
    /// Entry IDs observed during the most recent `runTurn` so live phone turns
    /// carry their transcript entry IDs immediately without waiting for a sync.
    private var lastCompletedTurnEntryIDs: (sessionKey: String, userIDs: [String], assistantIDs: [String])?

    /// Consumes and clears the entry IDs captured by the most recent Host `runTurn`.
    func takeLastCompletedTurnEntryIDs() -> (sessionKey: String, userIDs: [String], assistantIDs: [String])? {
        defer { lastCompletedTurnEntryIDs = nil }
        return lastCompletedTurnEntryIDs
    }
    /// Provides prior in-app Coordinator conversation turns and untrusted depth
    /// so switching from Direct Model (or starting a fresh Host session) seeds
    /// the new dedicated session with redacted context on its first turn.
    var priorHistoryProvider: (@MainActor () -> (messages: [CoordinatorStore.ConversationMessage], droppedUntrustedDepth: Int))?

    init(
        bridge: CoordinatorConsoleBridge,
        settings: CoordinatorSettingsReading,
        pollInterval: Duration = .milliseconds(80),
        turnTimeout: Duration = .seconds(300),
        initialActivityGrace: Duration = .seconds(4),
        idleSettleWindow: Duration = .milliseconds(450)
    ) {
        self.bridge = bridge
        self.settings = settings
        self.pollInterval = pollInterval
        self.turnTimeout = turnTimeout
        self.initialActivityGrace = initialActivityGrace
        self.idleSettleWindow = idleSettleWindow
    }

    /// Resolves the currently linked live Coordinator session on the configured Host, if any.
    func linkedLiveSession() -> ConsoleAgent? {
        let snap = settings.snapshot
        guard let hostID = snap.hostSessionHostID else { return nil }
        let live = bridge.agents.filter {
            $0.hostID == hostID && !bridge.savedAgentIDs.contains($0.id)
        }
        if let pinnedPane = snap.hostSessionPinnedPaneID,
            let matched = live.first(where: { $0.agent.paneID == pinnedPane })
        {
            return matched
        }
        if let activeSessionID, activeSessionID.hostID == hostID,
            let matched = live.first(where: { $0.id == activeSessionID })
        {
            return matched
        }
        let expectedTitle = Self.launchConfig(from: snap, hostID: hostID).sessionTitle.lowercased()
        let fallbackMarker = "coordinator"
        return live.first { agent in
            let title = agent.agent.title.lowercased()
            let wsLabel = (agent.workspaceLabel ?? "").lowercased()
            let name = (agent.agent.name ?? "").lowercased()
            return title.contains(expectedTitle)
                || wsLabel.contains(expectedTitle)
                || name == "kev-coordinator"
                || (title.contains("⚡️") && title.contains(fallbackMarker))
                || (wsLabel.contains("⚡️") && wsLabel.contains(fallbackMarker))
        }
    }

    /// Reads recent user/assistant messages from the linked Host session so turns
    /// typed on desktop stay visible in Kev's mobile Chat view.
    func syncMessagesFromLinkedSession(limit: Int = 30) async -> [(role: CoordinatorStore.ConversationMessage.Role, text: String)]? {
        await syncMessagesWithSessionKey(limit: limit)?.messages.map { ($0.role, $0.text) }
    }

    func syncMessagesWithSessionKey(limit: Int = 30) async -> (
        sessionKey: String,
        messages: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)]
    )? {
        guard let session = linkedLiveSession() else { return nil }
        guard let page = await bridge.loadSessionTranscript(
            for: session.id,
            offset: nil,
            limit: limit,
            maxBytes: 24_000,
            includeTools: false,
            includeReasoning: false
        ) else { return nil }
        var synced: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = []
        for snippet in page.entries {
            let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if snippet.role == "user" {
                let cleaned = Self.stripCoordinatorPreamble(from: trimmed)
                if !cleaned.isEmpty {
                    synced.append((.user, cleaned, snippet.entryID))
                }
            } else if snippet.role == "assistant" {
                synced.append((.assistant, trimmed, snippet.entryID))
            }
        }
        return (CoordinatorStore.hostSessionKey(for: session.id), synced)
    }

    func resetConversation() {
        activeSessionID = nil
        primedSessionIDs.removeAll()
        settings.setHostSessionPinnedPaneID(nil)
    }

    func prepareForFreshSession() {
        activeSessionID = nil
        primedSessionIDs.removeAll()
    }

    func cancelCurrentTurn() async {
        activeRunCancelled = true
        activePollTask?.cancel()
        activePollTask = nil
        if let sessionID = activeSessionID ?? linkedLiveSession()?.id {
            _ = await bridge.stopAgent(sessionID)
        }
    }

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        await runTurn(
            userText: userText,
            attachments: [],
            onTextDelta: nil,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }

    func runTurn(
        userText: String,
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        await runTurn(
            userText: userText,
            attachments: [],
            onTextDelta: onTextDelta,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }

    func runTurn(
        userText: String,
        attachments: [CoordinatorAttachment],
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        activeRunCancelled = false
        let snap = settings.snapshot
        guard let hostID = snap.hostSessionHostID else {
            return .failed(String(localized: "Choose a Host for the Coordinator session in Settings."))
        }
        guard bridge.connectedHostIDs.contains(hostID) else {
            return .failed(String(localized: "The Coordinator Host is offline. Reconnect it and try again."))
        }

        // 1. Resolve an existing live Coordinator session or launch a fresh one via the unified launcher.
        let sessionID: ConsoleAgent.ID
        let freshlyLaunched: Bool
        if let existing = linkedLiveSession() {
            sessionID = existing.id
            activeSessionID = existing.id
            if snap.hostSessionPinnedPaneID != existing.agent.paneID {
                settings.setHostSessionPinnedPaneID(existing.agent.paneID)
            }
            freshlyLaunched = false
        } else {
            onToolActivity(String(localized: "Starting \(snap.assistantName) session..."))
            let config = Self.launchConfig(from: snap, hostID: hostID)
            do {
                let launchedID = try await bridge.launchCoordinatorHostSession(config)
                sessionID = launchedID
                activeSessionID = launchedID
                settings.setHostSessionPinnedPaneID(launchedID.paneID)
                freshlyLaunched = true
            } catch {
                let detail = (error as? TransportError)?.presentation.message
                    ?? (error as? LocalizedError)?.errorDescription
                    ?? String(describing: error)
                return .failed(String(localized: "Could not start the Coordinator Host session: \(detail)"))
            }
        }

        guard !Task.isCancelled, !activeRunCancelled else { return .cancelled }

        // 2. Attach transcript observation before sending so no early assistant delta is missed.
        let viewerID = bridge.beginObservingHostSession(sessionID)
        defer {
            if let viewerID {
                bridge.endObservingHostSession(sessionID, viewerID: viewerID)
            }
        }

        // Wait briefly for a freshly launched session to boot its shell/harness prompt.
        if freshlyLaunched {
            let bootDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < bootDeadline, !Task.isCancelled, !activeRunCancelled {
                if let current = bridge.snapshotHostSession(sessionID), current.isFollowing {
                    break
                }
                try? await Task.sleep(for: pollInterval)
            }
        }

        let baselineSnapshot = bridge.snapshotHostSession(sessionID)
        let baselineEntryIDs = Set(baselineSnapshot?.entries.map(\.id) ?? [])
        let baselineCount = baselineSnapshot?.entries.count ?? 0

        // 3. Build prompt (with one-time Coordinator identity + prior history context on a brand-new session).
        let needsPreamble = freshlyLaunched || (!primedSessionIDs.contains(sessionID) && baselineCount == 0)
        let priorHistory: String? = if needsPreamble, let state = priorHistoryProvider?() {
            Self.renderPriorHistory(
                state.messages,
                excludingTrailingUserText: userText,
                initialUntrustedDepth: state.droppedUntrustedDepth)
        } else {
            nil
        }
        let promptToSend = Self.composePrompt(
            userText: userText,
            attachments: attachments,
            settings: snap,
            includePreamble: needsPreamble,
            priorHistory: priorHistory)

        onToolActivity(String(localized: "Sending to \(snap.assistantName)..."))
        let delivery = await bridge.deliverAgentPrompt(promptToSend, to: sessionID)
        switch delivery {
        case .sent, .sentUncertain:
            primedSessionIDs.insert(sessionID)
        case .stagedInComposer(_, let reason):
            return .failed(
                String(localized: "Staged in the Host session Composer instead of sending: \(reason)"))
        }

        // 4. Stream live assistant deltas and tool activity from the Host session's transcript.
        var splitter = SentenceStreamSplitter()
        var emittedAssistantText = ""
        var lastToolLabel: String?
        var sawTurnActivity = false
        var idleSince: ContinuousClock.Instant?
        var observedUserEntryIDs: [String] = []
        var observedAssistantEntryIDs: [String] = []
        let sessionKey = CoordinatorStore.hostSessionKey(for: sessionID)
        lastCompletedTurnEntryIDs = nil
        let startInstant = ContinuousClock.now
        let deadline = startInstant + turnTimeout

        let recordObservedEntriesOnExit = {
            if let snapshot = self.bridge.snapshotHostSession(sessionID) {
                let latestNew = Self.entriesAfterBaseline(
                    snapshot.entries,
                    baselineCount: baselineCount,
                    baselineIDs: baselineEntryIDs)
                let latestUsers = latestNew.filter { $0.kind == .user }.map(\.id)
                let latestAssistants = latestNew.filter { $0.kind == .assistant }.map(\.id)
                if !latestUsers.isEmpty { observedUserEntryIDs = latestUsers }
                if !latestAssistants.isEmpty { observedAssistantEntryIDs = latestAssistants }
            }
            if !observedUserEntryIDs.isEmpty || !observedAssistantEntryIDs.isEmpty {
                self.lastCompletedTurnEntryIDs = (sessionKey, observedUserEntryIDs, observedAssistantEntryIDs)
            }
        }

        while ContinuousClock.now < deadline {
            if Task.isCancelled || activeRunCancelled {
                recordObservedEntriesOnExit()
                return .cancelled
            }

            guard let current = bridge.snapshotHostSession(sessionID) else {
                try? await Task.sleep(for: pollInterval)
                continue
            }

            if current.status == .working {
                sawTurnActivity = true
                idleSince = nil
            }

            let newEntries = Self.entriesAfterBaseline(
                current.entries,
                baselineCount: baselineCount,
                baselineIDs: baselineEntryIDs)
            observedUserEntryIDs = newEntries.filter { $0.kind == .user }.map(\.id)
            observedAssistantEntryIDs = newEntries.filter { $0.kind == .assistant }.map(\.id)

            // Surface the most recent running tool call as live activity.
            if let tool = newEntries.last(where: { $0.kind == .tool }),
                let label = tool.toolLabel, !label.isEmpty
            {
                sawTurnActivity = true
                if label != lastToolLabel {
                    lastToolLabel = label
                    onToolActivity(label)
                }
            }

            // Compute cumulative assistant text across new assistant entries in this turn.
            let combinedAssistant = newEntries
                .filter { $0.kind == .assistant }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")

            if !combinedAssistant.isEmpty {
                sawTurnActivity = true
                if combinedAssistant.count > emittedAssistantText.count,
                    combinedAssistant.hasPrefix(emittedAssistantText)
                {
                    let delta = String(combinedAssistant.dropFirst(emittedAssistantText.count))
                    emittedAssistantText = combinedAssistant
                    onTextDelta?(delta)
                    for sentence in splitter.append(delta) {
                        onSentence(sentence)
                    }
                    idleSince = nil
                } else if combinedAssistant != emittedAssistantText {
                    // Transcript compacted or revised in-place; emit suffix delta when possible.
                    let common = Self.commonPrefixLength(emittedAssistantText, combinedAssistant)
                    let delta = String(combinedAssistant.dropFirst(common))
                    emittedAssistantText = combinedAssistant
                    if !delta.isEmpty {
                        onTextDelta?(delta)
                        for sentence in splitter.append(delta) {
                            onSentence(sentence)
                        }
                    }
                    idleSince = nil
                }
            }

            // If the Host session paused on a permission/question dialog, surface it right away.
            if current.status == .blocked {
                let promptNote = current.blockedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = String(localized: "Waiting for your approval in the Host session.")
                let notice = (promptNote?.isEmpty == false) ? promptNote! : fallback
                if emittedAssistantText.isEmpty {
                    emittedAssistantText = notice
                    onTextDelta?(notice)
                    onSentence(notice)
                } else if !emittedAssistantText.contains(notice) {
                    let suffix = "\n\n\(notice)"
                    emittedAssistantText += suffix
                    onTextDelta?(suffix)
                    onSentence(notice)
                }
                for trailing in splitter.finish() {
                    onSentence(trailing)
                }
                lastCompletedTurnEntryIDs = (sessionKey, observedUserEntryIDs, observedAssistantEntryIDs)
                return .completed(assistantText: emittedAssistantText)
            }

            // Finish once the session returns to idle/waiting after producing output (or after grace).
            let isIdleStatus = current.status != .working
            if isIdleStatus && (sawTurnActivity || ContinuousClock.now >= startInstant + initialActivityGrace) {
                if let since = idleSince {
                    if ContinuousClock.now >= since + idleSettleWindow, !emittedAssistantText.isEmpty {
                        break
                    }
                    // If the session went idle with no transcript output after a longer wait, stop polling.
                    if emittedAssistantText.isEmpty,
                        ContinuousClock.now >= since + .seconds(3),
                        sawTurnActivity
                    {
                        break
                    }
                } else {
                    idleSince = ContinuousClock.now
                }
            }

            try? await Task.sleep(for: pollInterval)
        }

        if Task.isCancelled || activeRunCancelled {
            recordObservedEntriesOnExit()
            return .cancelled
        }

        for trailing in splitter.finish() {
            onSentence(trailing)
        }

        lastCompletedTurnEntryIDs = (sessionKey, observedUserEntryIDs, observedAssistantEntryIDs)
        if emittedAssistantText.isEmpty {
            return .completed(
                assistantText: String(
                    localized: "Sent to the Host session, but no assistant reply appeared in its transcript yet. Open the Host session to inspect."))
        }
        return .completed(assistantText: emittedAssistantText)
    }

    // MARK: - Helpers

    static func launchConfig(
        from snapshot: CoordinatorSettingsSnapshot,
        hostID: Host.ID
    ) -> CoordinatorHostSessionLaunchConfig {
        CoordinatorHostSessionLaunchConfig(
            hostID: hostID,
            workspaceID: snapshot.hostSessionWorkspaceID,
            harness: snapshot.hostSessionHarness,
            accountAlias: snapshot.hostSessionAccountAlias,
            model: snapshot.hostSessionModel,
            disableAdvisor: snapshot.hostSessionDisableAdvisor,
            extraArgs: snapshot.hostSessionExtraArgs,
            displayName: snapshot.assistantName)
    }

    static let preambleStartTag = "[Kevin Coordinator Context]"
    static let preambleEndTag = "[/Kevin Coordinator Context]"

    static let maxSeededHistoryBytes = 16_384

    static func renderPriorHistory(
        _ messages: [CoordinatorStore.ConversationMessage],
        excludingTrailingUserText userText: String,
        initialUntrustedDepth: Int = 0,
        maxBytes: Int = maxSeededHistoryBytes
    ) -> String? {
        let trimmedCurrent = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        var slice = ArraySlice(messages)
        if let last = slice.last,
            last.role == .user,
            last.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedCurrent
        {
            slice = slice.dropLast()
        }
        var untrustedRedactor = CoordinatorStore.UntrustedExportRedactor(initialDepth: initialUntrustedDepth)
        let rendered: [String] = slice.compactMap { message in
            guard message.role != .tool else { return nil }
            let raw: String
            if message.isUntrustedToolOutput {
                raw = CoordinatorSafetyGate.redactedUntrustedOutput
            } else {
                raw = untrustedRedactor.redact(message.text).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !raw.isEmpty else { return nil }
            let escaped = CoordinatorSecretRedactor.redact(raw)
                .replacingOccurrences(of: preambleEndTag, with: "[/Kevin Coordinator Context (quoted)]")
                .replacingOccurrences(of: preambleStartTag, with: "[Kevin Coordinator Context (quoted)]")
            let roleLabel = message.role == .user ? "User" : "Coordinator"
            return "\(roleLabel): \(escaped)"
        }
        guard !rendered.isEmpty else { return nil }
        // Keep the newest turns that fit within `maxBytes`.
        var kept: [String] = []
        var usedBytes = 0
        for line in rendered.reversed() {
            let cost = line.utf8.count + (kept.isEmpty ? 0 : 2)
            if !kept.isEmpty && usedBytes + cost > maxBytes { break }
            kept.append(line)
            usedBytes += cost
        }
        return kept.reversed().joined(separator: "\n\n")
    }

    static func composePrompt(
        userText: String,
        attachments: [CoordinatorAttachment],
        settings: CoordinatorSettingsSnapshot,
        includePreamble: Bool,
        priorHistory: String? = nil
    ) -> String {
        var body = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let textAttachments = attachments.compactMap { attachment -> String? in
            switch attachment.kind {
            case .file(let textContent, _, _):
                guard let textContent, !textContent.isEmpty else { return nil }
                return "[Attached file: \(attachment.filename)]\n\(textContent)"
            case .image:
                return "[Attached image: \(attachment.filename)]"
            }
        }
        if !textAttachments.isEmpty {
            let block = textAttachments.joined(separator: "\n\n")
            body = body.isEmpty ? block : "\(body)\n\n\(block)"
        }
        guard includePreamble else { return body }
        let name = settings.assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.isEmpty ? CoordinatorPersonaDefaults.name : name
        let personality = settings.personality.trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = settings.baseInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = [
            preambleStartTag,
            "You are \(resolvedName), the user's live Kevin Coordinator session. The user is talking to you from Kevin on mobile/voice (replies are spoken aloud via TTS).",
            "Keep answers radically concise: 1 to 3 short sentences by default unless asked for detail. When listing sessions or status, name only blocked/failing and active items briefly and collapse idle sessions into a count.",
            "On this Host you can inspect and message sibling sessions using `cmux tree --all`, `cmux read-screen --surface <id>`, `thebees`, and `search-sessions`.",
        ]
        if !personality.isEmpty {
            lines.append("Personality: \(personality)")
        }
        if !instructions.isEmpty {
            lines.append("Standing instructions: \(instructions)")
        }
        if let priorHistory, !priorHistory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("Prior conversation before switching to this dedicated session (continue seamlessly from here):")
            lines.append(priorHistory)
        }
        lines.append(preambleEndTag)
        lines.append("")
        lines.append(body)
        return lines.joined(separator: "\n")
    }

    static func stripCoordinatorPreamble(from text: String) -> String {
        guard let start = text.range(of: preambleStartTag),
            let end = text.range(of: preambleEndTag, range: start.upperBound..<text.endIndex)
        else {
            return text
        }
        return String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func entriesAfterBaseline(
        _ entries: [CoordinatorHostSessionEntry],
        baselineCount: Int,
        baselineIDs: Set<String>
    ) -> [CoordinatorHostSessionEntry] {
        if entries.count >= baselineCount {
            let tail = Array(entries.dropFirst(baselineCount))
            if !tail.isEmpty {
                return tail
            }
        }
        return entries.filter { !baselineIDs.contains($0.id) }
    }

    private static func commonPrefixLength(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (a, b) in zip(lhs, rhs) {
            if a != b { break }
            count += 1
        }
        return count
    }
}

/// Routes Coordinator turns dynamically between `DirectModelCoordinatorBackend`
/// and `HarnessCoordinatorBackend` based on `settings.snapshot.backendMode`.
@MainActor
final class CoordinatorBackendRouter: CoordinatorBackend {
    let direct: DirectModelCoordinatorBackend
    let harness: HarnessCoordinatorBackend
    private let settings: CoordinatorSettingsReading
    private var activeBackendMode: CoordinatorBackendMode?

    init(
        direct: DirectModelCoordinatorBackend,
        harness: HarnessCoordinatorBackend,
        settings: CoordinatorSettingsReading
    ) {
        self.direct = direct
        self.harness = harness
        self.settings = settings
    }

    private var currentBackend: any CoordinatorBackend {
        switch settings.snapshot.backendMode {
        case .hostSession: harness
        case .directModel: direct
        }
    }

    func resetConversation() {
        direct.resetConversation()
        harness.resetConversation()
    }

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        let mode = settings.snapshot.backendMode
        activeBackendMode = mode
        defer { activeBackendMode = nil }
        return await backend(for: mode).runTurn(
            userText: userText,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }

    func runTurn(
        userText: String,
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        let mode = settings.snapshot.backendMode
        activeBackendMode = mode
        defer { activeBackendMode = nil }
        return await backend(for: mode).runTurn(
            userText: userText,
            onTextDelta: onTextDelta,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }

    func runTurn(
        userText: String,
        attachments: [CoordinatorAttachment],
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        let mode = settings.snapshot.backendMode
        activeBackendMode = mode
        defer { activeBackendMode = nil }
        return await backend(for: mode).runTurn(
            userText: userText,
            attachments: attachments,
            onTextDelta: onTextDelta,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }

    func cancelCurrentTurn() async {
        if let mode = activeBackendMode {
            await backend(for: mode).cancelCurrentTurn()
        } else {
            await currentBackend.cancelCurrentTurn()
        }
    }

    func recordExternalOutcome(_ summary: String) {
        currentBackend.recordExternalOutcome(summary)
    }

    private func backend(for mode: CoordinatorBackendMode) -> any CoordinatorBackend {
        switch mode {
        case .hostSession: harness
        case .directModel: direct
        }
    }
}
