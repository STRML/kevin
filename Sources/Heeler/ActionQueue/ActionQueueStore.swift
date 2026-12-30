import Foundation
import Observation
import UIKit

/// Dependencies that connect `ActionQueueStore` to live host screen reads and key delivery.
/// All closures are injectable for deterministic unit testing.
struct ActionQueueIO: Sendable {
    var readScreen: @MainActor @Sendable (ConsoleAgent) async throws -> ANSIScreen
    var sendKeys: @MainActor @Sendable ([String], ConsoleAgent) async throws -> Void
    var paste: @MainActor @Sendable (String, ConsoleAgent) async throws -> Void
    var existingBlockedCard: @MainActor @Sendable (ConsoleAgent.ID) -> BlockedCard?
    var existingGenericExcerpt: @MainActor @Sendable (ConsoleAgent.ID) -> GenericDialogExcerpt?
    var recordAnswer: @MainActor @Sendable (BlockedAnswerKind, ConsoleAgent) async -> Void
    var isHostReadyForInput: @MainActor @Sendable (Host.ID) -> Bool
    var canWriteInline: @MainActor @Sendable (ConsoleAgent) -> Bool
    var playSuccessHaptic: @MainActor @Sendable () -> Void
    var agyProjectContext: @MainActor @Sendable (ConsoleAgent) -> AgyProjectConfigStore.ProjectContext? = { _ in nil }
    var saveAgyProjectPermissionRules: (@Sendable ([String], AgyProjectConfigStore.ProjectContext, ConsoleAgent) async throws -> AgyProjectConfigStore.Target)? = nil
    var onAgyProjectRulesSaved: (@MainActor @Sendable (AgyProjectConfigStore.Target, ConsoleAgent) -> Void)? = nil
    var hostLatency: @MainActor @Sendable (Host.ID) -> Duration? = { _ in nil }

    static let unavailable = ActionQueueIO(
        readScreen: { _ in throw TransportError.hostFeatureUnavailable(feature: String(localized: "Action Queue")) },
        sendKeys: { _, _ in throw TransportError.hostFeatureUnavailable(feature: String(localized: "Action Queue")) },
        paste: { _, _ in throw TransportError.hostFeatureUnavailable(feature: String(localized: "Action Queue")) },
        existingBlockedCard: { _ in nil },
        existingGenericExcerpt: { _ in nil },
        recordAnswer: { _, _ in },
        isHostReadyForInput: { _ in false },
        canWriteInline: { _ in false },
        playSuccessHaptic: {}
    )
}

/// First-class store for Kevin's unified Action Queue ("Needs You"):
/// surfaces `.blocked` prompts (oldest first), `.error` items (newest first),
/// and unacknowledged `.done` turns, with on-demand live-screen enrichment
/// and verified inline answering (never blind keystrokes).
@MainActor
@Observable
final class ActionQueueStore {
    struct Timing: Sendable {
        /// Minimum time between automatic on-demand screen reads per agent.
        var promptRefreshThrottle: Duration = .seconds(15)
        /// Maximum time to wait for a single live screen read.
        var screenReadTimeout: Duration = .seconds(3)
        /// Polling interval and window when checking intermediate `DialogExpectation` steps.
        var stepPollInterval: Duration = .milliseconds(50)
        var stepExpectationWindow: Duration = .milliseconds(1_500)
        /// Settlement delay after sending keys before reporting completion.
        var postSendCheckDelay: Duration = .zero
    }

    @ObservationIgnored var io: ActionQueueIO
    @ObservationIgnored private let unread: UnreadAgentsStore?
    @ObservationIgnored private let clock: BlockedCardClock
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let timing: Timing

    /// Live attention-eligible agents from the latest Console sync (`.blocked`, `.error`, `.done`).
    private var attentionAgents: [ConsoleAgent] = []
    /// Tracks when each agent entered its current queue tier for stable oldest-first blocked sorting and age labels.
    private(set) var waitingSince: [ConsoleAgent.ID: Date] = [:]
    @ObservationIgnored private var trackedKind: [ConsoleAgent.ID: ActionQueueKind] = [:]
    private var lastActivityByAgent: [ConsoleAgent.ID: Date] = [:]
    private var fallbackSummaries: [ConsoleAgent.ID: String] = [:]
    private var prompts: [ConsoleAgent.ID: ActionQueuePromptSnapshot] = [:]
    private var executions: [ConsoleAgent.ID: ActionQueueExecutionState] = [:]
    /// Used when `unread` is nil (e.g. standalone unit tests) so dismiss still works.
    private var locallyDismissed: Set<ConsoleAgent.ID> = []
    /// Blocked prompts explicitly dismissed from the queue/bottom bar while leaving the agent's status `.blocked`.
    private struct DismissedBlocked: Equatable {
        var fingerprint: DialogFingerprint?
        var fallbackSummary: String?
    }
    private var dismissedBlocked: [ConsoleAgent.ID: DismissedBlocked] = [:]
    /// The card Chat held when each prompt was last set. A live read can be
    /// newer than that card, so only a card that changed since is news.
    @ObservationIgnored private var seededCards: [ConsoleAgent.ID: DialogFingerprint] = [:]
    @ObservationIgnored private var lastReadMonotonic: [ConsoleAgent.ID: ContinuousClock.Instant] = [:]
    /// A screen read under way, and the card Chat held when it began.
    private struct ScreenRead {
        let task: Task<Void, Never>
        let cardAtStart: DialogFingerprint?
    }
    @ObservationIgnored private var inFlightReads: [ConsoleAgent.ID: ScreenRead] = [:]
    @ObservationIgnored private var isDismissingBatch = false
    @ObservationIgnored private var isSuppressingUnreadRebuild = false
    @ObservationIgnored private var pendingUnreadRebuild = false
    @ObservationIgnored private(set) var rebuildCount = 0
    @ObservationIgnored private var inFlightExecutions: Set<ConsoleAgent.ID> = []
    @ObservationIgnored private var sentFingerprints: [ConsoleAgent.ID: DialogFingerprint] = [:]

    init(
        unread: UnreadAgentsStore? = nil,
        io: ActionQueueIO = .unavailable,
        timing: Timing = Timing(),
        clock: BlockedCardClock = .live,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.unread = unread
        self.io = io
        self.timing = timing
        self.clock = clock
        self.now = now
        observeUnreadChanges()
    }

    private(set) var items: [ActionQueueItem] = []
    private(set) var badgeCount = 0

    func isLocallyDismissed(_ id: ConsoleAgent.ID) -> Bool {
        locallyDismissed.contains(id) || dismissedBlocked[id] != nil
    }

    private func observeUnreadChanges() {
        guard let unread else { return }
        unread.addRevisionObserver { [weak self] in
            guard let self else { return }
            if self.isSuppressingUnreadRebuild || self.isDismissingBatch {
                self.pendingUnreadRebuild = true
                return
            }
            self.rebuildItems()
        }
    }

    func performWithCoalescedUnreadRebuild<T>(_ body: () -> T) -> T {
        let wasSuppressing = isSuppressingUnreadRebuild
        isSuppressingUnreadRebuild = true
        defer {
            isSuppressingUnreadRebuild = wasSuppressing
            if !wasSuppressing, pendingUnreadRebuild {
                pendingUnreadRebuild = false
                rebuildItems()
            }
        }
        return body()
    }

    /// Unified Action Queue sorted by priority:
    /// Tier 0: `.blocked` (oldest waiting first)
    /// Tier 1: `.error` (newest first)
    /// Tier 2: unacknowledged `.done` or unread `.idle` turns (newest first)
    private func rebuildItems() {
        guard !isDismissingBatch else { return }
        pendingUnreadRebuild = false
        rebuildCount += 1
        let built = attentionAgents.compactMap { agent -> ActionQueueItem? in
            let kind: ActionQueueKind
            if let unread {
                let isUnread = unread.isUnread(agent.id)
                guard let resolved = ActionQueueKind(status: agent.agent.status, isUnread: isUnread) else {
                    return nil
                }
                if resolved != .blocked, !isUnread { return nil }
                if resolved == .blocked, dismissedBlocked[agent.id] != nil { return nil }
                kind = resolved
            } else {
                guard let resolved = ActionQueueKind(status: agent.agent.status) else { return nil }
                if resolved != .blocked, locallyDismissed.contains(agent.id) { return nil }
                if resolved == .blocked, dismissedBlocked[agent.id] != nil { return nil }
                kind = resolved
            }
            let since = waitingSince[agent.id] ?? lastActivityByAgent[agent.id] ?? now()
            let title = AgentTerminalView.displayTitle(for: agent)
            let harness = AgentKindMark(kind: agent.agent.kind).label
            let workspace = agent.workspaceContext ?? agent.hostName
            return ActionQueueItem(
                agent: agent,
                kind: kind,
                waitingSince: since,
                lastActivityAt: lastActivityByAgent[agent.id],
                displayTitle: title,
                harnessLabel: harness,
                workspaceSubtitle: workspace,
                fallbackSummary: fallbackSummaries[agent.id],
                prompt: prompts[agent.id] ?? .idle,
                execution: executions[agent.id] ?? .idle)
        }
        let sorted = Self.sortItems(built)
        if items != sorted { items = sorted }
        if badgeCount != sorted.count { badgeCount = sorted.count }
    }

    /// Lookup helper for a single item currently in the Action Queue.
    func item(for id: ConsoleAgent.ID) -> ActionQueueItem? {
        items.first { $0.id == id }
    }

    /// Items narrowed to an optional host filter (empty set means all hosts).
    func items(filteredByHostIDs hostFilter: Set<Host.ID>) -> [ActionQueueItem] {
        guard !hostFilter.isEmpty else { return items }
        return items.filter { hostFilter.contains($0.agent.hostID) }
    }

    /// Highest-priority agent in the Action Queue other than `open` (prefers `.blocked` oldest-first).
    func nextAgent(excluding open: ConsoleAgent.ID) -> ConsoleAgent? {
        items.first(where: { $0.id != open })?.agent
    }

    /// Count of actionable items other than `open`.
    func count(excluding open: ConsoleAgent.ID) -> Int {
        items.count { $0.id != open }
    }

    /// Reconciles live Console agents into the Action Queue, preserving `waitingSince` timestamps
    /// and cached prompt state for agents remaining in the same tier (and for hosts currently reconnecting).
    func sync(
        agents: [ConsoleAgent],
        activityDates: [ConsoleAgent.ID: Date] = [:],
        messageSummaries: [ConsoleAgent.ID: String] = [:],
        reconnectingHostIDs: Set<Host.ID> = []
    ) {
        let currentTime = now()
        var needsRebuild = false
        var nextAttention: [ConsoleAgent] = []
        var activeIDs: Set<ConsoleAgent.ID> = []
        var nextKinds: [ConsoleAgent.ID: ActionQueueKind] = [:]

        for agent in agents {
            let status = agent.agent.status
            let isCandidate = status == .blocked || status == .error || status == .done || status == .idle
            guard isCandidate else { continue }
            nextAttention.append(agent)
            activeIDs.insert(agent.id)

            let kind: ActionQueueKind?
            let isActiveInQueue: Bool
            if let unread {
                let isUnread = unread.isUnread(agent.id)
                kind = ActionQueueKind(status: status, isUnread: isUnread)
                isActiveInQueue = kind == .blocked || (kind != nil && isUnread)
            } else {
                kind = ActionQueueKind(status: status)
                isActiveInQueue = kind == .blocked || (kind != nil && !locallyDismissed.contains(agent.id))
            }

            if let kind {
                nextKinds[agent.id] = kind
            }

            if isActiveInQueue, let kind {
                if trackedKind[agent.id] != kind || waitingSince[agent.id] == nil {
                    needsRebuild = true
                    waitingSince[agent.id] = kind == .blocked ? currentTime : (activityDates[agent.id] ?? currentTime)
                    if kind == .blocked {
                        prompts[agent.id] = nil
                        seededCards[agent.id] = nil
                        executions[agent.id] = nil
                        sentFingerprints[agent.id] = nil
                        lastReadMonotonic[agent.id] = nil
                    }
                }
            } else if waitingSince.removeValue(forKey: agent.id) != nil {
                needsRebuild = true
            }

            if kind == .blocked, let dismissed = dismissedBlocked[agent.id] {
                let nextSummary = messageSummaries[agent.id]
                let summaryChanged =
                    dismissed.fallbackSummary.map { !$0.isEmpty } == true
                    && nextSummary.map { !$0.isEmpty } == true
                    && dismissed.fallbackSummary != nextSummary
                if summaryChanged || chatMovedOn(from: dismissed, for: agent.id) {
                    dismissedBlocked[agent.id] = nil
                    needsRebuild = true
                }
            }

            if kind == .blocked, dismissedBlocked[agent.id] == nil,
               prompts[agent.id] == nil || hasNewChatCard(for: agent.id),
               seedPromptFromExistingChatIfAvailable(for: agent, at: currentTime) {
                cancelReadOlderThanChatCard(for: agent.id)
                needsRebuild = true
            }
        }

        // Prune departed agents and agents that left attention states,
        // preserving state for hosts currently reconnecting so transient blips
        // never wipe waitingSince timers, prompts, executions, or dismissals.
        for id in Array(waitingSince.keys)
            where !activeIDs.contains(id) && !reconnectingHostIDs.contains(id.hostID)
        {
            waitingSince[id] = nil
        }
        for id in Array(prompts.keys)
            where nextKinds[id] != .blocked && !reconnectingHostIDs.contains(id.hostID)
        {
            prompts[id] = nil
            seededCards[id] = nil
            lastReadMonotonic[id] = nil
        }
        for id in Array(executions.keys)
            where nextKinds[id] != .blocked && !reconnectingHostIDs.contains(id.hostID)
        {
            executions[id] = nil
            sentFingerprints[id] = nil
        }
        for id in Array(sentFingerprints.keys)
            where nextKinds[id] != .blocked && !reconnectingHostIDs.contains(id.hostID)
        {
            sentFingerprints[id] = nil
        }
        for id in Array(inFlightReads.keys) where nextKinds[id] != .blocked {
            inFlightReads.removeValue(forKey: id)?.task.cancel()
        }
        for id in Array(dismissedBlocked.keys)
            where nextKinds[id] != .blocked && !reconnectingHostIDs.contains(id.hostID)
        {
            dismissedBlocked[id] = nil
            needsRebuild = true
        }
        locallyDismissed = locallyDismissed.filter {
            activeIDs.contains($0) || reconnectingHostIDs.contains($0.hostID)
        }

        for (id, kind) in trackedKind
            where nextKinds[id] == nil && reconnectingHostIDs.contains(id.hostID)
        {
            nextKinds[id] = kind
        }
        trackedKind = nextKinds
        if lastActivityByAgent != activityDates {
            needsRebuild = true
            lastActivityByAgent = activityDates
        }
        if fallbackSummaries != messageSummaries {
            needsRebuild = true
            fallbackSummaries = messageSummaries
        }
        if attentionAgents != nextAttention {
            needsRebuild = true
            attentionAgents = nextAttention
        }
        if needsRebuild { rebuildItems() }
    }

    /// Marks an item read / dismissed, removing it from the Action Queue, badge, and bottom bar.
    /// For `.blocked` prompts, the underlying session remains marked `.blocked`, while the queue
    /// hides this prompt episode until the agent leaves `.blocked` or raises a different prompt.
    func dismiss(_ id: ConsoleAgent.ID) {
        if trackedKind[id] == .blocked {
            dismissedBlocked[id] = DismissedBlocked(
                fingerprint: promptFingerprint(for: id),
                fallbackSummary: fallbackSummaries[id])
            inFlightReads.removeValue(forKey: id)?.task.cancel()
            AgentNotificationCleaner.removeDelivered(for: [id])
            rebuildItems()
            return
        }
        waitingSince[id] = nil
        if let unread {
            let wasSuppressing = isSuppressingUnreadRebuild
            isSuppressingUnreadRebuild = true
            unread.markRead(id)
            isSuppressingUnreadRebuild = wasSuppressing
        } else {
            locallyDismissed.insert(id)
        }
        AgentNotificationCleaner.removeDelivered(for: [id])
        rebuildItems()
    }

    private func promptFingerprint(for id: ConsoleAgent.ID) -> DialogFingerprint? {
        switch prompts[id]?.state {
        case .dialog(_, _, _, _, let fingerprint, _, _, _):
            fingerprint
        case .generic(_, _, _, let fingerprint, _):
            fingerprint
        default:
            nil
        }
    }

    /// Marks every non-blocked item currently visible in the queue as read.
    func dismissAllDismissable(filteredByHostIDs hostFilter: Set<Host.ID> = []) {
        isDismissingBatch = true
        defer {
            isDismissingBatch = false
            rebuildItems()
        }
        for item in items(filteredByHostIDs: hostFilter) where item.kind != .blocked {
            dismiss(item.id)
        }
    }

    /// Clears a standalone local dismissal (e.g. if an agent transitions back to working and returns).
    func clearLocalDismissal(_ id: ConsoleAgent.ID) {
        if locallyDismissed.remove(id) != nil { rebuildItems() }
    }

    struct EnrichmentID: Equatable {
        let agentID: ConsoleAgent.ID
        let hostReady: Bool
    }

    func enrichmentIDs(for blockedIDs: [ConsoleAgent.ID]) -> [EnrichmentID] {
        blockedIDs.map { EnrichmentID(agentID: $0, hostReady: io.isHostReadyForInput($0.hostID)) }
    }

    /// Enriches the visible blocked items on demand concurrently (bounded to 4 in flight,
    /// or 2 when targeting a high-latency host so weak links aren't flooded).
    func enrichVisible(ids: [ConsoleAgent.ID], force: Bool = false) async {
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            await enrich(agentID: ids[0], force: force)
            return
        }
        let hasSlowHost = ids.contains { id in
            guard let latency = io.hostLatency(id.hostID) else { return false }
            return latency > .milliseconds(200)
        }
        let maxConcurrent = hasSlowHost ? 2 : 4
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            while index < min(maxConcurrent, ids.count) {
                let id = ids[index]
                index += 1
                group.addTask { await self.enrich(agentID: id, force: force) }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, index < ids.count else { continue }
                let id = ids[index]
                index += 1
                group.addTask { await self.enrich(agentID: id, force: force) }
            }
        }
    }

    /// Marks an agent as answered from another surface (such as Chat's BlockedCardStore)
    /// so every Action Queue surface grays it out with a spinner until the server clears `.blocked`.
    func markExternallyAnswered(_ id: ConsoleAgent.ID, label: String = String(localized: "Answered")) {
        guard trackedKind[id] == .blocked, executions[id]?.isProcessing != true else { return }
        executions[id] = .sent(label: label)
        rebuildItems()
    }

    /// Reads and parses the live screen for one blocked agent on demand.
    func enrich(agentID: ConsoleAgent.ID, force: Bool = false) async {
        guard dismissedBlocked[agentID] == nil else { return }
        guard let agent = attentionAgents.first(where: { $0.id == agentID }),
            agent.agent.status == .blocked
        else { return }
        guard !inFlightExecutions.contains(agentID) else { return }
        if !force, executions[agentID]?.isProcessing == true { return }

        guard io.isHostReadyForInput(agent.hostID) else {
            inFlightReads.removeValue(forKey: agentID)?.task.cancel()
            prompts[agentID] = ActionQueuePromptSnapshot(
                state: .failed(String(localized: "Host is reconnecting. Open Terminal once connected.")),
                readAt: now())
            lastReadMonotonic[agentID] = nil
            rebuildItems()
            return
        }

        if let read = inFlightReads[agentID] {
            await read.task.value
            return
        }

        if !force, !isChatBehind(for: agentID), seedPromptFromExistingChatIfAvailable(for: agent, at: now()) {
            rebuildItems()
            return
        }

        let monoNow = clock.now()
        if !force, let last = lastReadMonotonic[agentID], monoNow - last < timing.promptRefreshThrottle {
            if let existing = prompts[agentID], existing.state != .idle {
                return
            }
        }

        guard let program = ChatProgram(rawValue: agent.agent.kind), Self.supportsDialogParsing(program) else {
            prompts[agentID] = ActionQueuePromptSnapshot(
                state: .needsTerminal(reason: String(localized: "Open Terminal to view and answer this prompt.")),
                readAt: now())
            lastReadMonotonic[agentID] = monoNow
            rebuildItems()
            return
        }

        if prompts[agentID] == nil || prompts[agentID]?.state == .idle || force {
            prompts[agentID] = ActionQueuePromptSnapshot(state: .loading, readAt: prompts[agentID]?.readAt)
            rebuildItems()
        }

        let cardAtStart = chatFingerprint(for: agentID)
        let read = Task {
            await refreshPrompt(for: agent, program: program, cardAtStart: cardAtStart)
        }
        inFlightReads[agentID] = ScreenRead(task: read, cardAtStart: cardAtStart)
        await read.value
    }

    private func refreshPrompt(
        for agent: ConsoleAgent, program: ChatProgram, cardAtStart: DialogFingerprint?
    ) async {
        let agentID = agent.id
        defer {
            if !Task.isCancelled {
                inFlightReads[agentID] = nil
                rebuildItems()
            }
        }
        do {
            let screen = try await readScreenBounded(for: agent)
            guard !Task.isCancelled else { return }
            let parsed = BlockedDialogParser.parse(screen, program: program)
            let canWrite = io.canWriteInline(agent)
            if case .sent = executions[agentID],
                let previousFingerprint = sentFingerprints[agentID],
                let nextFingerprint = parsed.fingerprint,
                !nextFingerprint.matches(previousFingerprint)
            {
                // A brand-new prompt appeared while we were waiting on the previous answer.
                executions[agentID] = nil
                sentFingerprints[agentID] = nil
            }
            prompts[agentID] = ActionQueuePromptExtractor.snapshot(
                from: parsed,
                screen: screen,
                program: program,
                canWriteInline: canWrite,
                readAt: now(),
                agyProjectContext: io.saveAgyProjectPermissionRules != nil ? io.agyProjectContext(agent) : nil,
                request: io.existingBlockedCard(agentID)?.request)
            seededCards[agentID] = cardAtStart
            lastReadMonotonic[agentID] = io.isHostReadyForInput(agent.hostID) ? clock.now() : nil
        } catch {
            guard !Task.isCancelled else { return }
            prompts[agentID] = ActionQueuePromptSnapshot(
                state: .failed(String(localized: "Could not read live screen. Open Chat or Terminal.")),
                readAt: now())
            lastReadMonotonic[agentID] = io.isHostReadyForInput(agent.hostID) ? clock.now() : nil
        }
    }

    /// Executes a verified inline choice for a blocked item.
    /// Always re-reads and re-parses the live screen immediately before sending any keys,
    /// refuses if the prompt changed, and never sends blind keystrokes.
    /// With `requireExactFingerprint` the live read must show every digest the
    /// prompt had and no other, rather than only agree where both show one.
    @discardableResult
    func performChoice(
        _ choice: ActionQueueChoice, for agentID: ConsoleAgent.ID, requireExactFingerprint: Bool = false
    ) async -> Bool {
        guard !inFlightExecutions.contains(agentID), executions[agentID]?.isProcessing != true else { return false }
        defer { rebuildItems() }
        guard let agent = attentionAgents.first(where: { $0.id == agentID }),
            agent.agent.status == .blocked,
            let program = ChatProgram(rawValue: agent.agent.kind)
        else {
            executions[agentID] = .failed(BlockedCardStore.changedMessage)
            return false
        }

        guard io.isHostReadyForInput(agent.hostID) else {
            executions[agentID] = .failed(String(localized: "The Host is not ready. Open Terminal once connected."))
            return false
        }

        guard io.canWriteInline(agent) else {
            executions[agentID] = .failed(String(localized: "Open Chat or Terminal to answer this prompt."))
            return false
        }

        let expectedFingerprint: DialogFingerprint
        switch prompts[agentID]?.state {
        case .dialog(_, _, _, _, let fingerprint, let promptProgram, _, nil) where promptProgram == program:
            expectedFingerprint = fingerprint
        case .generic(_, _, _, let fingerprint, let promptProgram) where promptProgram == program:
            expectedFingerprint = fingerprint
        default:
            executions[agentID] = .failed(String(localized: "Refresh the prompt or open Chat to answer."))
            return false
        }

        inFlightExecutions.insert(agentID)
        defer { inFlightExecutions.remove(agentID) }
        executions[agentID] = .sending(choiceID: choice.id)
        rebuildItems()

        // Step 1: Mandatory live screen re-read and re-parse before sending any keys.
        let cardBeforeRead = chatFingerprint(for: agentID)
        let freshScreen: ANSIScreen
        do {
            freshScreen = try await readScreenBounded(for: agent)
        } catch {
            executions[agentID] = .failed(String(localized: "Could not verify the live screen, so nothing was sent."))
            return false
        }

        if freshScreen.cmuxDialogRead?.showsLiveRows == false {
            let reason = String(localized: "Terminal view is scrolled away from the live prompt. Open Terminal to answer.")
            prompts[agentID] = ActionQueuePromptSnapshot(state: .needsTerminal(reason: reason), readAt: now())
            executions[agentID] = .failed(reason)
            return false
        }

        let freshResult = BlockedDialogParser.parse(freshScreen, program: program)
        guard let freshFingerprint = freshResult.fingerprint,
            requireExactFingerprint
                ? freshFingerprint == expectedFingerprint
                : freshFingerprint.matches(expectedFingerprint)
        else {
            prompts[agentID] = ActionQueuePromptExtractor.snapshot(
                from: freshResult,
                screen: freshScreen,
                program: program,
                canWriteInline: io.canWriteInline(agent),
                readAt: now(),
                agyProjectContext: io.saveAgyProjectPermissionRules != nil ? io.agyProjectContext(agent) : nil,
                request: io.existingBlockedCard(agentID)?.request)
            seededCards[agentID] = cardBeforeRead
            lastReadMonotonic[agentID] = clock.now()
            executions[agentID] = .failed(BlockedCardStore.changedMessage)
            return false
        }

        // Step 2: Plan verified keystrokes via DialogActionPlanner (and persist project rule first if requested).
        let plan: DialogActionPlan
        let answerKind: BlockedAnswerKind
        var savedProjectTarget: AgyProjectConfigStore.Target?
        var postPersistMerge: (@Sendable () async -> Void)?
        do {
            switch freshResult {
            case .dialog(let freshDialog):
                // Oh My Pi ignores ctrl+q for 500 ms after drawing an approval panel.
                if freshDialog.kind == .ompApproval, let firstRead = lastReadMonotonic[agentID] {
                    let remaining = firstRead + .milliseconds(650) - clock.now()
                    if remaining > .zero {
                        try? await clock.sleep(remaining)
                    }
                }
                if let projectRules = choice.projectAllowRules, !projectRules.isEmpty {
                    guard program == .agy,
                        let save = io.saveAgyProjectPermissionRules,
                        let context = io.agyProjectContext(agent),
                        let approveOrdinal = BlockedCardStore.agyProjectApprovalOrdinal(
                            in: freshDialog, for: projectRules)
                    else {
                        executions[agentID] = .failed(BlockedCardStore.changedMessage)
                        return false
                    }
                    let action = DialogAction.choose(ordinal: approveOrdinal)
                    plan = try DialogActionPlanner.plan(action, for: freshDialog)
                    answerKind = BlockedCardStore.answerKind(action, on: freshDialog, plan: plan)
                    do {
                        savedProjectTarget = try await save(projectRules, context, agent)
                    } catch {
                        executions[agentID] = .failed(error.localizedDescription)
                        return false
                    }
                    if AgyProjectPermissionRule.needsPostPersistMerge(
                        ordinal: approveOrdinal, in: freshDialog, for: projectRules)
                    {
                        postPersistMerge = {
                            try? await Task.sleep(for: .milliseconds(600))
                            _ = try? await save(projectRules, context, agent)
                        }
                    }
                } else {
                    guard let ordinal = choice.ordinal,
                        let liveOption = freshDialog.option(ordinal),
                        liveOption.role == choice.role,
                        DialogRowScanner.comparable(liveOption.label) == DialogRowScanner.comparable(choice.label)
                    else {
                        executions[agentID] = .failed(BlockedCardStore.changedMessage)
                        return false
                    }
                    let action = DialogAction.choose(ordinal: ordinal)
                    plan = try DialogActionPlanner.plan(action, for: freshDialog)
                    answerKind = BlockedCardStore.answerKind(action, on: freshDialog, plan: plan)
                }
            case .unrecognized(let freshExcerpt):
                guard let number = choice.number,
                    freshExcerpt.numbered[number] != nil
                else {
                    executions[agentID] = .failed(BlockedCardStore.changedMessage)
                    return false
                }
                plan = try DialogActionPlanner.plan(number: number, for: freshExcerpt, program: program)
                answerKind = choice.isDestructive ? .decline : .answer
            case .none:
                executions[agentID] = .failed(BlockedCardStore.changedMessage)
                return false
            }
        } catch let planError {
            executions[agentID] = .failed(planError.message)
            return false
        }

        // Step 3: Execute steps with expectation verification.
        let sent = await executePlan(plan, fingerprint: freshFingerprint, program: program, agent: agent)
        guard sent else {
            if let savedProjectTarget, case .failed(let message) = executions[agentID] {
                executions[agentID] = .failed(
                    String(localized: "Saved to \(savedProjectTarget.projectID).json. \(message)"))
            }
            return false
        }

        await io.recordAnswer(answerKind, agent)
        io.playSuccessHaptic()
        sentFingerprints[agentID] = freshFingerprint
        executions[agentID] = .sent(label: choice.label)
        if let savedProjectTarget {
            io.onAgyProjectRulesSaved?(savedProjectTarget, agent)
        }
        if let postPersistMerge {
            Task { await postPersistMerge() }
        }
        return true
    }

    /// Handles a lock-screen Approve ("Allow once") or Deny push notification action.
    /// Reads and parses the live screen, verifies a matching permission dialog and safe option
    /// (never "Always allow" / persistent approval), sends verified keys, and returns whether it succeeded.
    @discardableResult
    func performPermissionAction(
        _ action: AgentNotificationPermissionAction,
        for agent: ConsoleAgent
    ) async -> Bool {
        let agentID = agent.id
        guard !inFlightExecutions.contains(agentID), executions[agentID]?.isProcessing != true else { return false }
        defer { rebuildItems() }
        guard io.isHostReadyForInput(agent.hostID),
            io.canWriteInline(agent),
            let program = ChatProgram(rawValue: agent.agent.kind),
            Self.supportsDialogParsing(program)
        else { return false }

        inFlightExecutions.insert(agentID)
        defer { inFlightExecutions.remove(agentID) }
        executions[agentID] = .sending(choiceID: action == .approve ? "push-approve" : "push-deny")
        rebuildItems()

        let screen: ANSIScreen
        do {
            screen = try await readScreenBounded(for: agent)
        } catch {
            executions[agentID] = nil
            return false
        }

        guard screen.cmuxDialogRead?.showsLiveRows != false else {
            executions[agentID] = nil
            return false
        }

        let parsed = BlockedDialogParser.parse(screen, program: program)
        guard case .dialog(let dialog) = parsed,
            ActionQueuePromptExtractor.permissionDialogKinds.contains(dialog.kind),
            !dialog.answersHeld,
            !dialog.hasTypedText
        else {
            executions[agentID] = nil
            return false
        }

        let dialogAction: DialogAction
        let answerKind: BlockedAnswerKind
        let sentLabel: String
        switch action {
        case .approve:
            // Strictly pick the first single-use `.approve` option, never `.approvePersistent` or `.approveModeSwitch`.
            guard let approveOption = dialog.options.first(where: { $0.role == .approve }) else {
                executions[agentID] = nil
                return false
            }
            dialogAction = .choose(ordinal: approveOption.ordinal)
            answerKind = .answer
            sentLabel = approveOption.label
        case .deny:
            if let declineOption = dialog.options.first(where: { $0.role == .decline }) {
                dialogAction = .choose(ordinal: declineOption.ordinal)
                sentLabel = declineOption.label
            } else if dialog.kind == .ompApproval {
                dialogAction = .dismiss
                sentLabel = String(localized: "Deny")
            } else {
                executions[agentID] = nil
                return false
            }
            answerKind = .decline
        }

        let plan: DialogActionPlan
        do {
            plan = try DialogActionPlanner.plan(dialogAction, for: dialog)
        } catch {
            executions[agentID] = nil
            return false
        }

        let sent = await executePlan(plan, fingerprint: dialog.fingerprint, program: program, agent: agent)
        guard sent else { return false }
        await io.recordAnswer(answerKind, agent)
        sentFingerprints[agentID] = dialog.fingerprint
        executions[agentID] = .sent(label: sentLabel)
        return true
    }

    // MARK: - Helpers

    private func chatFingerprint(for id: ConsoleAgent.ID) -> DialogFingerprint? {
        io.existingBlockedCard(id)?.dialog.fingerprint
    }

    /// Whether Chat's card changed since the prompt was last set. An answer in
    /// progress keeps its prompt until the answer settles.
    private func hasNewChatCard(for id: ConsoleAgent.ID) -> Bool {
        guard executions[id]?.isProcessing != true, let card = chatFingerprint(for: id) else { return false }
        return seededCards[id].map { !card.matches($0) } ?? true
    }

    /// A card Chat took up after the read began is newer than what the read saw.
    /// One it already held can be older, so that read goes on.
    private func cancelReadOlderThanChatCard(for id: ConsoleAgent.ID) {
        guard let read = inFlightReads[id], let card = chatFingerprint(for: id),
            read.cardAtStart.map(card.matches) != true
        else { return }
        read.task.cancel()
        inFlightReads[id] = nil
    }

    /// Whether the queue shows a live read that Chat's card has not caught up with.
    private func isChatBehind(for id: ConsoleAgent.ID) -> Bool {
        guard let card = chatFingerprint(for: id), let shown = promptFingerprint(for: id), let seeded = seededCards[id]
        else { return false }
        return card.matches(seeded) && !card.matches(shown)
    }

    /// Whether Chat asks something the dismissal did not cover. A card that
    /// catches up with the dismissed prompt becomes the one to compare with.
    private func chatMovedOn(from dismissed: DismissedBlocked, for id: ConsoleAgent.ID) -> Bool {
        guard let card = chatFingerprint(for: id) else { return false }
        let known = [dismissed.fingerprint, seededCards[id]].compactMap(\.self)
        if known.isEmpty || dismissed.fingerprint.map(card.matches) == true {
            seededCards[id] = card
            return false
        }
        return !known.contains(where: card.matches)
    }

    @discardableResult
    private func seedPromptFromExistingChatIfAvailable(for agent: ConsoleAgent, at date: Date) -> Bool {
        let canWrite = io.canWriteInline(agent)
        if let card = io.existingBlockedCard(agent.id) {
            prompts[agent.id] = ActionQueuePromptExtractor.snapshot(
                from: card.dialog,
                canWriteInline: canWrite,
                readAt: date,
                agyProjectContext: io.saveAgyProjectPermissionRules != nil ? io.agyProjectContext(agent) : nil,
                request: card.request)
            seededCards[agent.id] = card.dialog.fingerprint
            lastReadMonotonic[agent.id] = clock.now()
            return true
        }
        if let excerpt = io.existingGenericExcerpt(agent.id),
            let program = ChatProgram(rawValue: agent.agent.kind)
        {
            let lines = excerpt.displayLines ?? excerpt.rows.map(\.trimmedText)
            let excerptText = lines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            var choices: [ActionQueueChoice] = []
            if canWrite {
                for number in excerpt.numbered.keys.sorted() {
                    guard let label = excerpt.numbered[number],
                        (try? DialogActionPlanner.plan(number: number, for: excerpt, program: program)) != nil
                    else { continue }
                    let (cleanLabel, shortcut) = DialogRowScanner.splitShortcut(label)
                    let role = DialogRowScanner.permissionRole(for: cleanLabel, shortcut: shortcut) ?? .answer
                    choices.append(ActionQueueChoice(
                        id: "num-\(number)",
                        label: cleanLabel.isEmpty ? label : cleanLabel,
                        detail: nil,
                        role: role,
                        ordinal: nil,
                        number: number))
                }
            }
            if !choices.isEmpty {
                prompts[agent.id] = ActionQueuePromptSnapshot(
                    state: .generic(
                        title: String(localized: "Prompt waiting"),
                        excerptText: excerptText,
                        choices: choices,
                        fingerprint: excerpt.fingerprint,
                        program: program),
                    readAt: date)
                lastReadMonotonic[agent.id] = clock.now()
                return true
            }
        }
        return false
    }

    private func executePlan(
        _ plan: DialogActionPlan,
        fingerprint: DialogFingerprint,
        program: ChatProgram,
        agent: ConsoleAgent
    ) async -> Bool {
        for step in plan.steps {
            do {
                switch step {
                case .keys(let keys):
                    try await io.sendKeys(keys, agent)
                case .paste(let text):
                    try await io.paste(text, agent)
                case .expect(let expectation):
                    let met = await waitForExpectation(
                        expectation,
                        fingerprint: fingerprint,
                        program: program,
                        agent: agent)
                    guard met else {
                        executions[agent.id] = .failed(
                            String(localized: "The prompt did not respond as expected. Open Terminal to finish."))
                        return false
                    }
                }
            } catch {
                executions[agent.id] = .failed(
                    String(localized: "Could not deliver keys to the Agent. Open Terminal to check."))
                return false
            }
        }
        if timing.postSendCheckDelay > .zero {
            try? await clock.sleep(timing.postSendCheckDelay)
        }
        return true
    }

    private func waitForExpectation(
        _ expectation: DialogExpectation,
        fingerprint: DialogFingerprint,
        program: ChatProgram,
        agent: ConsoleAgent
    ) async -> Bool {
        let deadline = clock.now() + timing.stepExpectationWindow
        while true {
            if let screen = try? await readScreenBounded(for: agent) {
                let observation = DialogObservation(screen: screen, program: program, activity: .blocked)
                if expectation.isMet(by: observation, fingerprint: fingerprint) {
                    return true
                }
            }
            if clock.now() >= deadline || Task.isCancelled {
                return false
            }
            try? await clock.sleep(timing.stepPollInterval)
        }
    }

    private func effectiveScreenReadTimeout(for hostID: Host.ID) -> Duration {
        let base = timing.screenReadTimeout
        guard let latency = io.hostLatency(hostID), latency > .milliseconds(100) else {
            return base
        }
        let ceiling = max(base, .seconds(6))
        return min(ceiling, max(base, base + latency * 8))
    }

    private func readScreenBounded(for agent: ConsoleAgent) async throws -> ANSIScreen {
        let readScreen = io.readScreen
        let timeout = effectiveScreenReadTimeout(for: agent.hostID)
        return try await AsyncDeadline.run(for: timeout) {
            try await readScreen(agent)
        }
    }

    private static func supportsDialogParsing(_ program: ChatProgram) -> Bool {
        switch program {
        case .claude, .codex, .omp, .grok, .opencode, .agy, .droid, .devin:
            true
        case .pi, .amp:
            false
        }
    }

    /// Priority ordering:
    /// Tier 0: `.blocked` (oldest waiting first)
    /// Tier 1: `.error` (newest first)
    /// Tier 2: `.done` (newest first)
    static func sortItems(_ items: [ActionQueueItem]) -> [ActionQueueItem] {
        items.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind < rhs.kind
            }
            switch lhs.kind {
            case .blocked:
                if lhs.waitingSince != rhs.waitingSince {
                    return lhs.waitingSince < rhs.waitingSince
                }
            case .error, .done:
                if lhs.sortTimestamp != rhs.sortTimestamp {
                    return lhs.sortTimestamp > rhs.sortTimestamp
                }
            }
            if lhs.agent.hostName != rhs.agent.hostName {
                return lhs.agent.hostName < rhs.agent.hostName
            }
            if lhs.agent.hostID != rhs.agent.hostID {
                return lhs.agent.hostID.uuidString < rhs.agent.hostID.uuidString
            }
            return lhs.agent.agent.paneID < rhs.agent.agent.paneID
        }
    }

    @MainActor
    static func triggerSuccessHaptic() {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
    }
}
