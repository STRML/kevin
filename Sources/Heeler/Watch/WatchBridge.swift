import Foundation

/// What became of a prompt dictated on the Watch.
enum WatchPromptDeliveryOutcome: Equatable, Sendable {
    case sent
    case sentUncertain
    case blockedChanged
    case withheldDraftPending
    case stagedInComposer(reason: String)
    case failed(reason: String)
}

extension WatchAgentID {
    var consoleID: ConsoleAgent.ID { ConsoleAgent.ID(hostID: hostID, paneID: paneID) }
}

/// The iPhone's side of the Watch: publishes what the Console shows and runs
/// the Watch's commands through the same verified paths a tap on the iPhone
/// takes. A command may arrive with no window and the connections torn down.
@MainActor
final class WatchBridge {
    struct Timing: Sendable {
        var debounce: Duration = .milliseconds(350)
        var wakeTimeout: Duration = .seconds(6)
        var pollInterval: Duration = .milliseconds(100)
        /// Unchanged content is sent again after this, to move `confirmedAt`.
        var unchangedResendInterval: TimeInterval = 60
        var complicationInterval: TimeInterval = 60
        var responseLifetime: TimeInterval = 300
    }

    static let maxCachedResponses = 32

    private struct Content: Equatable {
        let hostHealth: WatchHostHealth
        let attentionCount: Int
        let counts: WatchSnapshot.Counts
        let actionItems: [WatchActionItem]
        let agents: [WatchAgentSummary]
        let usage: UsageWidgetSnapshot?

        init(_ snapshot: WatchSnapshot) {
            hostHealth = snapshot.hostHealth
            attentionCount = snapshot.attentionCount
            counts = snapshot.counts
            actionItems = snapshot.actionItems
            agents = snapshot.agents
            usage = snapshot.usage
        }
    }

    /// What one or more Hosts ask of the user.
    private struct Attention {
        var total = 0
        var blocked = 0
        var error = 0
        var done = 0

        static func + (lhs: Attention, rhs: Attention) -> Attention {
            Attention(
                total: lhs.total + rhs.total, blocked: lhs.blocked + rhs.blocked,
                error: lhs.error + rhs.error, done: lhs.done + rhs.done)
        }

        func isUrgent(after previous: Attention) -> Bool {
            (total == 0) != (previous.total == 0)
                || blocked + error > previous.blocked + previous.error
                || (done > previous.done && blocked == 0)
        }
    }

    private struct CachedResponse {
        let response: WatchCommandResponse
        let storedAt: Date
    }

    /// Starts the app's work; true when it was already running.
    var startApp: @MainActor () -> Bool = { true }
    var protectedDataDidBecomeAvailable: @MainActor () -> Void = {}
    var watchStateDidChange: @MainActor () -> Void = {}

    private let transport: any WatchConnectivityTransport
    private let console: ConsoleStore
    private let hostStore: HostStore
    private let activity: AppActivityCoordinator
    private let timing: Timing
    private let defaults: UserDefaults
    private let now: @MainActor () -> Date
    private let readUsage: @MainActor () -> UsageWidgetSnapshot?

    private let senderBootID = UUID()
    private var sequence: UInt64 = 0
    private lazy var usage: UsageWidgetSnapshot? = readUsage()
    private var pendingUpdate: Task<Void, Never>?
    private var lastContent: Content?
    private var lastPushedAt: Date?
    private var publishedShowsLastMessage: Bool?
    /// What each Host last asked of the user while its inventory was live. A Host
    /// that is not live keeps it, so a lost connection clears no attention.
    private var attention: [Host.ID: Attention] = [:]
    private var lastComplicationAt: Date?
    private var complicationRetryTask: Task<Void, Never>?
    private var responses: [UUID: CachedResponse] = [:]
    private var runningRequests: [UUID: Task<WatchCommandResponse, Never>] = [:]

    init(
        transport: any WatchConnectivityTransport,
        console: ConsoleStore,
        hostStore: HostStore,
        activity: AppActivityCoordinator,
        timing: Timing = Timing(),
        defaults: UserDefaults = .standard,
        now: @escaping @MainActor () -> Date = { Date() },
        readUsage: @escaping @MainActor () -> UsageWidgetSnapshot? = { UsageWidgetSnapshotStore().read() }
    ) {
        self.transport = transport
        self.console = console
        self.hostStore = hostStore
        self.activity = activity
        self.timing = timing
        self.defaults = defaults
        self.now = now
        self.readUsage = readUsage
        console.hasWatchUsageConsumer = { [weak self] in self?.isWatchAppInstalled == true }
        console.usageWidgets?.onPublish = { [weak self] snapshot in
            self?.usage = snapshot
            self?.storesDidChange()
        }
    }

    var isWatchAppInstalled: Bool {
        transport.isSupported && transport.isPaired && transport.isWatchAppInstalled
    }

    // MARK: Publishing

    /// Coalesces a burst of store changes into one snapshot.
    func storesDidChange() {
        guard isWatchAppInstalled, pendingUpdate == nil else { return }
        let delay = timing.debounce
        pendingUpdate = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            self?.publishNow()
        }
    }

    /// A Watch that just appeared or came into reach gets the content again.
    func connectionStateDidChange() {
        lastContent = nil
        watchStateDidChange()
        storesDidChange()
    }

    func defaultsDidChange() {
        if showsLastMessage != publishedShowsLastMessage { storesDidChange() }
    }

    func publishNow(force: Bool = false, bypassComplicationThrottleOnClear: Bool = false) {
        pendingUpdate?.cancel()
        pendingUpdate = nil
        guard isWatchAppInstalled, let snapshot = makeSnapshot() else { return }
        let content = Content(snapshot)
        let date = now()
        if !force, content == lastContent, let lastPushedAt,
            date.timeIntervalSince(lastPushedAt) < timing.unchangedResendInterval
        {
            return
        }
        guard let data = try? WatchSnapshotCodec.encode(snapshot) else { return }
        if (try? transport.updateApplicationContextData(data)) != nil {
            lastContent = content
            lastPushedAt = date
        }
        if transport.isReachable,
            let push = try? WatchSnapshotCodec.encode(WatchPushMessage(snapshot: snapshot))
        {
            transport.sendLiveSnapshotData(push)
        }
        transferToComplications(snapshot, bypassThrottleOnClear: bypassComplicationThrottleOnClear)
    }

    private var showsLastMessage: Bool {
        defaults.object(forKey: AgentListMessagePreference.key) as? Bool
            ?? AgentListMessagePreference.defaultValue
    }

    /// Without one, an empty Console says nothing about the Hosts, and
    /// publishing it would tell the Watch all is clear.
    private var hasLiveState: Bool {
        guard !hostStore.isCatalogUnavailable else { return false }
        let hosts = listedHosts
        return hosts.isEmpty || hosts.contains { isLive($0.id) }
    }

    /// Only then does the Console list what the Host has.
    private func isLive(_ hostID: Host.ID) -> Bool {
        console.hostStatuses[hostID] == .connected && !console.hostsAwaitingSnapshot.contains(hostID)
    }

    private var listedHosts: [Host] {
        hostStore.hosts.filter(\.serverKind.isConfirmed)
    }

    private func makeSnapshot() -> WatchSnapshot? {
        guard hasLiveState else { return nil }
        let showsLastMessage = showsLastMessage
        publishedShowsLastMessage = showsLastMessage
        let agents = console.agents
        var input = WatchSnapshotBuilder.Input()
        input.hostIDs = listedHosts.map(\.id)
        input.hostStatuses = console.hostStatuses
        input.agents = agents
        input.actionItems = console.actionQueue.items
        input.pinned = Set(
            agents.map(\.id).filter { console.pins.isPinned(hostID: $0.hostID, paneID: $0.paneID) })
        input.unread = Set(agents.map(\.id).filter { console.unread.isUnread($0) })
        input.showsLastMessage = showsLastMessage
        if showsLastMessage {
            for agent in agents { input.lastMessages[agent.id] = lastMessage(of: agent) }
        }
        input.usage = usage
        sequence += 1
        let date = now()
        return WatchSnapshotCodec.fitWithinBudget(
            WatchSnapshotBuilder.build(
                input, senderBootID: senderBootID, sequence: sequence, generatedAt: date, confirmedAt: date))
    }

    private func lastMessage(of agent: ConsoleAgent) -> String? {
        if let text = console.listMessageMember(for: agent)?.message?.displayText, !text.isEmpty {
            return text
        }
        let reply = console.recentChatTail(for: agent.id)?.last { $0.role == "assistant" }?.text
        return reply?
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    /// Complication transfers are budgeted per day, so only a change the face
    /// should not wait for spends one.
    private func transferToComplications(_ snapshot: WatchSnapshot, bypassThrottleOnClear: Bool = false) {
        var byHost: [Host.ID: Attention] = [:]
        for host in listedHosts {
            byHost[host.id] = isLive(host.id) ? liveAttention(on: host.id) : attention[host.id]
        }
        let current = byHost.values.reduce(Attention(), +)
        let previous = attention.values.reduce(Attention(), +)
        guard current.isUrgent(after: previous) else {
            attention = byHost
            complicationRetryTask?.cancel()
            complicationRetryTask = nil
            return
        }
        guard transport.remainingComplicationUserInfoTransfers > 0 else { return }
        let date = now()
        let immediateClear = bypassThrottleOnClear && current.total == 0 && previous.total > 0
        if let lastComplicationAt, !immediateClear {
            let elapsed = date.timeIntervalSince(lastComplicationAt)
            if elapsed < timing.complicationInterval, current.blocked <= previous.blocked {
                let remaining = max(0.05, timing.complicationInterval - elapsed)
                if complicationRetryTask == nil {
                    complicationRetryTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .seconds(remaining))
                        } catch {
                            return
                        }
                        guard let self else { return }
                        self.complicationRetryTask = nil
                        guard self.isWatchAppInstalled, self.hasLiveState else { return }
                        self.publishNow(force: true)
                    }
                }
                return
            }
        }
        complicationRetryTask?.cancel()
        complicationRetryTask = nil
        guard let data = try? WatchSnapshotCodec.encode(snapshot.forComplicationTransfer()) else { return }
        transport.transferComplicationData(data)
        attention = byHost
        lastComplicationAt = date
    }

    private func liveAttention(on hostID: Host.ID) -> Attention {
        let statuses = console.agents.filter { $0.hostID == hostID }
            .map { WatchSnapshotBuilder.status($0.agent.status) }
        return Attention(
            total: console.actionQueue.items.count { $0.agent.hostID == hostID },
            blocked: statuses.count { $0 == .blocked },
            error: statuses.count { $0 == .error },
            done: statuses.count { $0 == .done })
    }

    // MARK: Commands

    func handleIncomingCommandData(_ data: Data, reply: @escaping @Sendable (Data) -> Void) {
        Task { reply(await replyData(to: data)) }
    }

    func replyData(to data: Data) async -> Data {
        guard let request = try? WatchSnapshotCodec.decodeCommandRequest(data) else {
            return Self.failureReply(
                to: data, message: String(localized: "Kevin on iPhone could not read that request. Update both apps."))
        }
        let response = await response(to: request)
        return (try? WatchSnapshotCodec.encode(response)) ?? Self.unansweredReply(to: data)
    }

    nonisolated static func unansweredReply(to data: Data) -> Data {
        failureReply(to: data, message: String(localized: "Kevin on iPhone could not answer."))
    }

    private nonisolated static func failureReply(to data: Data, message: String) -> Data {
        struct Identified: Decodable { let requestID: UUID }
        let identified =
            data.count <= WatchSnapshotCodec.maxDecodeBytes
            ? try? JSONDecoder().decode(Identified.self, from: data) : nil
        let response = WatchCommandResponse(
            requestID: identified?.requestID ?? UUID(), outcome: .failed, message: message)
        return (try? WatchSnapshotCodec.encode(response)) ?? Data()
    }

    /// Runs a request once however often the Watch sends it.
    func response(to request: WatchCommandRequest) async -> WatchCommandResponse {
        let requestID = request.requestID
        if let problem = request.validate() {
            return WatchCommandResponse(requestID: requestID, outcome: .failed, message: problem)
        }
        let start = now()
        responses = responses.filter { start.timeIntervalSince($0.value.storedAt) < timing.responseLifetime }
        if let cached = responses[requestID] { return cached.response }
        if let running = runningRequests[requestID] { return await running.value }
        let running = Task { await execute(request) }
        runningRequests[requestID] = running
        let response = await running.value
        runningRequests[requestID] = nil
        // Nothing ran for these, so the same request may be tried again.
        if response.outcome != .deviceLocked, response.outcome != .hostUnreachable {
            responses[requestID] = CachedResponse(response: response, storedAt: now())
            if responses.count > Self.maxCachedResponses,
                let oldest = responses.min(by: { $0.value.storedAt < $1.value.storedAt })
            {
                responses[oldest.key] = nil
            }
        }
        return response
    }

    private func execute(_ request: WatchCommandRequest) async -> WatchCommandResponse {
        func refusal(_ outcome: WatchCommandOutcome, _ message: String) -> WatchCommandResponse {
            WatchCommandResponse(requestID: request.requestID, outcome: outcome, message: message)
        }
        protectedDataDidBecomeAvailable()
        guard !hostStore.isCatalogUnavailable else {
            return refusal(.deviceLocked, String(localized: "Unlock iPhone"))
        }
        let target = request.command.agentID
        // Checked first, so a stale Watch cannot wake every connection.
        if let target, !hostStore.hosts.contains(where: { $0.id == target.hostID }) {
            return refusal(.failed, String(localized: "Host not found."))
        }
        await activity.waitForPendingSuspendToFinish()
        let wasActive = activity.phase == .active
        let holder = activity.beginHeadlessActivity()
        defer { activity.endHeadlessActivity(holder) }
        let wasRunning = startApp()
        guard await wake(for: target, reconnects: wasRunning && wasActive) else {
            return refusal(.hostUnreachable, String(localized: "The Host did not connect. Try again."))
        }
        let (outcome, message) = await perform(request.command)
        publishNow(force: true, bypassComplicationThrottleOnClear: true)
        return WatchCommandResponse(
            requestID: request.requestID, outcome: outcome,
            message: message.map(CoordinatorSecretRedactor.redact), snapshot: makeSnapshot())
    }

    /// Waits for the target's Host and Agent, or for any Host without one.
    /// A suspended Console reconnects from the activity event; `reconnects`
    /// asks one that was never suspended.
    private func wake(for target: WatchAgentID?, reconnects: Bool) async -> Bool {
        func isHostReady() -> Bool {
            if let target { return console.isHostReadyForInput(target.hostID) }
            return hasLiveState
                && (listedHosts.isEmpty || listedHosts.contains { console.isHostReadyForInput($0.id) })
        }
        func isReady() -> Bool {
            guard let target else { return isHostReady() }
            return isHostReady() && console.agents.contains { $0.id == target.consoleID }
        }
        guard !isReady() else { return true }
        if reconnects, !isHostReady() {
            Task { await console.reactivate() }
        }
        let deadline = ContinuousClock.now + timing.wakeTimeout
        while !isReady(), ContinuousClock.now < deadline {
            guard (try? await Task.sleep(for: timing.pollInterval)) != nil else { break }
        }
        // A ready Host that lists no such Agent is the command's to report.
        return isHostReady()
    }

    private func perform(_ command: WatchCommand) async -> (WatchCommandOutcome, String?) {
        let agentChanged: (WatchCommandOutcome, String?) =
            (.promptChanged, String(localized: "The Agent changed. Check it before sending."))
        switch command {
        case .refresh(let enrichAgentID):
            if let id = enrichAgentID?.consoleID,
                console.agents.contains(where: { $0.id == id && $0.agent.status == .blocked })
            {
                await console.actionQueue.enrich(agentID: id, force: true)
            }
            return (.ok, nil)

        case .performChoice(let agentID, let sessionToken, let choiceID, let fingerprint):
            return await performChoice(
                choiceID, for: agentID.consoleID, sessionToken: sessionToken, fingerprint: fingerprint)

        case .sendPrompt(let agentID, let sessionToken, let text):
            guard let agent = liveAgent(agentID.consoleID, sessionToken: sessionToken),
                ConsoleStore.takesWatchPrompt(agent.agent.status)
            else { return agentChanged }
            switch await console.deliverWatchPrompt(text, to: agent.id, sessionToken: sessionToken) {
            case .sent: return (.ok, nil)
            case .sentUncertain: return (.sentUncertain, nil)
            case .blockedChanged: return agentChanged
            case .withheldDraftPending:
                return (.failed, String(localized: "An earlier draft is waiting in the terminal on iPhone."))
            case .stagedInComposer(let reason): return (.stagedInComposer, reason)
            case .failed(let reason): return (.failed, reason)
            }

        case .stopAgent(let agentID, let sessionToken):
            guard let agent = liveAgent(agentID.consoleID, sessionToken: sessionToken) else { return agentChanged }
            switch await console.stopAgent(agent.id) {
            case .stopped: return (.ok, nil)
            case .keysSent: return (.sentUncertain, nil)
            case .blockedRequiresPromptAnswer: return agentChanged
            case .leftRunning(let note): return (.failed, note)
            case .notRunning: return (.failed, String(localized: "That Agent is not working."))
            case .unsupportedWithoutOpenTerminal:
                return (.failed, String(localized: "Open the Terminal on iPhone to stop this Agent."))
            case .failed(let detail): return (.failed, detail)
            }

        case .dismissActionItem(let agentID, let sessionToken, let expectedKind):
            let id = agentID.consoleID
            guard let item = console.actionQueue.item(for: id),
                liveAgent(id, sessionToken: sessionToken) != nil,
                WatchSnapshotBuilder.actionKind(item.kind) == expectedKind
            else { return agentChanged }
            console.dismissActionQueueItem(id)
            return (.ok, nil)
        }
    }

    private func liveAgent(_ id: ConsoleAgent.ID, sessionToken: String?) -> ConsoleAgent? {
        console.agents.first {
            $0.id == id && WatchSnapshotBuilder.sessionToken($0.agent.agentSession) == sessionToken
        }
    }

    private func performChoice(
        _ choiceID: String, for id: ConsoleAgent.ID, sessionToken: String?,
        fingerprint: WatchDialogFingerprint
    ) async -> (WatchCommandOutcome, String?) {
        let changed: (WatchCommandOutcome, String?) = (.promptChanged, BlockedCardStore.changedMessage)
        func isStillBlocked() -> Bool {
            liveAgent(id, sessionToken: sessionToken)?.agent.status == .blocked
        }
        func matches(_ item: ActionQueueItem) -> Bool {
            item.promptFingerprint.map(WatchDialogFingerprint.init) == fingerprint
        }
        guard isStillBlocked() else { return changed }
        await console.actionQueue.enrich(agentID: id, force: true)
        // No suspension from here to the dispatch: what is compared is what is answered.
        guard isStillBlocked(), let item = console.actionQueue.item(for: id) else { return changed }
        if item.isProcessing {
            return (.failed, String(localized: "An answer is already being sent."))
        }
        guard matches(item),
            let choice = CoordinatorSafetyGate.allowedBlockedPromptChoices(item.inlineChoices)
                .first(where: { $0.id == choiceID })
        else { return changed }
        if await console.actionQueue.performChoice(choice, for: id, requireExactFingerprint: true) {
            return (.ok, nil)
        }
        guard isStillBlocked(), let after = console.actionQueue.item(for: id), matches(after) else {
            return changed
        }
        guard case .failed(let message) = after.execution else {
            return (.failed, String(localized: "Nothing was sent. Open Kevin on iPhone."))
        }
        return message == BlockedCardStore.changedMessage ? changed : (.failed, message)
    }
}
