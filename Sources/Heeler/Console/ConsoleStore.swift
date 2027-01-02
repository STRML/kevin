import Foundation
import Observation

/// The Console aggregate: reconciles the Host catalog and publishes one
/// Agent list with Pin and status-priority ordering across every Server Kind. Each ConsoleHostProjection
/// owns its own convergence, retry, snippets and Host-scoped RPC behavior.
/// How a close or a removal ended, for the Console to say with its screen gone.
struct ConsoleOutcomeNotice: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
@Observable
final class ConsoleStore {
    struct AgentStatusUpdate: Sendable, Equatable {
        let status: AgentStatus?
        let liveUpdatesAvailable: Bool
        /// The Host connection the status came over; a new one may follow
        /// turns that ran while no connection could see them.
        var connectionGeneration: UInt64? = nil
        var isWorkingInBackgroundOnly = false
    }

    /// Per-Agent focus metadata observed by an open `AgentDetailView` so
    /// status or title ticks on sibling Agents do not invalidate it.
    @MainActor
    @Observable
    final class AgentFocusCell {
        var terminalID: String?
        var status: AgentStatus?

        init(terminalID: String? = nil, status: AgentStatus? = nil) {
            self.terminalID = terminalID
            self.status = status
        }
    }

    private(set) var agents: [ConsoleAgent] = []
    @ObservationIgnored private var liveFocusByAgent: [ConsoleAgent.ID: (terminalID: String, status: AgentStatus)] = [:]
    @ObservationIgnored private var agentFocusCells: [ConsoleAgent.ID: AgentFocusCell] = [:]
    /// Who `agents` lists. A view that only asks whether an Agent is there
    /// reads this, and is left alone by every change to what an Agent is doing.
    private(set) var listedAgentIDs: Set<ConsoleAgent.ID> = []
    /// Agents off the list whose program was lost or ended. Only a detail
    /// already open on one reads them, through `detailAgent(for:)`.
    private(set) var departedAgents: [ConsoleAgent] = []
    private(set) var terminals: [ConsoleTerminal] = []
    /// See `sceneDidEnd`.
    @ObservationIgnored private var endedScenes: Set<UUID> = []
    private struct AgentViewer {
        let agent: ConsoleAgent.ID
        let scene: UUID?
    }
    /// See `setAgentShown`.
    @ObservationIgnored private var agentViewers: [UUID: AgentViewer] = [:]
    @ObservationIgnored private var backgroundAgentsRefreshTask: Task<Void, Never>?
    @ObservationIgnored var backgroundAgentsRefreshIntervalForTesting: Duration?
    nonisolated static let backgroundAgentsRefreshInterval: Duration = .seconds(90)
    /// Agents whose Composer input box should be revealed when their detail
    /// screen opens (e.g. GitHub Send to Agent staging a draft).
    @ObservationIgnored private var pendingComposerRevealAgentIDs: Set<ConsoleAgent.ID> = []
    private(set) var composerRevealRevision: UInt64 = 0
    private(set) var hostStatuses: [Host.ID: EventsSessionStatus] = [:]
    private(set) var hostStandingFailures: [Host.ID: TransportError] = [:]
    private(set) var hostLatencies: [Host.ID: Duration] = [:]
    private(set) var hostsCheckingConnection: Set<Host.ID> = []
    /// The route each connected Host's current connection reached.
    private(set) var hostRouteIDs: [Host.ID: HostRoute.ID] = [:]
    private(set) var hostSyncErrors: [Host.ID: String] = [:]
    /// Live subscription quota & context percentage scraped from each pane's
    /// terminal statusline (e.g. `5h 7% · 7d 4%`, `22%`).
    private(set) var terminalStatusUsage: [ConsoleAgent.ID: TerminalStatusUsage] = [:]
    /// Connected Hosts whose server inherited variables that break things.
    private(set) var hostCoreEnvironmentNotices: [Host.ID: HerdrCoreEnvironmentNotice] = [:]
    /// Why each core Agent reading Unknown does (ADR 0034). No Herdr TUI Agent is here.
    private(set) var coreStatusExplanations: [ConsoleAgent.ID: HerdrCoreStatusExplanation] = [:]
    @ObservationIgnored let actionQueueWidget = ActionQueueWidgetPublisher()
    @ObservationIgnored let spotlightIndexer = AgentSpotlightIndexer()
    @ObservationIgnored private var spotlightIndexTask: Task<Void, Never>?
    /// Agent selected by a Blocked card's post-answer jump (`BlockedCardStore.nextBlocked`).
    var pendingBlockedJumpAgentID: ConsoleAgent.ID?
    /// Requests opening the Action Queue (from Lock Screen widget `kevin://queue`).
    var pendingActionQueueRequestNonce: UInt64 = 0
    /// The harness configuration edits this device applied (ADR 0033).
    let harnessEdits: HarnessConfigEditStore
    /// First-time prompt to install `agy-project-flag` + shell hook on a POSIX Host
    /// after a user chooses "Always allow for <project>".
    private(set) var pendingAgyWrapperPrompt: AgyProjectWrapperPrompt?
    @ObservationIgnored private let agyWrapperPromptGate = AgyProjectWrapperPromptGate()
    private let hostHelperBundle: @Sendable () throws -> HostHelperBundle
    private(set) var hostConnectionGenerations: [Host.ID: UInt64] = [:]
    /// Hosts whose current connection has not produced its first snapshot.
    /// Their empty Agent projection is loading state, not proof that a pane
    /// disappeared.
    private(set) var hostsAwaitingSnapshot: Set<Host.ID> = []
    /// Panes a connected Host lists without having said yet what holds them.
    /// A detail open on one waits as it does for a first snapshot: nothing
    /// says its Agent went.
    private(set) var panesAwaitingForeground: Set<ConsoleAgent.ID> = []
    /// Hosts whose inventory predates their current connection, including one
    /// replaced silently. Their rows stay listed, but input waits.
    private(set) var hostsAwaitingFreshSnapshot: Set<Host.ID> = []
    /// Latest snapshot workspaces by Host. This is observable state rather
    /// than a projection lookup so an open New Agent picker refreshes when a
    /// snapshot arrives or a workspace membership event resyncs the Host.
    private(set) var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
    /// Successful or snapshot-reconciled removals keyed by the exact Agents
    /// that belonged to the validated worktree. This survives their rows
    /// disappearing so Agent detail can show a stable result.
    /// Outcomes whose screen had gone by the time they came. Off the Console's
    /// projections on purpose: a reconnect that clears an inventory leaves these.
    private(set) var outcomeNotices: [ConsoleOutcomeNotice] = []
    private(set) var removedWorktreesByAgent: [
        ConsoleAgent.ID: WorktreeRemovalReceipt
    ] = [:]
    /// Each Host's platform as its connection reported it; a core Host's Chat and
    /// uploads wait for it, and what they offer then follows `HostCapabilities`. Kept
    /// across reconnects of one catalog entry, so a reconnect does not take an
    /// open Chat away, and asked again on each new connection.
    private(set) var hostPlatforms: [Host.ID: HostPlatform] = [:]
    /// What each core Host's desktop app can name right now.
    private(set) var hostDesktopAppNaming: [Host.ID: HerdrAppNaming] = [:]
    /// Each core Host's kernel, as its locator prints it, once a link has located its core.
    private(set) var hostCoreKernels: [Host.ID: String] = [:]
    /// The core each core Host's inventory comes from, and the server instance
    /// each tmux Host's does. A detail reads it, so it redraws once the Host no
    /// longer serves what it opened on.
    private(set) var hostCores: [Host.ID: String] = [:]
    /// Per-Host capabilities, published only when a Host's effective capabilities
    /// actually change so connection retries do not invalidate observers of Herdr TUI
    /// or already-identified core Hosts.
    private(set) var hostCapabilities: [Host.ID: HostCapabilities] = [:]
    /// Actionable Host status rows for `catalog`, published only when a presentation
    /// changes so list passes reuse the built copy.
    private(set) var hostIssues: [ConsoleHostStatusPresentation] = []
    /// `catalog`'s conditions with one for each Host (ADR 0047), as the
    /// lists' status tile and its sheet show them: the connection is the
    /// Host's, whichever of its Servers the records are (ADR 0058).
    private(set) var machineIssues: [ConsoleHostStatusPresentation] = []
    /// Per-Host conditions excluding Hosts whose current connection error the
    /// user has acknowledged until the next clean connection.
    private(set) var visibleMachineIssues: [ConsoleHostStatusPresentation] = []
    /// Server record IDs whose Host connection error is currently acknowledged.
    private(set) var acknowledgedHostErrorIDs: Set<Host.ID> = []
    /// Live rows plus saved Chat entry points while a Host is unproven. The
    /// separate `agents` property remains the only realtime inventory.
    private(set) var chatDisplayAgents: [ConsoleAgent] = []
    /// Shared order for the Agents list and switcher, with global pins first.
    private(set) var switcherAgents: [ConsoleAgent] = []
    /// Monotonic revision bumped on every change to `switcherAgents` or `switcherOrder`
    /// so list presentation caches can validate in O(1) without scanning every Agent.
    private(set) var switcherAgentsRevision: UInt64 = 0
    /// Monotonic revision bumped on every change to `catalog`, `hostStatuses`,
    /// `hostStandingFailures`, `hostsAwaitingSnapshot`, `hostSyncErrors`,
    /// `hostIssues`, or `machineIssues`.
    private(set) var hostListStateRevision: UInt64 = 0
    /// Monotonic revision bumped on every change to `savedWorkspaceStructures`.
    private(set) var savedWorkspaceStructuresRevision: UInt64 = 0
    private(set) var switcherOrder: AgentSwitcherOrder
    @ObservationIgnored private let switcherDefaults: UserDefaults
    private(set) var attentionAgentIDs: Set<ConsoleAgent.ID> = []
    #if DEBUG
        @ObservationIgnored private(set) var chatDisplayPublicationCount = 0
    #endif
    @ObservationIgnored private var switcherInsertionRank: [ConsoleAgent.ID: Int] = [:]
    @ObservationIgnored private var lastSwitcherPosition: [ConsoleAgent.ID: Int] = [:]
    @ObservationIgnored private var nextSwitcherRank = 0
    @ObservationIgnored private let chatDisplayClock: BlockedCardClock
    @ObservationIgnored private var nextChatDisplayPublication: ContinuousClock.Instant?
    @ObservationIgnored private var pendingChatDisplay: Task<Void, Never>?
    /// The saved entries among `chatDisplayAgents`, each with its Host's
    /// readiness, so its row reads as saved rather than as an Agent that is
    /// running. Live Agents have no entry.
    private(set) var savedChatEntries: [ConsoleAgent.ID: HostReadiness] = [:]
    /// The Workspace structure each Host's last snapshot reported, for the
    /// Hosts whose rows may be saved Chat entries, so By Workspace groups
    /// those entries as it grouped the live Agents.
    private(set) var savedWorkspaceStructures: [Host.ID: [ChatCachedWorkspace]] = [:]
    /// The connection each Host's platform was last asked on.
    @ObservationIgnored private var hostPlatformGenerations: [Host.ID: UInt64] = [:]

    @ObservationIgnored private var projections: [
        Host.ID: any ConsoleHostProjection
    ] = [:]
    /// Skills probed per Host connection: keyed on the connection generation
    /// so a reconnect naturally invalidates, and evicted per Host on insert
    /// so stale generations cannot accumulate.
    @ObservationIgnored private var skillsCache: [SkillsCacheKey: [AgentSkill]] = [:]
    private struct AccountDirectoriesCacheKey: Hashable {
        let hostID: Host.ID
        let generation: UInt64
        let revision: UInt64
        let kind: SupportedAgentKind
    }

    @ObservationIgnored private var agyModelsCache: [Host.ID: (generation: UInt64, models: [AgyModelCatalog.Choice])] = [:]
    @ObservationIgnored private var accountDirectoriesRevisions: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var accountDirectoriesCache:
        [AccountDirectoriesCacheKey: (directories: [String], loadedAt: ContinuousClock.Instant)] = [:]
    @ObservationIgnored private var accountDirectoriesInFlight:
        [AccountDirectoriesCacheKey: Task<[String], any Error>] = [:]
    /// Status events already converge through each Host's one pane-scoped
    /// subscription. Composers consume this fan-out instead of opening a
    /// second events channel that could outlive the connection snapshot.
    @ObservationIgnored private var agentStatusObservers: [
        ConsoleAgent.ID: [UUID: AsyncStream<AgentStatusUpdate>.Continuation]
    ] = [:]
    @ObservationIgnored private var lastPublishedAgentStatuses: [
        ConsoleAgent.ID: AgentStatusUpdate
    ] = [:]
    @ObservationIgnored private var gitExecGates: [Host.ID: GitExecGate] = [:]
    @ObservationIgnored private var isAgentsListScrollActive = false
    @ObservationIgnored private var deferredActivityRebuildWhileScrolling = false
    /// The Agents list's Changes totals, one store per Agent, shared by
    /// every window's rows and by nothing else.
    @ObservationIgnored private(set) lazy var rowChanges = AgentRowChanges(
        reads: { [unowned self] agent in capabilities(for: agent.hostID).rowsReadChanges },
        defersForForegroundLoad: { [weak self] hostID in
            self?.hasForegroundChatInitialLoad(on: hostID) == true
        },
        yieldToForegroundLoad: { [weak self] hostID in
            await self?.yieldToForegroundChatLoad(on: hostID)
        }
    ) { [unowned self] agent in
        let store = makeChangesStore(
            agentID: agent.id, hostID: agent.hostID, openingDirectory: agent.directory)
        store.onLoaded = { [weak self] changes in
            guard let self, let host = projections[agent.hostID]?.host else { return }
            cachedChats.record(
                changes.head.branch, atCheckoutPath: String(decoding: changes.checkout.topLevel, as: UTF8.self),
                on: host)
        }
        return store
    }
    /// Composer ownership sits above the detail branch so a failed Host's
    /// missing-Agent placeholder cannot destroy a draft, and
    /// no view's lifetime decides an upload's.
    @ObservationIgnored private var composerSessions: [
        ConsoleAgent.ID: AgentComposerSession
    ] = [:]
    @ObservationIgnored private let composerDrafts: ComposerDraftStore
    /// Coalesces user-triggered reconnect taps per Host so repeat taps do not
    /// tear down an in-flight dial.
    @ObservationIgnored private var activeChatRetryTasks: [Host.ID: Task<Void, Never>] = [:]
    /// The shell tab this app created per Workspace, so Open Terminal
    /// reattaches to it instead of accumulating a new tab per visit.
    /// In-memory on purpose: tabs die with the herdr server, and reuse
    /// verifies liveness before attaching, so persistence would only add
    /// stale state. Deliberately kept across reconnects — tabs survive them.
    @ObservationIgnored private var shellTerminals: [
        ShellTerminalKey: ShellTerminalIdentity
    ] = [:]

    private struct ShellTerminalKey: Hashable {
        let hostID: Host.ID
        let workspaceID: String
    }
    @ObservationIgnored private let makeSession:
        @Sendable (Host, [EventSubscription]) -> EventsSession
    @ObservationIgnored private let makeCoreSession: @Sendable (Host) -> HerdrCoreHostSession
    @ObservationIgnored private let makeTmuxSession: @Sendable (Host) -> TmuxHostSession
    @ObservationIgnored private let connectCmux: @Sendable (Host, CmuxViewportLedger) async throws -> any CmuxTransport
    @ObservationIgnored private let makeRexSession: @Sendable (Host) -> RexHostSession
    /// Hears the paths a tmux Host's connection resolved again, for the catalog.
    @ObservationIgnored var onTmuxPathsResolved: (@MainActor (Host.ID, TmuxPaths) -> Void)?
    /// A test supplies each Host's projection. Production leaves the choice to
    /// the Server Kind.
    @ObservationIgnored private let makeProjection: (@MainActor (Host) -> any ConsoleHostProjection)?
    @ObservationIgnored private let herdrAppRename: Bool
    @ObservationIgnored private let coreSendClock: BlockedCardClock
    @ObservationIgnored private let coreHostMemory: HerdrCoreHostMemory
    @ObservationIgnored private let coreStopClock: BlockedCardClock
    @ObservationIgnored private let coreLinuxChatPrograms: Set<ChatProgram>
    @ObservationIgnored private let coreMacOSChatPrograms: Set<ChatProgram>
    @ObservationIgnored private let chatTiming: AgentChatStore.Timing
    @ObservationIgnored private let chatNow: @Sendable () -> Date
    @ObservationIgnored private let coreWindowsChatPrograms: Set<ChatProgram>
    /// A core Host's connection for the files rooted at its Host Helper, dialed
    /// for each use and apart from the session its projection holds.
    @ObservationIgnored private let connectCore: @Sendable (Host) async throws -> any HerdrCoreTransport
    /// A Host's connection for a port preview, dialed apart from every
    /// Server's. Nil where there is no SSH to dial, as in the demo.
    @ObservationIgnored private let connectPortPreview: (@Sendable (Host) async throws -> any PortPreviewConnection)?
    /// The tmux Hosts' equivalent, dialed when no live tmux session is up.
    @ObservationIgnored private let connectTmux: @Sendable (Host) async throws -> any TmuxTransport
    @ObservationIgnored private let snapshotRetryDelay: Duration
    @ObservationIgnored private let chatPrefetchRetryDelay: Duration
    @ObservationIgnored private let prefetchesProcessBoundChats: Bool
    @ObservationIgnored private var isActive = false
    /// The most recently enqueued lifecycle transition. Suspend and resume
    /// are each several awaits long, so without a chain a resume racing a
    /// suspend can finish first and leave every Host suspended with nothing
    /// left to re-activate it.
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?
    /// Shared with the Console list: a pin toggle must re-sort `agents` in
    /// the same turn, so the store lives here rather than only on the view.
    let pins: PinnedAgentsStore
    /// Which listed Agents ended a turn since the user last opened them.
    let unread: UnreadAgentsStore
    /// Unified Action Queue surfacing blocked prompts, errors, and unacknowledged done turns.
    let actionQueue: ActionQueueStore
    let rowLayouts: AgentRowLayoutStore
    @ObservationIgnored let dismissedLaunchNotices: ChatLaunchNoticeDismissalStore
    @ObservationIgnored let acknowledgedHostErrors: HostConnectionErrorAcknowledgmentStore
    let sidebarSnapshots = HerdrSidebarSnapshotStore()
    let pluginStatuses = HeelerPluginStatusStore()
    /// Made on demand while a view reads them, so not observed: each store
    /// is observable itself.
    @ObservationIgnored private var agentUsageStores: [Host.ID: AgentUsageStore] = [:]
    /// Hosts that share a plugin config directory share its Account file,
    /// so every Host's Account changes take turns.
    @ObservationIgnored private let usageAccountFileGate = GitExecGate()
    /// Hears what this device has seen on a core Host, for its Host Helper.
    @ObservationIgnored var onCoreSeenMarksChanged:
        (@MainActor (Host.ID, String, [String: HerdrCoreTurnState.Mark]) -> Void)?
    @ObservationIgnored private var hostAccountsStores: [Host.ID: HostAccountsStore] = [:]
    /// The device's Launch Presets (#622).
    let launchPresets: LaunchPresetStore
    /// Writes the widgets' snapshot of those readings. Only the app passes
    /// one: demo mode and tests must not replace the real widgets' figures.
    @ObservationIgnored let usageWidgets: AgentUsageWidgetPublisher?
    @ObservationIgnored private let usageSettings: AgentUsageSettings
    /// The GitHub tab's lists (ADR 0065).
    let gitHub: GitHubStore
    /// The Swarms tab: which Hosts have the swarm CLI, and the boards running on them.
    @ObservationIgnored lazy var swarmTab: SwarmTabStore = makeSwarmTab()
    @ObservationIgnored private lazy var diagnosticsSync: DiagnosticsHostSync = {
        DiagnosticsStore.shared.didGainReports = { [weak self] in
            self?.copyDiagnosticsToConnectedHosts()
            self?.remoteLogStreamer.diagnosticsDidGainReports()
        }
        return DiagnosticsHostSync(store: .shared)
    }()
    @ObservationIgnored lazy var remoteLogStreamer: RemoteLogStreamer = makeRemoteLogStreamer()
    @ObservationIgnored private var diagnosticsRetry: Task<Void, Never>?
    /// The connection on which each record's gh last needed the macOS
    /// desktop session, by its transport generation.
    @ObservationIgnored private var gitHubDesktopRoutes: [Host.ID: UInt64] = [:]
    /// Reads made only because a widget's figures went stale, per Host.
    @ObservationIgnored private var widgetUsageRefreshes: [Host.ID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var catalog: [Host] = []
    @ObservationIgnored private var catalogByID: [Host.ID: Host] = [:]
    @ObservationIgnored private let terminalBudget: TerminalRetentionBudget
    let terminalConnections: TerminalConnectionPool
    let agentTerminals: AgentTerminalCache
    /// Chat's saved conversations. Volatile unless the app passes the file
    /// cache: demo mode and tests build Console stores in the app's own
    /// container, and their `setHosts` would otherwise clear the real one.
    @ObservationIgnored let chatCache: any ChatTranscriptCache
    /// Whole Host files Files and Chat's previews read, kept to open again.
    /// A temporary one unless the app passes the real one, as `chatCache`.
    @ObservationIgnored let hostFileCache: HostFileCache
    let cachedChats: ConsoleChatCache
    @ObservationIgnored private var chatPrefetchTasks: [Host.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var chatPrefetchActiveAgent: [Host.ID: ConsoleAgent.ID] = [:]
    @ObservationIgnored private var chatPrefetched: [ConsoleAgent.ID: String] = [:]
    /// Prefetches that found no conversation yet, by the key they ran for.
    @ObservationIgnored private var chatPrefetchRetries: [ConsoleAgent.ID: (key: String, count: Int)] = [:]
    /// Tracks the last cleanly-followed status/seq synced in the background so
    /// when a hidden agent finishes a new turn or enters the Action Queue its
    /// transcript delta is automatically synced to the local cache.
    @ObservationIgnored private var chatPrefetchSyncedFollowing: [ConsoleAgent.ID: (status: AgentStatus, stateChangeSeq: Int?)] = [:]
    /// Status recorded when a prefetch finished without reaching `.following`,
    /// so a status transition on a brand-new or missing session re-arms prefetch
    /// without re-prefetching already-followed conversations on status flips.
    @ObservationIgnored private var chatPrefetchAwaitingTurnStatus: [ConsoleAgent.ID: AgentStatus] = [:]
    /// The connection whose saved Chat bindings were last re-proved, per Host.
    @ObservationIgnored private var chatCacheValidatedGenerations: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var chatCacheRetention: Task<Void, Never>?
    /// Whether this store has observed at least one non-empty Host catalog in
    /// this process, used to prevent a cold empty launch from sweeping caches.
    @ObservationIgnored private var hasSeenCatalogHosts = false
    /// How Chat reads each program's transcripts; nil leaves the program
    /// without Chat: not offered, not prefetched, and no reason to ask for
    /// its Host's platform.
    @ObservationIgnored private let chatAdapter: @Sendable (ChatProgram) -> ChatTranscriptAdapter?
    @ObservationIgnored private var chatStores: [ConsoleAgent.ID: AgentChatStore] = [:]
    /// Folders explicitly selected by the user when launching an Agent from Kevin.
    /// Kept briefly so startup workspace trust prompts for that folder are auto-accepted once.
    @ObservationIgnored private var launchedTrustDirectories: [ConsoleAgent.ID: (directory: String, expiresAt: ContinuousClock.Instant)] = [:]
    private static let launchedTrustTTL: Duration = .seconds(120)
    @ObservationIgnored private var visibleClaudeDialogs: [ConsoleAgent.ID: UUID] = [:]
    @ObservationIgnored private var visibleAgyDialogs: Set<ConsoleAgent.ID> = []
    @ObservationIgnored private var agyDialogObservationTokens: [ConsoleAgent.ID: UUID] = [:]
    @ObservationIgnored private var chatStoreRecency: [ConsoleAgent.ID: UInt64] = [:]
    @ObservationIgnored private var chatStoreAccessSequence: UInt64 = 0
    static let defaultMaximumHiddenChatStores = 2
    static let defaultHardMaximumHiddenChatStores = 6
    static let memoryWarningMaximumBackgroundWorkStores = 4
    static let maximumConcurrentChatPrefetches = 4
    static let maximumSessionUsageStores = 24
    @ObservationIgnored private let maximumHiddenChatStores: Int
    @ObservationIgnored private var activeChatPrefetchSlots: Set<UUID> = []
    @ObservationIgnored private var chatPrefetchSlotWaiters: [(id: UUID, continuation: CheckedContinuation<UUID?, Never>)] = []
    @ObservationIgnored private var prioritizedColdOpenAgentID: ConsoleAgent.ID?
    @ObservationIgnored private var projectedTranscriptClients: [Host.ID: ProjectedTranscriptClient] = [:]
    @ObservationIgnored private var projectedTranscriptClientTasks: [Host.ID: (token: UUID, task: Task<ProjectedTranscriptClient?, Never>)] = [:]
    @ObservationIgnored private let makeProjectedTranscriptClient: (@Sendable (Host) -> ProjectedTranscriptClient?)?
    @ObservationIgnored private var fastOpenTailCache: [ConsoleAgent.ID: ProjectedTailResponse] = [:]
    @ObservationIgnored private var fastOpenTailOrder: [ConsoleAgent.ID] = []
    private static let maximumFastOpenTailEntries = 6
    #if DEBUG
    var liveChatStoreCountForTesting: Int { chatStores.count }
    var liveChatStoreIDsForTesting: Set<ConsoleAgent.ID> { Set(chatStores.keys) }
    var liveSessionUsageStoreCountForTesting: Int { sessionUsageStores.count }
    var liveSessionUsageStoreIDsForTesting: Set<ConsoleAgent.ID> { Set(sessionUsageStores.keys) }
    var hasActiveChatPrefetchForTesting: Bool { !chatPrefetchTasks.isEmpty }
    func existingChatStoreForTesting(_ id: ConsoleAgent.ID) -> AgentChatStore? { chatStores[id] }
    #endif
    @ObservationIgnored private var foregroundChatLoadWaiters: [Host.ID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var foregroundChatLoadWatches: [Host.ID: ForegroundChatLoadWatch] = [:]
    @ObservationIgnored private var networkPausedHostIDs: Set<Host.ID> = []
    private struct RexAntigravityCheck: Equatable {
        let instance: String
        let pid: Int
        let conversation: String?
    }
    private enum RexAntigravityChat {
        case bound
        case checking
        case unavailable
    }
    private var rexAntigravityChecks: [ConsoleAgent.ID: RexAntigravityCheck] = [:]
    @ObservationIgnored private var chatSessionEventRevisions: [ConsoleAgent.ID: UInt64] = [:]
    @ObservationIgnored private var terminalSnapshotRevisions: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var terminalTransportGenerations: [Host.ID: UInt64] = [:]
    @ObservationIgnored private var isRebuilding = false
    @ObservationIgnored private var rebuildCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var dirtyHostIDs: Set<Host.ID> = []
    @ObservationIgnored private var needsFullRebuild = false
    @ObservationIgnored private var isRebuildUrgent = false

    private struct ProjectionRebuildSignature: Equatable {
        /// What the store publishes once per Host, whatever its Panes do.
        struct HostState: Equatable {
            let identity: ObjectIdentifier
            let host: Host
            let status: EventsSessionStatus?
            let standingFailure: TransportError?
            let routeID: UUID?
            let syncError: String?
            let leakedEnvironmentNames: Set<String>
            let transportGeneration: UInt64
            let isAwaitingSnapshot: Bool
            let isAwaitingFreshSnapshot: Bool
            let isCheckingConnection: Bool
            let inventoryCore: String?
            let kernel: String?
            let desktopAppNaming: HerdrAppNaming?
            let rexAcceptsCommand: Bool
            let rexAPIRevision: Int?
        }

        let sidebarRevision: UInt64
        let sidebarLayoutRevision: UInt64
        let hostState: HostState
        let panesAwaitingForeground: Set<String>
        let workspaces: [ConsoleWorkspace]
        let removedWorktreesByAgent: [ConsoleAgent.ID: WorktreeRemovalReceipt]
        let terminalsByPane: [String: ConsoleTerminal]
        let agentsByPane: [String: ConsoleAgent]
        let departedAgentsByPane: [String: ConsoleAgent]
        let statusExplanations: [String: HerdrCoreStatusExplanation]
        let processBoundSessionRevisions: [String: UInt64]
    }

    private struct SwitcherOrderSignature: Equatable {
        let rows: [ConsoleAgent]
        let order: AgentSwitcherOrder
        let catalogIDs: [Host.ID]
        let pinsRevision: UInt64
        let savedStructures: [Host.ID: [ChatCachedWorkspace]]
        let recentActivity: [ConsoleAgent.ID: Int]
    }

    private struct HostPlatformSyncEntry: Equatable {
        let hostID: Host.ID
        let hostName: String
        let status: EventsSessionStatus?
        let isAwaitingSnapshot: Bool
        let transportGeneration: UInt64
        let kernel: String?
        let platform: HostPlatform?
        let isNativeWindowsCore: Bool
        let isNativeWindowsTUI: Bool
    }

    @ObservationIgnored private var lastRebuildSignatures: [Host.ID: ProjectionRebuildSignature] = [:]
    @ObservationIgnored private var lastRebuildCatalogIDs: [Host.ID] = []
    @ObservationIgnored private var lastRebuildWasActive: Bool?
    @ObservationIgnored private var lastHostPlatformSyncEntries: [HostPlatformSyncEntry] = []
    @ObservationIgnored private var orderedPinsRevision: UInt64?
    /// Where each Host's rows stand in `agents`, by Pane.
    @ObservationIgnored private var agentRowIndexes: [Host.ID: [String: Int]] = [:]
    @ObservationIgnored private var hasAgyAgents = false
    @ObservationIgnored private var trackedAgyTitles = false
    @ObservationIgnored private var lastObservedUnreadObservations: [ConsoleAgent.ID: UnreadAgentsStore.AgentObservation] = [:]
    @ObservationIgnored private var observedActivityAt: [ConsoleAgent.ID: Date] = [:]
    @ObservationIgnored private var lastActionQueueReconnectingHostIDs: Set<Host.ID> = []
    @ObservationIgnored private var lastActionQueueChatInputs: [ConsoleAgent.ID: ActionQueueChatInputSignature] = [:]
    @ObservationIgnored private var hasSyncedActionQueueOnce = false

    private struct ActionQueueChatInputSignature: Equatable {
        let blockedCardFingerprint: DialogFingerprint?
        let blockedGenericExcerpt: String?
        let memberActivityAt: Int?
        let memberMessageText: String?
        let tailAssistantLine: String?
    }
    @ObservationIgnored private var lastSwitcherSignature: SwitcherOrderSignature?
    @ObservationIgnored private var cachedSwitcherAgents: [ConsoleAgent] = []
    #if DEBUG
    @ObservationIgnored private(set) var rebuildCountForTesting = 0
    @ObservationIgnored private(set) var agentSortCountForTesting = 0
    #endif
    @ObservationIgnored private lazy var agyTitles = AgyAnnotationTitleStore(
        retryDelay: chatPrefetchRetryDelay
    ) { [weak self] in
        guard let self, !self.isRebuilding else { return }
        self.scheduleRebuild()
    }
    @ObservationIgnored private let pendingTitleRenames: PendingAgentTitleRenameStore
    @ObservationIgnored private var pendingTitleRenameTasks:
        [ConsoleAgent.ID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pendingTitleRenameCleanupTasks:
        [ConsoleAgent.ID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pendingTitleRenameDeclinedKeys: [ConsoleAgent.ID: String] = [:]
    @ObservationIgnored private let pendingTitleRenameSleep: @Sendable (Duration) async throws -> Void

    init(
        snapshotRetryDelay: Duration = .seconds(2),
        chatPrefetchRetryDelay: Duration = .seconds(5),
        prefetchesProcessBoundChats: Bool = true,
        pins: PinnedAgentsStore = PinnedAgentsStore(),
        unread: UnreadAgentsStore = UnreadAgentsStore(),
        rowLayouts: AgentRowLayoutStore = AgentRowLayoutStore(),
        dismissedLaunchNotices: ChatLaunchNoticeDismissalStore = ChatLaunchNoticeDismissalStore(),
        acknowledgedHostErrors: HostConnectionErrorAcknowledgmentStore? = nil,
        chatCache: any ChatTranscriptCache = VolatileChatTranscriptCache(),
        hostFileCache: HostFileCache = HostFileCache(
            root: FileManager.default.temporaryDirectory.appending(
                path: "HostFileCache-\(UUID().uuidString)", directoryHint: .isDirectory)),
        usageWidgets: AgentUsageWidgetPublisher? = nil,
        usageSettings: AgentUsageSettings = AgentUsageSettings(),
        gitHubSettings: GitHubSettings = GitHubSettings(),
        gitHubCache: any GitHubListCache = VolatileGitHubListCache(),
        launchPresets: LaunchPresetStore = LaunchPresetStore(),
        makeSession: @escaping @Sendable (Host, [EventSubscription]) -> EventsSession =
            ConsoleStore.sshSessionFactory(),
        connectCore: @escaping @Sendable (Host) async throws -> any HerdrCoreTransport =
            ConsoleStore.sshCoreConnector(),
        connectTmux: @escaping @Sendable (Host) async throws -> any TmuxTransport =
            ConsoleStore.sshTmuxConnector(),
        connectPortPreview: (@Sendable (Host) async throws -> any PortPreviewConnection)? =
            ConsoleStore.sshPortPreviewConnector(),
        chatAdapter: @escaping @Sendable (ChatProgram) -> ChatTranscriptAdapter? = {
            ChatTranscriptAdapter.standard(for: $0)
        },
        makeCoreSession: @escaping @Sendable (Host) -> HerdrCoreHostSession =
            ConsoleStore.coreSessionFactory(),
        makeTmuxSession: @escaping @Sendable (Host) -> TmuxHostSession =
            ConsoleStore.tmuxSessionFactory(),
        connectCmux: @escaping @Sendable (Host, CmuxViewportLedger) async throws -> any CmuxTransport = ConsoleStore.sshCmuxConnector(),
        makeRexSession: @escaping @Sendable (Host) -> RexHostSession = ConsoleStore.rexSessionFactory(),
        makeProjection: (@MainActor (Host) -> any ConsoleHostProjection)? = nil,
        coreStopClock: BlockedCardClock = .live,
        coreHostMemory: HerdrCoreHostMemory = HerdrCoreHostMemory(),
        composerDrafts: ComposerDraftStore = ComposerDraftStore(),
        harnessEdits: HarnessConfigEditStore = HarnessConfigEditStore(),
        pendingTitleRenames: PendingAgentTitleRenameStore = PendingAgentTitleRenameStore(),
        pendingTitleRenameSleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        hostHelperBundle: @escaping @Sendable () throws -> HostHelperBundle = { try HostHelperBundle.load() },
        herdrAppRename: Bool = HerdrAppControl.isRenameOn,
        coreSendClock: BlockedCardClock = .live,
        coreLinuxChatPrograms: Set<ChatProgram> = HostCapabilities.confirmedLinuxCoreChatPrograms,
        coreMacOSChatPrograms: Set<ChatProgram> = HostCapabilities.confirmedMacOSCoreChatPrograms,
        coreWindowsChatPrograms: Set<ChatProgram> = HostCapabilities.confirmedWindowsCoreChatPrograms,
        chatDisplayClock: BlockedCardClock = .live,
        switcherDefaults: UserDefaults = .standard,
        chatTiming: AgentChatStore.Timing = AgentChatStore.Timing(),
        chatNow: @escaping @Sendable () -> Date = { Date() },
        maximumHiddenChatStores: Int = ConsoleStore.defaultMaximumHiddenChatStores,
        makeProjectedTranscriptClient: (@Sendable (Host) -> ProjectedTranscriptClient?)? = nil
    ) {
        self.maximumHiddenChatStores = max(0, maximumHiddenChatStores)
        self.makeProjectedTranscriptClient = makeProjectedTranscriptClient
        self.coreLinuxChatPrograms = coreLinuxChatPrograms
        self.coreMacOSChatPrograms = coreMacOSChatPrograms
        self.coreWindowsChatPrograms = coreWindowsChatPrograms
        self.chatDisplayClock = chatDisplayClock
        self.switcherDefaults = switcherDefaults
        self.switcherOrder = ConsoleListPresentationStore.switcherOrder(in: switcherDefaults)
        self.chatTiming = chatTiming
        self.chatNow = chatNow
        self.coreSendClock = coreSendClock
        self.makeCoreSession = makeCoreSession
        self.makeTmuxSession = makeTmuxSession
        self.connectCmux = connectCmux
        self.makeRexSession = makeRexSession
        self.makeProjection = makeProjection
        self.coreStopClock = coreStopClock
        self.herdrAppRename = herdrAppRename
        self.coreHostMemory = coreHostMemory
        self.composerDrafts = composerDrafts
        self.harnessEdits = harnessEdits
        self.pendingTitleRenames = pendingTitleRenames
        self.pendingTitleRenameSleep = pendingTitleRenameSleep
        self.hostHelperBundle = hostHelperBundle
        self.chatCache = chatCache
        self.hostFileCache = hostFileCache
        cachedChats = ConsoleChatCache(cache: chatCache, writeDebounce: .seconds(5))
        self.usageWidgets = usageWidgets
        self.usageSettings = usageSettings
        gitHub = GitHubStore(settings: gitHubSettings, cache: gitHubCache)
        self.launchPresets = launchPresets
        self.chatAdapter = chatAdapter
        let terminalBudget = TerminalRetentionBudget()
        self.terminalBudget = terminalBudget
        terminalConnections = TerminalConnectionPool(budget: terminalBudget)
        agentTerminals = AgentTerminalCache(budget: terminalBudget)
        self.snapshotRetryDelay = snapshotRetryDelay
        self.chatPrefetchRetryDelay = chatPrefetchRetryDelay
        self.prefetchesProcessBoundChats = prefetchesProcessBoundChats
        self.pins = pins
        self.unread = unread
        self.actionQueue = ActionQueueStore(unread: unread, now: { chatNow() })
        self.rowLayouts = rowLayouts
        self.dismissedLaunchNotices = dismissedLaunchNotices
        let resolvedAcknowledgments =
            acknowledgedHostErrors ?? HostConnectionErrorAcknowledgmentStore(defaults: switcherDefaults)
        self.acknowledgedHostErrors = resolvedAcknowledgments
        self.acknowledgedHostErrorIDs = resolvedAcknowledgments.acknowledgedIDs
        self.makeSession = makeSession
        self.connectCore = connectCore
        self.connectTmux = connectTmux
        self.connectPortPreview = connectPortPreview
        cachedChats.onChange = { [weak self] hostID in
            guard let self, !self.isRebuilding else { return }
            if let hostID, let projection = self.projections[hostID],
                !self.showsSavedChats(for: projection),
                self.sidebarSnapshots.snapshot(for: hostID) != nil
            {
                let hasUnresolvedAgy = projection.agentsByPane.values.contains {
                    $0.agent.kind == ChatProgram.agy.rawValue && !self.agyTitles.hasResolvedState(for: $0)
                }
                if !hasUnresolvedAgy { return }
            }
            self.rebuildAgentOrder()
        }
        sidebarSnapshots.onLoaded = { [weak self] hostID, snapshot in
            guard let self, let host = projections[hostID]?.host else { return }
            cachedChats.record(sidebarSnapshot: snapshot, on: host)
        }
        gitHub.access = self
        actionQueue.io = makeActionQueueIO()
    }

    /// Total actionable items in the unified Action Queue for tab and sidebar badges.
    var actionQueueBadgeCount: Int {
        actionQueue.badgeCount
    }

    /// Highest-priority actionable agent other than `open` (prefers `.blocked` oldest-first).
    func nextActionQueueAgent(excluding open: ConsoleAgent.ID) -> ConsoleAgent? {
        actionQueue.nextAgent(excluding: open)
    }

    /// Count of actionable agents other than `open`.
    func actionQueueCount(excluding open: ConsoleAgent.ID) -> Int {
        actionQueue.count(excluding: open)
    }

    /// Dismisses (marks read) an Action Queue item, clearing `.done` and `.error` from the queue and badge.
    func dismissActionQueueItem(_ id: ConsoleAgent.ID) {
        actionQueue.dismiss(id)
    }

    /// Handles a lock-screen Approve or Deny push notification action on the target pane.
    @discardableResult
    func performNotificationPermissionAction(
        _ action: AgentNotificationPermissionAction,
        target: AgentNotificationTarget
    ) async -> Bool {
        guard let agent = chatDisplayAgents.first(where: { $0.id == target.agentID })
            ?? agents.first(where: { $0.id == target.agentID })
        else { return false }
        return await actionQueue.performPermissionAction(action, for: agent)
    }

    private func makeActionQueueIO() -> ActionQueueIO {
        ActionQueueIO(
            readScreen: { [weak self] agent in
                guard let self else { throw TransportError.cancelled }
                return try await self.readAgentScreen(agent.agent.paneID, on: agent.hostID)
            },
            sendKeys: { [weak self] keys, agent in
                guard let self else { throw TransportError.cancelled }
                try await self.sendAgentKeys(keys, to: agent.agent.paneID, on: agent.hostID)
            },
            paste: { [weak self] text, agent in
                guard let self else { throw TransportError.cancelled }
                try await self.pasteIntoAgent(text, paneID: agent.agent.paneID, on: agent.hostID)
            },
            existingBlockedCard: { [weak self] id in
                guard let self, case .card(let card) = self.chatStores[id]?.blocked.content else { return nil }
                return card
            },
            existingGenericExcerpt: { [weak self] id in
                guard let self, case .generic(let excerpt) = self.chatStores[id]?.blocked.content else { return nil }
                return excerpt
            },
            recordAnswer: { [weak self] kind, agent in
                guard let self, kind != .unknown else { return }
                _ = await self.recordHeelerAnswer(declines: kind == .decline, for: agent)
            },
            isHostReadyForInput: { [weak self] hostID in
                self?.isHostReadyForInput(hostID) == true
            },
            canWriteInline: { [weak self] agent in
                guard let self, let program = ChatProgram(rawValue: agent.agent.kind) else { return false }
                let capabilities = self.capabilities(for: agent.hostID)
                if capabilities.readOnlyChatPrograms.contains(program) { return false }
                if program == .agy, capabilities.requiresBoundAntigravity { return false }
                if program.pinsComposerToSession { return false }
                return true
            },
            playSuccessHaptic: {
                ActionQueueStore.triggerSuccessHaptic()
            },
            agyProjectContext: { [weak self] agent in
                self?.agyProjectContext(for: agent)
            },
            saveAgyProjectPermissionRules: { [weak self] rules, context, agent in
                guard let self else { throw TransportError.cancelled }
                return try await self.saveAgyProjectPermissionRules(rules, context: context, on: agent.hostID)
            },
            onAgyProjectRulesSaved: { [weak self] target, agent in
                self?.scheduleAgyProjectWrapperPromptCheck(hostID: agent.hostID, target: target)
            },
            hostLatency: { [weak self] hostID in
                self?.hostLatencies[hostID]
            }
        )
    }

    private func agyProjectContext(for agent: ConsoleAgent) -> AgyProjectConfigStore.ProjectContext? {
        guard agent.agent.kind == ChatProgram.agy.rawValue else { return nil }
        guard hostPlatforms[agent.hostID] != .nativeWindows else { return nil }
        let capabilities = capabilities(for: agent.hostID)
        guard !capabilities.readOnlyChatPrograms.contains(.agy), !capabilities.requiresBoundAntigravity else {
            return nil
        }
        guard let directory = agent.directory, !directory.isEmpty, directory.hasPrefix("/") else { return nil }
        return AgyProjectConfigStore.ProjectContext(
            directory: directory,
            repoRoot: agent.repositoryCheckout?.repoRoot,
            checkoutPath: agent.repositoryCheckout?.checkoutPath,
            repoName: agent.repositoryCheckout?.repoName)
    }

    private func agyProjectContext(hostID: Host.ID, paneID: String) -> AgyProjectConfigStore.ProjectContext? {
        guard let agent = projections[hostID]?.agentsByPane[paneID] else { return nil }
        return agyProjectContext(for: agent)
    }

    private func saveAgyProjectPermissionRules(
        _ rules: [String],
        context: AgyProjectConfigStore.ProjectContext,
        on hostID: Host.ID
    ) async throws -> AgyProjectConfigStore.Target {
        let services = try await harnessEditServices(on: hostID)
        return try await AgyProjectConfigStore.addAllowRules(
            rules,
            context: context,
            over: HostServicesAgyProjectFileAccess(services: services))
    }

    func scheduleAgyProjectWrapperPromptCheck(hostID: Host.ID, target: AgyProjectConfigStore.Target) {
        guard hostPlatforms[hostID] != .nativeWindows else { return }
        guard agyWrapperPromptGate.shouldCheck(hostID: hostID) else { return }
        let hostName = catalog.first(where: { $0.id == hostID })?.name ?? String(localized: "this Host")
        let kernel = hostCoreKernels[hostID]
        Task { @MainActor [weak self] in
            guard let self else { return }
            let prompt = await self.agyWrapperPromptGate.evaluateAfterProjectAllow(
                hostID: hostID,
                hostName: hostName,
                projectID: target.projectID
            ) {
                let services = try await self.harnessEditServices(on: hostID)
                return try await AgyProjectWrapperInstaller.status(
                    over: HostServicesAgyProjectWrapperAccess(services: services),
                    kernel: kernel)
            }
            if let prompt, self.pendingAgyWrapperPrompt == nil {
                self.pendingAgyWrapperPrompt = prompt
            }
        }
    }

    func dismissAgyWrapperPrompt(hostID: Host.ID) {
        agyWrapperPromptGate.markPrompted(hostID: hostID)
        if pendingAgyWrapperPrompt?.hostID == hostID {
            pendingAgyWrapperPrompt = nil
        }
    }

    func installAgyProjectWrapper(on hostID: Host.ID) async throws -> AgyProjectWrapperInstaller.InstallResult {
        let services = try await harnessEditServices(on: hostID)
        let result = try await AgyProjectWrapperInstaller.install(
            over: HostServicesAgyProjectWrapperAccess(services: services),
            kernel: hostCoreKernels[hostID])
        if result.didConfigureShell {
            agyWrapperPromptGate.markInstalled(hostID: hostID)
        } else {
            agyWrapperPromptGate.markPrompted(hostID: hostID)
        }
        return result
    }

    private func currentReconnectingHostIDs() -> Set<Host.ID> {
        var ids: Set<Host.ID> = []
        for host in catalog {
            switch hostStatuses[host.id] {
            case .connecting, .reconnecting:
                ids.insert(host.id)
            case .connected where hostsAwaitingSnapshot.contains(host.id):
                ids.insert(host.id)
            default:
                break
            }
        }
        return ids
    }

    private func actionQueueChatInputs(for displayedLive: [ConsoleAgent]) -> [ConsoleAgent.ID: ActionQueueChatInputSignature] {
        var result: [ConsoleAgent.ID: ActionQueueChatInputSignature] = [:]
        result.reserveCapacity(displayedLive.count)
        for row in displayedLive where row.agent.status != .working {
            let blockedCardFingerprint = actionQueue.io.existingBlockedCard(row.id)?.dialog.fingerprint
            let blockedGenericExcerpt = actionQueue.io.existingGenericExcerpt(row.id).map { excerpt in
                (excerpt.displayLines ?? excerpt.rows.map(\.trimmedText)).joined(separator: "\n")
            }
            let member = listMessageMember(for: row)
            let memberMessageText = member?.message?.displayText
            var tailAssistantLine: String?
            if (memberMessageText == nil || memberMessageText?.isEmpty == true),
                row.agent.status == .done || row.agent.status == .error,
                let chat = chatStores[row.id],
                !chat.conversation.isFromCache
            {
                for entry in chat.conversation.transcript.entries.suffix(6).reversed() {
                    if case .assistant(let msg) = entry.content {
                        let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            let firstLine = trimmed
                                .split(whereSeparator: \.isNewline)
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .first(where: { !$0.isEmpty }) ?? trimmed
                            tailAssistantLine = String(firstLine.prefix(180))
                            break
                        }
                    }
                }
            }
            result[row.id] = ActionQueueChatInputSignature(
                blockedCardFingerprint: blockedCardFingerprint,
                blockedGenericExcerpt: blockedGenericExcerpt,
                memberActivityAt: member?.activityAt,
                memberMessageText: memberMessageText,
                tailAssistantLine: tailAssistantLine)
        }
        return result
    }

    private func syncActionQueue(
        displayedLive: [ConsoleAgent],
        reconnectingHostIDs: Set<Host.ID>,
        chatInputs: [ConsoleAgent.ID: ActionQueueChatInputSignature]? = nil
    ) {
        hasSyncedActionQueueOnce = true
        lastActionQueueReconnectingHostIDs = reconnectingHostIDs
        lastActionQueueChatInputs = chatInputs ?? actionQueueChatInputs(for: displayedLive)
        var activityDates: [ConsoleAgent.ID: Date] = [:]
        var summaries: [ConsoleAgent.ID: String] = [:]
        for row in displayedLive where row.agent.status != .working {
            if let member = listMessageMember(for: row) {
                if let at = member.activityAt {
                    activityDates[row.id] = Date(timeIntervalSince1970: Double(at) / 1000)
                }
                if let text = member.message?.displayText, !text.isEmpty {
                    summaries[row.id] = text
                }
            }
            if summaries[row.id] == nil, row.agent.status == .done || row.agent.status == .error {
                if let tail = recentChatTail(for: row.id, maxEntries: 6, maxBytes: 2048),
                    let lastAssistant = tail.last(where: { $0.role == "assistant" })?.text
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    !lastAssistant.isEmpty
                {
                    let firstLine = lastAssistant
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .first(where: { !$0.isEmpty }) ?? lastAssistant
                    summaries[row.id] = String(firstLine.prefix(180))
                }
            }
        }
        actionQueue.sync(
            agents: displayedLive,
            activityDates: activityDates,
            messageSummaries: summaries,
            reconnectingHostIDs: reconnectingHostIDs)
    }

    /// Pins or unpins the Agent and re-sorts the published list in the same
    /// turn — a pin must not wait on a reconnect to move.
    func togglePin(hostID: Host.ID, paneID: String) {
        pins.togglePin(hostID: hostID, paneID: paneID)
        nextChatDisplayPublication = nil
        rebuild()
    }

    /// Aligns Host projections with the catalog. Editing a Host replaces its
    /// projection because its connection coordinates may have changed. A Host
    /// waiting for its Server Kind is not the Console's yet.
    ///
    /// `hostsOutOfSight` is `HostStore.hostsOutOfSight`: Hosts in the catalog that
    /// are not listed, whose device memory stays. Nil says the catalog could not be
    /// read, so nobody can say which Hosts went and none of that memory is swept.
    func setHosts(_ catalogHosts: [Host], hostsOutOfSight: Set<Host.ID>? = []) {
        let hosts = catalogHosts.filter(\.serverKind.isConfirmed)
        let incoming = Dictionary(hosts.map { ($0.id, $0) }) { _, last in last }
        let catalogChanged = catalog != hosts
        catalog = hosts
        if catalogChanged {
            catalogByID = Dictionary(hosts.map { ($0.id, $0) }) { first, _ in first }
            hostListStateRevision &+= 1
        }
        updateSwarmTab()
        applyUsageChoices()
        // A tmux Host's stored paths are what a connection last resolved (ADR
        // 0044), and a Rex Host's first stored socket what one looked up (ADR
        // 0049): they move without making it another Host.
        for (id, projection) in projections {
            guard let host = incoming[id] else { continue }
            if let tmux = projection as? TmuxConsoleProjection {
                tmux.adoptPaths(of: host)
            } else if let rex = projection as? RexConsoleProjection {
                rex.adoptSocket(of: host)
            }
        }
        if !catalogHosts.isEmpty {
            hasSeenCatalogHosts = true
        }
        if let prioritizedHostID = prioritizedColdOpenAgentID?.hostID, incoming[prioritizedHostID] != nil {
            cachedChats.prioritize(hostID: prioritizedHostID)
        }
        cachedChats.setHosts(hosts)
        if let hostsOutOfSight {
            let retained = hostsOutOfSight.union(hosts.lazy.filter { $0.serverKind == .herdrCore }.map(\.id))
            // A tmux or Rex Host's server instance is kept where a core Host's core id is.
            coreHostMemory.retainHosts(
                retained.union(hosts.lazy.filter { $0.serverKind == .tmux || $0.serverKind == .rex }.map(\.id)))
            harnessEdits.retainHosts(retained)
            let retainedHosts = hostsOutOfSight.union(catalogHosts.map(\.id))
            pendingTitleRenames.retainHosts(retainedHosts)
            // Never sweep on-device caches to an empty set on a cold empty
            // launch: removed Hosts clear their caches on removal, and a
            // transient empty read before any Host was seen must not wipe saved
            // Chats or downloaded files.
            if !retainedHosts.isEmpty || hasSeenCatalogHosts {
                dismissedLaunchNotices.retainHosts(retainedHosts)
                composerDrafts.retainHosts(retainedHosts)
                chatCacheRetention = Task(priority: .utility) { [previous = chatCacheRetention, cachedChats, chatCache, hostFileCache] in
                    await previous?.value
                    await cachedChats.waitForPrioritizedRestores()
                    await chatCache.retainHosts(retainedHosts)
                    await hostFileCache.retainHosts(retainedHosts)
                }
            }
        }
        gitHub.setCatalog(catalogHosts, hostsOutOfSight: hostsOutOfSight)
        for id in projections.keys where incoming[id] != projections[id]?.host {
            activeChatRetryTasks.removeValue(forKey: id)?.cancel()
            projectedTranscriptClients[id] = nil
            projectedTranscriptClientTasks[id]?.task.cancel()
            projectedTranscriptClientTasks[id] = nil
            clearFastOpenTailCache(for: id)
            chatPrefetchTasks[id]?.cancel()
            chatPrefetchTasks[id] = nil
            chatPrefetchActiveAgent[id] = nil
            chatPrefetched = chatPrefetched.filter { $0.key.hostID != id }
            chatPrefetchRetries = chatPrefetchRetries.filter { $0.key.hostID != id }
            chatPrefetchAwaitingTurnStatus = chatPrefetchAwaitingTurnStatus.filter {
                $0.key.hostID != id
            }
            chatPrefetchSyncedFollowing = chatPrefetchSyncedFollowing.filter {
                $0.key.hostID != id
            }
            terminalStatusUsage = terminalStatusUsage.filter {
                $0.key.hostID != id
            }
            observedActivityAt = observedActivityAt.filter {
                $0.key.hostID != id
            }
            sessionUsageStores = sessionUsageStores.filter {
                $0.key.hostID != id
            }
            sessionUsageStoreOrder.removeAll { $0.hostID == id }
            chatCacheValidatedGenerations[id] = nil
        }
        for id in projections.keys where incoming[id] == nil {
            composerDrafts.removeDrafts(forHost: id)
        }
        for (id, session) in composerSessions where incoming[id.hostID] == nil {
            session.composer.retireDraft()
            session.end()
            composerSessions[id] = nil
        }
        for (id, store) in chatStores where incoming[id.hostID] != projections[id.hostID]?.host {
            shedHiddenChatStore(id, store: store)
        }
        for (id, projection) in projections where incoming[id] != projection.host {
            resumeAllForegroundChatLoadWaiters(on: id)
            networkPausedHostIDs.remove(id)
            dismissedLaunchNotices.removeHost(id)
            if acknowledgedHostErrors.clear([id]) {
                acknowledgedHostErrorIDs = acknowledgedHostErrors.acknowledgedIDs
            }
            sidebarSnapshots.invalidate(id)
            pluginStatuses.invalidate(id)
            agyTitles.invalidateHost(id)
            cancelPendingTitleRenameWork(on: id)
            agentUsageStores.removeValue(forKey: id)?.invalidate()
            widgetUsageRefreshes.removeValue(forKey: id)?.task.cancel()
            terminalSnapshotRevisions[id] = nil
            terminalTransportGenerations[id] = nil
            hostPlatforms[id] = nil
            hostPlatformGenerations[id] = nil
            gitHubDesktopRoutes[id] = nil
            Task {
                await terminalConnections.removeHost(id)
                await agentTerminals.removeHost(id)
            }
            lastRebuildSignatures[id] = nil
            projection.end()
            projections[id] = nil
        }
        for host in hosts where projections[host.id] == nil {
            startProjection(for: host)
        }
        rebuild()
        if hostsOutOfSight != nil || !catalog.isEmpty {
            publishUsageWidgets()
        }
    }

    /// Removes on-device caches owned by a Host explicitly removed by the user.
    func forgetRemovedHost(_ hostID: Host.ID) async {
        dismissedLaunchNotices.removeHost(hostID)
        clearAcknowledgedHostError(for: hostID)
        composerDrafts.removeDrafts(forHost: hostID)
        do {
            try AgentUsageReportCache.standard.remove(hostID)
        } catch {
            AppLog.event(
                .warn, .app, "Failed to remove cached usage report for removed host",
                fields: ["hostID": hostID.uuidString, "error": "\(error)"])
        }
        for (id, session) in composerSessions where id.hostID == hostID {
            session.composer.retireDraft()
            session.end()
            composerSessions[id] = nil
        }
        let previous = chatCacheRetention
        let task = Task { [chatCache, hostFileCache] in
            await previous?.value
            await chatCache.removeHost(hostID)
            await hostFileCache.removeHost(hostID)
        }
        chatCacheRetention = task
        await task.value
    }

    func settleCacheRetention() async {
        await chatCacheRetention?.value
    }

    func resume() async {
        await activate(revalidating: false)
    }

    /// Foreground activation: activates whatever is suspended, and re-proves
    /// whatever is not. A session the app was still holding when it went away
    /// comes back believing it is connected even when its link died in the
    /// meantime, and `resume()` has nothing to re-activate on it — so without
    /// the second half the Console shows a connection that is already gone
    /// until the keepalive gets round to noticing, up to its interval plus a
    /// request timeout later (#142). A Host already stopped on a
    /// non-retryable failure is asked once more here too: `resume()` no-ops on
    /// it as well, so on a return that no suspension preceded, nothing else
    /// would ask it again (#147).
    func reactivate() async {
        await activate(revalidating: true)
    }

    private func activate(revalidating: Bool) async {
        await enqueueLifecycleTransition { [self] in
            isActive = true
            for store in chatStores.values { store.resume() }
            let projections = Array(self.projections.values)
            await withTaskGroup(of: Void.self) { group in
                for projection in projections {
                    group.addTask { await projection.resume() }
                }
            }
            agyTitles.bumpRefreshEpoch()
            reconcileAgyAnnotationTitles()
            reconcilePendingTitleRenames()
            reconcileBackgroundAgentsRefresh()
            guard revalidating else {
                // A core Host with no connection never reports coming up.
                refreshStaleWidgetUsage()
                return
            }
            // Every Host, not only one the user has navigated to: recovery
            // that depends on navigation just trades the Retry button for
            // another hidden step, and the Console is a single list across
            // all Hosts anyway, so it has no notion of one being on screen.
            // The population this costs anything for is the Hosts currently
            // *failed*, which is normally none (#147).
            //
            // Revalidation schedules connection-owned probes without waiting
            // for their replies. Leaving again must still reach suspend() at
            // the existing grace deadline. Failed Hosts enqueue their restart
            // here, before a later lifecycle transition can overtake it.
            await withTaskGroup(of: Void.self) { group in
                for projection in projections {
                    group.addTask { await projection.revalidate() }
                }
            }
            // A connection held through the absence never reports coming
            // up, so the widgets' figures are checked here as well.
            refreshStaleWidgetUsage()
            if RemoteLogStreamSettings.shared.isEnabled, RemoteLogStreamSettings.shared.targetHostID != nil {
                remoteLogStreamer.scheduleFlushIfEnabled()
            }
        }
    }

    func suspend() async {
        await enqueueLifecycleTransition { [self] in
            isActive = false
            reconcileBackgroundAgentsRefresh()
            networkPausedHostIDs.removeAll()
            resumeAllForegroundChatLoadWaiters()
            cancelAllChatPrefetchSlotWaiters()
            coreHostMemory.flush()
            for refresh in widgetUsageRefreshes.values { refresh.task.cancel() }
            widgetUsageRefreshes.removeAll()
            cancelAllPendingTitleRenameWork()
            for store in chatStores.values { store.suspend() }
            for session in composerSessions.values { session.didSuspend() }
            let currentProjections = Array(projections.values)
            await withTaskGroup(of: Void.self) { group in
                for projection in currentProjections {
                    group.addTask { await projection.pauseHealthChecks() }
                }
            }
            async let suspendTerminals: Void = terminalConnections.suspend()
            async let suspendAgentTerminals: Void = agentTerminals.suspend()
            _ = await (suspendTerminals, suspendAgentTerminals)
            agyTitles.suspendAll()
            sidebarSnapshots.invalidateAll()
            rebuild()
            await withTaskGroup(of: Void.self) { group in
                for projection in currentProjections {
                    group.addTask { await projection.suspend() }
                }
            }
            flushScheduledRebuild()
            coreHostMemory.flush()
            composerDrafts.flush()
        }
    }

    func flushCoreHostMemory() {
        coreHostMemory.flush()
    }

    func flushDrafts() {
        composerDrafts.flush()
        unread.flushPendingPersist()
    }

    func handleMemoryWarning() {
        pruneHiddenChatStores(
            limit: 0,
            hardLimit: Self.memoryWarningMaximumBackgroundWorkStores,
            evictsActivePrefetch: true)
        for store in chatStores.values where !store.isVisible {
            store.shedInactiveMemory()
        }
        let activeAgentIDs = Set(agentViewers.values.map(\.agent))
            .union(chatStores.compactMap { $0.value.isVisible ? $0.key : nil })
        sessionUsageStores = sessionUsageStores.filter { activeAgentIDs.contains($0.key) }
        sessionUsageStoreOrder.removeAll { sessionUsageStores[$0] == nil }
        fastOpenTailCache.removeAll()
        fastOpenTailOrder.removeAll()
        skillsCache.removeAll()
        agyModelsCache.removeAll()
        accountDirectoriesCache.removeAll()
        ChatMarkdownRenderCache.shared.removeAll()
        AgentKindMenuGlyphCache.images.removeAll()
        Task { @MainActor [weak self] in
            await self?.terminalBudget.evictAllIdle()
        }
    }

    /// Chains `transition` behind the previously enqueued one and waits for
    /// it. Enqueueing is synchronous on the main actor, so the chain order is
    /// the call order.
    private func enqueueLifecycleTransition(
        _ transition: @escaping @MainActor () async -> Void
    ) async {
        let previous = lifecycleTask
        let task = Task { @MainActor in
            await previous?.value
            await transition()
        }
        lifecycleTask = task
        await task.value
    }

    func networkPathDidChange(isSatisfied: Bool = true) async {
        await enqueueLifecycleTransition { [self] in
            guard isActive else { return }
            if !isSatisfied {
                let pausing = projections.values.filter { projection in
                    switch projection.status {
                    case .reconnecting, .connecting:
                        return true
                    case .connected, .failed, .suspended, .ended, nil:
                        return false
                    }
                }
                await withTaskGroup(of: Void.self) { group in
                    for projection in pausing {
                        networkPausedHostIDs.insert(projection.host.id)
                        group.addTask { await projection.cancelConnecting() }
                    }
                }
                return
            }
            let resumedFromOffline = networkPausedHostIDs
            networkPausedHostIDs.removeAll()
            let active = projections.values.filter { projection in
                switch projection.status {
                case .connected, .reconnecting, .connecting:
                    return true
                case .suspended:
                    return resumedFromOffline.contains(projection.host.id)
                case .failed, .ended, nil:
                    return false
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for projection in active {
                    if projection.status == .suspended, resumedFromOffline.contains(projection.host.id) {
                        group.addTask { await projection.retry() }
                    } else {
                        group.addTask { await projection.handleNetworkPathChange() }
                    }
                }
            }
        }
    }

    /// A Server that just lost its connection puts the route in doubt for the
    /// Host's other Servers, which share it (ADR 0058). Each is asked now
    /// rather than at its next keepalive: until they notice, they hold the
    /// route, and the Server reconnecting would follow it nowhere.
    private func revalidateHostsLosingAServer(
        from previous: [Host.ID: EventsSessionStatus],
        to next: [Host.ID: EventsSessionStatus],
        among current: [any ConsoleHostProjection]
    ) {
        let dropped = current.filter { projection in
            guard previous[projection.host.id] == .connected,
                case .reconnecting = next[projection.host.id]
            else { return false }
            return true
        }
        guard !dropped.isEmpty else { return }
        let machines = Set(dropped.map { HostMachine.Connection($0.host) })
        for projection in current
        where next[projection.host.id] == .connected
            && machines.contains(HostMachine.Connection(projection.host))
        {
            Task { await projection.revalidate() }
        }
    }

    /// Reconnect on Host detail: the Host forgets its route and every Server
    /// that is on dials again, so the routes race once and the Servers settle
    /// on the winner together (ADR 0058). It also forgets that its SSH
    /// server refused SFTP, so the new connections ask once more (#596).
    func reconnect(
        _ machine: HostMachine, leases: HostRouteLeases = .shared, sftpRefusals: HostSFTPRefusals = .shared
    ) async {
        clearAcknowledgedHostErrors(for: machine.servers.map(\.id))
        sftpRefusals.refusal(for: machine.id).forget()
        await leases.release(machine.id)
        for server in machine.servers {
            await retryHost(server.id)
        }
    }

    /// Stop on Host detail: every Server of the Host that is still dialing
    /// stops at once. A connected one is left alone.
    func stopConnecting(_ machine: HostMachine) async {
        for server in machine.servers {
            await cancelHostConnection(server.id)
        }
    }

    func retryFailedHosts() async {
        for projection in projections.values {
            await projection.retry()
        }
    }

    /// Restarts one Host without disturbing other Hosts that may be connected,
    /// reconnecting, or waiting for their own repair.
    func retryHost(_ id: Host.ID) async {
        clearAcknowledgedHostError(for: id)
        await projections[id]?.retry()
    }

    /// Hides the current connection error for the Host containing `hostID`
    /// until the Host connects cleanly (or is manually retried or edited).
    func acknowledgeHostError(for hostID: Host.ID) {
        acknowledgeHostErrors(for: [hostID])
    }

    /// Hides the current connection errors for every Host containing any id in
    /// `hostIDs` until each Host connects cleanly (or is manually retried or edited).
    func acknowledgeHostErrors(for hostIDs: some Sequence<Host.ID>) {
        var expanded: [Host.ID] = []
        for id in hostIDs {
            expanded.append(contentsOf: hostGroupServerIDs(containing: id))
        }
        guard acknowledgedHostErrors.acknowledge(expanded) else { return }
        acknowledgedHostErrorIDs = acknowledgedHostErrors.acknowledgedIDs
        if rebuildHostIssues() {
            hostListStateRevision &+= 1
        }
    }

    /// Restores error visibility for the Host containing `hostID`.
    func clearAcknowledgedHostError(for hostID: Host.ID) {
        clearAcknowledgedHostErrors(for: hostGroupServerIDs(containing: hostID))
    }

    private func clearAcknowledgedHostErrors(for hostIDs: some Sequence<Host.ID>) {
        guard acknowledgedHostErrors.clear(hostIDs) else { return }
        acknowledgedHostErrorIDs = acknowledgedHostErrors.acknowledgedIDs
        if rebuildHostIssues() {
            hostListStateRevision &+= 1
        }
    }

    func isHostErrorAcknowledged(_ hostID: Host.ID) -> Bool {
        hostGroupServerIDs(containing: hostID).contains { acknowledgedHostErrorIDs.contains($0) }
    }

    private func hostGroupServerIDs(containing hostID: Host.ID) -> [Host.ID] {
        ConsoleHostSectionGroup.grouping(catalog)
            .first { $0.servers.contains { $0.id == hostID } }?
            .servers.map(\.id) ?? [hostID]
    }

    /// Coalesces Chat-initiated reconnect taps per Host so repeat taps or taps
    /// during an active `.connecting` dial do not tear down and restart the
    /// in-flight connection attempt.
    @discardableResult
    func requestChatReconnect(for hostID: Host.ID) -> Bool {
        guard activeChatRetryTasks[hostID] == nil else { return false }
        if case .connecting = hostStatuses[hostID] { return false }
        if case .connected = hostStatuses[hostID] { return false }
        let task = Task { @MainActor [weak self] in
            defer { self?.activeChatRetryTasks[hostID] = nil }
            await self?.retryHost(hostID)
        }
        activeChatRetryTasks[hostID] = task
        return true
    }

    func cancelHostConnection(_ id: Host.ID) async {
        networkPausedHostIDs.remove(id)
        await projections[id]?.cancelConnecting()
    }

    /// The returned runner resolves the Host's live projection on every
    /// call: editing a Host replaces its projection (and session), and a
    /// runner captured by a long-lived Attach screen must follow it there
    /// instead of staying bound to the ended session. Its pipeline keeps to one
    /// core, for a Server Kind that has them, however many projections it sees.
    func terminalRunner(
        for hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) -> TerminalSessionRunner {
        let pin = corePin ?? TerminalCorePin()
        return { [weak self] request, handler in
            guard let runner = await self?.liveTerminalRunner(for: hostID) else {
                throw TransportError.sshUnreachable(
                    detail: String(localized: "The Host is not connected."))
            }
            try await runner(request, handler.keeping(to: pin))
        }
    }

    /// A pin naming the core whose inventory this Host shows now, for a detail
    /// opening on one of its rows. A Herdr TUI Host has no core to name.
    func coreProjection(on hostID: Host.ID) -> HerdrCoreConsoleProjection? {
        projections[hostID] as? HerdrCoreConsoleProjection
    }

    func terminalDialogFrame(for agent: ConsoleAgent) -> TerminalDialogFrame? {
        guard let cmux = projections[agent.hostID] as? CmuxConsoleProjection,
              let program = ChatProgram(rawValue: agent.agent.kind) else { return nil }
        return cmux.displayedDialogFrame(agent.id, program: program)
    }

    func listMessageMember(for agent: ConsoleAgent) -> AgentListMessageMember? {
        guard savedChatEntries[agent.id] == nil,
              let cmux = projections[agent.hostID] as? CmuxConsoleProjection,
              let cell = cmux.summaryCells[agent.id.paneID] else { return nil }
        let title = agent.agent.terminalTitleStripped?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return AgentListMessageMember(cell: cell, status: agent.agent.status, name: title.isEmpty ? agent.agent.displayName : title)
    }

    /// Most recent known activity timestamp for `agent`, combining server-side
    /// summary timestamps (cmux) with live observed status changes on this device.
    func recentActivityDate(for agent: ConsoleAgent) -> Date? {
        let cmuxDate: Date? = listMessageMember(for: agent)?.activityAt.map {
            Date(timeIntervalSince1970: Double($0) / 1000)
        }
        let observed = observedActivityAt[agent.id]
        switch (cmuxDate, observed) {
        case (let lhs?, let rhs?): return max(lhs, rhs)
        case (let lhs?, nil): return lhs
        case (nil, let rhs?): return rhs
        case (nil, nil): return nil
        }
    }

    func tmuxProjection(on hostID: Host.ID) -> TmuxConsoleProjection? {
        projections[hostID] as? TmuxConsoleProjection
    }

    /// Whether an address on this Host can come to mean another Terminal, as the
    /// Host's projection answers it. A detail there keeps to the one it opened on.
    func keepsDetailsToCores(on hostID: Host.ID) -> Bool {
        projections[hostID]?.keepsDetailsToInventory == true
    }

    func corePin(on hostID: Host.ID) -> TerminalCorePin {
        TerminalCorePin(joined: hostCores[hostID])
    }

    /// Whether this Host has moved on from the core `pin` keeps to. An address then
    /// means another Terminal, so nothing a detail holding `pin` does may go by it.
    func hasLeftCore(_ pin: TerminalCorePin?, on hostID: Host.ID) -> Bool {
        guard let pin, let core = hostCores[hostID] else { return false }
        return !pin.admits(core)
    }

    /// Whether another agent holds the pane `pin` opened on, which only a Host whose
    /// panes change hands under one core answers. The detail is then left behind
    /// as it is when the core goes.
    func hasLeftAgent(_ pin: TerminalCorePin?, of id: ConsoleAgent.ID) -> Bool {
        guard let pin, let cmux = projections[id.hostID] as? CmuxConsoleProjection, cmux.inventoryCore != nil else {
            return false
        }
        return !pin.keepsToAgent(cmux.agentsByPane[id.paneID]?.agent.kind, at: id.paneID)
    }

    /// What an ended terminal says in a detail that keeps to `corePin`, or nil for
    /// its own words.
    func terminalEndedMessage(keepingTo corePin: TerminalCorePin?, on hostID: Host.ID) -> String? {
        guard hasLeftCore(corePin, on: hostID) else { return nil }
        return projections[hostID]?.leftInventoryMessage ?? TerminalStatusPresentation.coreGoneMessage
    }

    /// What an action from a detail that `hasLeftCore` throws, as the Host's
    /// projection names what its addresses belong to. A Host gone from the
    /// catalog answers as a core Host.
    func leftCoreError(on hostID: Host.ID) -> TransportError {
        projections[hostID]?.leftInventoryError ?? .herdrCoreTerminalGone
    }

    /// What Agent Ended says for `id`, when it has more to say than its plain
    /// words: another core's exit at the address is no word about this Terminal.
    func agentEndedMessage(of id: ConsoleAgent.ID, keepingTo corePin: TerminalCorePin?) -> String? {
        if let message = terminalEndedMessage(keepingTo: corePin, on: id.hostID) { return message }
        // The exit lives in the inventory, which a reconnect empties for a while.
        // Its rows are what say it changed, so the open dialog redraws.
        _ = terminals
        return programExit(of: id)?.code.map(TerminalStatusPresentation.finishedMessage(exitCode:))
    }

    /// Late-bound for the same reason as `terminalRunner(for:)`: a retryable
    /// upload taken before a Host edit must stage over the new session.
    func imageStager(
        for hostID: Host.ID, beside paneID: String, keepingTo corePin: TerminalCorePin
    ) -> ImageStager {
        { [weak self] image, reporter in
            guard let stager = await self?.projections[hostID]?.imageStager(beside: paneID, keepingTo: corePin) else {
                throw TransportError.sshUnreachable(
                    detail: String(localized: "The Host is not connected."))
            }
            return try await stager(image, reporter)
        }
    }

    func fileStager(
        for hostID: Host.ID, beside paneID: String, keepingTo corePin: TerminalCorePin
    ) -> FileStager {
        { [weak self] file, reporter in
            guard let stager = await self?.projections[hostID]?.fileStager(beside: paneID, keepingTo: corePin) else {
                throw TransportError.sshUnreachable(
                    detail: String(localized: "The Host is not connected."))
            }
            return try await stager(file, reporter)
        }
    }

    private func liveTerminalRunner(for hostID: Host.ID) -> TerminalSessionRunner? {
        projections[hostID]?.terminalRunner()
    }

    /// Ranged Host-file reads for the terminal usage strip (#325). Late-bound
    /// for the same reason as `imageStager(for:beside:keepingTo:)`: the strip refreshes on a
    /// timer, and a reconnect between two refreshes must not leave it reading
    /// through the transport that was replaced.
    func sessionFileReader(for hostID: Host.ID) -> SessionFileReader {
        { [weak self] range in
            guard let reader = await self?.liveSessionFileReader(for: hostID) else {
                throw TransportError.sshUnreachable(
                    detail: String(localized: "The Host is not connected."))
            }
            return try await reader(range)
        }
    }

    func resolveOMPSessionFilePath(for agent: ConsoleAgent) async -> String? {
        if let path = agent.sessionFilePath { return path }
        guard agent.agent.kind == ConsoleAgent.sessionFileAgent,
            hostPlatforms[agent.hostID] == .posix,
            let projection = projections[agent.hostID],
            projection.usesProcessBoundChat,
            capabilities(for: agent.hostID).offersChat(for: .omp)
        else { return nil }
        guard let evidence = try? await projection.checkChatSession(paneID: agent.agent.paneID, program: .omp)
        else { return nil }
        let sessionID: String
        let transcriptRoot: String?
        let directory: String?
        switch evidence {
        case .bound(let id, let root, let dir):
            sessionID = id
            transcriptRoot = root
            directory = dir
        case .picked(let id, let root):
            sessionID = id
            transcriptRoot = root
            directory = nil
        case .pickUnconfirmed, .unavailable, .launching:
            return nil
        }
        if sessionID.hasPrefix("/") {
            guard RemoteFilePath.isAcceptable(sessionID), sessionID.hasSuffix(".jsonl") else { return nil }
            return sessionID
        }
        let reference = ConversationReference(program: .omp, sessionID: sessionID)
        let directories = [directory, agent.directory, agent.agent.cwd].compactMap { $0 }
        let locator = PiTranscriptLocator(files: chatHostFiles(for: agent.hostID))
        guard let result = try? await locator.locate(
            reference: reference,
            directories: directories,
            sessionsRoot: transcriptRoot,
            searchesEveryProject: transcriptRoot == nil),
            case .success(let path) = result
        else { return nil }
        return path
    }

    private func liveSessionFileReader(for hostID: Host.ID) -> SessionFileReader? {
        projections[hostID]?.sessionFileReader()
    }

    /// Per-Agent session usage stores retained across view navigation so
    /// switching away from an omp terminal and returning does not restart
    /// folding from byte 0.
    @ObservationIgnored private var sessionUsageStores: [ConsoleAgent.ID: AgentSessionUsageStore] = [:]
    @ObservationIgnored private var sessionUsageStoreOrder: [ConsoleAgent.ID] = []

    func sessionUsageStore(for agentID: ConsoleAgent.ID) -> AgentSessionUsageStore {
        if let existing = sessionUsageStores[agentID] {
            sessionUsageStoreOrder.removeAll { $0 == agentID }
            sessionUsageStoreOrder.append(agentID)
            return existing
        }
        if sessionUsageStores.count >= Self.maximumSessionUsageStores {
            let shownIDs = Set(agentViewers.values.map(\.agent))
            let liveIDs = Set(agents.map(\.id))
            sessionUsageStores = sessionUsageStores.filter {
                liveIDs.contains($0.key) || shownIDs.contains($0.key)
            }
            sessionUsageStoreOrder.removeAll { sessionUsageStores[$0] == nil }
            if sessionUsageStores.count >= Self.maximumSessionUsageStores,
               let dropIndex = sessionUsageStoreOrder.firstIndex(where: { !shownIDs.contains($0) })
                   ?? sessionUsageStoreOrder.indices.first
            {
                let dropKey = sessionUsageStoreOrder.remove(at: dropIndex)
                sessionUsageStores.removeValue(forKey: dropKey)
            }
        }
        let store = AgentSessionUsageStore()
        sessionUsageStores[agentID] = store
        sessionUsageStoreOrder.append(agentID)
        return store
    }

    /// Host-side one-shot session usage summary, late-bound like
    /// `sessionFileReader(for:)`.
    func sessionUsageSummarizer(for hostID: Host.ID) -> SessionUsageSummarizer {
        { [weak self] path in
            try await self?.summarizeSessionUsage(on: hostID, path: path)
        }
    }

    private func summarizeSessionUsage(
        on hostID: Host.ID,
        path: String
    ) async throws -> AgentSessionUsageSummary? {
        guard let projection = projections[hostID] else { return nil }
        return try await projection.withHostServices { services in
            try await services.summarizeSessionUsage(atPath: path)
        }
    }

    /// Model window lookups for the terminal usage strip (#325), late-bound
    /// like `sessionFileReader(for:)`.
    func modelContextWindowResolver(for hostID: Host.ID) -> ModelContextWindowResolver {
        { [weak self] selector in
            guard let resolver = await self?.liveModelContextWindowResolver(for: hostID) else {
                throw TransportError.sshUnreachable(
                    detail: String(localized: "The Host is not connected."))
            }
            return try await resolver(selector)
        }
    }

    private func liveModelContextWindowResolver(
        for hostID: Host.ID
    ) -> ModelContextWindowResolver? {
        projections[hostID]?.modelContextWindowResolver()
    }

    func workspaces(for hostID: Host.ID) -> [ConsoleWorkspace] {
        workspacesByHost[hostID] ?? []
    }

    func movableWorkspaces(for hostID: Host.ID) -> [ConsoleWorkspace] {
        let all = workspaces(for: hostID)
        guard let allowed = projections[hostID]?.movableWorkspaceIDs else { return all }
        return all.filter { allowed.contains($0.id) }
    }

    /// The projection behind every Host-scoped RPC; an unconnected Host
    /// fails loudly instead of silently dropping the action.
    func knownHomeDirectory(on hostID: Host.ID) -> String? {
        (projections[hostID] as? RexConsoleProjection)?.knownHomeDirectory
    }

    func rexBannerRecipient(for id: ConsoleAgent.ID) -> RexBannerRecipient? {
        (projections[id.hostID] as? RexConsoleProjection)?.bannerRecipient(for: id.paneID)
    }

    func verifyRexBannerRecipient(_ captured: RexBannerRecipient, for id: ConsoleAgent.ID) async -> Bool {
        guard let rex = projections[id.hostID] as? RexConsoleProjection,
            await rex.verifyBannerRecipient(captured, for: id.paneID)
        else { return false }
        return projections[id.hostID] === rex
    }

    private func projection(for hostID: Host.ID) throws -> any ConsoleHostProjection {
        guard let projection = projections[hostID] else {
            throw TransportError.sshUnreachable(
                detail: String(localized: "The Host is not connected."))
        }
        return projection
    }

    /// Learns the Host's platform on its current connection, at most once
    /// per connection. A failure keeps the last answer and lets the next
    /// call ask again.
    func resolveHostPlatform(_ hostID: Host.ID) async {
        guard let projection = projections[hostID] else { return }
        let generation = projection.transportGeneration
        guard hostPlatformGenerations[hostID] != generation else { return }
        hostPlatformGenerations[hostID] = generation
        let platform: HostPlatform
        do {
            platform = try await projection.withHostServices { services in
                try await services.hostPlatform()
            }
        } catch {
            if projections[hostID] === projection, hostPlatformGenerations[hostID] == generation {
                hostPlatformGenerations[hostID] = nil
            }
            return
        }
        guard projections[hostID] === projection else { return }
        if hostPlatforms[hostID] != platform {
            hostPlatforms[hostID] = platform
            rebuildCapabilities()
        }
        syncCachedChats([projection])
        reconcileChatPrefetches([projection])
        reconcileAgyAnnotationTitles()
    }

    func availableAgentKinds(on hostID: Host.ID) async throws -> [SupportedAgentKind] {
        try await projection(for: hostID).availableAgentKinds()
    }

    /// Discovers installed harnesses AND Host account aliases (wrapper executables
    /// like `claude-rush`/`claude-sigint`/`agy-sigint`, profile dirs, and configured
    /// Host Accounts) in one pass.
    func availableAgentDiscovery(on hostID: Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents {
        let installed = try await projection(for: hostID).availableAgentDiscovery()
        guard let accountsStore = hostAccountsStores[hostID] else {
            return installed
        }
        var merged: [AgentAccountAlias] = []
        for kind in installed.kinds {
            let rows = accountsStore.rows(for: kind)
            let variable = accountsStore.variable(for: kind) ?? kind.configDirectoryVariable
            merged.append(
                contentsOf: AgentAccountAlias.merged(
                    discovered: installed.aliases,
                    hostAccounts: rows,
                    for: kind,
                    hostVariable: variable))
        }
        return HerdrCoreLaunch.InstalledAgents(
            kinds: installed.kinds,
            openCodeVersion: installed.openCodeVersion,
            aliases: merged)
    }

    /// Ensures `~/.cache/kevin/omp-coordinator-no-advisor.yml` exists on `hostID`
    /// with `advisor:\n  enabled: false\n` and returns its resolved path.
    func prepareOMPNoAdvisorOverlay(on hostID: Host.ID) async throws -> String {
        let result = try await projection(for: hostID).runGitHubScript(
            AgentLaunchBuilder.ompNoAdvisorOverlaySetupScript(),
            isMutation: true)
        let path = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard result.exitStatus == 0, !path.isEmpty else {
            throw TransportError.malformedResponse(
                String(localized: "Could not write the OMP advisor-off config overlay on this Host."))
        }
        return path
    }

    func availableTemplates(on hostID: Host.ID) async throws -> [AgentTemplate] {
        try await projection(for: hostID).availableTemplates()
    }

    @discardableResult
    func startTemplate(
        _ request: TemplateLaunchRequest, on hostID: Host.ID
    ) async throws -> Agent {
        let agent = try await projection(for: hostID).startTemplate(request)
        flushScheduledRebuild()
        return agent
    }

    /// See `ConsoleHostProjection.launchDirectory(ofWorkspace:asked:)`.
    func launchDirectory(ofWorkspace workspaceID: String, asked: String, on hostID: Host.ID) -> String {
        projections[hostID]?.launchDirectory(ofWorkspace: workspaceID, asked: asked) ?? asked
    }

    /// See `ConsoleHostProjection.programExit(ofPane:)`.
    func programExit(of id: ConsoleAgent.ID) -> ProgramExit? {
        projections[id.hostID]?.programExit(ofPane: id.paneID)
    }

    /// The names a new Agent's generated default keeps clear of on `hostID`.
    func takenAgentNames(on hostID: Host.ID) -> Set<String> {
        Set(agents.filter { $0.hostID == hostID }.compactMap { $0.agent.name })
            .union(projections[hostID]?.heldTerminalNames ?? [])
    }

    /// Resolves the Host's remote home directory for the New Workspace
    /// directory browser (#280). Throws the error's own presentation,
    /// including homeDirectoryUnresolvable when the probe fails.
    func remoteHomeDirectory(on hostID: Host.ID) async throws -> String {
        try await projection(for: hostID).remoteHomeDirectory()
    }

    /// Lists one absolute remote path's subdirectories for the New Workspace
    /// directory browser (#280).
    func listRemoteDirectories(at path: String, on hostID: Host.ID) async throws -> RemoteDirectoryListing {
        try await projection(for: hostID).listRemoteDirectories(at: path)
    }

    private struct SkillsCacheKey: Hashable {
        let hostID: Host.ID
        let generation: UInt64
        let kind: SupportedAgentKind
        let projectRoot: String?
    }

    /// The Skills pane's data source: probes the Host over its live Console
    /// connection, cached per (connection, kind, project root) until the
    /// connection is replaced. `forceRefresh` is the pane's manual refresh.
    func fetchSkills(
        kind: SupportedAgentKind,
        projectRoot: String?,
        on hostID: Host.ID,
        forceRefresh: Bool = false
    ) async throws -> [AgentSkill] {
        let generation = hostConnectionGenerations[hostID] ?? 0
        let key = SkillsCacheKey(
            hostID: hostID, generation: generation, kind: kind, projectRoot: projectRoot)
        if !forceRefresh, let cached = skillsCache[key] {
            return cached
        }
        let query = SkillListQuery(kind: kind, projectRoot: projectRoot)
        let skills = try await projection(for: hostID).withProjectReads { services in
            try await services.listSkills(query)
        }
        skillsCache = skillsCache.filter {
            $0.key.hostID != hostID || $0.key.generation == generation
        }
        skillsCache[key] = skills
        return skills
    }

    /// The skill content sheet's data source: reads one skill document over
    /// the Host's live Console connection. Uncached — it is user-triggered,
    /// one file at a time.
    func readSkillFile(path: String, on hostID: Host.ID) async throws -> String {
        try await projection(for: hostID).withProjectReads { services in
            try await services.readSkillFile(atPath: path)
        }
    }

    /// Antigravity CLI's model catalog on a Host (`agy models`), cached per
    /// Host connection once non-empty so subsequent agy Chats open the menu
    /// immediately while an unauthenticated or transient empty read retries.
    func fetchAgyModels(on hostID: Host.ID) async throws -> [AgyModelCatalog.Choice] {
        let generation = hostConnectionGenerations[hostID] ?? 0
        if let cached = agyModelsCache[hostID], cached.generation == generation {
            return cached.models
        }
        let models: [AgyModelCatalog.Choice]
        if let rex = projections[hostID] as? RexConsoleProjection {
            models = try await rex.listAgyModels()
        } else {
            models = try await projection(for: hostID).withHostServices { services in
                try await services.listAgyModels()
            }
        }
        if !models.isEmpty {
            agyModelsCache[hostID] = (generation, models)
        }
        return models
    }

    /// Shared across Changes presentations and the Agents list's row reads
    /// for the same Host, including ones for different Agents or windows.
    func gitExecGate(for hostID: Host.ID) -> GitExecGate {
        if let gate = gitExecGates[hostID] { return gate }
        let gate = GitExecGate()
        gitExecGates[hostID] = gate
        return gate
    }

    /// The Changes view's listing for one untracked directory. Uncached, like
    /// the document itself: the expansion lives only in the view's store.
    func listUntrackedDirectory(
        _ request: UntrackedDirectoryRequest, on hostID: Host.ID
    ) async throws -> UntrackedDirectoryListing {
        try await projection(for: hostID).withProjectReads { services in
            try await services.listUntrackedDirectory(request)
        }
    }

    /// The Changes view's and the Agents list's data source: one git read
    /// over the Host's live Console connection. Uncached: each document
    /// lives only in the store that asked for it.
    func readChanges(
        _ request: ChangesReadRequest, on hostID: Host.ID
    ) async throws -> CheckoutChangesRead {
        try await projection(for: hostID).withProjectReads { services in
            try await services.readChanges(request)
        }
    }

    /// Reads only the open file through the Host's existing connection.
    func readFilePatch(
        _ request: FilePatchRequest, on hostID: Host.ID
    ) async throws -> FilePatch {
        try await projection(for: hostID).withProjectReads { services in
            try await services.readFilePatch(request)
        }
    }

    /// Composer's one-shot delivery source. Prompts borrow the Host's current
    /// Console connection rather than dialing a parallel connection or holding
    /// an RPC open for Agent completion.
    func promptAgent(_ params: AgentPromptParams, on hostID: Host.ID) async throws -> Agent {
        try requireNoTitleRename(.init(hostID: hostID, paneID: params.target))
        return try await projection(for: hostID).promptAgent(params)
    }

    func noteTerminalStatusUsage(
        _ reading: TerminalStatusUsage.Reading,
        for agentID: ConsoleAgent.ID,
        now: Date = .now
    ) {
        guard terminalStatusUsage[agentID]?.reading != reading else { return }
        terminalStatusUsage[agentID] = TerminalStatusUsage(reading: reading, observedAt: now)
    }

    func terminalStatusContextText(for agentID: ConsoleAgent.ID) -> String? {
        terminalStatusUsage[agentID]?.reading.contextPercent.map { "\($0)%" }
    }

    /// The Agent's screen as herdr renders it now, colors kept
    /// (`agent.read`). Chat reads it around a send instead of the Attach
    /// PTY, which it never touches.
    func readAgentScreen(
        _ paneID: String, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws -> ANSIScreen {
        guard !hasLeftCore(corePin, on: hostID) else { throw leftCoreError(on: hostID) }
        let screen = try await projection(for: hostID).readAgentScreen(paneID)
        if let reading = TerminalStatusUsage.parse(lines: screen.rows.map(\.text)) {
            noteTerminalStatusUsage(reading, for: ConsoleAgent.ID(hostID: hostID, paneID: paneID))
        }
        return screen
    }

    /// A remembered or cached detail can mount before the new inventory arrives. The scene
    /// observes these published values so opening that detail does not spend the tap's single read.
    func notificationCardReady(for agent: ConsoleAgent, keepingTo pin: TerminalCorePin?) -> Bool {
        guard hostStatuses[agent.hostID] == .connected, !hostsAwaitingSnapshot.contains(agent.hostID),
              let row = agents.first(where: { $0.id == agent.id }), row.agent.kind == agent.agent.kind,
              row.agent.terminalID == agent.agent.terminalID, row.agent.agentSession == agent.agent.agentSession,
              !hasLeftCore(pin, on: agent.hostID), let origin = projections[agent.hostID] else { return false }
        return origin.status == .connected && !origin.isAwaitingFreshSnapshot && origin.agentsByPane[agent.id.paneID] != nil
    }

    /// A push may outlive its prompt. Inspect this pane once for navigation alone; Chat's
    /// normal card confirmation and pre-answer checks still own everything it shows and sends.
    func hasNotificationCard(for agent: ConsoleAgent, program: ChatProgram, keepingTo pin: TerminalCorePin?) async -> Bool {
        let id = agent.id
        guard !hasLeftCore(pin, on: id.hostID), let origin = projections[id.hostID],
              origin.status == .connected, !origin.isAwaitingFreshSnapshot,
              let row = origin.agentsByPane[id.paneID]?.agent, row.kind == program.rawValue,
              row.terminalID == agent.agent.terminalID, row.agentSession == agent.agent.agentSession else { return false }
        let generation = origin.transportGeneration
        let core = origin.inventoryCore
        let cmux = origin as? CmuxConsoleProjection
        let foreground = cmux?.chatForeground(id.paneID)
        guard let screen = try? await AsyncDeadline.run(for: .seconds(2), operation: {
            try await origin.readAgentScreen(id.paneID)
        }), !Task.isCancelled, projections[id.hostID] === origin, origin.transportGeneration == generation,
              origin.status == .connected, !origin.isAwaitingFreshSnapshot, origin.inventoryCore == core,
              let current = origin.agentsByPane[id.paneID]?.agent, current.kind == row.kind,
              current.terminalID == row.terminalID, current.agentSession == row.agentSession else { return false }
        if let cmux {
            guard let read = screen.cmuxDialogRead, read.showsLiveRows, read.holder.program == program,
                  read.holder.connectionID == cmux.connectionID, let foreground,
                  cmux.chatForeground(id.paneID) == foreground else { return false }
        }
        guard let chat = chatStore(for: agent, program: program) else { return false }
        return chat.blocked.offersNotificationCard(on: screen, reported: ChatAgentActivity(current.status))
    }

    /// Presses keys in the Agent's program (`agent.send_keys`): a Blocked
    /// card's answers and the Agent controls, never through the Attach PTY.
    func sendAgentKeys(
        _ keys: [String], to paneID: String, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws {
        try requireNoTitleRename(.init(hostID: hostID, paneID: paneID))
        guard !hasLeftCore(corePin, on: hostID), !hasLeftAgent(corePin, of: .init(hostID: hostID, paneID: paneID)) else {
            throw HerdrCoreChatTyping.Refusal(message: leftCoreError(on: hostID).presentation.message)
        }
        try requireReadyForInput(hostID)
        let currentAgent = (projections[hostID] as? TmuxConsoleProjection)?.agentsByPane[paneID]?.agent
        let declines =
            keys == ["esc"]
            && TmuxConsoleProjection.toolsEscapeDeclines(
                kind: currentAgent?.kind, status: currentAgent?.status ?? .unknown)
        try await projection(for: hostID).sendAgentKeys(keys, to: paneID)
        if declines, !hasLeftCore(corePin, on: hostID),
            let tmux = projections[hostID] as? TmuxConsoleProjection
        {
            _ = await tmux.recordHeelerAnswer(declines: true, on: paneID)
        }
    }

    /// Types one line of text into the Agent's pane (`pane.send_input`): a
    /// Blocked card's note or typed answer.
    func pasteIntoAgent(_ text: String, paneID: String, on hostID: Host.ID) async throws {
        try requireNoTitleRename(.init(hostID: hostID, paneID: paneID))
        try requireReadyForInput(hostID)
        try await projection(for: hostID).pasteIntoAgent(text, paneID: paneID)
    }

    /// Stages clipboard media (image or video) onto `hostID` and pastes its
    /// remote path directly into the active terminal.
    func pasteAttachmentIntoTerminal(
        _ attachment: ClipboardAttachment,
        paneID: String,
        on hostID: Host.ID,
        keepingTo corePin: TerminalCorePin,
        pastePath: @escaping @MainActor (String) -> Void,
        onFailure: (@MainActor (String) -> Void)? = nil
    ) {
        guard capabilities(for: hostID).uploads else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let remotePath: String
                switch attachment {
                case .image(let selection):
                    let prepared = try await ImagePreparer().prepare(selection)
                    defer { try? FileManager.default.removeItem(at: prepared.fileURL) }
                    let stager = self.imageStager(for: hostID, beside: paneID, keepingTo: corePin)
                    remotePath = try await stager(prepared, AttachmentStageProgressReporter { _ in }).path
                case .file(let selection):
                    let materialized = try await selection.materialize()
                    defer { materialized.cleanup() }
                    let prepared = try await FilePreparer().prepare(materialized.url)
                    defer { try? FileManager.default.removeItem(at: prepared.fileURL) }
                    let stager = self.fileStager(for: hostID, beside: paneID, keepingTo: corePin)
                    remotePath = try await stager(prepared, AttachmentStageProgressReporter { _ in }).path
                }
                guard !self.hasLeftCore(corePin, on: hostID) else { return }
                pastePath(remotePath)
            } catch is CancellationError {
                return
            } catch {
                AppLog.event(
                    .warn, .app, "Terminal media paste failed",
                    fields: ["host": hostID.uuidString, "pane": paneID, "error": error.localizedDescription])
                onFailure?(error.localizedDescription)
            }
        }
    }

    /// An upload can finish after a reconnect or after another agent took the
    /// pane, so `corePin` is the detail's: the path goes only into the agent it
    /// was added to, asked again through the read and the write.
    func pasteImagePathIntoInput(
        _ path: String, paneID: String, on hostID: Host.ID, keepingTo corePin: TerminalCorePin
    ) async throws {
        try requireNoTitleRename(.init(hostID: hostID, paneID: paneID))
        let id = ConsoleAgent.ID(hostID: hostID, paneID: paneID)
        let holds: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.hasLeftCore(corePin, on: hostID) && !self.hasLeftAgent(corePin, of: id)
        }
        guard holds() else {
            throw HerdrCoreChatTyping.Refusal(message: leftCoreError(on: hostID).presentation.message)
        }
        try requireReadyForInput(hostID)
        try await projection(for: hostID).pasteImagePathIntoInput(path, paneID: paneID, holds: holds)
    }

    /// Recovery rejects new input rather than holding it for the replacement.
    /// Nothing left Heeler, which a core Host's Chat tells from a key that may have gone.
    private func requireReadyForInput(_ hostID: Host.ID) throws {
        guard isHostReadyForInput(hostID) else {
            if projections[hostID]?.usesProcessBoundChat == true {
                throw HerdrCoreChatTyping.Refusal(message: String(localized: "The Host is not ready."))
            }
            throw TransportError.sshUnreachable(detail: String(localized: "The Host is not ready."))
        }
    }

    /// One Composer and staging per selected Agent for the lifetime of its
    /// Host catalog entry. A failed Host's placeholder may replace the Console
    /// detail; retaining the session here keeps its entirely local draft intact.
    func composerSession(for agent: ConsoleAgent) -> AgentComposerSession {
        let hostID = agent.hostID
        // Another core's Agent is another Agent. A detail still open on the old
        // one keeps its own session, which keeps to the old core (`ConsoleDetailCores`).
        if let existing = composerSessions[agent.id] {
            if !hasLeftCore(existing.corePin, on: hostID), !hasLeftAgent(existing.corePin, of: agent.id) { return existing }
            existing.end()
        }
        let corePin = self.corePin(on: hostID)
        // A detail made while its Host recovers has no inventory to look at.
        if projections[hostID] is CmuxConsoleProjection {
            _ = corePin.admits(agent: agent.agent.kind, at: agent.agent.paneID)
        }
        let checkedSend = projections[hostID]?.checkedComposerSend(
            for: agent.agent.paneID, keepingTo: corePin,
            live: { [weak self] in self?.projections[hostID] })
        let composer = AgentComposerStore(
            target: agent.agent.paneID,
            initialStatus: agent.agent.status,
            statusUpdates: agentStatusUpdates(for: agent.id),
            checkedSend: checkedSend
        ) { [weak self] params in
            guard let self else { throw TransportError.cancelled }
            return try await self.promptAgent(params, on: hostID)
        }
        composer.offersStopWhileBlocked = catalog.first(where: { $0.id == hostID })?.serverKind == .tmux
        composer.isConnectionAvailable = isHostReadyForInput(hostID)
        let paneID = agent.agent.paneID
        if let savedDraft = composerDrafts.draft(for: hostID, paneID: paneID), !savedDraft.isEmpty {
            composer.replaceDraft(with: savedDraft)
        }
        composer.onDraftChanged = { [weak self] text in
            self?.composerDrafts.setDraft(text, for: hostID, paneID: paneID)
        }
        let session = AgentComposerSession(
            composer: composer,
            stageImage: imageStager(for: hostID, beside: paneID, keepingTo: corePin),
            stageFile: fileStager(for: hostID, beside: paneID, keepingTo: corePin),
            corePin: corePin,
            saysTransportFailures: projections[hostID]?.stagingSaysTransportFailures == true,
            filePreparer: WindowsCoreFilePreparer(isOnWindows: { [weak self] in
                self?.capabilities(for: hostID).isNativeWindowsCore == true
            }),
            // Weak: the store holds the session, which holds the keys.
            sendAgentKeys: { [weak self] keys in
                guard let self else { throw TransportError.cancelled }
                try await self.sendAgentKeys(keys, to: paneID, on: hostID, keepingTo: corePin)
            })
        composerSessions[agent.id] = session
        return session
    }

    func ensureHostPlatformsRequested() {
        requestHostPlatforms(Array(projections.values))
    }

    func sendBoundAntigravitySettingCommand(
        _ command: String, for agent: ConsoleAgent, keepingTo corePin: TerminalCorePin,
        verifying: ComposerWriteVerification
    ) async -> CheckedSendOutcome {
        let hostID = agent.hostID
        guard let sender = projections[hostID]?.checkedComposerSend(
            for: agent.agent.paneID, keepingTo: corePin,
            live: { [weak self] in self?.projections[hostID] })
        else {
            return .failed(String(localized: "The Host is not connected."))
        }
        return await sender.send(command, route: .chat, attach: nil, verifying: verifying)
    }

    /// Whether this Host keeps Program Status on its own tmux socket, so a
    /// decline or another answer from Heeler can write it.
    func recordsHeelerAnswers(on hostID: Host.ID) -> Bool {
        projections[hostID] is TmuxConsoleProjection
    }

    /// Writes idle when `declines`, otherwise working. A Host that does not
    /// record answers writes nothing.
    @discardableResult
    func recordHeelerAnswer(declines: Bool, for agent: ConsoleAgent) async -> TmuxStatusWrite.Outcome {
        guard let tmux = projections[agent.hostID] as? TmuxConsoleProjection else { return .failed }
        return await tmux.recordHeelerAnswer(declines: declines, on: agent.agent.paneID)
    }

    /// The terminal Composer's Stop, or nil to keep Send. A projection that
    /// supplies Stop says whether this Pane gets one. One that does not keeps
    /// Esc, which Grok Build does not take. `pressEsc` is that Esc.
    func terminalInterrupt(
        for agent: ConsoleAgent,
        keepingTo corePin: TerminalCorePin? = nil,
        attach: AgentAttachStore? = nil,
        pressEsc: @escaping @MainActor () async -> AgentInterruptOutcome
    ) -> AgentComposerInterrupt? {
        guard capabilities(for: agent.hostID).composerStop else { return nil }
        let hostID = agent.hostID
        let pin = corePin ?? TerminalCorePin()
        if let tmux = projections[hostID] as? TmuxConsoleProjection {
            return tmux.terminalStop(
                for: agent.agent.paneID, keepingTo: pin, attach: attach,
                live: { [weak self] in self?.projections[hostID] }
            ).map { flushingRebuildAfter($0) }
        }
        switch projections[hostID]?.checkedTerminalStop(
            for: agent.agent.paneID, keepingTo: pin,
            live: { [weak self] in self?.projections[hostID] }
        ) {
        case .interrupt(let interrupt): return flushingRebuildAfter(interrupt)
        case .keepSend: return nil
        case nil: return .terminal(forAgentKind: agent.agent.kind, pressEsc)
        }
    }

    private func flushingRebuildAfter(_ interrupt: AgentComposerInterrupt) -> AgentComposerInterrupt {
        var wrapped = interrupt
        let perform = interrupt.perform
        wrapped.perform = { [weak self] in
            let outcome = await perform()
            self?.flushScheduledRebuild()
            return outcome
        }
        return wrapped
    }

    func composerStore(for agent: ConsoleAgent) -> AgentComposerStore {
        composerSession(for: agent).composer
    }

    /// The live process's opt-in, never a saved transcript or a terminal's launch command.
    func claudePermissionLaunch(
        for agent: ConsoleAgent, corePin: TerminalCorePin
    ) async throws -> ClaudePermissionMode.Launch? {
        let projection = try projection(for: agent.hostID)
        if projection.usesProcessBoundChat {
            guard !hasLeftCore(corePin, on: agent.hostID) else { return nil }
            return try await projection.claudePermissionLaunch(paneID: agent.agent.paneID)
        }
        let info = try await projection.processInfo(paneID: agent.agent.paneID)
        guard let pid = ClaudePermissionMode.processID(in: info) else { return nil }
        let facts = try await projection.withHostServices {
            try await $0.readProcesses(ClaudePermissionMode.request(pid: pid))
        }
        let current = try await projection.processInfo(paneID: agent.agent.paneID)
        guard ClaudePermissionMode.processID(in: current) == pid, let process = facts[pid] else { return nil }
        return ClaudePermissionMode.Launch(pid: pid, facts: process)
    }

    /// Pending `cmux-next` `feed.list` question or permission dialog for this pane, if any.
    func pendingCmuxFeedDialog(for agent: ConsoleAgent) -> CmuxFeedDialog? {
        guard let cmux = projections[agent.hostID] as? CmuxConsoleProjection else { return nil }
        return cmux.pendingFeedDialog(for: agent.agent.paneID)
    }

    /// Sends a `feed.question.reply` or `feed.permission.reply` for a `cmux-next` dialog.
    func replyToCmuxFeedDialog(
        _ dialog: CmuxFeedDialog, on hostID: Host.ID, selections: [String]?, mode: String?
    ) async throws {
        guard let cmux = projections[hostID] as? CmuxConsoleProjection else {
            throw CmuxFailure.notConnected
        }
        let kind = dialog.isQuestion ? "question" : "permission"
        try await cmux.sendFeedReply(requestID: dialog.requestID, kind: kind, selections: selections, mode: mode)
    }

    /// The Agent's Chat (ADR 0024), made on first use and kept while the
    /// Agent and its Host entry last. Nil when the Host is not in the
    /// catalog or the program has no transcript adapter.
    func chatStore(for agent: ConsoleAgent, program: ChatProgram) -> AgentChatStore? {
        if prioritizedColdOpenAgentID != agent.id {
            prioritizeColdOpen(for: agent.id)
        }
        let capabilities = capabilities(for: agent.hostID)
        let savedChat = isSavedChat(agent.id)
        let checksAntigravity = program == .agy && capabilities.requiresBoundAntigravity
        if !savedChat, checksAntigravity, capabilities.offersChat(for: program),
           antigravityChat(for: agent.id) == .checking, let existing = chatStores[agent.id], existing.program == program
        {
            touchChatStore(agent.id)
            return existing
        }
        guard savedChat
            || (capabilities.offersChat(for: program) && (!checksAntigravity || hasBoundAntigravity(agent)))
        else { return nil }
        if let existing = chatStores[agent.id], existing.program == program {
            touchChatStore(agent.id)
            return existing
        }
        guard let hostProjection = projections[agent.hostID], let defaultAdapter = chatAdapter(program) else {
            return nil
        }
        let cmuxProjection = hostProjection as? CmuxConsoleProjection
        let acpmuxConnection = cmuxProjection?.acpmuxChatConnection(for: agent.agent.paneID)
        let adapter = acpmuxConnection != nil ? ChatTranscriptAdapter.acpmux : defaultAdapter
        let host = hostProjection.host
        let processBound = hostProjection.usesProcessBoundChat ? hostProjection : nil
        let resolvedCoreScope = processBound.flatMap {
            $0.chatCacheScope ?? (savedChat ? cachedChats.cachedCoreScope(for: agent.agent, on: host) : nil)
        }
        if processBound != nil, resolvedCoreScope == nil { return nil }
        chatStores[agent.id]?.end()
        let hostID = agent.hostID
        let paneID = agent.agent.paneID
        var files = chatHostFiles(for: hostID, agentID: agent.id)
        if let acpmuxConnection {
            files.acpmux = acpmuxConnection
        }
        if program == .amp {
            guard hostProjection is any AmpChatProjection else { return nil }
            let readOnly = capabilities.readOnlyChatPrograms.contains(.amp)
            files.amp = AmpChatConnection(pane: paneID, readOnly: readOnly) { [weak self, weak hostProjection] in
                guard let live = self?.projections[hostID], !readOnly || live === hostProjection,
                      let amp = live as? any AmpChatProjection else { throw TransportError.cancelled }
                return amp
            }
        }
        var source = AgentChatSource(
            hostID: hostID, socketLocation: host.socketLocation,
            files: files,
            agentInfo: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.liveChatAgentInfo(hostID: hostID, paneID: paneID)
            },
            cache: chatCache, adapter: adapter, fileCache: hostFileCache,
            cachedSession: { [weak self] agent in
                guard let self else { return nil }
                return await self.cachedChats.cachedSession(for: agent, on: host, coreScope: resolvedCoreScope)
            },
            processInfo: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.projection(for: hostID).processInfo(paneID: paneID)
            },
            screen: BlockedScreenIO(
                readScreen: { [weak self] in
                    guard let self else { throw TransportError.cancelled }
                    return try await self.readAgentScreen(paneID, on: hostID)
                },
                sendKeys: { [weak self] keys in
                    guard let self else { throw TransportError.cancelled }
                    try await self.sendAgentKeys(keys, to: paneID, on: hostID)
                },
                paste: { [weak self] text in
                    guard let self else { throw TransportError.cancelled }
                    try await self.pasteIntoAgent(text, paneID: paneID, on: hostID)
                }))
        source.requiresIndependentInputSession = hostProjection is RexConsoleProjection || hostProjection is CmuxConsoleProjection
        if let cmux = hostProjection as? CmuxConsoleProjection {
            source.screen = cmux.chatScreenIO(paneID)
        } else if let typing = hostProjection.checkedChatTyping(at: paneID) {
            source.screen = typing.blockedScreen
        }
        if program.pinsComposerToSession {
            source.screen.hostName = host.name
            source.screen.herdrReportsDroidSession = host.serverKind == .herdrTUI
            source.screen.droidTarget = { [weak self] in
                guard let live = await self?.projections[hostID] else { return nil }
                return try await live.chatInputTarget(paneID: paneID, program: program)
            }
        }
        if program.pinsComposerToSession, let tui = hostProjection as? HostConsoleProjection {
            source.sessionEvidence = { try await tui.droidSessionEvidence(paneID: paneID, program: program) }
        }
        if program == .codex, hostProjection is HostConsoleProjection {
            let agentID = agent.id
            source.isSavedChat = { [weak self] in
                self?.isSavedChat(agentID) ?? false
            }
            source.codexThreadHold = { [weak self] in
                guard let self else { throw TransportError.cancelled }
                guard !(await self.isSavedChat(agentID)),
                    let tui = try await self.projection(for: hostID) as? HostConsoleProjection
                else { return nil }
                return try await tui.codexThreadHold(paneID: paneID)
            }
        }
        if let processBound {
            source.processInfo = nil
            source.coreScope = resolvedCoreScope
            source.sessionEvidence = { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.checkChatSession(paneID: paneID, program: program, on: hostID)
            }
            source.picks = chatPicks(paneID: paneID, program: program, on: hostID, scope: resolvedCoreScope)
            source.onProcessSessionBound = { [weak self] session, scope in
                guard let self, let projection = self.projections[hostID],
                    projection.usesProcessBoundChat,
                    self.hostPlatforms[hostID] == .posix,
                    let snapshot = projection.agentsByPane[paneID]
                else { return }
                let fresh = Agent(
                    terminalID: snapshot.agent.terminalID,
                    kind: snapshot.agent.kind,
                    title: snapshot.agent.title,
                    status: snapshot.agent.status,
                    workspaceID: snapshot.agent.workspaceID,
                    tabID: snapshot.agent.tabID,
                    paneID: snapshot.agent.paneID,
                    cwd: snapshot.agent.cwd,
                    revision: snapshot.agent.revision,
                    name: snapshot.agent.name,
                    terminalTitle: snapshot.agent.terminalTitle,
                    terminalTitleStripped: snapshot.agent.terminalTitleStripped,
                    paneTitle: snapshot.agent.paneTitle,
                    agentSession: session,
                    tokens: snapshot.agent.tokens,
                    stateLabels: snapshot.agent.stateLabels,
                    stateChangeSeq: snapshot.agent.stateChangeSeq,
                    foregroundCwd: snapshot.agent.foregroundCwd)
                let resolvedTitle =
                    self.agyTitles.knownTitle(for: fresh, id: agent.id)
                    ?? (self.agyTitles.hasResolvedState(for: snapshot)
                        ? nil
                        : self.cachedChats.cachedConversationTitle(for: fresh, on: projection.host))
                let cachedFresh = resolvedTitle.map(fresh.applyingConversationTitle) ?? fresh
                self.cachedChats.confirm(
                    cachedFresh, for: snapshot, conversationTitle: resolvedTitle,
                    coreScope: scope ?? projection.chatCacheScope, on: projection.host)
            }
            chatSessionEventRevisions[agent.id] = processBound.sessionEventRevision(of: paneID)
        }
        if program == .agy, capabilities.requiresBoundAntigravity {
            source.picks = nil
            // Plain messages use RexComposerSend. A dialog or background
            // action must never acquire an unchecked screen writer.
            source.stopScreen = source.screen
            let readScreen = source.screen.readScreen
            source.screen = .unavailable
            source.screen.readScreen = readScreen
        }
        if let amp = files.amp {
            if amp.isReadOnly { source.screen = .unavailable }
            source.picks = nil
            source.sessionEvidence = { try await amp.evidence() }
        }
        if files.acpmux != nil {
            source.screen = .unavailable
            source.picks = nil
        }
        if !capabilities.readOnlyChatPrograms.contains(program),
           !(program == .agy && capabilities.requiresBoundAntigravity),
           files.amp?.isReadOnly != true
        {
            let trustAgentID = agent.id
            source.screen.autoTrustDirectory = { [weak self] in
                self?.autoTrustDirectory(for: trustAgentID)
            }
            source.screen.onAutoTrusted = { [weak self] in
                self?.clearAutoTrustDirectory(for: trustAgentID)
            }
        }
        if program == .agy {
            if !capabilities.requiresBoundAntigravity, !capabilities.readOnlyChatPrograms.contains(.agy) {
                source.screen.agyProjectAllowContext = { [weak self] in
                    self?.agyProjectContext(hostID: hostID, paneID: paneID)
                }
                source.screen.saveAgyProjectPermissionRules = { [weak self] rules, context in
                    guard let self else { throw TransportError.cancelled }
                    return try await self.saveAgyProjectPermissionRules(rules, context: context, on: hostID)
                }
                source.screen.onAgyProjectRulesSaved = { [weak self] target in
                    self?.scheduleAgyProjectWrapperPromptCheck(hostID: hostID, target: target)
                }
            }
            source.onAgyConversationBound = { [weak self] root, rootID in
                guard let self, let projection = self.projections[hostID],
                    let current = projection.agentsByPane[paneID] ?? projection.departedAgentsByPane[paneID]
                else { return }
                // Ignore a binding reported by a Chat store whose `agentSession`
                // has not yet caught up with a newer snapshot on the projection,
                // so the previous conversation never aliases the new session id.
                if let chat = self.chatStores[agent.id],
                    chat.agent.agentSession != current.agent.agentSession
                {
                    return
                }
                self.agyTitles.noteChatBinding(
                    for: agent.id, agent: current.agent,
                    generation: projection.transportGeneration,
                    root: root, rootID: rootID)
                self.reconcileAgyAnnotationTitles()
            }
        }
        if program.promotesBackgroundWorkToWorking {
            // No Host says this, so a rebuild scoped to one finds nothing new.
            source.onRunningBackgroundWorkChanged = { [weak self] _ in
                guard let self, !self.isRebuilding else { return }
                self.scheduleRebuild()
            }
        }
        let previousRecordAnswer = source.screen.recordAnswer
        let answeredAgentID = agent.id
        source.screen.recordAnswer = { [weak self] kind in
            if kind != .unknown {
                await MainActor.run {
                    self?.actionQueue.markExternallyAnswered(answeredAgentID)
                }
            }
            await previousRecordAnswer?(kind)
        }
        source.onDidBecomeVisible = { [weak self] in
            guard let self else { return }
            self.prioritizeColdOpen(for: agent.id)
            self.touchChatStore(agent.id)
            self.pruneHiddenChatStores(limit: self.maximumHiddenChatStores)
            self.preemptBackgroundPrefetchForVisibleChat(agent.id)
        }
        source.onDidBecomeHidden = { [weak self] in
            guard let self else { return }
            self.pruneHiddenChatStores(limit: self.maximumHiddenChatStores)
        }
        source.onWillPerformVisibleRead = { [weak self] in
            self?.preemptBackgroundPrefetchForVisibleChat(agent.id)
        }
        source.onDidFinishVisibleRead = { [weak self] in
            self?.notifyForegroundChatLoadStateChanged(on: hostID)
        }
        source.yieldToVisibleChat = { [weak self] in
            await self?.yieldToForegroundChatLoad(on: hostID)
        }
        source.hasVisibleChatOnHost = { [weak self] in
            self?.hasVisibleChat(on: hostID) == true
        }
        if program == .claude || program == .agy || program == .codex || program == .omp {
            source.projectedTranscriptClient = { [weak self] in
                self?.projectedTranscriptClient(for: hostID)
            }
            source.resolveProjectedTranscriptClient = { [weak self] in
                await self?.resolveProjectedTranscriptClient(for: hostID)
            }
        }
        if program == .agy {
            source.projectedSwarm = { [weak self] brainDir, afterRev in
                guard let self, let client = await self.resolveProjectedTranscriptClient(for: hostID) else {
                    return nil
                }
                return try await AgySwarmFollower.projectedFetcher(using: client)(brainDir, afterRev)
            }
        }
        let rawAgent =
            projections[hostID]?.agentsByPane[paneID].map { applyingAgyAnnotationTitle(to: $0).agent }
            ?? agent.agent
        let store = AgentChatStore(
            agentID: agent.id, agent: rawAgent, program: program, source: source,
            dismissedLaunchNotices: dismissedLaunchNotices, timing: chatTiming, now: chatNow)
        let sourceAgentID = agent.id
        store.blocked.nextBlocked = { [weak self] in
            guard let self else { return nil }
            guard let next = self.agents.first(where: { $0.id != sourceAgentID && $0.agent.status == .blocked }) else {
                return nil
            }
            let nextStore: AgentChatStore?
            if let existing = self.chatStores[next.id] {
                nextStore = existing
            } else if let nextProgram = ChatProgram(rawValue: next.agent.kind) {
                nextStore = self.chatStore(for: next, program: nextProgram)
            } else {
                nextStore = nil
            }
            guard let nextStore else { return nil }
            return BlockedJumpTarget(store: nextStore.blocked) { [weak self] in
                self?.pendingBlockedJumpAgentID = next.id
            }
        }
        if hostProjection is CmuxConsoleProjection, program == .claude {
            let id = agent.id
            store.blocked.onVisibleClaudeDialogChange = { [weak self, weak store] run in
                guard let self, let store, self.chatStores[id] === store,
                      self.visibleClaudeDialogs[id] != run else { return }
                self.visibleClaudeDialogs[id] = run
                if !self.isRebuilding { self.rebuildChatDisplayAgents() }
            }
        }
        store.hostConnectionChanged(hostStatuses[hostID] == .connected)
        if !isActive { store.suspend() }
        chatStores[agent.id] = store
        if program == .agy {
            observeVisibleAgyDialog(for: agent.id, store: store)
        }
        touchChatStore(agent.id)
        pruneHiddenChatStores(limit: maximumHiddenChatStores, excluding: agent.id)
        return store
    }

    private func touchChatStore(_ id: ConsoleAgent.ID) {
        chatStoreAccessSequence &+= 1
        chatStoreRecency[id] = chatStoreAccessSequence
    }

    private func hasInFlightSendOrPendingEcho(for id: ConsoleAgent.ID, store: AgentChatStore) -> Bool {
        if store.sendStatuses.values.contains(where: { $0 == .awaiting }) {
            return true
        }
        if let composer = composerSessions[id]?.composer {
            if composer.messages.contains(where: { $0.state == .sending }) || composer.hasPendingImages {
                return true
            }
        }
        return false
    }

    private func observeVisibleAgyDialog(for id: ConsoleAgent.ID, store: AgentChatStore) {
        let token = UUID()
        agyDialogObservationTokens[id] = token
        trackVisibleAgyDialog(for: id, store: store, token: token)
    }

    private func trackVisibleAgyDialog(for id: ConsoleAgent.ID, store: AgentChatStore, token: UUID) {
        guard agyDialogObservationTokens[id] == token, chatStores[id] === store else {
            if visibleAgyDialogs.remove(id) != nil, !isRebuilding {
                rebuildChatDisplayAgents()
            }
            return
        }
        let content = withObservationTracking {
            store.blocked.content
        } onChange: { [weak self, weak store] in
            Task { @MainActor in
                guard let self, let store else { return }
                self.trackVisibleAgyDialog(for: id, store: store, token: token)
            }
        }
        let showsDialog: Bool
        switch content {
        case .card, .generic:
            showsDialog = true
        case .unreadable, .none:
            showsDialog = false
        }
        let changed: Bool
        if showsDialog {
            changed = visibleAgyDialogs.insert(id).inserted
        } else {
            changed = visibleAgyDialogs.remove(id) != nil
        }
        if changed, !isRebuilding {
            rebuildChatDisplayAgents()
        }
    }

    struct HiddenChatStoreCandidate: Equatable, Sendable {
        let id: ConsoleAgent.ID
        let isHardProtected: Bool
        let isSoftProtected: Bool
        let isBacklog: Bool
        let recency: UInt64
    }

    nonisolated static func hiddenChatStoreIDsToEvict(
        candidates: [HiddenChatStoreCandidate],
        limit: Int,
        hardLimit: Int
    ) -> [ConsoleAgent.ID] {
        let regularCap = max(0, min(limit, hardLimit))
        let totalCap = max(0, hardLimit)
        let eligible = candidates
            .filter { !$0.isHardProtected }
            .sorted { lhs, rhs in
                if lhs.isBacklog != rhs.isBacklog { return !lhs.isBacklog }
                return lhs.recency < rhs.recency
            }
        let regular = eligible.filter { !$0.isSoftProtected }
        let softProtected = eligible.filter(\.isSoftProtected)
        let softBudget = max(0, totalCap - min(regular.count, regularCap))
        return Array(regular.prefix(max(0, regular.count - regularCap)).map(\.id))
            + Array(softProtected.prefix(max(0, softProtected.count - softBudget)).map(\.id))
    }

    private func shedHiddenChatStore(_ id: ConsoleAgent.ID, store: AgentChatStore) {
        chatStores[id] = nil
        if chatPrefetchActiveAgent[id.hostID] == id {
            chatPrefetchActiveAgent[id.hostID] = nil
        }
        visibleClaudeDialogs[id] = nil
        visibleAgyDialogs.remove(id)
        agyDialogObservationTokens[id] = nil
        if store.hasRunningBackgroundWork { scheduleRebuild() }
        chatStoreRecency[id] = nil
        chatSessionEventRevisions[id] = nil
        store.end()
        store.shedInactiveMemory()
    }

    private func pruneHiddenChatStores(
        limit: Int,
        hardLimit: Int? = nil,
        evictsActivePrefetch: Bool = false,
        excluding excludedID: ConsoleAgent.ID? = nil
    ) {
        let shownIDs = Set(agentViewers.values.map(\.agent))
        let backlogIDs = Set(actionQueue.items.map(\.id))
        let effectiveHardLimit = hardLimit ?? max(limit, Self.defaultHardMaximumHiddenChatStores)
        let candidates = chatStores.map { id, store in
            let isActivePrefetch = chatPrefetchActiveAgent[id.hostID] == id
            let isHardProtected = id == excludedID
                || store.isVisible
                || shownIDs.contains(id)
                || hasInFlightSendOrPendingEcho(for: id, store: store)
                || (!evictsActivePrefetch && isActivePrefetch)
            let isSoftProtected = store.hasRunningBackgroundWork
            return HiddenChatStoreCandidate(
                id: id,
                isHardProtected: isHardProtected,
                isSoftProtected: isSoftProtected,
                isBacklog: backlogIDs.contains(id),
                recency: chatStoreRecency[id] ?? 0)
        }
        for id in Self.hiddenChatStoreIDsToEvict(
            candidates: candidates,
            limit: limit,
            hardLimit: effectiveHardLimit
        ) {
            if let store = chatStores[id] {
                shedHiddenChatStore(id, store: store)
            }
        }
    }

    private func acquireChatPrefetchSlot() async -> UUID? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isActive {
                    continuation.resume(returning: nil)
                } else if activeChatPrefetchSlots.count < Self.maximumConcurrentChatPrefetches {
                    activeChatPrefetchSlots.insert(waiterID)
                    continuation.resume(returning: waiterID)
                } else {
                    chatPrefetchSlotWaiters.append((id: waiterID, continuation: continuation))
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancelChatPrefetchSlotWaiter(waiterID)
            }
        }
    }

    private func cancelChatPrefetchSlotWaiter(_ waiterID: UUID) {
        guard let index = chatPrefetchSlotWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = chatPrefetchSlotWaiters.remove(at: index)
        waiter.continuation.resume(returning: nil)
    }

    private func cancelAllChatPrefetchSlotWaiters() {
        let waiters = chatPrefetchSlotWaiters
        chatPrefetchSlotWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: nil)
        }
    }

    private func releaseChatPrefetchSlot(_ token: UUID) {
        guard activeChatPrefetchSlots.remove(token) != nil else { return }
        while activeChatPrefetchSlots.count < Self.maximumConcurrentChatPrefetches,
              !chatPrefetchSlotWaiters.isEmpty
        {
            let next = chatPrefetchSlotWaiters.removeFirst()
            activeChatPrefetchSlots.insert(next.id)
            next.continuation.resume(returning: next.id)
        }
    }

    // MARK: - Cold-Open Prioritization & Fast-Open Tail Cache

    /// Prioritizes restoring `agentID`'s Host directory and tail cache ahead of
    /// background host restores so tapping a notification or row opens immediately.
    func prioritizeColdOpen(for agentID: ConsoleAgent.ID) {
        prioritizedColdOpenAgentID = agentID
        cachedChats.prioritize(hostID: agentID.hostID)
    }

    func projectedTranscriptClient(for hostID: Host.ID) -> ProjectedTranscriptClient? {
        if let existing = projectedTranscriptClients[hostID] {
            return existing
        }
        guard let host = projections[hostID]?.host ?? catalogHost(hostID),
              let created = makeProjectedTranscriptClient?(host)
        else { return nil }
        projectedTranscriptClients[hostID] = created
        return created
    }

    func setProjectedTranscriptClient(_ client: ProjectedTranscriptClient?, for hostID: Host.ID) {
        projectedTranscriptClients[hostID] = client
    }

    func projectedSwarmFetcher(
        for hostID: Host.ID
    ) -> (@Sendable (_ brainDir: String, _ afterRev: Int) async throws -> ProjectedSwarmResponse?)? {
        guard let client = projectedTranscriptClient(for: hostID) else { return nil }
        return AgySwarmFollower.projectedFetcher(using: client)
    }

    private static let minimumTranscriptIndexHelperVersion = PluginVersion(0, 5, 24)

    func resolveProjectedTranscriptClient(for hostID: Host.ID) async -> ProjectedTranscriptClient? {
        if let existing = projectedTranscriptClient(for: hostID) {
            return existing
        }
        if let inflight = projectedTranscriptClientTasks[hostID] {
            return await inflight.task.value
        }
        guard let host = projections[hostID]?.host ?? catalogHost(hostID),
            hostPlatforms[hostID] != .nativeWindows
        else { return nil }

        let token = UUID()
        let task = Task<ProjectedTranscriptClient?, Never> { [weak self] in
            guard let self else { return nil }
            guard await self.liveTranscriptIndexSocketHost(for: hostID) != nil else { return nil }
            guard let reading = try? await self.withNotificationFiles(for: hostID, { files in
                try await files.readHostHelper()
            }),
                reading.unsupportedPlatform == nil,
                let layout = reading.layout
            else { return nil }

            let helperVersion: PluginVersion?
            switch reading.integrity {
            case .intact(let version), .newer(let version): helperVersion = version
            case .absent, .damaged: helperVersion = nil
            }
            guard let helperVersion, helperVersion >= Self.minimumTranscriptIndexHelperVersion else {
                return nil
            }

            let socketPath = layout.file(named: "transcript-index.sock")
            let pool = TranscriptIndexChannelPool()
            let client = ProjectedTranscriptClient(
                transport: .httpOverSocketBridge(keepAlive: true) { [weak self] requestData, timeout in
                    guard let self,
                        let bridge = await self.liveTranscriptIndexSocketHost(for: hostID)
                    else {
                        throw TransportError.sshUnreachable(
                            detail: String(localized: "The Host is not connected."))
                    }
                    return try await pool.exchange(
                        requestData, timeout: timeout, socketPath: socketPath, over: bridge)
                }
            )
            guard await client.isAvailable() else { return nil }
            if !Task.isCancelled, self.projections[hostID]?.host == host || self.catalogHost(hostID) == host {
                self.projectedTranscriptClients[hostID] = client
            }
            return client
        }
        projectedTranscriptClientTasks[hostID] = (token, task)
        let client = await task.value
        if projectedTranscriptClientTasks[hostID]?.token == token {
            projectedTranscriptClientTasks[hostID] = nil
        }
        return client
    }

    private func liveTranscriptIndexSocketHost(for hostID: Host.ID) async -> (any TranscriptIndexSocketHost)? {
        if let cmux = projections[hostID] as? CmuxConsoleProjection,
            let transport = cmux.transport,
            await transport.isConnected
        {
            return (try? await transport.resolveHostHelperHost()) as? any TranscriptIndexSocketHost
        }
        if let session = (projections[hostID] as? HerdrCoreConsoleProjection)?.session,
            let live = try? await session.withTransport({ $0 }),
            await live.isConnected
        {
            return live.hostHelperHost as? any TranscriptIndexSocketHost
        }
        if let session = (projections[hostID] as? TmuxConsoleProjection)?.session,
            let live = try? await session.withTransport({ $0 }),
            await live.isConnected
        {
            return live.hostHelperHost as? any TranscriptIndexSocketHost
        }
        if let session = (projections[hostID] as? RexConsoleProjection)?.session,
            let helperHost = (try? await session.withConnection({ connection -> (any HostHelperHost)? in
                guard await connection.transport.isConnected else { return nil }
                return connection.transport.hostHelperHost
            })) ?? nil
        {
            return helperHost as? any TranscriptIndexSocketHost
        }
        if let tui = projections[hostID] as? HostConsoleProjection {
            return try? await tui.withNotificationTransport { transport in
                transport as? any TranscriptIndexSocketHost
            }
        }
        return nil
    }

    nonisolated private static func performTranscriptIndexSocketRequest(
        _ requestData: Data,
        socketPath: String,
        over bridge: any TranscriptIndexSocketHost
    ) async throws -> Data {
        let channel = try await bridge.openTranscriptIndexChannel(socketPath: socketPath)
        do {
            try await channel.write(requestData, timeout: .seconds(10))
            var responseData = Data()
            while true {
                guard let chunk = try await channel.read(maximumBytes: 64 * 1024, timeout: .seconds(10)),
                    !chunk.isEmpty
                else { break }
                responseData.append(chunk)
                if ProjectedTranscriptClient.isCompleteHTTP1Response(responseData) {
                    break
                }
            }
            try? await channel.close(timeout: .seconds(2))
            return responseData
        } catch {
            try? await channel.close(timeout: .seconds(2))
            throw error
        }
    }

    func fastOpenTailSnapshot(for agentID: ConsoleAgent.ID) -> ProjectedTailResponse? {
        guard let hit = fastOpenTailCache[agentID] else { return nil }
        fastOpenTailOrder.removeAll { $0 == agentID }
        fastOpenTailOrder.append(agentID)
        return hit
    }

    func recordFastOpenTailSnapshot(_ tail: ProjectedTailResponse, for agentID: ConsoleAgent.ID) {
        fastOpenTailCache[agentID] = tail
        fastOpenTailOrder.removeAll { $0 == agentID }
        fastOpenTailOrder.append(agentID)
        while fastOpenTailOrder.count > Self.maximumFastOpenTailEntries {
            let evicted = fastOpenTailOrder.removeFirst()
            fastOpenTailCache[evicted] = nil
        }
    }

    func loadFastOpenTail(
        for agentID: ConsoleAgent.ID,
        transcriptPath: String,
        limit: Int = 50
    ) async -> ProjectedTailResponse? {
        prioritizeColdOpen(for: agentID)
        if let client = projectedTranscriptClient(for: agentID.hostID),
           let tail = await client.tailIfAvailable(path: transcriptPath, limit: limit)
        {
            recordFastOpenTailSnapshot(tail, for: agentID)
            return tail
        }
        return fastOpenTailSnapshot(for: agentID)
    }

    private func clearFastOpenTailCache(for hostID: Host.ID) {
        let keys = fastOpenTailCache.keys.filter { $0.hostID == hostID }
        for key in keys {
            fastOpenTailCache[key] = nil
        }
        fastOpenTailOrder.removeAll { $0.hostID == hostID }
    }

    /// Chat's Stop for this Agent (ADR 0024). On a herdr-core Template's Terminal
    /// it presses the Template's stop key (ADR 0035).
    func chatStopPlan(for agent: ConsoleAgent, program: ChatProgram) -> ChatStopPlan {
        let plan = ChatStopPlan.standard(for: program)
        guard program != .devin, let core = projections[agent.hostID] as? HerdrCoreConsoleProjection,
            let stopKey = core.terminalRecord(at: agent.agent.paneID)?.stop
        else { return plan }
        return plan.pressing(templateStopKey: stopKey)
    }

    /// Chat's Stop interrupt for this Agent, keeping to `corePin`.
    func chatInterrupt(
        for agent: ConsoleAgent,
        program: ChatProgram,
        keepingTo corePin: TerminalCorePin,
        context: @escaping @MainActor () async throws -> ChatStopContext,
        agentKeys: ChatAgentKeysStore,
        followThrough: (@MainActor () -> ChatStopFollowThrough?)? = nil
    ) -> AgentComposerInterrupt {
        let hostID = agent.hostID
        let unverified: ChatStopVerification = { false }
        let verification: ChatStopVerification?
        if projections[hostID] is RexConsoleProjection {
            verification = chatStores[agent.id]?.rexStopVerification() ?? unverified
        } else if program.pinsComposerToSession {
            verification = chatStores[agent.id]?.droidStopVerification() ?? unverified
        } else if projections[hostID]?.usesProcessBoundChat == true {
            verification = chatStores[agent.id]?.processBoundStopVerification()
        } else {
            verification = nil
        }
        if let stop = projections[hostID]?.checkedChatStop(
            for: agent.agent.paneID,
            program: program,
            keepingTo: corePin,
            agentKeys: agentKeys,
            followThrough: followThrough,
            confirmTarget: verification,
            live: { [weak self] in self?.projections[hostID] })
        {
            return flushingRebuildAfter(stop)
        }
        return chatStopPlan(for: agent, program: program).composerInterrupt(
            context: context, agentKeys: agentKeys, followThrough: followThrough, confirmTarget: verification)
    }

    /// A confirmation is an action a detail takes on an address, so it keeps to the
    /// detail's core (ADR 0031).
    private func chatPicks(paneID: String, program: ChatProgram, on hostID: Host.ID, scope: String?) -> ChatPickIO {
        ChatPickIO(
            list: { [weak self] pin in
                guard let self, let projection = self.projections[hostID], projection.usesProcessBoundChat else {
                    throw TransportError.cancelled
                }
                guard !self.hasLeftCore(pin, on: hostID) else { throw self.leftCoreError(on: hostID) }
                return try await projection.chatCandidates(paneID: paneID, program: program)
            },
            confirm: { [weak self] candidate, list, pin in
                guard let self, let projection = self.projections[hostID], projection.usesProcessBoundChat else {
                    throw TransportError.cancelled
                }
                guard !self.hasLeftCore(pin, on: hostID) else { throw self.leftCoreError(on: hostID) }
                try await projection.writeChatPick(candidate, of: list, paneID: paneID)
            },
            drop: { [weak self] in
                guard let projection = self?.projections[hostID], projection.usesProcessBoundChat else { return }
                projection.dropChatPick(paneID: paneID, scope: scope, program: program)
            },
            cannotTell: { [weak self] in
                guard let projection = self?.projections[hostID], projection.usesProcessBoundChat else {
                    return .cannotTellSession(program)
                }
                return projection.chatCannotTell(program)
            })
    }

    private func checkChatSession(
        paneID: String, program: ChatProgram, on hostID: Host.ID
    ) async throws -> ChatSessionEvidence {
        guard let projection = projections[hostID], projection.usesProcessBoundChat else {
            throw TransportError.cancelled
        }
        return try await projection.checkChatSession(paneID: paneID, program: program)
    }

    nonisolated static let backgroundPrefetchReadChunk = 1 << 20

    private func isBackgroundPrefetchRead(for agentID: ConsoleAgent.ID, on hostID: Host.ID) -> Bool {
        chatPrefetchActiveAgent[hostID] == agentID && chatStores[agentID]?.isVisible != true
    }

    /// Chat's transcript reads and store queries on the Host's live
    /// connection, resolved on every call like `sessionFileReader(for:)`.
    func chatHostFiles(for hostID: Host.ID, agentID: ConsoleAgent.ID? = nil) -> ChatHostFiles {
        ChatHostFiles(
            status: { [weak self] path in
                try Task.checkCancellation()
                guard let self else { throw TransportError.cancelled }
                return try await liveChatHostFiles(for: hostID).status(path)
            },
            list: { [weak self] request in
                try Task.checkCancellation()
                guard let self else { throw TransportError.cancelled }
                return try await liveChatHostFiles(for: hostID).list(request)
            },
            read: { [weak self] range in
                try Task.checkCancellation()
                guard let self else { throw TransportError.cancelled }
                var boundedRange = range
                if let agentID,
                    boundedRange.maxBytes > Self.backgroundPrefetchReadChunk,
                    await self.isBackgroundPrefetchRead(for: agentID, on: hostID)
                {
                    boundedRange = RemoteFileRange(
                        path: range.path,
                        offset: range.offset,
                        maxBytes: Self.backgroundPrefetchReadChunk)
                }
                return try await liveChatHostFiles(for: hostID).read(boundedRange)
            },
            home: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await liveChatHostFiles(for: hostID).home()
            },
            queryDevin: { [weak self] query in
                guard let self, let read = try await liveChatHostFiles(for: hostID).queryDevin else { throw TransportError.cancelled }
                return try await read(query)
            },
            queryOpenCode: { [weak self] query in
                guard let self else { throw TransportError.cancelled }
                guard let queryOpenCode = try await liveChatHostFiles(for: hostID).queryOpenCode else {
                    throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat"))
                }
                return try await queryOpenCode(query)
            },
            accountDirectories: { [weak self] kind in
                guard let self else { throw TransportError.cancelled }
                return try await self.cachedAccountDirectories(for: kind, on: hostID)
            },
            retrySFTP: { [weak self] in
                guard let host = self?.projections[hostID]?.host else { return }
                HostSFTPRefusals.shared.refusal(for: HostMachine.Connection(host)).forget()
            })
    }

    private func liveChatHostFiles(for hostID: Host.ID) throws -> ChatHostFiles {
        try projection(for: hostID).chatHostFiles()
    }

    private static let accountDirectoriesCacheTTL: Duration = .seconds(60)

    private func invalidateCachedAccountDirectories(on hostID: Host.ID) {
        accountDirectoriesRevisions[hostID, default: 0] &+= 1
        accountDirectoriesCache = accountDirectoriesCache.filter { $0.key.hostID != hostID }
        accountDirectoriesInFlight = accountDirectoriesInFlight.filter { $0.key.hostID != hostID }
    }

    private func cachedAccountDirectories(
        for kind: SupportedAgentKind, on hostID: Host.ID
    ) async throws -> [String] {
        let generation = try projection(for: hostID).transportGeneration
        let revision = accountDirectoriesRevisions[hostID, default: 0]
        let key = AccountDirectoriesCacheKey(
            hostID: hostID, generation: generation, revision: revision, kind: kind)
        accountDirectoriesCache = accountDirectoriesCache.filter {
            $0.key.hostID != hostID || ($0.key.generation == generation && $0.key.revision == revision)
        }
        if let hit = accountDirectoriesCache[key],
            ContinuousClock.now - hit.loadedAt < Self.accountDirectoriesCacheTTL
        {
            return hit.directories
        }
        if let inFlight = accountDirectoriesInFlight[key] {
            let directories = try await inFlight.value
            try Task.checkCancellation()
            return directories
        }
        let task = Task<[String], any Error> { [weak self] in
            guard let self else { throw TransportError.cancelled }
            return try await self.liveChatHostFiles(for: hostID).accountDirectories(kind)
        }
        accountDirectoriesInFlight[key] = task
        defer {
            if accountDirectoriesInFlight[key] != nil {
                accountDirectoriesInFlight[key] = nil
            }
        }
        let directories = try await task.value
        try Task.checkCancellation()
        if projections[hostID]?.transportGeneration == generation,
            accountDirectoriesRevisions[hostID, default: 0] == revision
        {
            accountDirectoriesCache[key] = (directories, ContinuousClock.now)
        }
        return directories
    }

    func hasVisibleChat(on hostID: Host.ID) -> Bool {
        chatStores.contains { $0.key.hostID == hostID && $0.value.isVisible }
    }

    func hasForegroundChatInitialLoad(on hostID: Host.ID) -> Bool {
        chatStores.contains {
            $0.key.hostID == hostID
                && ($0.value.isPerformingForegroundInitialLoad || $0.value.isPerformingVisibleStep)
        }
    }

    nonisolated static let foregroundChatLoadYieldCap: Duration = .seconds(60)

    func yieldToForegroundChatLoad(
        on hostID: Host.ID,
        maximumWait: Duration = foregroundChatLoadYieldCap
    ) async {
        guard !Task.isCancelled, isActive, hasForegroundChatInitialLoad(on: hostID) else { return }
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: maximumWait)
            guard !Task.isCancelled else { return }
            self?.resumeForegroundChatLoadWaiter(waiterID, on: hostID)
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled, isActive, hasForegroundChatInitialLoad(on: hostID) else {
                    continuation.resume()
                    return
                }
                foregroundChatLoadWaiters[hostID, default: [:]][waiterID] = continuation
                armForegroundChatLoadObserver(on: hostID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeForegroundChatLoadWaiter(waiterID, on: hostID)
            }
        }
    }

    func notifyForegroundChatLoadStateChanged(on hostID: Host.ID) {
        guard foregroundChatLoadWaiters[hostID]?.isEmpty == false else { return }
        if !isActive || !hasForegroundChatInitialLoad(on: hostID) {
            resumeAllForegroundChatLoadWaiters(on: hostID)
        } else {
            armForegroundChatLoadObserver(on: hostID)
        }
    }

    private func armForegroundChatLoadObserver(on hostID: Host.ID) {
        guard foregroundChatLoadWaiters[hostID]?.isEmpty == false else { return }
        let watch = foregroundChatLoadWatches[hostID] ?? ForegroundChatLoadWatch()
        foregroundChatLoadWatches[hostID] = watch
        guard !watch.isArmed else { return }
        let stillLoading = watch.arm(
            loading: { [weak self] in
                guard let self else { return false }
                var loading = false
                for (id, store) in self.chatStores where id.hostID == hostID {
                    if store.isPerformingForegroundInitialLoad || store.isPerformingVisibleStep { loading = true }
                }
                return loading
            },
            pollsWhileLoading: { false },
            changed: { [weak self] in self?.notifyForegroundChatLoadStateChanged(on: hostID) })
        if !stillLoading || !isActive {
            resumeAllForegroundChatLoadWaiters(on: hostID)
        }
    }

    private func disarmForegroundChatLoadObserver(on hostID: Host.ID) {
        foregroundChatLoadWatches.removeValue(forKey: hostID)?.disarm()
    }

    private func resumeForegroundChatLoadWaiter(_ waiterID: UUID, on hostID: Host.ID) {
        guard let continuation = foregroundChatLoadWaiters[hostID]?.removeValue(forKey: waiterID) else { return }
        if foregroundChatLoadWaiters[hostID]?.isEmpty == true {
            foregroundChatLoadWaiters[hostID] = nil
            disarmForegroundChatLoadObserver(on: hostID)
        }
        continuation.resume()
    }

    private func resumeAllForegroundChatLoadWaiters(on hostID: Host.ID) {
        disarmForegroundChatLoadObserver(on: hostID)
        guard let waiters = foregroundChatLoadWaiters.removeValue(forKey: hostID) else { return }
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private func resumeAllForegroundChatLoadWaiters() {
        for watch in foregroundChatLoadWatches.values { watch.disarm() }
        foregroundChatLoadWatches.removeAll()
        let allWaiters = foregroundChatLoadWaiters
        foregroundChatLoadWaiters.removeAll()
        for waiters in allWaiters.values {
            for continuation in waiters.values {
                continuation.resume()
            }
        }
    }

    /// Cancels an in-flight background `prefetch()` of another Agent on the
    /// same Host when a Chat opens on screen or performs a visible read and
    /// needs the SFTP channel immediately, resuming background prefetches once
    /// foreground work settles.
    private func preemptBackgroundPrefetchForVisibleChat(_ visibleAgentID: ConsoleAgent.ID) {
        let hostID = visibleAgentID.hostID
        guard let chat = chatStores[visibleAgentID],
            chat.isPerformingForegroundInitialLoad || chat.isPerformingVisibleStep
        else { return }
        var preemptedPrefetch = false
        if let runningTask = chatPrefetchTasks[hostID],
            let activePrefetch = chatPrefetchActiveAgent[hostID],
            activePrefetch != visibleAgentID
        {
            runningTask.cancel()
            chatPrefetchTasks[hostID] = nil
            chatPrefetchActiveAgent[hostID] = nil
            chatPrefetched[activePrefetch] = nil
            preemptedPrefetch = true
        }
        let preemptedAgyTitles =
            chat.isPerformingForegroundInitialLoad ? agyTitles.cancelInFlight(on: hostID) : false
        guard preemptedPrefetch || preemptedAgyTitles else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.yieldToForegroundChatLoad(on: hostID)
            guard self.isActive else { return }
            if preemptedPrefetch {
            self.reconcileChatPrefetches(self.projections[hostID].map { [$0] } ?? [])
        }
            if preemptedAgyTitles { self.reconcileAgyAnnotationTitles() }
        }
    }

    private func liveChatAgentInfo(hostID: Host.ID, paneID: String) async throws -> Agent {
        let origin = try projection(for: hostID)
        let generation = origin.transportGeneration
        let snapshot = origin.agentsByPane[paneID]
        let fresh = try await origin.agentInfo(paneID: paneID)
        guard projections[hostID] === origin, origin.transportGeneration == generation,
            !origin.isAwaitingSnapshot else { throw TransportError.cancelled }
        let agentID = ConsoleAgent.ID(hostID: hostID, paneID: paneID)
        let defersUncachedAgyLocate =
            chatStores[agentID]?.isPerformingForegroundInitialLoad == true
            && !agyTitles.hasCachedResolution(for: fresh, paneID: paneID, on: hostID, generation: generation)
        var snapshotRowForAgy = snapshot
        snapshotRowForAgy?.agent = fresh
        let skipsSteadyIdleAgyRecheck =
            snapshotRowForAgy.map { row in
                fresh.kind == ChatProgram.agy.rawValue
                    && fresh.agentSession != nil
                    && fresh.agentSession == snapshot?.agent.agentSession
                    && agyTitles.hasResolvedState(for: row)
                    && titleRenamesInFlight[agentID] == nil
            } ?? false
        let enriched: Agent
        if defersUncachedAgyLocate {
            enriched = fresh
        } else if skipsSteadyIdleAgyRecheck {
            enriched =
                agyTitles.knownTitle(for: fresh, id: agentID).map(fresh.applyingConversationTitle)
                ?? (snapshotRowForAgy.map(agyTitles.isKnownUntitled) == true
                    ? fresh.clearingUntrackedConversationTitle()
                    : fresh)
        } else {
            enriched = await readAgyTitleForRename(
                fresh: fresh, paneID: paneID, hostID: hostID, generation: generation)
        }
        guard projections[hostID] === origin, origin.transportGeneration == generation,
            !origin.isAwaitingSnapshot else { throw TransportError.cancelled }
        if hostPlatforms[hostID] == .posix, let snapshot,
            origin.agentsByPane[paneID]?.agent.agentSession == snapshot.agent.agentSession,
            origin.agentsByPane[paneID]?.agent.terminalID == snapshot.agent.terminalID,
            origin.agentsByPane[paneID]?.agent.workspaceID == snapshot.agent.workspaceID,
            origin.agentsByPane[paneID]?.agent.tabID == snapshot.agent.tabID {
            var freshRow = snapshot
            freshRow.agent = fresh
            let resolvedTitle =
                agyTitles.knownTitle(for: fresh, id: agentID)
                ?? (agyTitles.hasResolvedState(for: freshRow)
                    ? nil
                    : cachedChats.cachedConversationTitle(for: fresh, on: origin.host))
            let cachedFresh = resolvedTitle.map(fresh.applyingConversationTitle) ?? fresh
            cachedChats.confirm(
                cachedFresh, for: snapshot, conversationTitle: resolvedTitle, on: origin.host)
            if defersUncachedAgyLocate {
                return cachedFresh
            }
        }
        return enriched
    }

    /// A latest-value view of the existing `pane.agent_status_changed`
    /// subscription for one Agent. Composer consumes it for delivery
    /// transitions without opening another event channel.
    func agentStatusUpdates(for id: ConsoleAgent.ID) -> AsyncStream<AgentStatusUpdate> {
        let observerID = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: AgentStatusUpdate.self, bufferingPolicy: .bufferingNewest(1))
        agentStatusObservers[id, default: [:]][observerID] = continuation
        let initial = agentStatusUpdate(for: id, agent: agents.first(where: { $0.id == id }))
        lastPublishedAgentStatuses[id] = initial
        continuation.yield(initial)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.removeAgentStatusObserver(observerID, for: id)
            }
        }
        return stream
    }

    @discardableResult
    func startAgent(
        _ request: AgentLaunchRequest,
        on hostID: Host.ID,
        recordAutoTrust: Bool = true
    ) async throws -> Agent {
        let request = DevinSession.localLaunch(request, platform: hostPlatforms[hostID])
        let agent = try await projection(for: hostID).startAgent(request)
        if recordAutoTrust {
            let workspaceDirectory = request.workspaceID.flatMap { workspaceID in
                workspaces(for: hostID).first(where: { $0.id == workspaceID })?.launchDirectory
            }
            recordLaunchedTrustDirectory(
                request.cwd ?? (agent.cwd.isEmpty ? workspaceDirectory : agent.cwd),
                for: ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID))
        }
        flushScheduledRebuild()
        return agent
    }

    func refreshTerminalInventory(on hostID: Host.ID) async {
        await projections[hostID]?.refreshTerminalInventory()
        flushScheduledRebuild()
        agyTitles.bumpRefreshEpoch(for: hostID)
        reconcileAgyAnnotationTitles()
    }

    func createShellTerminal(
        _ request: ShellTerminalCreationRequest,
        on hostID: Host.ID
    ) async throws -> ShellTerminalIdentity {
        let identity = try await projection(for: hostID).createShellTerminal(request)
        flushScheduledRebuild()
        return identity
    }

    func createShellWorkspace(
        _ workspace: NewWorkspaceSpec, tabLabel: String?, on hostID: Host.ID
    ) async throws -> ShellTerminalIdentity {
        let identity = try await projection(for: hostID).createShellWorkspace(
            workspace, tabLabel: tabLabel)
        flushScheduledRebuild()
        return identity
    }

    func recallShellTerminal(
        forWorkspaceID workspaceID: String, on hostID: Host.ID
    ) -> ShellTerminalIdentity? {
        shellTerminals[ShellTerminalKey(hostID: hostID, workspaceID: workspaceID)]
    }

    func rememberShellTerminal(
        _ identity: ShellTerminalIdentity,
        forWorkspaceID workspaceID: String,
        on hostID: Host.ID
    ) {
        shellTerminals[ShellTerminalKey(hostID: hostID, workspaceID: workspaceID)] =
            identity
    }

    func forgetShellTerminal(
        forWorkspaceID workspaceID: String, on hostID: Host.ID
    ) {
        shellTerminals[ShellTerminalKey(hostID: hostID, workspaceID: workspaceID)] = nil
    }

    func shellTerminalStillExists(
        _ identity: ShellTerminalIdentity, on hostID: Host.ID
    ) async throws -> Bool {
        try await projection(for: hostID).paneExists(identity.paneID)
    }

    @discardableResult
    func startAgentInNewWorktree(
        _ request: AgentLaunchRequest,
        worktree: WorktreeSpec,
        on hostID: Host.ID,
        recordAutoTrust: Bool = true
    ) async throws -> Agent {
        let request = DevinSession.localLaunch(request, platform: hostPlatforms[hostID])
        let agent = try await projection(for: hostID).startAgentInNewWorktree(
            request, worktree: worktree)
        if recordAutoTrust {
            recordLaunchedTrustDirectory(
                agent.cwd.isEmpty ? request.cwd : agent.cwd,
                for: ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID))
        }
        flushScheduledRebuild()
        return agent
    }

    @discardableResult
    func startAgentInNewWorkspace(
        _ request: AgentLaunchRequest,
        workspace: NewWorkspaceSpec,
        on hostID: Host.ID,
        recordAutoTrust: Bool = true
    ) async throws -> Agent {
        let request = DevinSession.localLaunch(request, platform: hostPlatforms[hostID])
        let agent = try await projection(for: hostID).startAgentInNewWorkspace(
            request, workspace: workspace)
        if recordAutoTrust {
            recordLaunchedTrustDirectory(
                workspace.directory,
                for: ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID))
        }
        flushScheduledRebuild()
        return agent
    }

    func recordLaunchedTrustDirectory(_ directory: String?, for id: ConsoleAgent.ID) {
        guard let trimmed = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        launchedTrustDirectories[id] = (trimmed, ContinuousClock.now + Self.launchedTrustTTL)
    }

    func autoTrustDirectory(for id: ConsoleAgent.ID) -> String? {
        guard let entry = launchedTrustDirectories[id] else { return nil }
        if ContinuousClock.now >= entry.expiresAt {
            launchedTrustDirectories.removeValue(forKey: id)
            return nil
        }
        return entry.directory
    }

    func clearAutoTrustDirectory(for id: ConsoleAgent.ID) {
        launchedTrustDirectories.removeValue(forKey: id)
    }

    /// Suspends until `id` is reported by its Host's sync machinery, its program
    /// has ended for good, or the timeout elapses. The new-agent flow (#12) opens the started Agent's
    /// terminal, and the row it navigates to exists only once the post-start
    /// resync lands — waiting keeps the detail column from flashing its
    /// missing-Agent placeholder over a launch that just succeeded. A row
    /// whose launch shell has not started the program yet is not reported.
    func waitForAgent(_ id: ConsoleAgent.ID, timeout: Duration = .seconds(5)) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !hasStarted(id), programExit(of: id) == nil {
            guard clock.now < deadline,
                (try? await Task.sleep(for: .milliseconds(50))) != nil
            else { return }
        }
    }

    /// Listed, and past the shell its launch runs the program through.
    private func hasStarted(_ id: ConsoleAgent.ID) -> Bool {
        agents.contains { $0.id == id } && projections[id.hostID]?.isStartingProgram(ofPane: id.paneID) != true
    }

    /// Suspends until a shell created on `hostID` is in the terminal
    /// inventory, or the timeout elapses; nil then. Creation already
    /// refreshes the inventory, so this only covers a snapshot that lands
    /// late, which would otherwise open a terminal with no row behind it.
    func waitForTerminal(
        _ identity: ShellTerminalIdentity, on hostID: Host.ID,
        timeout: Duration = .seconds(5)
    ) async -> ConsoleTerminal? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            if let terminal = terminals.first(where: {
                $0.hostID == hostID && $0.terminalID == identity.terminalID
            }) {
                return terminal
            }
            guard clock.now < deadline,
                (try? await Task.sleep(for: .milliseconds(50))) != nil
            else { return nil }
        }
    }

    private func clearAndRetireDraft(for hostID: Host.ID, paneID: String) {
        composerDrafts.clearDraft(for: hostID, paneID: paneID)
        let id = ConsoleAgent.ID(hostID: hostID, paneID: paneID)
        if let session = composerSessions.removeValue(forKey: id) {
            session.composer.retireDraft()
            session.end()
        }
    }

    /// `corePin` is a detail's: a row acts on the inventory it came from.
    func closePane(
        _ paneID: String, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws {
        guard !hasLeftCore(corePin, on: hostID) else { throw leftCoreError(on: hostID) }
        let closing = terminalIDs(of: agents.filter { $0.hostID == hostID && $0.agent.paneID == paneID })
        try await projection(for: hostID).closePane(paneID)
        clearAndRetireDraft(for: hostID, paneID: paneID)
        forgetFiles(openedBy: closing, on: hostID)
        flushScheduledRebuild()
    }

    /// Moves an Agent's or a Terminal's Pane to another Workspace of its Host
    /// and answers the id it has there, carrying its pin along. The
    /// projection's resync brings the row to its new Workspace.
    func movePane(
        _ paneID: String, on hostID: Host.ID, to destination: PaneMoveDestination,
        keepingTo instance: String? = nil, from workspace: String? = nil
    ) async throws -> String {
        if let instance, hostCores[hostID] != instance { throw leftCoreError(on: hostID) }
        if instance != nil, let workspace, terminals.first(where: { $0.hostID == hostID && $0.paneID == paneID })?.workspaceID != workspace {
            throw TransportError.malformedResponse(String(localized: "The Pane has left this Workspace."))
        }
        let movedPaneID = try await projection(for: hostID).movePane(paneID, to: destination)
        pins.movePin(hostID: hostID, from: paneID, to: movedPaneID)
        rebuild()
        return movedPaneID
    }

    /// Whether the Console row's close takes the Agent's whole tab: only
    /// when its pane is the tab's last one. Beside other panes (shells
    /// count), only the Agent's own pane closes.
    func closesTab(of agent: ConsoleAgent) -> Bool {
        agent.tabPaneCount <= 1
    }

    /// Whether the Console row's close also closes the Workspace: it takes
    /// the whole tab and that tab is the workspace's last one (shell tabs
    /// count), which herdr turns into a workspace close.
    func closesWorkspaceWithTab(of agent: ConsoleAgent) -> Bool {
        closesTab(of: agent) && agent.workspaceTabCount <= 1
    }

    /// Closes the Agent from its Console row's swipe action: its pane when
    /// the tab holds others, otherwise the whole tab. Every agent on the
    /// Host that closes with it loses its pin — a deliberate close must not
    /// leave a pin that would re-pin a herdr-reused id. The projection's
    /// resync refreshes the list.
    func closeAgent(_ agent: ConsoleAgent) async throws {
        let hostID = agent.hostID
        guard closesTab(of: agent) else {
            let paneID = agent.agent.paneID
            try await projection(for: hostID).closePane(paneID)
            clearAndRetireDraft(for: hostID, paneID: paneID)
            pins.removePin(hostID: hostID, paneID: paneID)
            forgetFiles(openedBy: [agent.agent.terminalID], on: hostID)
            rebuild()
            return
        }
        let tabID = agent.agent.tabID
        let closing = agents.filter { $0.hostID == hostID && $0.agent.tabID == tabID }
        let closingPaneIDs = Set((closing + [agent]).map(\.agent.paneID))
        let pinnedPaneIDs = closing
            .map(\.agent.paneID)
            .filter { pins.isPinned(hostID: hostID, paneID: $0) }
        try await projection(for: hostID).closeTab(tabID)
        for paneID in closingPaneIDs {
            clearAndRetireDraft(for: hostID, paneID: paneID)
        }
        for paneID in pinnedPaneIDs {
            pins.removePin(hostID: hostID, paneID: paneID)
        }
        forgetFiles(openedBy: terminalIDs(of: closing + [agent]), on: hostID)
        rebuild()
    }

    private func terminalIDs(of agents: [ConsoleAgent]) -> Set<String> {
        Set(agents.map(\.agent.terminalID))
    }

    /// Deletes the Host files these Agents (by terminal id) opened that no
    /// other Agent opened too. Only closing an Agent or removing its saved
    /// Chat forgets: one that ends on the Host leaves its copies to age out.
    private func forgetFiles(openedBy terminalIDs: Set<String>, on hostID: Host.ID) {
        guard !terminalIDs.isEmpty else { return }
        Task { [hostFileCache] in await hostFileCache.forget(openers: terminalIDs, on: hostID) }
    }

    /// What a Close Agent dialog opened now asks for.
    func closeRequest(for id: ConsoleAgent.ID) -> AgentCloseRequest {
        isSavedChat(id) ? .removeSavedChat : .closeAgent
    }

    /// Removes a saved Chat entry from this device, which needs no Host and
    /// never asks one to close anything. False, with nothing changed, once
    /// the entry is no longer saved: a Host that connected behind the
    /// confirmation lists the live Agent, which only `closeAgent` closes.
    @discardableResult
    func removeSavedChat(_ agent: ConsoleAgent) -> Bool {
        guard isSavedChat(agent.id), let host = projections[agent.hostID]?.host else { return false }
        if let store = chatStores[agent.id] {
            shedHiddenChatStore(agent.id, store: store)
        }
        cachedChats.remove(paneID: agent.agent.paneID, on: host)
        clearAndRetireDraft(for: agent.hostID, paneID: agent.agent.paneID)
        pins.removePin(hostID: agent.hostID, paneID: agent.agent.paneID)
        forgetFiles(openedBy: [agent.agent.terminalID], on: agent.hostID)
        rebuild()
        return true
    }

    /// Whether a Terminals row's close takes the shell's whole tab: only when
    /// no other pane, Agent or shell, shares it.
    func closesTab(of terminal: ConsoleTerminal) -> Bool {
        Self.closesTab(of: terminal, terminals: terminals, agents: agents)
    }

    /// Whether that close also ends the Workspace: herdr closes a Workspace
    /// with its last tab.
    func closesWorkspaceWithTab(of terminal: ConsoleTerminal) -> Bool {
        Self.closesWorkspaceWithTab(of: terminal, terminals: terminals, agents: agents)
    }

    nonisolated static func closesTab(
        of terminal: ConsoleTerminal, terminals: [ConsoleTerminal], agents: [ConsoleAgent]
    ) -> Bool {
        let panes = Set(
            terminals.filter { $0.hostID == terminal.hostID && $0.tabID == terminal.tabID }
                .map(\.paneID)
                + agents.filter { $0.hostID == terminal.hostID && $0.agent.tabID == terminal.tabID }
                .map(\.agent.paneID))
        return panes.subtracting([terminal.paneID]).isEmpty
    }

    nonisolated static func closesWorkspaceWithTab(
        of terminal: ConsoleTerminal, terminals: [ConsoleTerminal], agents: [ConsoleAgent]
    ) -> Bool {
        guard closesTab(of: terminal, terminals: terminals, agents: agents) else { return false }
        let tabs = Set(
            terminals.filter {
                $0.hostID == terminal.hostID && $0.workspaceID == terminal.workspaceID
            }.map(\.tabID)
                + agents.filter {
                    $0.hostID == terminal.hostID && $0.agent.workspaceID == terminal.workspaceID
                }.map(\.agent.tabID))
        return tabs.subtracting([terminal.tabID]).isEmpty
    }

    /// Closes a shell from its Terminals row: its pane beside others, else
    /// its tab. A retained connection to it is dropped rather than left to
    /// expire against a pane that no longer exists.
    func closeTerminal(_ terminal: ConsoleTerminal) async throws {
        let projection = try projection(for: terminal.hostID)
        if closesTab(of: terminal) {
            try await projection.closeTab(terminal.tabID)
        } else {
            try await projection.closePane(terminal.paneID)
        }
        await terminalConnections.remove(
            hostID: terminal.hostID,
            identity: ShellTerminalIdentity(
                paneID: terminal.paneID, tabID: terminal.tabID, terminalID: terminal.terminalID))
        flushScheduledRebuild()
    }

    /// A close nobody answered may have happened, so it is left to the user to
    /// check, and nothing sends it again.
    static let closeUnconfirmedMessage =
        String(localized: "The Host did not confirm the close. The Terminal may already have ended, so check it before trying again.")

    /// User-facing copy for a failed `tab.close`. `TransportError` is not a
    /// `LocalizedError`, so `localizedDescription` would read as an opaque
    /// Foundation code; mirror the rename path's mapping instead.
    static func tabCloseFailureMessage(for error: any Error) -> String {
        switch error {
        case TransportError.sshUnreachable:
            String(localized: "The Host is not connected.")
        case TransportError.timedOut:
            String(localized: "The Host did not answer in time.")
        case TransportError.coreMutationOutcomeUnknown:
            closeUnconfirmedMessage
        case let refusal as HerdrCoreCloseRefusal:
            String(localized: "Herdr Core rejected the close: \(refusal.message)")
        case let apiError as HerdrAPIError:
            String(localized: "Herdr rejected the close: \(apiError.message)")
        case TransportError.apiRejected(_, let message):
            String(localized: "Herdr rejected the close: \(message)")
        default:
            TransportError.herdrCoreLinkMessage(for: error)
                ?? String(localized: "Closing failed: \(String(describing: error))")
        }
    }

    func listWorktrees(
        forWorkspaceID workspaceID: String, on hostID: Host.ID
    ) async throws -> WorktreeListResponse {
        try await projection(for: hostID).listWorktrees(forWorkspaceID: workspaceID)
    }

    func removeWorktree(
        _ request: WorktreeRemovalRequest, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws -> WorktreeRemovalReceipt {
        guard !hasLeftCore(corePin, on: hostID) else { throw leftCoreError(on: hostID) }
        let receipt = try await projection(for: hostID).removeWorktree(request)
        flushScheduledRebuild()
        return receipt
    }

    /// Where a core Host's close or removal says how it ended once the screen that
    /// asked has gone. Nil on a Herdr TUI Host, whose screens stay as they were.
    func outcomeReporter(on hostID: Host.ID, title: String) -> ((String) -> Void)? {
        guard catalog.contains(where: { $0.id == hostID && $0.serverKind == .herdrCore }) else {
            return nil
        }
        return { [weak self] message in
            self?.outcomeNotices.append(ConsoleOutcomeNotice(title: title, message: message))
        }
    }

    func dismissOutcomeNotice(_ notice: ConsoleOutcomeNotice) {
        outcomeNotices.removeAll { $0.id == notice.id }
    }

    /// The other Workspaces on this Worktree's checkout. Removing it ends only its
    /// own Workspace (ADR 0032), so the confirmation names these.
    func workspaceLabels(sharingCheckoutOf identity: WorktreeIdentity) -> [String] {
        workspaces(for: identity.hostID)
            .filter { $0.id != identity.workspaceID && $0.checkoutPath == identity.checkoutPath }
            .map(\.label)
    }

    func worktreeRemovalRisk(
        _ request: WorktreeRemovalRequest, on hostID: Host.ID
    ) async throws -> WorktreeRemovalRisk? {
        try await projection(for: hostID).worktreeRemovalRisk(request)
    }

    func focusAgent(_ paneID: String, on hostID: Host.ID) async throws {
        try await projection(for: hostID).focusAgent(paneID)
    }

    /// Which Agent one Agent detail shows now, on either surface, nil once it
    /// shows none. On a core, tmux or Rex Host this is what Done per device
    /// reads: a shown Agent's turns are seen as they end, whichever window
    /// shows it.
    func setAgentShown(_ agent: ConsoleAgent.ID?, viewer: UUID, scene: UUID?) {
        // A window that ended may still run a late update.
        let shown = scene.map(endedScenes.contains) == true ? nil : agent
        let previous = agentViewers[viewer]?.agent
        guard previous != shown else { return }
        agentViewers[viewer] = shown.map { AgentViewer(agent: $0, scene: scene) }
        if let shown {
            unread.opened(shown)
            prioritizeColdOpen(for: shown)
            AgentNotificationCleaner.removeDelivered(for: [shown])
        }
        for hostID in Set([previous?.hostID, shown?.hostID].compactMap(\.self)) {
            projections[hostID]?.setShownAgents(shownAgents(on: hostID))
        }
        pruneHiddenChatStores(limit: maximumHiddenChatStores)
        reconcileBackgroundAgentsRefresh()
        flushScheduledRebuild()
    }

    /// Runs a lightweight periodic Agents refresh while the user is inside a
    /// session (`isActive && !agentViewers.isEmpty`), warming off-screen git
    /// row metadata and asking connected Hosts for fresh inventory so returning
    /// to the Agents list does not jump right after opening.
    private func reconcileBackgroundAgentsRefresh() {
        guard isActive, !agentViewers.isEmpty else {
            backgroundAgentsRefreshTask?.cancel()
            backgroundAgentsRefreshTask = nil
            return
        }
        guard backgroundAgentsRefreshTask == nil else { return }
        let interval = backgroundAgentsRefreshIntervalForTesting ?? Self.backgroundAgentsRefreshInterval
        backgroundAgentsRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, self.isActive, !self.agentViewers.isEmpty else {
                    return
                }
                await self.runBackgroundAgentsRefreshTick()
            }
        }
    }

    func runBackgroundAgentsRefreshTick() async {
        let connectedAgents = agents.filter {
            hostStatuses[$0.hostID] == .connected && !hostsAwaitingSnapshot.contains($0.hostID)
        }
        rowChanges.refreshOffscreenPending(for: connectedAgents)
        agyTitles.bumpRefreshEpoch()
        reconcileAgyAnnotationTitles()
        let eligibleProjections = projections.values.filter { projection in
            projection.status == .connected
                && !projection.isAwaitingSnapshot
                && !hasForegroundChatInitialLoad(on: projection.host.id)
        }
        guard !eligibleProjections.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for projection in eligibleProjections {
                group.addTask {
                    await projection.refreshTerminalInventory()
                    await projection.refreshSidebarMetadata()
                }
            }
        }
    }

    private func shownAgents(on hostID: Host.ID) -> Set<String> {
        Set(agentViewers.values.lazy.filter { $0.agent.hostID == hostID }.map(\.agent.paneID))
    }

    private var titleRenamesInFlight: [ConsoleAgent.ID: UUID] = [:]

    private func requireNoTitleRename(_ id: ConsoleAgent.ID) throws {
        guard titleRenamesInFlight[id] == nil else {
            throw AgentTitleRenameError(message: String(localized: "Wait for the title rename to finish before sending input."))
        }
    }

    func offersTitleRename(for agent: ConsoleAgent) -> Bool {
        capabilities(for: agent.hostID).renamesConversationTitles
            && ChatProgram(rawValue: agent.agent.kind).map(AgentTitleNaming.supportsRename) == true
    }

    func titleRenameStore(for agent: ConsoleAgent) -> AgentTitleRenameStore? {
        guard offersTitleRename(for: agent), let program = ChatProgram(rawValue: agent.agent.kind),
            let origin = try? projection(for: agent.hostID) else { return nil }
        let generation = origin.transportGeneration
        func connection() throws -> any ConsoleHostProjection {
            try requireReadyForInput(agent.hostID)
            let current = try projection(for: agent.hostID)
            guard current === origin, current.transportGeneration == generation else {
                throw AgentTitleRenameError(message: String(localized: "The Host connection changed. Reopen Rename."))
            }
            return current
        }
        var seeded = applyingClientTitles(to: agent).agent
        if !pendingTitleRenames.hasUndispatched(for: agent), agyTitles.isKnownUntitled(for: agent) {
            seeded = seeded.clearingUntrackedConversationTitle()
        }
        let lockID = UUID()
        let paneID = agent.agent.paneID
        let isProcessBound = origin.usesProcessBoundChat
        var io = AgentTitleRenameIO(
            agent: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                let current = try connection()
                let fresh = try await current.titleRenameAgentInfo(paneID: paneID)
                return await self.readAgyTitleForRename(
                    fresh: fresh, paneID: paneID,
                    hostID: agent.hostID, generation: generation)
            },
            screen: { try await connection().readAgentScreen(paneID) },
            prompt: { text in
                try await connection().titleRenamePrompt(text, paneID: paneID)
            },
            keys: { try await connection().sendAgentKeys($0, to: paneID) },
            paste: { try await connection().pasteIntoAgent($0, paneID: paneID) },
            refresh: { [weak self] in
                self?.agyTitles.bumpRefreshEpoch(for: agent.hostID)
                self?.reconcileAgyAnnotationTitles()
                await origin.refreshSidebarMetadata()
                self?.flushScheduledRebuild()
            },
            initialTitle: (program == .agy || origin is TmuxConsoleProjection || origin is CmuxConsoleProjection) ? { [weak self] in
                guard let self, let current = try? connection() else { return nil }
                guard let fresh = try? await current.titleRenameAgentInfo(paneID: paneID) else {
                    return nil
                }
                let updated = await self.readAgyTitleForRename(
                    fresh: fresh, paneID: paneID,
                    hostID: agent.hostID, generation: generation)
                return AgentTitleNaming.title(of: updated, program: program)
            } : nil,
            isBusyInConsole: { [weak self] in
                self?.isAgentBusyInConsole(agent.id) == true
            },
            queueWhenIdle: { [weak self] liveAgent, title in
                self?.enqueuePendingTitleRename(
                    for: agent.id, liveAgent: liveAgent, program: program, title: title)
            },
            clearQueued: { [weak self] in
                self?.clearPendingTitleRename(for: agent.id)
            },
            hasQueuedRename: { [weak self] in
                guard let self else { return false }
                let current = self.projections[agent.hostID]?.agentsByPane[paneID] ?? agent
                return self.pendingTitleRenames.hasUndispatched(for: current)
            },
            shouldSuppressBusyNotice: { [weak self] in
                self?.pendingTitleRenames.suppressBusyNotice == true
            },
            setSuppressBusyNotice: { [weak self] suppress in
                self?.pendingTitleRenames.suppressBusyNotice = suppress
            },
            acquire: { [weak self] in
                guard let self else { return false }
                if self.pendingTitleRenameTasks[agent.id] != nil,
                    !self.pendingTitleRenames.isDispatched(agent.id)
                {
                    self.pendingTitleRenameTasks.removeValue(forKey: agent.id)?.task.cancel()
                    self.titleRenamesInFlight[agent.id] = nil
                }
                guard self.titleRenamesInFlight[agent.id] == nil else { return false }
                self.titleRenamesInFlight[agent.id] = lockID
                return true
            },
            release: { [weak self] in
                guard let self else { return }
                if self.titleRenamesInFlight[agent.id] == lockID {
                    self.titleRenamesInFlight[agent.id] = nil
                }
                if !self.isRebuilding {
                    self.reconcilePendingTitleRenames()
                }
            },
            sleep: pendingTitleRenameSleep)
        if isProcessBound {
            io.sessionToken = { (try? connection())?.titleRenameSessionToken(paneID: paneID) }
        }
        io.queueWhenIdleWithToken = { [weak self] liveAgent, title, token in
            self?.enqueuePendingTitleRename(
                for: agent.id, liveAgent: liveAgent, program: program, title: title, sessionToken: token)
        }
        return AgentTitleRenameStore(agent: seeded, program: program, io: io)
    }

    private func applyingAgyAnnotationTitle(to row: ConsoleAgent) -> ConsoleAgent {
        let resolved = agyTitles.applying(to: row)
        if resolved != row || row.agent.kind != ChatProgram.agy.rawValue
            || agyTitles.hasResolvedState(for: row)
        {
            return resolved
        }
        guard let host = projections[row.hostID]?.host,
            let saved = cachedChats.cachedConversationTitle(for: row.agent, on: host)
        else { return row }
        var copy = row
        copy.agent = copy.agent.applyingConversationTitle(saved)
        return copy
    }

    private func applyingClientTitles(to row: ConsoleAgent) -> ConsoleAgent {
        pendingTitleRenames.applying(to: applyingAgyAnnotationTitle(to: row))
    }

    private func isAgentBusyInConsole(_ id: ConsoleAgent.ID) -> Bool {
        guard let row = projections[id.hostID]?.agentsByPane[id.paneID] else { return false }
        let status = applyingBackgroundWork(to: row).agent.status
        return status == .working || status == .blocked
    }

    private func enqueuePendingTitleRename(
        for id: ConsoleAgent.ID, liveAgent: Agent, program: ChatProgram, title: String,
        sessionToken: String? = nil
    ) {
        cancelPendingTitleRenameWork(for: id)
        var item = PendingAgentTitleRename(
            hostID: id.hostID,
            paneID: liveAgent.paneID,
            terminalID: liveAgent.terminalID,
            workspaceID: liveAgent.workspaceID,
            tabID: liveAgent.tabID,
            program: program,
            session: liveAgent.agentSession,
            title: title)
        item.sessionToken = sessionToken
        pendingTitleRenames.enqueue(item)
        if !isRebuilding {
            rebuild()
        }
    }

    private func clearPendingTitleRename(for id: ConsoleAgent.ID) {
        cancelPendingTitleRenameWork(for: id)
        if pendingTitleRenames.remove(id), !isRebuilding {
            rebuild()
        }
    }

    private func cancelPendingTitleRenameWork(for id: ConsoleAgent.ID) {
        pendingTitleRenameTasks.removeValue(forKey: id)?.task.cancel()
        pendingTitleRenameCleanupTasks.removeValue(forKey: id)?.task.cancel()
        pendingTitleRenameDeclinedKeys[id] = nil
    }

    private func cancelPendingTitleRenameWork(on hostID: Host.ID) {
        for id in Array(pendingTitleRenameTasks.keys) where id.hostID == hostID {
            pendingTitleRenameTasks.removeValue(forKey: id)?.task.cancel()
        }
        for id in Array(pendingTitleRenameCleanupTasks.keys) where id.hostID == hostID {
            pendingTitleRenameCleanupTasks.removeValue(forKey: id)?.task.cancel()
        }
        pendingTitleRenameDeclinedKeys = pendingTitleRenameDeclinedKeys.filter { $0.key.hostID != hostID }
    }

    private func cancelAllPendingTitleRenameWork() {
        for entry in pendingTitleRenameTasks.values { entry.task.cancel() }
        pendingTitleRenameTasks.removeAll()
        for entry in pendingTitleRenameCleanupTasks.values { entry.task.cancel() }
        pendingTitleRenameCleanupTasks.removeAll()
        pendingTitleRenameDeclinedKeys.removeAll()
    }

    private func pruneStalePendingTitleRenames() {
        guard !pendingTitleRenames.entries.isEmpty else { return }
        for (id, pending) in Array(pendingTitleRenames.entries) {
            guard let projection = projections[id.hostID],
                projection.status == .connected,
                !projection.isAwaitingSnapshot
            else { continue }
            guard let liveRow = projection.agentsByPane[id.paneID],
                pending.matchesIdentity(of: liveRow.agent)
            else {
                cancelPendingTitleRenameWork(for: id)
                pendingTitleRenames.remove(id)
                continue
            }
            if pending.session == nil, let observed = liveRow.agent.agentSession {
                pendingTitleRenames.noteObservedSession(observed, for: id)
            }
            if pendingTitleRenameTasks[id] == nil {
                let hostTitled = agyTitles.applying(to: liveRow).agent
                if AgentTitleNaming.matches(hostTitled, program: pending.program, title: pending.title) {
                    cancelPendingTitleRenameWork(for: id)
                    pendingTitleRenames.remove(id)
                }
            }
        }
    }

    private func reconcilePendingTitleRenames() {
        guard isActive, !pendingTitleRenames.entries.isEmpty else { return }
        for (id, pending) in Array(pendingTitleRenames.entries) {
            guard !pendingTitleRenames.isDispatched(id),
                pendingTitleRenameTasks[id] == nil,
                titleRenamesInFlight[id] == nil,
                isHostReadyForInput(id.hostID),
                let origin = projections[id.hostID],
                !origin.isAwaitingSnapshot,
                let liveRow = origin.agentsByPane[id.paneID],
                pending.matchesIdentity(of: liveRow.agent),
                offersTitleRename(for: liveRow)
            else { continue }
            let effectiveStatus = applyingBackgroundWork(to: liveRow).agent.status
            guard effectiveStatus == .idle || effectiveStatus == .done else {
                pendingTitleRenameDeclinedKeys[id] = nil
                continue
            }
            let attemptKey =
                "\(origin.transportGeneration):\(liveRow.agent.terminalID):\(effectiveStatus):\(liveRow.agent.agentSession?.value ?? pending.sessionToken ?? ""):\(pending.title)"
            guard pendingTitleRenameDeclinedKeys[id] != attemptKey else { continue }
            startPendingTitleRenameFlush(
                id: id, pending: pending, liveRow: liveRow, origin: origin, attemptKey: attemptKey)
        }
    }

    private func startPendingTitleRenameFlush(
        id: ConsoleAgent.ID,
        pending: PendingAgentTitleRename,
        liveRow: ConsoleAgent,
        origin: any ConsoleHostProjection,
        attemptKey: String
    ) {
        let generation = origin.transportGeneration
        func connection() throws -> any ConsoleHostProjection {
            try requireReadyForInput(id.hostID)
            let current = try projection(for: id.hostID)
            guard current === origin, current.transportGeneration == generation else {
                throw AgentTitleRenameError(message: String(localized: "The Host connection changed. Reopen Rename."))
            }
            return current
        }
        var expectedAgent = liveRow.agent
        if let pinnedSession = pending.session {
            expectedAgent = Agent(
                terminalID: expectedAgent.terminalID,
                kind: expectedAgent.kind,
                title: expectedAgent.title,
                status: expectedAgent.status,
                workspaceID: expectedAgent.workspaceID,
                tabID: expectedAgent.tabID,
                paneID: expectedAgent.paneID,
                cwd: expectedAgent.cwd,
                revision: expectedAgent.revision,
                name: expectedAgent.name,
                terminalTitle: expectedAgent.terminalTitle,
                terminalTitleStripped: expectedAgent.terminalTitleStripped,
                paneTitle: expectedAgent.paneTitle,
                agentSession: pinnedSession,
                tokens: expectedAgent.tokens,
                stateLabels: expectedAgent.stateLabels,
                stateChangeSeq: expectedAgent.stateChangeSeq,
                foregroundCwd: expectedAgent.foregroundCwd)
        }
        let lockID = UUID()
        let isProcessBound = origin.usesProcessBoundChat
        var io = AgentTitleRenameIO(
            agent: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                let current = try connection()
                let fresh = try await current.titleRenameAgentInfo(paneID: id.paneID)
                return await self.readAgyTitleForRename(
                    fresh: fresh, paneID: id.paneID,
                    hostID: id.hostID, generation: generation)
            },
            screen: { try await connection().readAgentScreen(id.paneID) },
            prompt: { text in
                try await connection().titleRenamePrompt(text, paneID: id.paneID)
            },
            keys: { try await connection().sendAgentKeys($0, to: id.paneID) },
            paste: { try await connection().pasteIntoAgent($0, paneID: id.paneID) },
            refresh: { [weak self] in
                self?.agyTitles.bumpRefreshEpoch(for: id.hostID)
                self?.reconcileAgyAnnotationTitles()
                await origin.refreshSidebarMetadata()
            },
            isBusyInConsole: { [weak self] in
                self?.isAgentBusyInConsole(id) == true
            },
            onWillDispatch: { [weak self] in
                self?.pendingTitleRenames.markDispatched(id)
            },
            waitForSendableScreen: true,
            acquire: { [weak self] in
                guard let self, self.titleRenamesInFlight[id] == nil else { return false }
                self.titleRenamesInFlight[id] = lockID
                return true
            },
            release: { [weak self] in
                guard let self else { return }
                if self.titleRenamesInFlight[id] == lockID {
                    self.titleRenamesInFlight[id] = nil
                }
            },
            sleep: pendingTitleRenameSleep)
        if isProcessBound {
            io.sessionToken = { (try? connection())?.titleRenameSessionToken(paneID: id.paneID) }
        }
        io.expectedSessionToken = pending.sessionToken
        let flusher = AgentTitleRenameStore(
            agent: expectedAgent,
            program: pending.program,
            io: io)
        flusher.input = pending.title
        let taskToken = UUID()
        let task = Task { @MainActor [weak self] in
            await flusher.save()
            guard let self, self.pendingTitleRenameTasks[id]?.token == taskToken else { return }
            self.pendingTitleRenameTasks[id] = nil
            if flusher.state == .renamed {
                self.pendingTitleRenameDeclinedKeys[id] = nil
                if let currentRow = self.projections[id.hostID]?.agentsByPane[id.paneID],
                    AgentTitleNaming.matches(
                        self.agyTitles.applying(to: currentRow).agent,
                        program: pending.program,
                        title: pending.title)
                {
                    self.pendingTitleRenames.remove(id)
                } else {
                    self.pendingTitleRenames.markCompleted(id)
                    self.scheduleCompletedPendingTitleRenameCleanup(for: id)
                }
                if !self.isRebuilding { self.rebuild() }
                return
            }
            if self.pendingTitleRenames.isDispatched(id) {
                self.pendingTitleRenameDeclinedKeys[id] = nil
                self.pendingTitleRenames.remove(id)
                if !self.isRebuilding { self.rebuild() }
                return
            }
            guard !Task.isCancelled else { return }
            if let projection = self.projections[id.hostID],
                projection.status == .connected,
                !projection.isAwaitingSnapshot
            {
                if let currentRow = projection.agentsByPane[id.paneID],
                    pending.matchesIdentity(of: currentRow.agent)
                {
                    let status = self.applyingBackgroundWork(to: currentRow).agent.status
                    if status == .idle || status == .done {
                        self.pendingTitleRenameDeclinedKeys[id] = attemptKey
                    }
                } else {
                    self.pendingTitleRenames.remove(id)
                    if !self.isRebuilding { self.rebuild() }
                }
            }
        }
        pendingTitleRenameTasks[id] = (taskToken, task)
    }

    private func scheduleCompletedPendingTitleRenameCleanup(for id: ConsoleAgent.ID) {
        pendingTitleRenameCleanupTasks.removeValue(forKey: id)?.task.cancel()
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.pendingTitleRenameSleep(.seconds(5))
            guard !Task.isCancelled, self.pendingTitleRenameCleanupTasks[id]?.token == token else { return }
            self.pendingTitleRenameCleanupTasks[id] = nil
            if self.pendingTitleRenames.isCompleted(id), self.pendingTitleRenames.remove(id), !self.isRebuilding {
                self.rebuild()
            }
        }
        pendingTitleRenameCleanupTasks[id] = (token, task)
    }

    /// The presented sheet keeps the block and foreground it was opened for.
    func agentNameStore(for agent: ConsoleAgent, keepingTo pin: TerminalCorePin?) -> RenameStore {
        let rex = projections[agent.hostID] as? RexConsoleProjection
        let block = rex?.renameBlockAction(for: agent.agent.paneID)
        return RenameStore(subject: .agent(detectedKind: agent.agent.kind), currentValue: agent.agent.name ?? "") { name in
            if let rex {
                guard !self.hasLeftCore(pin, on: agent.hostID) else { throw self.leftCoreError(on: agent.hostID) }
                guard self.projections[agent.hostID] === rex, let block else { throw TransportError.rexServerGone }
                try await block(name)
            } else {
                try await self.renameAgent(agent.agent.paneID, name: name, on: agent.hostID, keepingTo: pin)
            }
        }
    }

    func renameAgent(
        _ paneID: String, name: String?, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws {
        guard !hasLeftCore(corePin, on: hostID) else { throw leftCoreError(on: hostID) }
        try await projection(for: hostID).renameAgent(paneID, name: name)
        flushScheduledRebuild()
    }

    func renameWorkspace(
        _ workspaceID: String, label: String, on hostID: Host.ID, keepingTo corePin: TerminalCorePin? = nil
    ) async throws {
        guard !hasLeftCore(corePin, on: hostID) else { throw leftCoreError(on: hostID) }
        try await projection(for: hostID).renameWorkspace(workspaceID, label: label)
        flushScheduledRebuild()
    }

    func renameTab(
        _ tabID: String, label: String, on hostID: Host.ID, keepingTo instance: String?
    ) async throws {
        guard let instance, hostCores[hostID] == instance else { throw leftCoreError(on: hostID) }
        try await projection(for: hostID).renameTab(tabID, label: label)
        flushScheduledRebuild()
    }

    /// Asks a core Host whether its desktop app is running now, for a surface
    /// about to offer a name.
    func checkDesktopApp(on hostID: Host.ID) async {
        await (projections[hostID] as? HerdrCoreConsoleProjection)?.checkDesktopApp()
        flushScheduledRebuild()
    }

    /// What New Agent offers a core Host waits on its platform (Worktrees) and
    /// its desktop app (names), so the form asks for both as it opens.
    func checkNewAgentOffers(on hostID: Host.ID) async {
        guard projections[hostID] is HerdrCoreConsoleProjection else { return }
        await resolveHostPlatform(hostID)
        await checkDesktopApp(on: hostID)
    }

    func swarmRoomsClient(on hostID: Host.ID) async -> SwarmRoomsClient? {
        guard let projection = projections[hostID], projection.status == .connected else { return nil }
        if let rex = projection as? RexConsoleProjection {
            return try? await rex.session.withConnection { $0.transport.hostServices?.swarmRoomsClient() }
        }
        return try? await projection.withHostServices { $0.swarmRoomsClient() }
    }

    private func startProjection(for host: Host) {
        let onChange: @MainActor @Sendable () -> Void = { [weak self, id = host.id] in
            self?.scheduleRebuild(hostID: id)
        }
        let onLatencyChange: @MainActor @Sendable () -> Void = { [weak self, id = host.id] in
            self?.updateHostLatency(for: id)
        }
        let projection: any ConsoleHostProjection =
            if let makeProjection {
                makeProjection(host)
            } else {
                switch host.serverKind {
                case .herdrCore:
                    HerdrCoreConsoleProjection(
                        host: host, session: makeCoreSession(host), memory: coreHostMemory, pins: pins,
                        gitGate: gitExecGate(for: host.id), herdrAppRename: herdrAppRename,
                        chatTypingClock: coreSendClock,
                        isNativeWindows: { [weak self] in
                            self?.capabilities(for: host.id).isNativeWindowsCore == true
                        },
                        stopClock: coreStopClock,
                        onSeenMarksChanged: { [weak self, id = host.id] core, marks in
                            self?.onCoreSeenMarksChanged?(id, core, marks)
                        },
                        onLatencyChange: onLatencyChange,
                        onChange: onChange)
                case .tmux:
                    TmuxConsoleProjection(
                        host: host, session: makeTmuxSession(host), memory: coreHostMemory, pins: pins,
                        gitGate: gitExecGate(for: host.id),
                        sendClock: coreSendClock,
                        onPathsResolved: { [weak self, id = host.id] paths in
                            self?.onTmuxPathsResolved?(id, paths)
                        },
                        onSeenMarksChanged: { [weak self, id = host.id] core, marks in
                            self?.onCoreSeenMarksChanged?(id, core, marks)
                        },
                        onLatencyChange: onLatencyChange,
                        onChange: onChange)
                case .cmux:
                    CmuxConsoleProjection(
                        host: host, connect: { [connectCmux, viewports = CmuxViewportLedger.persisted(for: host.id)] in
                            try await connectCmux(host, viewports)
                        }, onActivityChange: { [weak self] in
                            guard let self, self.switcherOrder == .recentActivity else { return }
                            if self.isAgentsListScrollActive {
                                self.deferredActivityRebuildWhileScrolling = true
                                return
                            }
                            self.rebuildChatDisplayAgents()
                        }, onChange: onChange)
                case .rex:
                    RexConsoleProjection(
                        host: host, session: makeRexSession(host), memory: coreHostMemory, pins: pins,
                        gitGate: gitExecGate(for: host.id),
                        onSeenMarksChanged: { [weak self, id = host.id] core, marks in
                            self?.onCoreSeenMarksChanged?(id, core, marks)
                        },
                        onLatencyChange: onLatencyChange,
                        onChange: onChange)
                case .herdrTUI, .unconfirmed:
                    HostConsoleProjection(
                        host: host,
                        session: makeSession(host, HostConsoleProjection.subscriptions(paneIDs: [])),
                        snapshotRetryDelay: snapshotRetryDelay,
                        onLatencyChange: onLatencyChange,
                        onChange: onChange)
                }
            }
        projections[host.id] = projection
        projection.setShownAgents(shownAgents(on: host.id))
        projection.start(isActive: isActive)
    }

    private func updateHostLatency(for hostID: Host.ID) {
        guard let projection = projections[hostID] else { return }
        let latest = projection.latency
        if hostLatencies[hostID] != latest {
            hostLatencies[hostID] = latest
        }
    }

    #if DEBUG
    func requestRebuildForBench() {
        scheduleRebuild()
    }
    #endif

    private func scheduleRebuild(hostID: Host.ID? = nil) {
        if let hostID {
            dirtyHostIDs.insert(hostID)
        } else {
            needsFullRebuild = true
        }
        let isUrgent = hostID.map(hasUnpublishedConnectionState) ?? false
        guard rebuildCoalesceTask == nil || (isUrgent && !isRebuildUrgent) else { return }
        rebuildCoalesceTask?.cancel()
        isRebuildUrgent = isUrgent
        rebuildCoalesceTask = Task { @MainActor [weak self] in
            if isUrgent {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard let self, !Task.isCancelled else { return }
            self.rebuildCoalesceTask = nil
            self.rebuildFromScheduled()
        }
    }

    /// A link can drop and come back inside the wait that gathers row updates.
    /// Its Host's other Servers, input and the list must each see that it did.
    private func hasUnpublishedConnectionState(_ hostID: Host.ID) -> Bool {
        guard let projection = projections[hostID] else { return false }
        return hostStatuses[hostID] != (projection.status ?? .connecting)
            || hostConnectionGenerations[hostID] != projection.transportGeneration
            || hostsAwaitingSnapshot.contains(hostID) != projection.isAwaitingSnapshot
            || hostsAwaitingFreshSnapshot.contains(hostID) != projection.isAwaitingFreshSnapshot
            || hostsCheckingConnection.contains(hostID) != projection.isCheckingConnection
    }

    private func flushScheduledRebuild() {
        guard rebuildCoalesceTask != nil else { return }
        rebuildFromScheduled()
    }

    private func rebuildFromScheduled() {
        let scoped: Set<Host.ID>? = needsFullRebuild || dirtyHostIDs.isEmpty ? nil : dirtyHostIDs
        rebuild(scopedHostIDs: scoped)
    }

    private func projectionRebuildSignature(for projection: any ConsoleHostProjection) -> ProjectionRebuildSignature {
        let hostID = projection.host.id
        var sessionRevisions: [String: UInt64] = [:]
        if projection.usesProcessBoundChat {
            for agentID in chatStores.keys where agentID.hostID == hostID {
                sessionRevisions[agentID.paneID] = projection.sessionEventRevision(of: agentID.paneID)
            }
        }
        return ProjectionRebuildSignature(
            sidebarRevision: projection.sidebarRevision,
            sidebarLayoutRevision: projection.sidebarLayoutRevision,
            hostState: .init(
                identity: ObjectIdentifier(projection),
                host: projection.host,
                status: projection.status,
                standingFailure: projection.standingFailure,
                routeID: projection.routeID,
                syncError: projection.syncError,
                leakedEnvironmentNames: projection.leakedEnvironmentNames,
                transportGeneration: projection.transportGeneration,
                isAwaitingSnapshot: projection.isAwaitingSnapshot,
                isAwaitingFreshSnapshot: projection.isAwaitingFreshSnapshot,
                isCheckingConnection: projection.isCheckingConnection,
                inventoryCore: projection.inventoryCore,
                kernel: projection.kernel,
                desktopAppNaming: (projection as? HerdrCoreConsoleProjection)?.desktopAppNaming,
                rexAcceptsCommand: (projection as? RexConsoleProjection)?.acceptsAgentCommand == true,
                rexAPIRevision: (projection as? RexConsoleProjection)?.apiRevision),
            panesAwaitingForeground: projection.panesAwaitingForeground,
            workspaces: projection.workspaces,
            removedWorktreesByAgent: projection.removedWorktreesByAgent,
            terminalsByPane: projection.terminalsByPane,
            agentsByPane: projection.agentsByPane,
            departedAgentsByPane: projection.departedAgentsByPane,
            statusExplanations: projection.statusExplanations,
            processBoundSessionRevisions: sessionRevisions)
    }

    /// What the last rebuild read from each of these Hosts, or nil when a
    /// rebuild cannot be told apart from it and must publish everything.
    private func priorSignatures(of hostIDs: Set<Host.ID>) -> [Host.ID: ProjectionRebuildSignature]? {
        guard lastRebuildWasActive == isActive, lastRebuildCatalogIDs == catalog.map(\.id) else { return nil }
        var prior: [Host.ID: ProjectionRebuildSignature] = [:]
        for hostID in hostIDs {
            let signature = lastRebuildSignatures[hostID]
            guard (signature == nil) == (projections[hostID] == nil) else { return nil }
            prior[hostID] = signature
        }
        return prior
    }

    private func rebuild(scopedHostIDs: Set<Host.ID>? = nil) {
        dirtyHostIDs.removeAll()
        needsFullRebuild = false
        for (id, check) in rexAntigravityChecks where !antigravityCheckHolds(check, at: id) {
            rexAntigravityChecks.removeValue(forKey: id)
        }
        rebuildCoalesceTask?.cancel()
        rebuildCoalesceTask = nil
        let prior = scopedHostIDs.flatMap(priorSignatures)
        let current = Array(projections.values)
        let targetProjections: [any ConsoleHostProjection] =
            scopedHostIDs.map { $0.compactMap { projections[$0] } } ?? current
        for projection in targetProjections {
            lastRebuildSignatures[projection.host.id] = projectionRebuildSignature(for: projection)
            updateHostLatency(for: projection.host.id)
        }
        func changed<Value: Equatable>(_ field: KeyPath<ProjectionRebuildSignature, Value>) -> Bool {
            guard let prior else { return true }
            return prior.contains { $0.value[keyPath: field] != lastRebuildSignatures[$0.key]?[keyPath: field] }
        }
        guard changed(\.self) else {
            PerfHotCounters.recordRebuildSkipped()
            return
        }
        PerfHotCounters.recordRebuild()
        lastRebuildCatalogIDs = catalog.map(\.id)
        lastRebuildWasActive = isActive
        lastRebuildSignatures = lastRebuildSignatures.filter { projections[$0.key] != nil }
        #if DEBUG
        rebuildCountForTesting += 1
        #endif
        let span = PerfTrace.begin("console.rebuild")
        isRebuilding = true
        defer {
            isRebuilding = false
            PerfTrace.end(span)
        }
        let hostStateChanged = changed(\.hostState)
        if hostStateChanged { publishHostPlatforms(current, targetProjections: targetProjections) }
        reconcileTerminalConnections(targetProjections)
        requestHostPlatforms(targetProjections)
        if hostStateChanged { publishHostStates(current) }
        if changed(\.statusExplanations) {
            let nextExplanations = Dictionary(
                uniqueKeysWithValues: current.lazy.flatMap { projection in
                    projection.statusExplanations.map {
                        (ConsoleAgent.ID(hostID: projection.host.id, paneID: $0.key), $0.value)
                    }
                })
            if coreStatusExplanations != nextExplanations {
                coreStatusExplanations = nextExplanations
            }
        }
        if !dismissedLaunchNotices.isEmpty {
            for projection in targetProjections {
                let hostID = projection.host.id
                guard hostStatuses[hostID] == .connected,
                    !hostsAwaitingSnapshot.contains(hostID),
                    dismissedLaunchNotices.hasEntries(for: hostID)
                else { continue }
                let liveTerminalIDs = Set(projection.agentsByPane.values.map(\.agent.terminalID))
                dismissedLaunchNotices.retainTerminals(hostID: hostID, terminalIDs: liveTerminalIDs)
            }
        }
        if changed(\.panesAwaitingForeground) {
            let nextAwaitingForeground = Set(
                current.lazy.flatMap { projection in
                    projection.panesAwaitingForeground.map { ConsoleAgent.ID(hostID: projection.host.id, paneID: $0) }
                })
            if panesAwaitingForeground != nextAwaitingForeground {
                panesAwaitingForeground = nextAwaitingForeground
            }
        }
        for (id, session) in composerSessions where scopedHostIDs == nil || scopedHostIDs?.contains(id.hostID) == true {
            let ready = isHostReadyForInput(id.hostID)
            if session.composer.isConnectionAvailable != ready {
                session.composer.isConnectionAvailable = ready
            }
        }
        for entry in agentTerminals.entries.values where scopedHostIDs == nil || scopedHostIDs?.contains(entry.agentID.hostID) == true {
            let ready = isHostReadyForInput(entry.agentID.hostID)
            if entry.attach.input.isEnabled != ready {
                entry.attach.input.isEnabled = ready
            }
        }
        if changed(\.workspaces) {
            let nextWorkspacesByHost = Dictionary(
                uniqueKeysWithValues: current.map {
                    ($0.host.id, $0.workspaces)
                })
            if workspacesByHost != nextWorkspacesByHost {
                workspacesByHost = nextWorkspacesByHost
            }
        }
        if changed(\.removedWorktreesByAgent) {
            let nextRemovedWorktreesByAgent = current.reduce(into: [:]) { result, projection in
                result.merge(projection.removedWorktreesByAgent) { _, latest in latest }
            }
            if removedWorktreesByAgent != nextRemovedWorktreesByAgent {
                removedWorktreesByAgent = nextRemovedWorktreesByAgent
            }
        }
        let sidebarConnections = Dictionary(uniqueKeysWithValues: current.compactMap { projection
            -> (Host.ID, HerdrSidebarSnapshotStore.Connection)? in
            guard projection.host.capabilities.syncLayoutFromPlugin, isActive,
                projection.status == .connected, !projection.isAwaitingSnapshot,
                let generation = hostConnectionGenerations[projection.host.id]
            else { return nil }
            return (projection.host.id, HerdrSidebarSnapshotStore.Connection(
                generation: generation, revision: projection.sidebarLayoutRevision))
        })
        sidebarSnapshots.reconcile(sidebarConnections, transports: self) { [weak self] in
            self?.rebuildAgentOrder()
        }
        if prior == nil {
            let nextTerminals = current.flatMap { $0.terminalsByPane.values }.sorted(by: Self.terminalPrecedes)
            if terminals != nextTerminals { terminals = nextTerminals }
        } else if changed(\.terminalsByPane) {
            targetProjections.forEach(replaceTerminals)
        }
        pruneStalePendingTitleRenames()
        // Ahead of the Agents: a detail must never find its Agent in neither.
        if changed(\.departedAgentsByPane) {
            let nextDeparted = current.flatMap { $0.departedAgentsByPane.values }
                .map { applyingClientTitles(to: $0) }
                .sorted { ($0.hostID.uuidString, $0.agent.paneID) < ($1.hostID.uuidString, $1.agent.paneID) }
            if departedAgents != nextDeparted { departedAgents = nextDeparted }
        }
        publishChatAgents(scopedHostIDs: scopedHostIDs, targetProjections: targetProjections)
        syncCachedChats(targetProjections)
        let keptRows = prior != nil && patchAgentRows(on: targetProjections)
        if keptRows {
            rebuildSwimlanes()
            rebuildChatDisplayAgents()
        } else {
            rebuildAgentOrder()
        }
        pruneComposerSessions(scopedHostIDs: scopedHostIDs)
        publishAgentStatuses(scopedHostIDs: scopedHostIDs)
        reconcileChatPrefetches(targetProjections)
        let tracksAgyTitles = hasAgyAgents
            || departedAgents.contains { $0.agent.kind == ChatProgram.agy.rawValue }
        // Once more after the last one goes, to drop what was kept for it.
        if tracksAgyTitles || trackedAgyTitles { reconcileAgyAnnotationTitles() }
        trackedAgyTitles = tracksAgyTitles
        reconcilePendingTitleRenames()
        guard hostStateChanged || !keptRows else { return }
        let liveAgents = listedAgentIDs
        let awaiting = hostsAwaitingSnapshot
        rowChanges.retain { liveAgents.contains($0) || awaiting.contains($0.hostID) }
        if !terminalStatusUsage.isEmpty {
            let filtered = terminalStatusUsage.filter {
                liveAgents.contains($0.key) || awaiting.contains($0.key.hostID)
            }
            if filtered.count != terminalStatusUsage.count {
                terminalStatusUsage = filtered
            }
        }
        if !observedActivityAt.isEmpty {
            observedActivityAt = observedActivityAt.filter {
                liveAgents.contains($0.key) || awaiting.contains($0.key.hostID)
            }
        }
    }

    private func publishHostPlatforms(
        _ current: [any ConsoleHostProjection], targetProjections: [any ConsoleHostProjection]
    ) {
        let nextCoreKernels = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.kernel.map { (projection.host.id, $0) }
            })
        if hostCoreKernels != nextCoreKernels { hostCoreKernels = nextCoreKernels }
        for projection in targetProjections {
            let hostID = projection.host.id
            switch projection.host.serverKind {
            case .tmux, .cmux:
                if hostPlatforms[hostID] != .posix {
                    hostPlatforms[hostID] = .posix
                }
            case .rex:
                let inferred: HostPlatform? =
                    switch projection.kernel {
                    case HerdrCoreLocator.macOSKernel, HerdrCoreLocator.linuxKernel: .posix
                    case HerdrCoreLocator.windowsKernel: .nativeWindows
                    default: projection.host.rexSocket?.isWindowsPipe == true ? .nativeWindows : nil
                    }
                if let inferred, hostPlatforms[hostID] != inferred {
                    hostPlatforms[hostID] = inferred
                }
            case .herdrTUI, .herdrCore, .unconfirmed:
                break
            }
        }
        let nextCores = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.inventoryCore.map { (projection.host.id, $0) }
            })
        if hostCores != nextCores { hostCores = nextCores }
    }

    private func publishHostStates(_ current: [any ConsoleHostProjection]) {
        // A configured Host without a session update is awaiting its first
        // activation, not gone. Publish that pending connection to every
        // surface, including the list and saved Chat banners. Removed Hosts
        // have no projection; explicit ended and suspended states stay intact.
        var hostListStateChanged = false
        let previousStatuses = hostStatuses
        let nextStatuses = Dictionary(
            uniqueKeysWithValues: current.map { projection in
                (projection.host.id, projection.status ?? .connecting)
            })
        if hostStatuses != nextStatuses {
            hostStatuses = nextStatuses
            hostListStateChanged = true
        }
        revalidateHostsLosingAServer(from: previousStatuses, to: nextStatuses, among: current)
        for (id, store) in agentUsageStores
        where nextStatuses[id] == .connected && previousStatuses[id] != .connected {
            store.connectionBecameUsable()
        }
        for (id, status) in nextStatuses where (status == .connected) != (previousStatuses[id] == .connected) {
            gitHub.hostConnectionChanged(for: id, isConnected: status == .connected)
        }
        for id in previousStatuses.keys where nextStatuses[id] == nil && previousStatuses[id] == .connected {
            gitHub.hostConnectionChanged(for: id, isConnected: false)
        }
        // A Host the widgets have no figures for names why: connected or not.
        if nextStatuses.mapValues({ $0 == .connected }) != previousStatuses.mapValues({ $0 == .connected }) {
            publishUsageWidgets()
            refreshStaleWidgetUsage()
        }
        let nextStandingFailures = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.standingFailure.map { (projection.host.id, $0) }
            })
        if hostStandingFailures != nextStandingFailures {
            hostStandingFailures = nextStandingFailures
            hostListStateChanged = true
        }
        let nextLatencies = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.latency.map { (projection.host.id, $0) }
            })
        if hostLatencies != nextLatencies { hostLatencies = nextLatencies }
        let nextCheckingConnection = Set(current.filter(\.isCheckingConnection).map(\.host.id))
        if hostsCheckingConnection != nextCheckingConnection {
            hostsCheckingConnection = nextCheckingConnection
        }
        let nextRouteIDs = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.routeID.map { (projection.host.id, $0) }
            })
        if hostRouteIDs != nextRouteIDs { hostRouteIDs = nextRouteIDs }
        let nextSyncErrors = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                projection.syncError.map { (projection.host.id, $0) }
            })
        if hostSyncErrors != nextSyncErrors {
            hostSyncErrors = nextSyncErrors
            hostListStateChanged = true
        }
        let nextEnvironmentNotices = Dictionary(
            uniqueKeysWithValues: current.compactMap { projection in
                HerdrCoreEnvironmentNotice(names: projection.leakedEnvironmentNames)
                    .map { (projection.host.id, $0) }
            })
        if hostCoreEnvironmentNotices != nextEnvironmentNotices {
            hostCoreEnvironmentNotices = nextEnvironmentNotices
        }
        let nextDesktopAppNaming = Dictionary(
            uniqueKeysWithValues: current.lazy.compactMap { $0 as? HerdrCoreConsoleProjection }
                .compactMap { projection in
                    projection.desktopAppNaming.map { (projection.host.id, $0) }
                })
        if hostDesktopAppNaming != nextDesktopAppNaming {
            hostDesktopAppNaming = nextDesktopAppNaming
        }
        let nextGenerations = Dictionary(
            uniqueKeysWithValues: current.map {
                ($0.host.id, $0.transportGeneration)
            })
        if hostConnectionGenerations != nextGenerations {
            hostConnectionGenerations = nextGenerations
        }
        let nextAwaitingSnapshot = Set(
            current.lazy.filter(\.isAwaitingSnapshot).map(\.host.id))
        if hostsAwaitingSnapshot != nextAwaitingSnapshot {
            hostsAwaitingSnapshot = nextAwaitingSnapshot
            hostListStateChanged = true
        }
        let nextAwaitingFreshSnapshot = Set(
            current.lazy.filter(\.isAwaitingFreshSnapshot).map(\.host.id))
        if hostsAwaitingFreshSnapshot != nextAwaitingFreshSnapshot {
            hostsAwaitingFreshSnapshot = nextAwaitingFreshSnapshot
        }
        rebuildCapabilities()
        if rebuildHostIssues() {
            hostListStateChanged = true
        }
        if hostListStateChanged {
            hostListStateRevision &+= 1
        }
    }

    private static func terminalPrecedes(_ lhs: ConsoleTerminal, _ rhs: ConsoleTerminal) -> Bool {
        if lhs.hostName != rhs.hostName { return lhs.hostName < rhs.hostName }
        if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
        if lhs.workspaceOrder != rhs.workspaceOrder { return lhs.workspaceOrder < rhs.workspaceOrder }
        if lhs.tabPosition != rhs.tabPosition {
            return (lhs.tabPosition ?? Int.max) < (rhs.tabPosition ?? Int.max)
        }
        if lhs.snapshotOrder != rhs.snapshotOrder { return lhs.snapshotOrder < rhs.snapshotOrder }
        return lhs.paneID < rhs.paneID
    }

    /// Terminals sort by Host first, so one Host's are a run of their own.
    private func replaceTerminals(of projection: any ConsoleHostProjection) {
        guard !patchTerminals(of: projection) else { return }
        let hostID = projection.host.id
        let next = projection.terminalsByPane.values.sorted(by: Self.terminalPrecedes)
        guard !terminals.lazy.filter({ $0.hostID == hostID }).elementsEqual(next) else { return }
        var merged = terminals.filter { $0.hostID != hostID }
        if let first = next.first {
            let start = merged.firstIndex { Self.terminalPrecedes(first, $0) } ?? merged.endIndex
            merged.insert(contentsOf: next, at: start)
        }
        terminals = merged
    }

    /// False, with nothing published, when a Terminal came, left or moved.
    private func patchTerminals(of projection: any ConsoleHostProjection) -> Bool {
        let hostID = projection.host.id
        let live = projection.terminalsByPane
        let shown = terminals
        guard let start = shown.firstIndex(where: { $0.hostID == hostID }) else { return live.isEmpty }
        let end = start + live.count
        guard end <= shown.count, end == shown.count || shown[end].hostID != hostID else { return false }
        var patches: [(index: Int, terminal: ConsoleTerminal)] = []
        for index in start..<end {
            guard let next = live[shown[index].paneID], !Self.terminalPrecedes(next, shown[index]),
                !Self.terminalPrecedes(shown[index], next)
            else { return false }
            if next != shown[index] { patches.append((index, next)) }
        }
        for patch in patches { terminals[patch.index] = patch.terminal }
        return true
    }

    private func pruneComposerSessions(scopedHostIDs: Set<Host.ID>?) {
        let shownIDs = Set(agentViewers.values.map(\.agent))
        for departed in departedAgents where chatDeparture(of: departed.id) != .restarting {
            if let scopedHostIDs, !scopedHostIDs.contains(departed.hostID) { continue }
            composerDrafts.clearDraft(for: departed.hostID, paneID: departed.agent.paneID)
            if let session = composerSessions[departed.id] {
                session.composer.retireDraft()
                if !shownIDs.contains(departed.id) {
                    session.end()
                    composerSessions[departed.id] = nil
                }
            }
        }
        let targetHostIDs = scopedHostIDs ?? Set(projections.keys)
        var confirmedLivePanesByHost: [Host.ID: Set<String>] = [:]
        for hostID in targetHostIDs {
            guard hostStatuses[hostID] == .connected,
                !hostsAwaitingSnapshot.contains(hostID)
            else { continue }
            var keptPanes = Set((agentRowIndexes[hostID] ?? [:]).keys)
            keptPanes.formUnion(panesAwaitingForeground.filter { $0.hostID == hostID }.map(\.paneID))
            for departed in departedAgents where departed.hostID == hostID && chatDeparture(of: departed.id) == .restarting {
                keptPanes.insert(departed.agent.paneID)
            }
            confirmedLivePanesByHost[hostID] = keptPanes
            composerDrafts.pruneAbsentPanes(on: hostID, keeping: keptPanes)
        }
        guard !composerSessions.isEmpty else { return }
        for (id, session) in Array(composerSessions) {
            guard let keptPanes = confirmedLivePanesByHost[id.hostID],
                !keptPanes.contains(id.paneID)
            else { continue }
            // Fresh inventory confirmed this pane is gone (including externally
            // closed tmux panes that emit no departed entry). Retire its live
            // draft and persistence, and drop the session once off-screen.
            session.composer.retireDraft()
            if !shownIDs.contains(id) {
                session.end()
                composerSessions[id] = nil
            }
        }
    }

    private func reconcileTerminalConnections(_ current: [any ConsoleHostProjection]) {
        for projection in current {
            let hostID = projection.host.id
            let generation = projection.transportGeneration
            if terminalTransportGenerations[hostID] != generation {
                terminalTransportGenerations[hostID] = generation
                Task { [weak self, weak projection] in
                    guard let self, let projection, projections[hostID] === projection,
                        projection.transportGeneration == generation
                    else { return }
                    let isCurrent: @MainActor () -> Bool = { [weak self, weak projection] in
                        guard let self, let projection else { return false }
                        return projections[hostID] === projection
                            && projection.transportGeneration == generation
                    }
                    await terminalConnections.transportGenerationDidChange(
                        generation, for: hostID, isCurrent: isCurrent)
                    await agentTerminals.transportGenerationDidChange(
                        generation, for: hostID, isCurrent: isCurrent)
                }
            }
            guard !projection.isAwaitingSnapshot,
                projection.status == .connected,
                terminalSnapshotRevisions[hostID] != projection.sidebarRevision
            else { continue }
            terminalSnapshotRevisions[hostID] = projection.sidebarRevision
            // An Agent's terminal is its detail's, on a Rex Host too (ADR 0056):
            // each block has one holder.
            let identities = Set(
                projection.terminalsByPane.values.filter { !$0.isAgent }.map {
                    ShellTerminalIdentity(
                        paneID: $0.paneID, tabID: $0.tabID, terminalID: $0.terminalID)
                })
            let revision = projection.sidebarRevision
            // A tmux or Rex Host can restart its server on the same SSH connection,
            // and a tmux one reuse an address such as `%0`, without bumping
            // `transportGeneration`.
            let kind = projection.host.serverKind
            let serverInstance = kind == .tmux || kind == .rex || kind == .cmux ? projection.inventoryCore : nil
            let tmuxServerInstance = kind == .tmux ? serverInstance : nil
            // A detail stays on a departed Agent, and so does its terminal.
            let agents = Array(projection.agentsByPane.values)
                + Array(projection.departedAgentsByPane.values)
            let isCurrent: @MainActor () -> Bool = { [weak self, weak projection] in
                guard let self, let projection else { return false }
                return projections[hostID] === projection && !projection.isAwaitingSnapshot
                    && projection.status == .connected && projection.sidebarRevision == revision
            }
            Task {
                await terminalConnections.reconcile(
                    hostID: hostID, identities: identities, serverInstance: serverInstance,
                    isCurrent: isCurrent)
                await agentTerminals.reconcile(
                    hostID: hostID, agents: agents, tmuxServerInstance: tmuxServerInstance, isCurrent: isCurrent)
            }
        }
    }

    /// Chat needs each Host's platform before it can offer itself. Asking as
    /// soon as a connection lists a Claude or Codex Agent means a detail
    /// opening on Chat rarely has to show the terminal first. The answer is
    /// usually already known to the transport, which learned it connecting.
    /// A core Host's Add needs it too, once an Agent has a Composer to show it.
    private func requestHostPlatforms(_ current: [any ConsoleHostProjection]) {
        let nextSyncEntries = catalog.map { host -> HostPlatformSyncEntry in
            let projection = projections[host.id]
            let caps = capabilities(for: host.id)
            return HostPlatformSyncEntry(
                hostID: host.id,
                hostName: host.hostName,
                status: projection?.status,
                isAwaitingSnapshot: projection?.isAwaitingSnapshot ?? true,
                transportGeneration: projection?.transportGeneration ?? 0,
                kernel: projection?.kernel,
                platform: hostPlatforms[host.id],
                isNativeWindowsCore: caps.isNativeWindowsCore,
                isNativeWindowsTUI: caps.isNativeWindowsTUI)
        }
        if lastHostPlatformSyncEntries != nextSyncEntries {
            lastHostPlatformSyncEntries = nextSyncEntries
            updateSwarmTab()
            copyDiagnostics(to: Array(projections.values))
        }
        for projection in current
        where projection.status == .connected && !projection.isAwaitingSnapshot {
            let hostID = projection.host.id
            // A Rex Host is POSIX without a probe (ADR 0056).
            guard projection.host.serverKind != .rex,
                projection.host.serverKind != .tmux, projection.host.serverKind != .cmux,
                hostPlatformGenerations[hostID] != projection.transportGeneration,
                mayOfferChat(on: projection)
                    || (projection.host.serverKind == .herdrCore
                        && (herdrAppRename || composerSessions.keys.contains { $0.hostID == hostID }))
            else { continue }
            Task { [weak self] in await self?.resolveHostPlatform(hostID) }
        }
    }

    private func mayOfferChat(on projection: any ConsoleHostProjection) -> Bool {
        let chat =
            projection.host.serverKind == .herdrCore
            ? prefetchesProcessBoundChats
                && (projection.kernel == HerdrCoreLocator.linuxKernel || projection.kernel == HerdrCoreLocator.macOSKernel)
            : projection.host.capabilities.chat
        return chat
            && projection.agentsByPane.values.contains(where: {
                AgentChatAvailability.mayOfferChat(for: $0.agent, hasAdapter: { chatAdapter($0) != nil })
            })
    }

    /// All current terminal Panes, including Agents, across the Workspace's Tabs.
    func terminals(on hostID: Host.ID, workspaceID: String) -> [ConsoleTerminal] {
        terminals.filter { $0.hostID == hostID && $0.workspaceID == workspaceID }
    }

    private func effectiveSidebarSnapshot(for hostID: Host.ID) -> AgentRowLayoutSnapshot? {
        if let snapshot = sidebarSnapshots.snapshot(for: hostID) {
            return snapshot
        }
        guard let host = projections[hostID]?.host,
            let cached = cachedChats.sidebarSnapshot(on: host),
            isActive || !cachedChats.agents(on: host).isEmpty
        else { return nil }
        if case .loaded(nil) = sidebarSnapshots.states[hostID] {
            return nil
        }
        return cached
    }

    /// A core, tmux or Rex Host follows no plugin, and starts from
    /// `rowLayoutWithoutPlugin`.
    func rowLayout(for hostID: Host.ID) -> AgentRowLayout {
        let kind = catalogByID[hostID]?.serverKind
        return rowLayouts.resolvedLayout(
            for: hostID, pluginSnapshot: effectiveSidebarSnapshot(for: hostID),
            followsPlugin: kind == nil || kind == .herdrTUI, withoutPlugin: .withoutPlugin(on: kind))
    }

    /// Where the rows of a Host that follows no plugin start until it saves
    /// its own, which Agent List Fields starts editing from too.
    func rowLayoutWithoutPlugin(for hostID: Host.ID) -> AgentRowLayout {
        .withoutPlugin(on: catalogByID[hostID]?.serverKind)
    }

    /// The fields this Host's Live Activity carries. Label fields are only for
    /// a core Host, whose Helper reads them: a Herdr TUI Host has no label to
    /// show, and plugin 0.8.0 reads a field it does not know as a malformed
    /// layout, which costs that Host all of its Live Activity rows.
    func liveActivityRowLayout(for hostID: Host.ID) -> AgentRowLayout {
        let layout = rowLayout(for: hostID)
        return coreHost(hostID) == nil ? layout.droppingTerminalLabels() : layout
    }

    /// The labels on the Host's Terminals right now, offered as row fields.
    func terminalLabelKeys(on hostID: Host.ID) -> [String] {
        projections[hostID]?.terminalLabelKeys ?? []
    }

    func refreshSidebarLayouts() async {
        let current = Array(projections.values)
        await withTaskGroup(of: Void.self) { group in
            for projection in current {
                group.addTask { await projection.refreshSidebarMetadata() }
            }
        }
        flushScheduledRebuild()
        agyTitles.bumpRefreshEpoch()
        reconcileAgyAnnotationTitles()
        await sidebarSnapshots.refresh(transports: self) { [weak self] in
            self?.rebuildAgentOrder()
        }
    }

    func agentUsageStore(for hostID: Host.ID) -> AgentUsageStore {
        if let store = agentUsageStores[hostID] { return store }
        let store = AgentUsageStore(hostID: hostID, reader: .init { [weak self] timeZone, claudeLimits, codexLimits, agyLimits, force in
            guard let self else { throw TransportError.cancelled }
            if let host = self.cmuxHost(hostID) {
                return try await self.withCmuxHelperConnection(host) { helperHost, _ in
                    try await AgentUsageStore.reading(
                        overHelper: helperHost, session: "",
                        timeZone: timeZone, claudeLimits: claudeLimits,
                        codexLimits: codexLimits, agyLimits: agyLimits, force: force)
                }
            }
            if let host = self.coreHost(hostID) {
                return try await self.withCoreConnection(host) { transport in
                    try await AgentUsageStore.reading(
                        overHelper: transport.hostHelperHost, session: host.sessionName,
                        timeZone: timeZone, claudeLimits: claudeLimits,
                        codexLimits: codexLimits, agyLimits: agyLimits, force: force)
                }
            }
            if let host = self.tmuxHost(hostID) {
                return try await self.withTmuxConnection(host) { transport in
                    try await AgentUsageStore.reading(
                        overHelper: transport.hostHelperHost, tmuxSocket: host.tmuxSocketName,
                        tmuxPaths: host.storedTmuxPaths, timeZone: timeZone,
                        claudeLimits: claudeLimits, codexLimits: codexLimits, agyLimits: agyLimits, force: force)
                }
            }
            if let host = self.rexHost(hostID) {
                return try await self.withRexHelperConnection(host) { helperHost, _, rexSocket in
                    try await AgentUsageStore.reading(
                        overHelper: helperHost, rexSocket: rexSocket,
                        timeZone: timeZone, claudeLimits: claudeLimits,
                        codexLimits: codexLimits, agyLimits: agyLimits, force: force)
                }
            }
            return try await self.withNotificationTransport(for: hostID) { transport in
                try await AgentUsageStore.reading(
                    over: transport, timeZone: timeZone, claudeLimits: claudeLimits,
                    codexLimits: codexLimits, agyLimits: agyLimits)
            }
        }, limits: usageSettings.choice(for: usageRecordIDs(sharingHostWith: hostID)).limits)
        store.didChange = { [weak self] in self?.publishUsageWidgets() }
        agentUsageStores[hostID] = store
        return store
    }

    func agentUsageStoreIfRead(for hostID: Host.ID) -> AgentUsageStore? {
        guard isUsageEnabled, usageSettings.choice(for: usageRecordIDs(sharingHostWith: hostID)).readsUsage else {
            return nil
        }
        return agentUsageStore(for: hostID)
    }

    func usageChoice(for host: AgentUsageHost) -> AgentUsageHostChoice {
        usageSettings.choice(for: host.records.map(\.id))
    }

    func setUsageChoice(_ choice: AgentUsageHostChoice, for host: AgentUsageHost) {
        let records = host.records.map(\.id)
        guard choice != usageSettings.choice(for: records) else { return }
        usageSettings.setChoice(choice, for: records)
        applyUsageChoice(choice, to: records)
        publishUsageWidgets()
        refreshStaleWidgetUsage()
    }

    private func applyUsageChoice(_ choice: AgentUsageHostChoice, to records: [Host.ID]) {
        for id in records {
            if choice.readsUsage {
                agentUsageStores[id]?.limits = choice.limits
            } else {
                widgetUsageRefreshes.removeValue(forKey: id)?.task.cancel()
                agentUsageStores.removeValue(forKey: id)?.invalidate()
                do {
                    try AgentUsageReportCache.standard.remove(id)
                } catch {
                    AppLog.event(
                        .warn, .app, "Failed to remove cached usage report after disabling usage",
                        fields: ["hostID": id.uuidString, "error": "\(error)"])
                }
            }
        }
    }

    private func applyUsageChoices() {
        for machine in HostMachine.grouped(catalog.filter(\.serverKind.hasHostIntegrations)) {
            let records = machine.members.map(\.id)
            applyUsageChoice(usageSettings.choice(for: records), to: records)
        }
    }

    private func usageRecordIDs(sharingHostWith id: Host.ID) -> [Host.ID] {
        HostMachine.grouped(catalog.filter(\.serverKind.hasHostIntegrations))
            .first { $0.members.contains { $0.id == id } }?.members.map(\.id) ?? [id]
    }

    var usageHosts: [AgentUsageHost] {
        AgentUsageHost.grouped(catalog.filter(\.serverKind.hasHostIntegrations))
    }

    var everyUsageHostIsOff: Bool {
        let hosts = usageHosts
        return !hosts.isEmpty && hosts.allSatisfy { !usageChoice(for: $0).readsUsage }
    }

    func readsUsageOverHostHelper(_ host: AgentUsageHost) -> Bool {
        Self.readsUsageOverHostHelper(usageRecord(of: host))
    }

    func claudeAccountsRequirement(for host: AgentUsageHost) -> String? {
        agentUsageStores[usageRecord(of: host).id]?.claudeAccountsRequirement
    }

    private static func readsUsageOverHostHelper(_ record: Host) -> Bool {
        record.serverKind == .herdrCore || record.serverKind == .tmux || record.serverKind == .rex || record.serverKind == .cmux
    }

    func agentUsageEntries(for records: [Host]) -> [AgentUsageHostEntry] {
        AgentUsageHost.grouped(records).filter { usageChoice(for: $0).readsUsage }.map { host in
            let record = usageRecord(of: host)
            let store = agentUsageStore(for: record.id)
            return AgentUsageHostEntry(
                id: host.id, name: host.name, store: store,
                isConnected: usageHasConnection(record, state: store.state),
                readsOverHostHelper: Self.readsUsageOverHostHelper(record),
                recordID: record.id,
                servers: host.records.map { .init(id: $0.id, store: agentUsageStore(for: $0.id)) })
        }
    }

    func usageRecord(of host: AgentUsageHost) -> Host {
        let chosen = AgentUsageHost.chosen(among: host.records.map { record in
            let state = agentUsageStores[record.id]?.state ?? .idle
            return (state, usageHasConnection(record, state: state))
        })
        return host.records[chosen]
    }

    private func usageHasConnection(_ host: Host, state: AgentUsageStore.State) -> Bool {
        if hostStatuses[host.id] == .connected { return true }
        return (host.serverKind == .herdrCore || host.serverKind == .tmux || host.serverKind == .rex || host.serverKind == .cmux) && !state.couldNotReachHost
    }

    func hostAccountsStore(for hostID: Host.ID) -> HostAccountsStore {
        if let store = hostAccountsStores[hostID] { return store }
        let store = HostAccountsStore(
            hostID: hostID,
            onHost: { [weak self] operation in
                guard let self else { throw TransportError.cancelled }
                try await self.withUsageHost(for: hostID, operation)
            },
            fileGate: usageAccountFileGate,
            usage: { [weak self] in self?.agentUsageStoreIfRead(for: hostID) })
        hostAccountsStores[hostID] = store
        return store
    }

    func accountVariable(for kind: SupportedAgentKind, on hostID: Host.ID) async throws -> String? {
        if projections[hostID] is RexConsoleProjection, isNativeWindows(hostID) {
            return kind.configDirectoryVariable
        }
        let store = hostAccountsStore(for: hostID)
        try await store.load()
        return store.variable(for: kind)
    }

    /// One Account a Launch Preset can name: its folder with `~` for the
    /// home, so one preset serves every Host that keeps it there.
    struct PresetAccountChoice: Hashable, Identifiable {
        let name: String
        let directory: String
        let hostName: String
        var id: String { directory }
    }

    /// Loads every Host's Accounts, for a preset's Account picker.
    func loadAllHostAccounts() async {
        for host in catalog { try? await hostAccountsStore(for: host.id).load() }
    }

    /// The Accounts of `kind` the Hosts loaded so far keep, each folder once.
    func presetAccountChoices(for kind: SupportedAgentKind) -> [PresetAccountChoice] {
        var choices: [PresetAccountChoice] = []
        for host in catalog {
            guard let store = hostAccountsStores[host.id] else { continue }
            for account in store.file.accounts(for: kind) {
                let directory = AccountsListing.displayDirectory(account.directory, home: store.hostHome)
                guard !choices.contains(where: { $0.directory == directory }) else { continue }
                choices.append(.init(name: account.name, directory: directory, hostName: host.displayName))
            }
        }
        return choices
    }

    /// Whether Usage is on: its tab, its Host section, and its reads.
    var isUsageEnabled: Bool { usageSettings.isEnabled }

    /// Turning Usage off ends its reads and forgets its figures, here and in
    /// the widgets. Each Host's Usage choices stay for when it returns, and
    /// the widgets read again then if any is installed.
    func setUsageEnabled(_ enabled: Bool) {
        guard enabled != isUsageEnabled else { return }
        usageSettings.setEnabled(enabled)
        if !enabled {
            for refresh in widgetUsageRefreshes.values { refresh.task.cancel() }
            widgetUsageRefreshes.removeAll()
            for store in agentUsageStores.values { store.invalidate() }
            agentUsageStores.removeAll()
        }
        publishUsageWidgets()
        refreshStaleWidgetUsage()
    }

    var isGitHubEnabled: Bool { gitHub.settings.isEnabled }

    /// Turning GitHub off stops its reads and removes every list, here and
    /// on the device; the chosen Host stays for when it returns.
    func setGitHubEnabled(_ enabled: Bool) {
        guard enabled != isGitHubEnabled else { return }
        gitHub.settings.setEnabled(enabled)
        if !enabled {
            gitHub.reset()
            gitHubDesktopRoutes.removeAll()
        }
    }

    /// Hands every catalog Host's current Usage reading to the widgets, each
    /// Host once through the Server it is read through now.
    private func publishUsageWidgets() {
        guard let usageWidgets else { return }
        guard isUsageEnabled else {
            usageWidgets.publishUsageOff(hosts: usageCatalog)
            return
        }
        usageWidgets.publish(AgentUsageHost.grouped(usageCatalog).map { host in
            let record = usageRecord(of: host)
            let store = agentUsageStores[record.id]
            let state = store?.state ?? .idle
            return AgentUsageWidgetReading(
                id: host.id, name: host.name, state: state, readAt: store?.readAt,
                isConnected: usageHasConnection(record, state: state),
                keepsLastAnswerUntilRead: record.serverKind == .herdrCore || record.serverKind == .tmux || record.serverKind == .rex || record.serverKind == .cmux)
        })
    }

    private var usageCatalog: [Host] {
        HostMachine.grouped(catalog.filter(\.serverKind.hasHostIntegrations)).flatMap { machine in
            usageSettings.choice(for: machine.members.map(\.id)).readsUsage ? machine.members : []
        }
    }

    private func canReadUsageForWidgets(_ id: Host.ID) -> Bool {
        hostStatuses[id] == .connected || coreHost(id) != nil || tmuxHost(id) != nil || rexHost(id) != nil
    }

    /// Reads Usage again for each Host that can be read and whose widget figures
    /// went stale, so returning to the app updates the widgets without opening
    /// Usage. A stale Host is read through every one of its Servers, so the
    /// widgets follow whichever one answers. Nothing is read while no Usage
    /// widget is installed.
    private func refreshStaleWidgetUsage() {
        guard let usageWidgets, isActive, isUsageEnabled else { return }
        let recordIDs = AgentUsageHost.grouped(usageCatalog).flatMap { host -> [Host.ID] in
            let readAt = host.records.compactMap { agentUsageStores[$0.id]?.figuresReadAt }.max()
            guard usageWidgets.isStale(host.id, readAt: readAt) else { return [] }
            return host.records.map(\.id).filter { id in
                canReadUsageForWidgets(id) && widgetUsageRefreshes[id] == nil
                    && agentUsageStores[id]?.isLoading != true
            }
        }
        for id in recordIDs {
            let refresh = UUID()
            let task = Task { [weak self] in
                defer {
                    if self?.widgetUsageRefreshes[id]?.id == refresh { self?.widgetUsageRefreshes[id] = nil }
                }
                guard await usageWidgets.widgetsInstalled(), !Task.isCancelled, let self,
                    canReadUsageForWidgets(id)
                else { return }
                await agentUsageStore(for: id).refresh()
            }
            widgetUsageRefreshes[id] = (refresh, task)
        }
    }

    /// Settings' plugin requirement notes: each Host's plugin, read on its
    /// current connection.
    func refreshPluginStatuses(for hostIDs: [Host.ID]) async {
        await pluginStatuses.refresh(hostIDs, transports: self)
    }

    /// Settings' Sync from plugin: one Host's layout file, on its current
    /// connection. nil means the Host has no connection to read from.
    func refreshSidebarLayout(for hostID: Host.ID) async -> HerdrSidebarSnapshotStore.HostState? {
        await sidebarSnapshots.refresh(hostID, transports: self) { [weak self] in
            self?.rebuildAgentOrder()
        }
    }

    /// Antigravity CLI and Claude Code report `Idle` or `Done` once a
    /// foreground turn finishes, even while their Subagents, Workflows,
    /// Swarm task workers, background commands, or Monitors keep running.
    /// Present the Agent as `Working` across Console and Composer surfaces
    /// while a live connected transcript confirms running, non-stale
    /// Background Work.
    private func applyingBackgroundWork(to row: ConsoleAgent) -> ConsoleAgent {
        guard row.agent.status != .blocked,
            visibleClaudeDialogs[row.id] == nil,
            !visibleAgyDialogs.contains(row.id),
            let program = ChatProgram(rawValue: row.agent.kind),
            program.promotesBackgroundWorkToWorking,
            row.agent.status == .idle || row.agent.status == .done,
            hostStatuses[row.hostID] == .connected,
            !hostsAwaitingSnapshot.contains(row.hostID),
            let store = chatStores[row.id],
            store.program == program,
            store.blocked.content == .none,
            store.hasRunningBackgroundWork,
            store.agent.terminalID == row.agent.terminalID,
            store.agent.workspaceID == row.agent.workspaceID,
            store.agent.tabID == row.agent.tabID,
            store.agent.paneID == row.agent.paneID
        else {
            return row
        }
        var copy = row
        copy.agent.status = .working
        return copy
    }

    /// Returns a lightweight swimlane snapshot when an Agent has subagents,
    /// teammates, workflows, or a native swarm; nil otherwise.
    private(set) var swimlanes: [ConsoleAgent.ID: AgentSwimlaneSnapshot] = [:]

    func swimlane(for agentID: ConsoleAgent.ID) -> AgentSwimlaneSnapshot? {
        swimlanes[agentID]
    }

    private func catalogServerOrder() -> [Host.ID: Int] {
        Dictionary(catalog.enumerated().map { ($0.element.id, $0.offset) }) { first, _ in first }
    }

    private func rebuildAgentOrder() {
        orderedPinsRevision = pins.revision
        let unsorted = projections.values.flatMap { $0.agentsByPane.values }.map(presented)
        publishSorted(unsorted)
        let listed = Set(unsorted.map(\.id))
        if listedAgentIDs != listed { listedAgentIDs = listed }
        rebuildSwimlanes()
        rebuildChatDisplayAgents()
    }

    private func presented(_ row: ConsoleAgent) -> ConsoleAgent {
        applyingBackgroundWork(to: applyingClientTitles(to: row))
    }

    private func publishSorted(_ unsorted: [ConsoleAgent]) {
        let span = PerfTrace.begin("console.rebuild.order")
        defer { PerfTrace.end(span) }
        #if DEBUG
        agentSortCountForTesting += 1
        #endif
        let pinRanks = Dictionary(uniqueKeysWithValues: unsorted.compactMap { agent in
            pins.pinRank(hostID: agent.hostID, paneID: agent.agent.paneID)
                .map { (agent.id, $0) }
        })
        let nextAgents = unsorted.consoleSorted(serverOrder: catalogServerOrder()) {
            pinRanks.isEmpty ? nil : pinRanks[$0.id]
        }
        guard agents != nextAgents else { return }
        agents = nextAgents
        agentRowIndexes = [:]
        for (index, row) in nextAgents.enumerated() {
            agentRowIndexes[row.hostID, default: [:]][row.agent.paneID] = index
        }
        hasAgyAgents = nextAgents.contains { $0.agent.kind == ChatProgram.agy.rawValue }
        updateAgentFocusCells(for: nextAgents)
        publishExternalAgentSurfaces(for: nextAgents)
    }

    private func publishExternalAgentSurfaces(for snapshot: [ConsoleAgent]) {
        actionQueueWidget.publish(snapshot)
        spotlightIndexTask?.cancel()
        let indexer = spotlightIndexer
        spotlightIndexTask = Task { await indexer.update(snapshot) }
    }

    /// Replaces the rows these Hosts changed where they stand, sorting only
    /// when one moved. False, with nothing published, when one came or left.
    private func patchAgentRows(on targets: [any ConsoleHostProjection]) -> Bool {
        guard orderedPinsRevision == pins.revision else { return false }
        let shown = agents
        var patches: [(index: Int, row: ConsoleAgent)] = []
        func patch(_ live: ConsoleAgent, at index: Int) {
            let next = presented(live)
            if next != shown[index] { patches.append((index, next)) }
        }
        for projection in targets {
            let indexes = agentRowIndexes[projection.host.id] ?? [:]
            guard indexes.count == projection.agentsByPane.count else { return false }
            for (paneID, live) in projection.agentsByPane {
                guard let index = indexes[paneID] else { return false }
                patch(live, at: index)
            }
        }
        // A Chat's dialog can hide its Background Work with no word from its Host.
        let targetIDs = Set(targets.map(\.host.id))
        for id in chatStores.keys where !targetIDs.contains(id.hostID) {
            guard let index = agentRowIndexes[id.hostID]?[id.paneID],
                let live = projections[id.hostID]?.agentsByPane[id.paneID]
            else { continue }
            patch(live, at: index)
        }
        if patches.contains(where: { !$0.row.sortsAlike(shown[$0.index]) }) {
            var nextAgents = shown
            for patch in patches { nextAgents[patch.index] = patch.row }
            publishSorted(nextAgents)
            return true
        }
        for patch in patches {
            agents[patch.index] = patch.row
            if patch.row.agent.kind == ChatProgram.agy.rawValue { hasAgyAgents = true }
            let live = (terminalID: patch.row.agent.terminalID, status: patch.row.agent.status)
            liveFocusByAgent[patch.row.id] = live
            if let cell = agentFocusCells[patch.row.id] { Self.update(cell, to: live) }
        }
        if !patches.isEmpty {
            publishExternalAgentSurfaces(for: agents)
        }
        return true
    }

    private func rebuildSwimlanes() {
        var nextSwimlanes: [ConsoleAgent.ID: AgentSwimlaneSnapshot] = [:]
        for (id, store) in chatStores where listedAgentIDs.contains(id) {
            if let snapshot = AgentSwimlaneSnapshot.build(
                backgroundWork: store.backgroundWork.rows.map(\.item),
                swarm: store.agySwarm)
            {
                nextSwimlanes[id] = snapshot
            }
        }
        if swimlanes != nextSwimlanes { swimlanes = nextSwimlanes }
    }

    /// Per-Agent focus metadata cell for `AgentDetailView.focusViewingState`.
    /// Reading this subscribes only to this Agent's `terminalID` and `status`,
    /// leaving the detail untouched by sibling Agent updates.
    func focusCell(for id: ConsoleAgent.ID) -> AgentFocusCell {
        if let existing = agentFocusCells[id] {
            return existing
        }
        let live = liveFocusByAgent[id]
        let cell = AgentFocusCell(terminalID: live?.terminalID, status: live?.status)
        agentFocusCells[id] = cell
        return cell
    }

    private func updateAgentFocusCells(for nextAgents: [ConsoleAgent]) {
        var nextLiveFocus: [ConsoleAgent.ID: (terminalID: String, status: AgentStatus)] = [:]
        nextLiveFocus.reserveCapacity(nextAgents.count)
        for row in nextAgents {
            nextLiveFocus[row.id] = (row.agent.terminalID, row.agent.status)
        }
        liveFocusByAgent = nextLiveFocus
        guard !agentFocusCells.isEmpty else { return }
        for (id, cell) in agentFocusCells { Self.update(cell, to: nextLiveFocus[id]) }
        if agentFocusCells.count > 128 {
            let shownIDs = Set(agentViewers.values.map(\.agent))
            agentFocusCells = agentFocusCells.filter { id, _ in
                nextLiveFocus[id] != nil || shownIDs.contains(id)
            }
        }
    }

    private static func update(_ cell: AgentFocusCell, to live: (terminalID: String, status: AgentStatus)?) {
        if cell.terminalID != live?.terminalID { cell.terminalID = live?.terminalID }
        if cell.status != live?.status { cell.status = live?.status }
    }

    private func rebuildCapabilities() {
        var next: [Host.ID: HostCapabilities] = [:]
        next.reserveCapacity(catalog.count)
        for host in catalog {
            next[host.id] = HostCapabilities(
                serverKind: host.serverKind,
                platform: hostPlatforms[host.id],
                desktopAppNaming: hostDesktopAppNaming[host.id],
                coreKernel: hostCoreKernels[host.id],
                coreLinuxChatPrograms: coreLinuxChatPrograms,
                coreMacOSChatPrograms: coreMacOSChatPrograms,
                coreWindowsChatPrograms: coreWindowsChatPrograms,
                isLocatingCore: hostStatuses[host.id] == .connecting,
                rexAcceptsCommand: (projections[host.id] as? RexConsoleProjection)?.acceptsAgentCommand == true,
                rexAPIRevision: (projections[host.id] as? RexConsoleProjection)?.apiRevision)
        }
        if hostCapabilities != next {
            let beganReading = Set(next.compactMap { id, offers in
                offers.rowsReadChanges && hostCapabilities[id]?.rowsReadChanges == false ? id : nil
            })
            hostCapabilities = next
            gitHub.refreshHosts()
            if !beganReading.isEmpty {
                rowChanges.readsBegan(for: chatDisplayAgents.filter { beganReading.contains($0.hostID) })
            }
        }
    }

    @discardableResult
    private func rebuildHostIssues() -> Bool {
        var changed = false
        if !acknowledgedHostErrorIDs.isEmpty {
            var connectedIDs: [Host.ID] = []
            for group in ConsoleHostSectionGroup.grouping(catalog) {
                let hasConnectedServer = group.servers.contains { hostStatuses[$0.id] == .connected }
                let hasConnectedSyncError = group.servers.contains {
                    hostStatuses[$0.id] == .connected && hostSyncErrors[$0.id] != nil
                }
                if hasConnectedServer && !hasConnectedSyncError {
                    connectedIDs.append(contentsOf: group.servers.map(\.id))
                }
            }
            if !connectedIDs.isEmpty, acknowledgedHostErrors.clear(connectedIDs) {
                acknowledgedHostErrorIDs = acknowledgedHostErrors.acknowledgedIDs
                changed = true
            }
        }
        let next = PerfTrace.span("console.host-issues") {
            catalog.compactMap { host in
                ConsoleHostStatusPresentation(
                    host: host,
                    status: hostStatuses[host.id],
                    standingFailure: hostStandingFailures[host.id],
                    isAwaitingSnapshot: hostsAwaitingSnapshot.contains(host.id),
                    syncError: hostSyncErrors[host.id])
            }
        }
        if hostIssues != next {
            hostIssues = next
            changed = true
        }
        let nextMachines = perHostIssues(for: catalog, includingAcknowledged: true)
        if machineIssues != nextMachines {
            machineIssues = nextMachines
            changed = true
        }
        let nextVisibleMachines = perHostIssues(for: catalog, includingAcknowledged: false)
        if visibleMachineIssues != nextVisibleMachines {
            visibleMachineIssues = nextVisibleMachines
            changed = true
        }
        return changed
    }

    private static func sameHostBuffer(_ lhs: [Host], _ rhs: [Host]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { lBuf in
            rhs.withUnsafeBufferPointer { rBuf in
                guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else { return false }
                return lBase == rBase
            }
        }
    }

    /// One condition for each Host among `hosts`, reusing `machineIssues`
    /// when `hosts` matches the synced `catalog`.
    func machineIssues(for hosts: [Host]) -> [ConsoleHostStatusPresentation] {
        (Self.sameHostBuffer(hosts, catalog) || hosts == catalog)
            ? machineIssues : perHostIssues(for: hosts, includingAcknowledged: true)
    }

    /// One unacknowledged condition for each Host among `hosts`, for the
    /// floating status badge and Host issues sheet.
    func visibleMachineIssues(for hosts: [Host]) -> [ConsoleHostStatusPresentation] {
        (Self.sameHostBuffer(hosts, catalog) || hosts == catalog)
            ? visibleMachineIssues : perHostIssues(for: hosts, includingAcknowledged: false)
    }

    private func perHostIssues(
        for hosts: [Host], includingAcknowledged: Bool
    ) -> [ConsoleHostStatusPresentation] {
        PerfTrace.span("console.machine-issues") {
            ConsoleHostStatusPresentation.perHost(
                hosts, statuses: hostStatuses, standingFailures: hostStandingFailures,
                awaitingSnapshot: hostsAwaitingSnapshot, syncErrors: hostSyncErrors,
                excludingAcknowledged: includingAcknowledged ? [] : acknowledgedHostErrorIDs)
        }
    }

    /// Actionable status presentations for `hosts`, reusing `hostIssues` when
    /// `hosts` matches the synced `catalog`.
    func hostIssues(for hosts: [Host]) -> [ConsoleHostStatusPresentation] {
        if Self.sameHostBuffer(hosts, catalog) || hosts == catalog {
            return hostIssues
        }
        return PerfTrace.span("console.host-issues") {
            hosts.compactMap { host in
                ConsoleHostStatusPresentation(
                    host: host,
                    status: hostStatuses[host.id],
                    standingFailure: hostStandingFailures[host.id],
                    isAwaitingSnapshot: hostsAwaitingSnapshot.contains(host.id),
                    syncError: hostSyncErrors[host.id])
            }
        }
    }

    private func showsSavedChats(for projection: any ConsoleHostProjection) -> Bool {
        guard projection.status != .connected || projection.isAwaitingSnapshot else { return false }
        let host = projection.host
        return capabilities(for: host.id).chat || !cachedChats.agents(on: host).isEmpty
    }

    private func agentsWithVisibleDialogs() -> [ConsoleAgent] {
        let liveClaudeDialogs = visibleClaudeDialogs.filter { id, run in
            (projections[id.hostID] as? CmuxConsoleProjection)?.claudeRuns[id.paneID]?.id == run
        }
        var liveAgyDialogs: Set<ConsoleAgent.ID> = []
        for agent in agents where agent.agent.kind == ChatProgram.agy.rawValue {
            guard hostStatuses[agent.hostID] == .connected,
                !hostsAwaitingSnapshot.contains(agent.hostID),
                let store = chatStores[agent.id],
                store.program == .agy,
                store.agent.terminalID == agent.agent.terminalID
            else { continue }
            switch store.blocked.content {
            case .card, .generic:
                liveAgyDialogs.insert(agent.id)
            case .unreadable, .none:
                break
            }
        }
        guard !liveClaudeDialogs.isEmpty || !liveAgyDialogs.isEmpty else { return agents }
        return agents.map { agent in
            var row = agent
            if liveClaudeDialogs[row.id] != nil || liveAgyDialogs.contains(row.id) {
                row.agent.status = .blocked
            }
            return row
        }.consoleSorted(serverOrder: catalogServerOrder()) { [pins] in
            pins.pinRank(hostID: $0.hostID, paneID: $0.agent.paneID)
        }
    }

    private func rebuildChatDisplayAgents() {
        let now = chatDisplayClock.now()
        if let deadline = nextChatDisplayPublication, now < deadline {
            guard pendingChatDisplay == nil else { return }
            pendingChatDisplay = Task { [weak self, clock = chatDisplayClock] in
                let delay = deadline - clock.now()
                if delay > .zero { try? await clock.sleep(delay) }
                guard !Task.isCancelled, let self else { return }
                self.pendingChatDisplay = nil
                self.rebuildChatDisplayAgents()
            }
            return
        }
        pendingChatDisplay?.cancel()
        pendingChatDisplay = nil
        let span = PerfTrace.begin("console.chat-display-agents")
        defer { PerfTrace.end(span) }
        let live = listedAgentIDs
        let savedPairs = projections.values.flatMap {
            projection -> [(agent: ConsoleAgent, readiness: HostReadiness)] in
            guard showsSavedChats(for: projection) else { return [] }
            let saved = cachedChats.agents(on: projection.host)
                .filter { !live.contains($0.id) }
                .map { pendingTitleRenames.applying(to: $0) }
            guard !saved.isEmpty else { return [] }
            let hostReadiness = readiness(of: projection.host)
            return saved.map { ($0, hostReadiness) }
        }
        let nextDisplay: [ConsoleAgent]
        let nextSavedEntries: [ConsoleAgent.ID: HostReadiness]
        let displayedLive = agentsWithVisibleDialogs()
        if savedPairs.isEmpty {
            nextDisplay = displayedLive
            nextSavedEntries = [:]
        } else {
            let serverOrder = catalogServerOrder()
            nextDisplay =
                displayedLive
                + savedPairs.map(\.agent).consoleSorted(serverOrder: serverOrder) { [pins] in
                    pins.pinRank(hostID: $0.id.hostID, paneID: $0.id.paneID)
                }
            nextSavedEntries = Dictionary(savedPairs.map { ($0.agent.id, $0.readiness) }) {
                first, _ in first
            }
        }
        if savedChatEntries != nextSavedEntries { savedChatEntries = nextSavedEntries }
        var nextStructures: [Host.ID: [ChatCachedWorkspace]] = [:]
        for projection in projections.values where showsSavedChats(for: projection) {
            let structure = cachedChats.structure(on: projection.host)
            if !structure.isEmpty { nextStructures[projection.host.id] = structure }
        }
        if savedWorkspaceStructures != nextStructures {
            savedWorkspaceStructures = nextStructures
            savedWorkspaceStructuresRevision &+= 1
        }
        let line = cachedOrOrderedSwitcherAgents(nextDisplay, savedStructures: nextStructures)
        let reconnectingHostIDs = currentReconnectingHostIDs()
        let nextObservations = Dictionary(
            displayedLive.map { ($0.id, unreadObservation(for: $0)) },
            uniquingKeysWith: { first, _ in first })
        let unreadChanged = nextObservations != lastObservedUnreadObservations
        var liveAttention: Set<ConsoleAgent.ID> = []
        for row in displayedLive {
            switch row.agent.status.rawValue {
            case "blocked", "done", "error": liveAttention.insert(row.id)
            default: break
            }
        }
        let displayChanged = chatDisplayAgents != nextDisplay
        let reconnectingChanged = reconnectingHostIDs != lastActionQueueReconnectingHostIDs
        let nextActionQueueChatInputs = actionQueueChatInputs(for: displayedLive)
        let chatInputsChanged = nextActionQueueChatInputs != lastActionQueueChatInputs
        let unreadRevisionBefore = unread.revision
        let attention = liveAttention.union(
            attentionAgentIDs.filter { reconnectingHostIDs.contains($0.hostID) }
        )
        actionQueue.performWithCoalescedUnreadRebuild {
            if unreadChanged {
                let previousObservations = lastObservedUnreadObservations
                let wallNow = Date()
                for (id, observation) in nextObservations {
                    if observation.status == .working {
                        observedActivityAt[id] = wallNow
                    } else if let previous = previousObservations[id], previous.status != observation.status {
                        observedActivityAt[id] = wallNow
                    }
                }
                lastObservedUnreadObservations = nextObservations
                let viewed = Set(agentViewers.values.map(\.agent))
                unread.observe(observations: nextObservations, viewed: viewed)
            }
            for viewer in agentViewers.values { unread.acknowledgeObservedViewer(viewer.agent) }
            let unreadRevisionChanged = unread.revision != unreadRevisionBefore
            if unreadChanged
                || unreadRevisionChanged
                || displayChanged
                || reconnectingChanged
                || chatInputsChanged
                || !hasSyncedActionQueueOnce
            {
                syncActionQueue(
                    displayedLive: displayedLive,
                    reconnectingHostIDs: reconnectingHostIDs,
                    chatInputs: nextActionQueueChatInputs)
            }
        }
        let switcherChanged = switcherAgents != line
        if displayChanged || switcherChanged || attentionAgentIDs != attention {
            nextChatDisplayPublication = now + .milliseconds(250)
            if displayChanged {
                chatDisplayAgents = nextDisplay
                #if DEBUG
                    chatDisplayPublicationCount += 1
                #endif
            }
            if switcherChanged {
                switcherAgents = line
                switcherAgentsRevision &+= 1
            }
            if attentionAgentIDs != attention {
                let cleared = attentionAgentIDs
                    .subtracting(attention)
                    .filter { !reconnectingHostIDs.contains($0.hostID) }
                attentionAgentIDs = attention
                if !cleared.isEmpty {
                    AgentNotificationCleaner.removeDelivered(for: cleared)
                }
            }
        }
    }

    private func cachedOrOrderedSwitcherAgents(
        _ rows: [ConsoleAgent],
        savedStructures: [Host.ID: [ChatCachedWorkspace]]
    ) -> [ConsoleAgent] {
        var activity = [ConsoleAgent.ID: Int]()
        if switcherOrder == .recentActivity {
            activity.reserveCapacity(rows.count)
            for row in rows {
                if let at = listMessageMember(for: row)?.activityAt {
                    activity[row.id] = at
                }
            }
        }
        let signature = SwitcherOrderSignature(
            rows: rows,
            order: switcherOrder,
            catalogIDs: catalog.map(\.id),
            pinsRevision: pins.revision,
            savedStructures: savedStructures,
            recentActivity: activity)
        if let lastSwitcherSignature, lastSwitcherSignature == signature {
            return cachedSwitcherAgents
        }
        let ordered = orderedSwitcherAgents(rows, activity: activity, savedStructures: savedStructures)
        lastSwitcherSignature = signature
        cachedSwitcherAgents = ordered
        return ordered
    }

    func setAgentsListScrollActive(_ active: Bool) {
        guard isAgentsListScrollActive != active else { return }
        isAgentsListScrollActive = active
        if !active, deferredActivityRebuildWhileScrolling {
            deferredActivityRebuildWhileScrolling = false
            rebuildChatDisplayAgents()
        }
    }

    func setSwitcherOrder(_ order: AgentSwitcherOrder) {
        guard switcherOrder != order else { return }
        switcherOrder = order
        switcherAgentsRevision &+= 1
        ConsoleListPresentationStore.saveSwitcherOrder(order, in: switcherDefaults)
        nextChatDisplayPublication = nil
        rebuildChatDisplayAgents()
    }

    private func orderedSwitcherAgents(
        _ rows: [ConsoleAgent],
        activity: [ConsoleAgent.ID: Int]? = nil,
        savedStructures: [Host.ID: [ChatCachedWorkspace]]? = nil
    ) -> [ConsoleAgent] {
        let hostRanks = catalogServerOrder()
        let present = Set(rows.map(\.id))
        switcherInsertionRank = switcherInsertionRank.filter { id, _ in
            if present.contains(id) { return true }
            guard let projection = projections[id.hostID] else { return false }
            return showsSavedChats(for: projection)
        }
        lastSwitcherPosition = lastSwitcherPosition.filter { switcherInsertionRank[$0.key] != nil }
        for row in rows {
            if switcherInsertionRank[row.id] == nil {
                switcherInsertionRank[row.id] = nextSwitcherRank
                nextSwitcherRank += 1
            }
            if let position = row.snapshotOrder { lastSwitcherPosition[row.id] = position }
        }
        let desktop = rows.sorted { a, b in
            if a.hostID != b.hostID {
                return (hostRanks[a.hostID] ?? .max, a.hostID.uuidString)
                    < (hostRanks[b.hostID] ?? .max, b.hostID.uuidString)
            }
            return (lastSwitcherPosition[a.id] ?? .max, switcherInsertionRank[a.id] ?? .max)
                < (lastSwitcherPosition[b.id] ?? .max, switcherInsertionRank[b.id] ?? .max)
        }
        let resolvedActivity: [ConsoleAgent.ID: Int]
        if let activity {
            resolvedActivity = activity
        } else {
            var computed = [ConsoleAgent.ID: Int]()
            if switcherOrder == .recentActivity {
                for row in rows {
                    computed[row.id] = listMessageMember(for: row)?.activityAt
                }
            }
            resolvedActivity = computed
        }
        return ConsoleListPresentationStore.switcherRows(switcherOrder, priority: rows, desktop: desktop,
            hosts: catalog, saved: savedStructures ?? savedWorkspaceStructures, pins: pins, activity: resolvedActivity)
    }

    /// What a detail column shows for this selection: an Agent on the list, the
    /// Agent as last listed while its Host recovers, a saved Chat, or a departed
    /// Agent, which no list shows. A selected terminal stays mounted through
    /// automatic recovery, without stale metadata reading as live inventory on
    /// other surfaces.
    func detailAgent(for id: ConsoleAgent.ID) -> ConsoleAgent? {
        if let live = agents.first(where: { $0.id == id }) { return live }
        if let projection = projections[id.hostID] {
            let isRecovering: Bool
            switch hostStatuses[id.hostID] {
            // Leaving past the grace period tears the terminal down, not the
            // screen: the detail acquires a new one when the app is active.
            case .connecting, .reconnecting, .suspended:
                isRecovering = true
            case .connected:
                isRecovering = hostsAwaitingSnapshot.contains(id.hostID)
            default:
                isRecovering = false
            }
            if isRecovering, let previous = projection.lastKnownAgentsByPane[id.paneID] {
                return applyingClientTitles(to: previous)
            }
        }
        if let projection = projections[id.hostID], showsSavedChats(for: projection),
           let saved = cachedChats.agents(on: projection.host).first(where: { $0.id == id }) {
            return pendingTitleRenames.applying(to: saved)
        }
        if let departed = departedAgents.first(where: { $0.id == id }) { return departed }
        guard panesAwaitingForeground.contains(id), let projection = projections[id.hostID] else { return nil }
        return cachedChats.agents(on: projection.host).first { $0.id == id }.map { pendingTitleRenames.applying(to: $0) }
    }

    func hostName(for hostID: Host.ID) -> String? {
        catalogHost(hostID)?.displayName
    }

    func isRestoringSavedChats(on hostID: Host.ID) -> Bool {
        cachedChats.restoringHosts.contains(hostID)
    }

    /// What became of an Agent a detail stays open on, for its Chat to say. Nil
    /// while the Agent is there.
    func chatDeparture(of id: ConsoleAgent.ID) -> ChatAgentDeparture? {
        guard departedAgents.contains(where: { $0.id == id }) else { return nil }
        // The Console hides a finished Terminal.
        guard let terminal = terminals.first(where: { $0.hostID == id.hostID && $0.paneID == id.paneID }) else {
            return .ended
        }
        return terminal.isRestarting ? .restarting : .shell
    }

    func isHostReadyForInput(_ hostID: Host.ID) -> Bool {
        hostStatuses[hostID] == .connected && !hostsCheckingConnection.contains(hostID)
            && !hostsAwaitingFreshSnapshot.contains(hostID)
    }

    func chatHeaderStatus(for hostID: Host.ID, hostName: String, catchUp: ChatCatchUp.Presentation,
                          checkingConversation: Bool) -> ChatCatchUp.Header {
        if case .reconnecting(let seconds) = catchUp {
            return .init(recoveryTitle: String(localized: "Reconnecting to \(hostName)… \(seconds) s"), catchUp: catchUp)
        }
        switch detailConnectionActivity(for: hostID) {
        case .recovery(let message): return .init(recoveryTitle: message, catchUp: catchUp)
        case .updatingSnapshot: return .init(catchUp: .updating)
        case nil: return .init(catchUp: checkingConversation ? .updating : catchUp)
        }
    }

    private enum DetailConnectionActivity {
        case recovery(String)
        case updatingSnapshot
    }

    private func detailConnectionActivity(for hostID: Host.ID) -> DetailConnectionActivity? {
        if hostsCheckingConnection.contains(hostID) { return .recovery(String(localized: "Connection slow…")) }
        switch hostStatuses[hostID] {
        case .connecting, .reconnecting:
            return .recovery(String(localized: "Reconnecting…"))
        case .connected where hostsAwaitingFreshSnapshot.contains(hostID):
            return .updatingSnapshot
        default:
            return nil
        }
    }

    /// Replaces a terminal detail's title while its Host is not ready for input.
    func connectionRecoveryTitle(for hostID: Host.ID) -> String? {
        switch detailConnectionActivity(for: hostID) {
        case .recovery(let message): message
        case .updatingSnapshot: String(localized: "Updating session…")
        case nil: nil
        }
    }

    /// One row's answer to `savedChatEntries`, cheap enough for a detail
    /// screen to ask on every render. It asks who is listed, not what they
    /// are doing, so a detail that asks is left alone by other Agents'
    /// status changes.
    func isSavedChat(_ id: ConsoleAgent.ID) -> Bool {
        guard let projection = projections[id.hostID], showsSavedChats(for: projection),
            !listedAgentIDs.contains(id)
        else { return false }
        return cachedChats.agents(on: projection.host).contains { $0.id == id }
    }

    /// The branch the latest Changes read of the Host's checkout at `path`
    /// found, saved with the Workspace structure, so a card titles the
    /// checkout as it last did until a read of this launch lands.
    func savedBranch(on hostID: Host.ID, atCheckoutPath path: String?) -> CheckoutHead.Branch? {
        guard let path, let host = projections[hostID]?.host else { return nil }
        return cachedChats.structure(on: host).first { $0.checkout.checkoutPath == path }?.branch
    }

    /// What the Host's section header says of it, from the same inputs.
    private func readiness(of host: Host) -> HostReadiness {
        let isAwaitingSnapshot = hostsAwaitingSnapshot.contains(host.id)
        let issue = ConsoleHostStatusPresentation(
            host: host, status: hostStatuses[host.id],
            standingFailure: hostStandingFailures[host.id],
            isAwaitingSnapshot: isAwaitingSnapshot, syncError: hostSyncErrors[host.id])
        return ConsoleHostSectionHeaderPresentation.readiness(
            connectionStatus: hostStatuses[host.id], isAwaitingSnapshot: isAwaitingSnapshot,
            statusSeverity: issue?.severity, isEmpty: false, inventoryNoun: "Agents")
    }

    /// A window closed, or the system disconnected it. What it shows still
    /// reads as selected, so its screens never let go of a core Terminal on
    /// their own, and one that did not would stay a viewer the Terminal sizes
    /// to. A Herdr TUI Host keeps its window rules, which go through
    /// `HostTerminalOwnership`.
    func sceneDidEnd(_ sceneID: UUID) {
        endedScenes.insert(sceneID)
        for (viewer, shown) in agentViewers where shown.scene == sceneID {
            setAgentShown(nil, viewer: viewer, scene: sceneID)
        }
        agentTerminals.sceneDidEnd(sceneID)
        terminalConnections.sceneDidEnd(sceneID) { [self] hostID in
            !capabilities(for: hostID).takeOver
        }
    }

    /// SwiftUI can pair a window's root `onDisappear` with an `onAppear`.
    func sceneDidStart(_ sceneID: UUID) {
        endedScenes.remove(sceneID)
    }

    /// A window that ended may still run a load it started or a late update.
    /// Its screens ask this before showing a core Terminal again.
    func hasSceneEnded(_ sceneID: UUID?, on hostID: Host.ID) -> Bool {
        guard let sceneID, endedScenes.contains(sceneID) else { return false }
        return !capabilities(for: hostID).takeOver
    }

    /// What the Host offers. A detail can outlive its Host's catalog entry for
    /// a moment; its actions stay as they were and fail as not connected.
    func capabilities(for hostID: Host.ID) -> HostCapabilities {
        hostCapabilities[hostID] ?? HostCapabilities(serverKind: .herdrTUI)
    }

    func capabilities(for host: Host) -> HostCapabilities {
        hostCapabilities[host.id] ?? HostCapabilities(serverKind: host.serverKind)
    }

    /// Add Host found a native Windows machine here. A Unix Host says nothing until
    /// its first attempt has, as nothing could start before that attempt. This one's
    /// first attempt may never reach it, and offers must not wait.
    func noteWindowsCore(on hostID: Host.ID) {
        coreHostMemory.noteKernel(HerdrCoreLocator.windowsKernel, for: hostID)
    }

    // MARK: Harness configuration edits

    /// The Grok Build edit an Unknown Grok Build Agent offers. `process` is the
    /// Agent's, whose `GROK_HOME` says which file its program reads.
    /// The edit this explanation may offer, where its Host can make it: it reads
    /// the Agent's environment and writes a POSIX path, neither of which a native
    /// Windows core Host serves (ADRs 0033 and 0046).
    func grokBuildEditFlow(
        for explanation: HerdrCoreStatusExplanation, on hostID: Host.ID
    ) -> HarnessConfigEditFlow? {
        guard explanation.offersGrokBuildEdit, capabilities(for: hostID).readsProjects else {
            return nil
        }
        return grokBuildEditFlow(on: hostID, process: explanation.agentProcess)
    }

    func grokBuildEditFlow(on hostID: Host.ID, process: Int?) -> HarnessConfigEditFlow {
        HarnessConfigEditFlow(
            hostID: hostID, editID: GrokBuildProgramStatusEdit.id, store: harnessEdits,
            services: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                if let rex = self.projections[hostID] as? RexConsoleProjection {
                    return try await rex.grokBuildEditFiles()
                }
                return try await self.harnessEditServices(on: hostID)
            },
            makeEdit: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.grokBuildEdit(on: hostID, process: process)
            })
    }

    /// What a Chat that can't bind a Pi or Oh My Pi offers where no Host Helper
    /// brings Heeler's extension: a Rex Host's flow, else a native Windows core
    /// Host's.
    func heelersExtensionFlow(
        for agentID: ConsoleAgent.ID, keepingTo corePin: TerminalCorePin? = nil
    ) -> HeelersExtensionFlow {
        projections[agentID.hostID] is RexConsoleProjection
            ? rexExtensionFlow(for: agentID, keepingTo: corePin)
            : windowsExtensionFlow(for: agentID, keepingTo: corePin)
    }

    /// Heeler's extension for the Pi or Oh My Pi in a Rex terminal (ADR 0056): the one
    /// folder that Agent loads its extensions from, found from its own process, and
    /// one file written there over SFTP once the user confirms. A detail keeps to its
    /// own server: one that has moved on writes nothing.
    func rexExtensionFlow(
        for agentID: ConsoleAgent.ID, keepingTo corePin: TerminalCorePin? = nil
    ) -> HeelersExtensionFlow {
        let hostID = agentID.hostID
        func rex(of store: ConsoleStore) throws -> RexConsoleProjection {
            guard !store.hasLeftCore(corePin, on: hostID) else { throw store.leftCoreError(on: hostID) }
            guard let rex = store.projections[hostID] as? RexConsoleProjection else {
                throw TransportError.cancelled
            }
            return rex
        }
        return HeelersExtensionFlow(
            readyFooter: String(
                localized: "Expect this Agent's program to load what is in this folder for every session on this Host. In a Rex terminal the extension keeps which conversation a session is in, in a small file of its own under kevin-session beside this folder, and Chat reads it there."),
            locate: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return [try await rex(of: self).chatExtensionFolder(paneID: agentID.paneID)]
            },
            write: { [weak self] folders in
                guard let self else { throw TransportError.cancelled }
                guard let contents = try self.hostHelperBundle().files[HostHelperScript.extensionPath] else {
                    throw HostHelperBundle.LoadError.unreadable(HostHelperScript.extensionPath)
                }
                for folder in folders {
                    try await rex(of: self).placeChatExtension(contents, inFolder: folder, keepingTo: corePin)
                }
            })
    }

    /// Heeler's extension on a native Windows core Host (ADR 0033). A detail keeps to
    /// its own core: a Host that has moved on writes nothing more, even part way.
    func windowsExtensionFlow(
        for agentID: ConsoleAgent.ID, keepingTo corePin: TerminalCorePin? = nil
    ) -> HeelersExtensionFlow {
        let hostID = agentID.hostID
        func core(of store: ConsoleStore) throws -> HerdrCoreConsoleProjection {
            guard !store.hasLeftCore(corePin, on: hostID) else { throw store.leftCoreError(on: hostID) }
            guard let core = store.projections[hostID] as? HerdrCoreConsoleProjection else {
                throw TransportError.cancelled
            }
            return core
        }
        return HeelersExtensionFlow(
            locate: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await core(of: self).windowsExtensionFolders()
            },
            write: { [weak self] folders in
                guard let self else { throw TransportError.cancelled }
                guard let contents = try self.hostHelperBundle().files[HerdrCoreWindowsExtensions.bundlePath] else {
                    throw HostHelperBundle.LoadError.unreadable(HerdrCoreWindowsExtensions.bundlePath)
                }
                for folder in folders {
                    try await core(of: self).writeWindowsExtension(contents, to: folder)
                }
            })
    }

    /// The OpenCode edit a Chat that can't bind offers. It keeps to `corePin`, as
    /// anything a detail does: past that core there is no Agent left to do it for.
    func openCodePluginEditFlow(
        for agentID: ConsoleAgent.ID, keepingTo corePin: TerminalCorePin? = nil
    ) -> HarnessConfigEditFlow {
        let hostID = agentID.hostID
        return HarnessConfigEditFlow(
            hostID: hostID, editID: OpenCodePluginEdit.id, store: harnessEdits,
            services: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                guard !self.hasLeftCore(corePin, on: hostID) else { throw self.leftCoreError(on: hostID) }
                return try await self.harnessConfigFileAccess(on: hostID)
            },
            makeEdit: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                guard !self.hasLeftCore(corePin, on: hostID) else { throw self.leftCoreError(on: hostID) }
                return try await self.openCodePluginEdit(paneID: agentID.paneID, on: hostID)
            })
    }

    /// A Host detail row's own way to its edit, which can only undo it.
    func harnessEditFlow(for edit: HarnessConfigAppliedEdit, on hostID: Host.ID) -> HarnessConfigEditFlow {
        HarnessConfigEditFlow(
            hostID: hostID, listing: edit, store: harnessEdits,
            services: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.harnessConfigFileAccess(on: hostID)
            })
    }

    /// Host detail's Claude Code hooks on a tmux Host (ADR 0046): it reads and
    /// writes through the harness edit seam, and finds and places Heeler's script
    /// through the Host's tmux projection.
    func claudeCodeHooksFlow(on hostID: Host.ID) -> ClaudeCodeHooksFlow {
        func tmux(of store: ConsoleStore) throws -> TmuxConsoleProjection {
            guard let tmux = store.projections[hostID] as? TmuxConsoleProjection else {
                throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
            }
            return tmux
        }
        return ClaudeCodeHooksFlow(
            services: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await self.harnessEditServices(on: hostID)
            },
            locate: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                return try await tmux(of: self).claudeCodeHookLocations()
            },
            place: { [weak self] in
                guard let self else { throw TransportError.cancelled }
                _ = try await tmux(of: self).placeClaudeCodeHooks()
            })
    }

    func configureDroidChatHook(_ action: DroidChatHook.Action, on hostID: Host.ID, keepingTo pin: TerminalCorePin?) async throws {
        guard capabilities(for: hostID).offersDroidChatHook else {
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "Droid Chat hooks"))
        }
        guard !hasLeftCore(pin, on: hostID) else {
            throw leftCoreError(on: hostID)
        }
        if let rex = projections[hostID] as? RexConsoleProjection {
            return try await rex.configureDroidChatHook(action, keepingTo: pin)
        }
        if let tmux = projections[hostID] as? TmuxConsoleProjection {
            _ = try await tmux.configureDroidChatHook(action, keepingTo: pin)
            return
        }
        let services = try await harnessEditServices(on: hostID)
        guard !hasLeftCore(pin, on: hostID) else { throw leftCoreError(on: hostID) }
        _ = try await services.prepareDroidChatHook(action)
    }

    private func harnessEditServices(on hostID: Host.ID) async throws -> any HostServices {
        try await projection(for: hostID).withHostServices { $0 }
    }

    private func harnessConfigFileAccess(on hostID: Host.ID) async throws -> any HarnessConfigFileAccess {
        if let rex = projections[hostID] as? RexConsoleProjection {
            return try await rex.openCodeEditServices()
        }
        return try await harnessEditServices(on: hostID)
    }

    private func reconcileAgyAnnotationTitles() {
        agyTitles.reconcile(
            projections: projections,
            isActive: isActive,
            hostPlatforms: hostPlatforms,
            offersAgyChat: { [weak self] hostID in
                self?.capabilities(for: hostID).offersChat(for: .agy) == true
            },
            files: { [weak self] hostID in
                guard let self else {
                    return ChatHostFiles(
                        status: { _ in throw TransportError.cancelled },
                        list: { _ in throw TransportError.cancelled },
                        read: { _ in throw TransportError.cancelled },
                        home: { throw TransportError.cancelled })
                }
                return self.chatHostFiles(for: hostID)
            },
            isProjectionCurrent: { [weak self] hostID, expected, generation in
                guard let self else { return false }
                return self.isActive
                    && self.projections[hostID] === expected
                    && expected.status == .connected
                    && !expected.isAwaitingSnapshot
                    && expected.transportGeneration == generation
            },
            awaitForegroundReady: { [weak self] hostID in
                await self?.yieldToForegroundChatLoad(on: hostID)
            },
            onReconcileNeeded: { [weak self] in
                self?.reconcileAgyAnnotationTitles()
            })
    }

    private func readAgyTitleForRename(
        fresh: Agent, paneID: String, hostID: Host.ID, generation: UInt64
    ) async -> Agent {
        guard fresh.kind == ChatProgram.agy.rawValue,
            capabilities(for: hostID).offersChat(for: .agy),
            hostPlatforms[hostID] == .posix
        else { return fresh }
        let files = chatHostFiles(for: hostID)
        do {
            let outcome = try await agyTitles.readLive(
                for: fresh, paneID: paneID, hostID: hostID, generation: generation, files: files,
                isCurrent: { [weak self] in
                    guard let self, let projection = self.projections[hostID] else { return false }
                    return projection.transportGeneration == generation
                        && !projection.isAwaitingSnapshot
                })
            switch outcome {
            case .titled(_, _, let title):
                flushScheduledRebuild()
                return fresh.applyingConversationTitle(title)
            case .untitled:
                flushScheduledRebuild()
                return fresh.clearingUntrackedConversationTitle()
            case .unresolved:
                return fresh
            }
        } catch {
            return fresh
        }
    }

    private func grokBuildEdit(on hostID: Host.ID, process: Int?) async throws -> HarnessConfigEdit {
        let grokHome: String?
        let home: String
        if let core = projections[hostID] as? HerdrCoreConsoleProjection {
            guard let process else { throw HarnessConfigEditError.agentEnvironmentUnavailable }
            switch await core.processVariable("GROK_HOME", pid: process) {
            case .value(let value): grokHome = value
            case .unset: grokHome = nil
            case .unavailable: throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
            home = try await harnessEditServices(on: hostID).hostHomeDirectory()
        } else if let tmux = projections[hostID] as? TmuxConsoleProjection {
            guard let process else { throw HarnessConfigEditError.agentEnvironmentUnavailable }
            switch await tmux.grokBuildProcessVariable("GROK_HOME", paneProcessID: process) {
            case .value(let value): grokHome = value
            case .unset: grokHome = nil
            case .unavailable: throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
            home = try await harnessEditServices(on: hostID).hostHomeDirectory()
        } else if let rex = projections[hostID] as? RexConsoleProjection {
            guard let process else { throw HarnessConfigEditError.agentEnvironmentUnavailable }
            let context = try await rex.grokBuildEditContext(process: process)
            grokHome = context.grokHome
            home = context.home
        } else {
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
        }
        guard let path = GrokBuildProgramStatusEdit.configPath(grokHome: grokHome, home: home) else {
            throw HarnessConfigEditError.unresolvedPath
        }
        return GrokBuildProgramStatusEdit.edit(path: path)
    }

    private func openCodePluginEdit(paneID: String, on hostID: Host.ID) async throws -> HarnessConfigEdit {
        let version: String?
        let home: String
        let xdgConfigHome: String?
        if let core = projections[hostID] as? HerdrCoreConsoleProjection {
            guard let foreground = core.foreground(of: paneID), let process = foreground.pid else {
                throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
            let path: String?
            switch await core.processVariable("PATH", pid: process) {
            case .value(let value): path = value
            case .unset: path = nil
            case .unavailable: throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
            version = try await core.openCodeVersion(
                running: OpenCodePluginEdit.program(running: foreground.argv), path: path, directory: foreground.cwd)
            let services = try await harnessEditServices(on: hostID)
            switch await core.processVariable("HOME", pid: process) {
            case .value(let value): home = value
            case .unset: home = try await services.hostHomeDirectory()
            case .unavailable: throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
            switch await core.processVariable("XDG_CONFIG_HOME", pid: process) {
            case .value(let value): xdgConfigHome = value
            case .unset: xdgConfigHome = nil
            case .unavailable: throw HarnessConfigEditError.agentEnvironmentUnavailable
            }
        } else if let tmux = projections[hostID] as? TmuxConsoleProjection {
            let context = try await tmux.openCodeEditContext(paneID: paneID)
            version = context.version
            home = context.home
            xdgConfigHome = context.xdgConfigHome
        } else if let rex = projections[hostID] as? RexConsoleProjection {
            let context = try await rex.openCodeEditContext(paneID: paneID)
            version = context.version
            home = context.home
            xdgConfigHome = context.xdgConfigHome
        } else {
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
        }
        guard let form = OpenCodePluginEdit.ConfigForm.of(version: version) else {
            throw HarnessConfigEditError.openCodeVersionUnknown
        }
        let files = try await harnessConfigFileAccess(on: hostID)
        guard let directory = OpenCodePluginEdit.configDirectory(xdgConfigHome: xdgConfigHome, home: home) else {
            throw HarnessConfigEditError.unresolvedPath
        }
        return OpenCodePluginEdit.edit(
            configDirectory: directory,
            fileName: try await OpenCodePluginEdit.fileName(in: directory, form: form, over: files),
            form: form, files: try OpenCodePluginEdit.pluginFiles(from: try hostHelperBundle()))
    }

    /// The foreground detail asks about its own pane. A lock can change in
    /// the same process without Rex announcing a new foreground.
    func refreshAntigravityBinding(for agent: ConsoleAgent) async {
        let id = agent.id
        guard let rex = projections[id.hostID] as? RexConsoleProjection else {
            rexAntigravityChecks.removeValue(forKey: id)
            return
        }
        guard rex.isInventoryCurrent, rex.departedAgentsByPane[id.paneID] == nil else { return }
        guard let instance = rex.server?.instanceID, let pid = rex.antigravityForeground(in: id.paneID) else {
            if let check = rexAntigravityChecks[id], !antigravityCheckHolds(check, at: id) {
                rexAntigravityChecks.removeValue(forKey: id)
            }
            return
        }
        let evidence: ChatSessionEvidence
        do {
            evidence = try await rex.checkChatSession(paneID: id.paneID, program: .agy)
        } catch {
            return
        }
        guard !Task.isCancelled, projections[id.hostID] === rex, rex.server?.instanceID == instance,
              rex.antigravityForeground(in: id.paneID) == pid else { return }
        let conversation: String?
        if case .bound(let bound, _, _) = evidence {
            conversation = bound
        } else {
            conversation = nil
        }
        let check = RexAntigravityCheck(instance: instance, pid: pid, conversation: conversation)
        if rexAntigravityChecks[id] != check { rexAntigravityChecks[id] = check }
    }

    func awaitsAntigravityCheck(_ id: ConsoleAgent.ID) -> Bool {
        capabilities(for: id.hostID).requiresBoundAntigravity && antigravityChat(for: id) == .checking
    }

    private func backgroundChatProgram(for agent: ConsoleAgent) -> ChatProgram? {
        guard agent.agent.kind != ChatProgram.agy.rawValue || !awaitsAntigravityCheck(agent.id) else { return nil }
        return chatProgram(for: agent)
    }

    private func hasBoundAntigravity(_ agent: ConsoleAgent) -> Bool {
        antigravityChat(for: agent.id) == .bound
    }

    private func antigravityChat(for id: ConsoleAgent.ID) -> RexAntigravityChat {
        guard let rex = projections[id.hostID] as? RexConsoleProjection else { return .unavailable }
        if let check = rexAntigravityChecks[id], antigravityCheckHolds(check, at: id) {
            return check.conversation == nil ? .unavailable : .bound
        }
        guard rex.departedAgentsByPane[id.paneID] == nil else { return .unavailable }
        guard rex.isInventoryCurrent, !rex.awaitsForeground(in: id.paneID) else { return .checking }
        return rex.antigravityForeground(in: id.paneID) == nil ? .unavailable : .checking
    }

    private func antigravityCheckHolds(_ check: RexAntigravityCheck, at id: ConsoleAgent.ID) -> Bool {
        guard let rex = projections[id.hostID] as? RexConsoleProjection else { return false }
        guard rex.isInventoryCurrent, rex.departedAgentsByPane[id.paneID] == nil else { return true }
        guard check.instance == rex.server?.instanceID else { return false }
        return check.pid == rex.antigravityForeground(in: id.paneID) || rex.mayStillHoldAntigravity(check.pid, in: id.paneID)
    }

    func chatProgram(for agent: ConsoleAgent, keepingTo corePin: TerminalCorePin? = nil) -> ChatProgram? {
        guard !hasLeftCore(corePin, on: agent.hostID) else { return nil }
        if isSavedChat(agent.id) {
            return AgentChatAvailability.program(
                for: agent.agent, platform: .posix, hasAdapter: { chatAdapter($0) != nil })
        }
        let capabilities = capabilities(for: agent.hostID)
        guard capabilities.chat else { return nil }
        if capabilities.requiresBoundAntigravity, agent.agent.kind == ChatProgram.agy.rawValue,
            antigravityChat(for: agent.id) == .unavailable
        {
            return nil
        }
        if let program = ChatProgram(rawValue: agent.agent.kind), !capabilities.offersChat(for: program) {
            return nil
        }
        let host = catalogByID[agent.hostID]
        let kind = host?.serverKind
        let platform =
            kind == .rex && host?.rexSocket?.isWindowsPipe == true
            ? .nativeWindows
            : hostPlatforms[agent.hostID] ?? (kind == .tmux || kind == .rex || kind == .cmux ? .posix : nil)
        if let platform {
            return AgentChatAvailability.program(
                for: agent.agent, platform: platform,
                readsChatOnNativeWindows: capabilities.isNativeWindowsCore || capabilities.isNativeWindowsTUI || kind == .rex,
                hasAdapter: { chatAdapter($0) != nil })
        }
        guard let host = projections[agent.hostID]?.host,
            cachedChats.agents(on: host).contains(where: { $0.id == agent.id }) else { return nil }
        return AgentChatAvailability.program(
            for: agent.agent, platform: .posix, hasAdapter: { chatAdapter($0) != nil })
    }

    private func syncCachedChats(_ targetProjections: [any ConsoleHostProjection]) {
        for projection in targetProjections {
            let host = projection.host
            guard capabilities(for: host.id).chat, isActive,
                projection.status == .connected, !projection.isAwaitingSnapshot
            else { continue }
            guard hostPlatforms[host.id] == .posix else { continue }
            if chatCacheValidatedGenerations[host.id] != projection.transportGeneration {
                chatCacheValidatedGenerations[host.id] = projection.transportGeneration
                cachedChats.revalidate(on: host)
            }
            var conversationTitles: [ConsoleAgent.ID: String] = [:]
            let observed = projection.agentsByPane.values.map { row -> ConsoleAgent in
                if let title = agyTitles.knownTitle(for: row.agent, id: row.id) {
                    conversationTitles[row.id] = title
                    var copy = row
                    copy.agent = copy.agent.applyingConversationTitle(title)
                    return copy
                }
                if row.agent.kind == ChatProgram.agy.rawValue, !agyTitles.hasResolvedState(for: row),
                    let saved = cachedChats.cachedConversationTitle(for: row.agent, on: host)
                {
                    conversationTitles[row.id] = saved
                    var copy = row
                    copy.agent = copy.agent.applyingConversationTitle(saved)
                    return copy
                }
                return row
            }
            cachedChats.observe(
                observed, conversationTitles: conversationTitles,
                coreScope: projection.chatCacheScope,
                awaitingPaneIDs: projection.panesAwaitingForeground, on: host)
        }
    }

    private func reconcileChatPrefetches(_ targetProjections: [any ConsoleHostProjection]) {
        let span = PerfTrace.begin("console.rebuild.chat-cache")
        defer { PerfTrace.end(span) }
        for projection in targetProjections {
            let host = projection.host
            let processBound = projection.usesProcessBoundChat
            let scope = processBound ? projection.chatCacheScope : nil
            let prefetches =
                processBound
                ? prefetchesProcessBoundChats && capabilities(for: host.id).chat && scope != nil
                : host.capabilities.chat
            guard prefetches, isActive,
                projection.status == .connected, !projection.isAwaitingSnapshot else {
                chatPrefetchTasks[host.id]?.cancel()
                chatPrefetchTasks[host.id] = nil
                chatPrefetchActiveAgent[host.id] = nil
                chatPrefetched = chatPrefetched.filter { $0.key.hostID != host.id }
                chatPrefetchRetries = chatPrefetchRetries.filter { $0.key.hostID != host.id }
                chatPrefetchAwaitingTurnStatus = chatPrefetchAwaitingTurnStatus.filter {
                    $0.key.hostID != host.id
                }
                chatPrefetchSyncedFollowing = chatPrefetchSyncedFollowing.filter {
                    $0.key.hostID != host.id
                }
                continue
            }
            guard hostPlatforms[host.id] == .posix else { continue }
            for agent in projection.agentsByPane.values {
                if let priorStatus = chatPrefetchAwaitingTurnStatus[agent.id],
                    priorStatus != agent.agent.status
                {
                    chatPrefetchAwaitingTurnStatus[agent.id] = nil
                    chatPrefetched[agent.id] = nil
                    chatPrefetchRetries[agent.id] = nil
                }
                if let synced = chatPrefetchSyncedFollowing[agent.id] {
                    let enteredAttention = agent.agent.status != synced.status
                        && (agent.agent.status == .done || agent.agent.status == .blocked || agent.agent.status == .error)
                    let advancedSeq = agent.agent.stateChangeSeq != nil
                        && agent.agent.stateChangeSeq != synced.stateChangeSeq
                    if enteredAttention || advancedSeq {
                        chatPrefetchSyncedFollowing[agent.id] = nil
                        chatPrefetched[agent.id] = nil
                        chatPrefetchRetries[agent.id] = nil
                    }
                }
            }
            guard chatPrefetchTasks[host.id] == nil else { continue }
            let generation = projection.transportGeneration
            let rawCandidates = projection.agentsByPane.values.filter { agent in
                let offered =
                    processBound
                    ? backgroundChatProgram(for: agent) != nil
                    : AgentChatAvailability.mayOfferChat(for: agent.agent, hasAdapter: { chatAdapter($0) != nil })
                guard offered else { return false }
                guard ChatProgram(rawValue: agent.agent.kind).flatMap(chatAdapter)?.readsByQuery != true
                else { return false }
                return chatPrefetched[agent.id] != chatPrefetchKey(agent, generation: generation, scope: scope)
            }
            guard !rawCandidates.isEmpty else { continue }
            let actionQueueOrder = Dictionary(
                uniqueKeysWithValues: actionQueue.items.enumerated().map { ($0.element.id, $0.offset) })
            let pinnedIDs = Set(rawCandidates.filter { pins.isPinned(hostID: $0.hostID, paneID: $0.agent.paneID) }.map(\.id))
            let candidates = Array(Self.prioritizedChatPrefetchCandidates(
                rawCandidates, actionQueueOrder: actionQueueOrder, pinnedIDs: pinnedIDs).prefix(3))
            chatPrefetchTasks[host.id] = Task { [weak self, weak projection] in
                guard let self, let projection else { return }
                var needsRetry = false
                var maxRetryAttempt = 0
                for (index, agent) in candidates.enumerated() {
                    guard !Task.isCancelled, isActive, projections[host.id] === projection,
                        projection.status == .connected, !projection.isAwaitingSnapshot,
                        projection.transportGeneration == generation, projection.chatCacheScope == scope else { break }
                    guard let program = ChatProgram(rawValue: agent.agent.kind) else { continue }
                    var acquiredSlot: UUID?
                    while acquiredSlot == nil {
                        if chatStores[agent.id]?.isVisible != true {
                            await yieldToForegroundChatLoad(on: host.id)
                            guard !Task.isCancelled, isActive, projections[host.id] === projection,
                                projection.status == .connected, !projection.isAwaitingSnapshot,
                                projection.transportGeneration == generation, projection.chatCacheScope == scope,
                                !processBound || backgroundChatProgram(for: agent) == program else { break }
                        }
                        guard let token = await acquireChatPrefetchSlot() else { break }
                        guard !Task.isCancelled, isActive, projections[host.id] === projection,
                            projection.status == .connected, !projection.isAwaitingSnapshot,
                            projection.transportGeneration == generation, projection.chatCacheScope == scope,
                            !processBound || backgroundChatProgram(for: agent) == program else {
                            releaseChatPrefetchSlot(token)
                            break
                        }
                        if chatStores[agent.id]?.isVisible != true,
                           hasForegroundChatInitialLoad(on: host.id)
                        {
                            releaseChatPrefetchSlot(token)
                            continue
                        }
                        acquiredSlot = token
                    }
                    guard let slotToken = acquiredSlot else { break }
                    defer { releaseChatPrefetchSlot(slotToken) }
                    guard projection.agentsByPane[agent.agent.paneID]?.agent.kind == agent.agent.kind else { continue }
                    let existing = chatStores[agent.id]
                    guard let chat = chatStore(for: agent, program: program) else { continue }
                    let key = chatPrefetchKey(agent, generation: generation, scope: scope)
                    chatPrefetched[agent.id] = key
                    chatPrefetchActiveAgent[host.id] = agent.id
                    let shouldWarmTimeline = false
                    let read = PerfTrace.beginInterval("chat.prefetch", "pane=\(agent.agent.paneID)")
                    let outcome: AgentChatStore.BindingPrefetch =
                        if chat.isFollowingLiveTranscript {
                            .read(await chat.syncFollowedDelta(warmTimeline: shouldWarmTimeline))
                        } else if processBound {
                            await chat.prefetchBinding(warmTimeline: shouldWarmTimeline)
                        } else {
                            .read(await chat.prefetch(warmTimeline: shouldWarmTimeline))
                        }
                    PerfTrace.endInterval(
                        read, "outcome=\(outcome) entries=\(chat.conversation.transcript.entries.count)")
                    if chatPrefetchActiveAgent[host.id] == agent.id {
                        chatPrefetchActiveAgent[host.id] = nil
                    }
                    guard chatStores[agent.id] === chat else {
                        chatPrefetched[agent.id] = nil
                        needsRetry = true
                        continue
                    }
                    let prefetched: Bool?
                    switch outcome {
                    case .read(let completed):
                        prefetched = completed
                    case .unchecked, .unbound:
                        prefetched = nil
                        if existing !== chat, !chat.hasBeenShown {
                            shedHiddenChatStore(agent.id, store: chat)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    let latestStatus = projection.agentsByPane[agent.agent.paneID]?.agent.status ?? agent.agent.status
                    if case .unbound(let evidence) = outcome {
                        chatPrefetchAwaitingTurnStatus[agent.id] =
                            Self.chatPrefetchBindsAfterATurn(evidence) ? latestStatus : nil
                        chatPrefetchRetries[agent.id] = nil
                        continue
                    }
                    let snapshot = chat.conversation
                    let latestAgent = projection.agentsByPane[agent.agent.paneID]?.agent ?? agent.agent
                    if prefetched != nil {
                        chatPrefetchAwaitingTurnStatus[agent.id] =
                            Self.chatPrefetchRearmsOnStatusChange(snapshot) ? latestStatus : nil
                        if snapshot.readFailure == nil, case .following = snapshot.phase {
                            chatPrefetchSyncedFollowing[agent.id] = (
                                status: latestAgent.status,
                                stateChangeSeq: latestAgent.stateChangeSeq)
                        }
                    }
                    let retries = chatPrefetchRetries[agent.id].flatMap { $0.key == key ? $0.count : nil } ?? 0
                    if prefetched != true {
                        chatPrefetchRetries[agent.id] = (key, retries + 1)
                        if retries < Self.chatPrefetchMaxRetries {
                            chatPrefetched[agent.id] = nil
                            needsRetry = true
                            maxRetryAttempt = max(maxRetryAttempt, retries + 1)
                        }
                    } else {
                        let tracksRetry = snapshot.readFailure != nil || Self.chatPrefetchWaits(on: snapshot.phase)
                        chatPrefetchRetries[agent.id] = tracksRetry ? (key, retries + 1) : nil
                        if Self.chatPrefetchRetries(after: retries, snapshot: snapshot) {
                            chatPrefetched[agent.id] = nil
                            needsRetry = true
                            maxRetryAttempt = max(maxRetryAttempt, retries + 1)
                        }
                    }
                    pruneHiddenChatStores(limit: maximumHiddenChatStores)
                }
                if needsRetry {
                    let backoffFactor = min(1 << max(0, maxRetryAttempt - 1), 4)
                    try? await Task.sleep(for: chatPrefetchRetryDelay * backoffFactor)
                }
                guard !Task.isCancelled, projections[host.id] === projection else { return }
                chatPrefetchTasks[host.id] = nil
                reconcileChatPrefetches([projection])
            }
        }
    }

    nonisolated static let chatPrefetchMaxRetries = 3

    /// Orders background prefetch candidates so Action Queue backlog chats
    /// (blocked, error, done/unread) sync and warm their timelines first,
    /// followed by pinned and active agents.
    nonisolated static func prioritizedChatPrefetchCandidates(
        _ candidates: [ConsoleAgent],
        actionQueueOrder: [ConsoleAgent.ID: Int],
        pinnedIDs: Set<ConsoleAgent.ID>
    ) -> [ConsoleAgent] {
        func tier(_ agent: ConsoleAgent) -> (Int, Int, String) {
            if let queueRank = actionQueueOrder[agent.id] {
                return (0, queueRank, agent.agent.paneID)
            }
            if pinnedIDs.contains(agent.id) {
                return (1, 0, agent.agent.paneID)
            }
            if agent.agent.status == .working || agent.agent.status == .blocked || agent.agent.status == .error {
                return (2, 0, agent.agent.paneID)
            }
            return (3, 0, agent.agent.paneID)
        }
        return candidates.sorted { tier($0) < tier($1) }
    }

    nonisolated static func chatPrefetchBindsAfterATurn(_ evidence: ChatSessionEvidence) -> Bool {
        switch evidence {
        case .launching, .unavailable(.noConversationYet): true
        default: false
        }
    }

    /// Whether a subsequent Agent status change should re-arm a completed
    /// background prefetch: only when the Host answered cleanly
    /// (`readFailure == nil`) and the bound conversation is genuinely awaiting
    /// its transcript file to be created by a turn — never on SFTP/read
    /// timeouts or sessionless (`.noSession` / deferred `.locating`) panes.
    nonisolated static func chatPrefetchRearmsOnStatusChange(
        _ snapshot: ChatConversationSnapshot
    ) -> Bool {
        guard snapshot.readFailure == nil else { return false }
        switch snapshot.phase {
        case .unavailable(.awaitingFirstMessage), .unavailable(.notFound):
            return true
        default:
            return false
        }
    }

    /// Whether a prefetch that ended in `phase` looks again in a while: the
    /// session or its transcript may still appear. A new conversation's file
    /// comes only with a turn, whose status change prefetches again.
    nonisolated static func chatPrefetchWaits(on phase: ChatConversationSnapshot.Phase) -> Bool {
        switch phase {
        case .locating: true
        case .unavailable(.noSession), .unavailable(.notFound): true
        default: false
        }
    }

    /// Whether a prefetch that ended in `phase`, after `retries` earlier
    /// ones for the same key, looks again. A conversation still missing
    /// after a few looks waits for a change to its Agent, a new connection,
    /// or its Chat, which keeps looking while it shows.
    nonisolated static func chatPrefetchRetries(after retries: Int, phase: ChatConversationSnapshot.Phase) -> Bool {
        chatPrefetchWaits(on: phase) && retries < 3
    }

    /// Whether a completed prefetch pass for `snapshot` should retry in the
    /// background after `retries` earlier attempts for the same key.
    nonisolated static func chatPrefetchRetries(
        after retries: Int,
        snapshot: ChatConversationSnapshot
    ) -> Bool {
        if let failure = snapshot.readFailure {
            if case .hostFeatureUnavailable = failure { return false }
            return retries < 3
        }
        return chatPrefetchRetries(after: retries, phase: snapshot.phase)
    }

    private func chatPrefetchKey(_ agent: ConsoleAgent, generation: UInt64, scope: String?) -> String {
        let key = "\(generation):\(agent.agent.terminalID):\(agent.agent.kind):\(agent.agent.agentSession?.value ?? "")"
        return scope.map { "\(key):\($0)" } ?? key
    }

    private func publishChatAgents(
        scopedHostIDs: Set<Host.ID>?,
        targetProjections: [any ConsoleHostProjection]
    ) {
        guard !chatStores.isEmpty else { return }
        let span = PerfTrace.begin("console.rebuild.chat-agents")
        defer { PerfTrace.end(span) }
        let current = Dictionary(
            targetProjections.flatMap { $0.agentsByPane.values }
                .map { row in
                    let titled = applyingAgyAnnotationTitle(to: row)
                    return (titled.id, titled)
                }
        ) { first, _ in first }
        let departedByID = Dictionary(departedAgents.map { ($0.id, $0.agent) }) { first, _ in first }
        var affectedWaiterHosts: Set<Host.ID> = []
        for (id, store) in Array(chatStores) {
            if let scopedHostIDs, !scopedHostIDs.contains(id.hostID) { continue }
            let connected = hostStatuses[id.hostID] == .connected
            store.hostConnectionChanged(connected)
            if !connected { affectedWaiterHosts.insert(id.hostID) }
            let processBound = projections[id.hostID].flatMap { $0.usesProcessBoundChat ? $0 : nil }
            if let processBound, let liveScope = processBound.chatCacheScope,
                !Self.coreScope(store.coreScope, belongsTo: liveScope)
            {
                let viewers = store.viewerTokens
                shedHiddenChatStore(id, store: store)
                affectedWaiterHosts.insert(id.hostID)
                if !viewers.isEmpty, let agent = current[id],
                    let next = chatStore(for: agent, program: store.program)
                {
                    for viewer in viewers { next.show(viewer) }
                }
                continue
            }
            if let processBound {
                let revision = processBound.sessionEventRevision(of: id.paneID)
                if chatSessionEventRevisions.updateValue(revision, forKey: id) != revision {
                    store.sessionEvidenceMayHaveChanged()
                }
            }
            if let agent = current[id]?.agent ?? departedByID[id] {
                store.agentDidChange(agent)
            } else if connected,
                !hostsAwaitingSnapshot.contains(id.hostID),
                !panesAwaitingForeground.contains(id)
            {
                shedHiddenChatStore(id, store: store)
                affectedWaiterHosts.insert(id.hostID)
                if store.hasBeenShown { processBound?.settleChatPick(paneID: id.paneID, program: store.program) }
            }
        }
        for hostID in affectedWaiterHosts {
            notifyForegroundChatLoadStateChanged(on: hostID)
        }
    }

    private static func coreScope(_ storeScope: String?, belongsTo liveScope: String) -> Bool {
        guard let storeScope else { return false }
        return storeScope == liveScope || storeScope.hasPrefix(liveScope + "/")
    }

    private func publishAgentStatuses(scopedHostIDs: Set<Host.ID>?) {
        guard !agentStatusObservers.isEmpty else { return }
        let agentsByID = Dictionary(agents.map { ($0.id, $0) }) { first, _ in first }
        for (id, observers) in agentStatusObservers {
            if let scopedHostIDs, !scopedHostIDs.contains(id.hostID) { continue }
            let update = agentStatusUpdate(for: id, agent: agentsByID[id])
            guard lastPublishedAgentStatuses[id] != update else { continue }
            lastPublishedAgentStatuses[id] = update
            for continuation in observers.values {
                continuation.yield(update)
            }
        }
    }

    private func agentStatusUpdate(for id: ConsoleAgent.ID, agent: ConsoleAgent?) -> AgentStatusUpdate {
        let status = agent?.agent.status
        return AgentStatusUpdate(
            status: status,
            liveUpdatesAvailable: status != nil
                && hostStatuses[id.hostID] == .connected
                && !hostsAwaitingSnapshot.contains(id.hostID),
            connectionGeneration: hostConnectionGenerations[id.hostID],
            isWorkingInBackgroundOnly: isWorkingInBackgroundOnly(id, agent: agent))
    }

    func isWorkingInBackgroundOnly(_ id: ConsoleAgent.ID) -> Bool {
        isWorkingInBackgroundOnly(id, agent: agents.first(where: { $0.id == id }))
    }

    private func isWorkingInBackgroundOnly(_ id: ConsoleAgent.ID, agent: ConsoleAgent?) -> Bool {
        guard agent?.agent.status == .working,
            let reported = projections[id.hostID]?.agentsByPane[id.paneID]?.agent.status
        else { return false }
        return reported == .idle || reported == .done
    }

    private func removeAgentStatusObserver(_ observerID: UUID, for id: ConsoleAgent.ID) {
        agentStatusObservers[id]?[observerID] = nil
        if agentStatusObservers[id]?.isEmpty == true {
            agentStatusObservers[id] = nil
            lastPublishedAgentStatuses[id] = nil
        }
    }
}

private extension ConsoleAgent {
    /// Whether `consoleSorted` cannot tell this row from the same Pane's `other`.
    func sortsAlike(_ other: ConsoleAgent) -> Bool {
        agent.status.consoleSortBucket == other.agent.status.consoleSortBucket
            && hostName == other.hostName
            && snapshotOrder == other.snapshotOrder
            && workspaceLabel == other.workspaceLabel
    }
}

extension ConsoleStore: NotificationTransportProvider {
    /// Notification Registration work borrows the Host's live Console
    /// connection (#75) instead of dialing a second one; an unconnected Host
    /// fails loudly like every other Host-scoped RPC here. A herdr-core Host's
    /// projection says it has no plugin, and its plugin surfaces say so.
    func withNotificationTransport<Value: Sendable>(
        for hostID: Host.ID,
        _ operation: @escaping @Sendable (any Transport) async throws -> Value
    ) async throws -> Value {
        try await projection(for: hostID).withNotificationTransport(operation)
    }

    /// The root follows the Server Kind: a herdr-core or tmux Host's files are
    /// the Host Helper's, every other Host's the plugin's, over its live connection.
    func withNotificationFiles<Value: Sendable>(
        for hostID: Host.ID,
        _ operation: @escaping @Sendable (any HostNotificationFiles) async throws -> Value
    ) async throws -> Value {
        if let host = catalog.first(where: { $0.id == hostID && $0.serverKind == .cmux }) {
            if let live = (projections[hostID] as? CmuxConsoleProjection)?.transport, await live.isConnected {
                let helperHost = try await live.resolveHostHelperHost()
                return try await operation(HostHelperFiles(host: helperHost))
            }
            let link = try await connectCmux(host, CmuxViewportLedger())
            do {
                let helperHost = try await link.resolveHostHelperHost()
                let value = try await operation(HostHelperFiles(host: helperHost))
                try? await link.close()
                return value
            } catch {
                try? await link.close()
                throw error
            }
        }
        if let host = coreHost(hostID) {
            return try await withCoreConnection(host) { transport in
                try await operation(HostHelperFiles(host: transport.hostHelperHost, session: host.sessionName))
            }
        }
        if let host = tmuxHost(hostID) {
            let projectionPaths = (projections[hostID] as? TmuxConsoleProjection)?.host.storedTmuxPaths
            return try await withTmuxConnection(host) { transport in
                let paths = await transport.hostFacts().paths ?? projectionPaths ?? host.storedTmuxPaths
                return try await operation(
                    HostHelperFiles(
                        host: transport.hostHelperHost, tmuxSocket: host.tmuxSocketName,
                        tmuxPaths: paths))
            }
        }
        if let host = rexHost(hostID) {
            return try await withRexHelperConnection(host) { helperHost, _, rexSocket in
                try await operation(HostHelperFiles(host: helperHost, rexSocket: rexSocket))
            }
        }
        return try await projection(for: hostID).withNotificationTransport { transport in
            try await operation(transport)
        }
    }

    fileprivate func withUsageHost(
        for hostID: Host.ID,
        _ operation: @escaping @Sendable (any HostServices & HostNotificationFiles) async throws -> Void
    ) async throws {
        defer { invalidateCachedAccountDirectories(on: hostID) }
        if let host = cmuxHost(hostID) {
            try await withCmuxHelperConnection(host) { helperHost, services in
                try await operation(HostHelperUsageHost(
                    services: services,
                    files: HostHelperFiles(host: helperHost, session: "")))
            }
            return
        }
        if let host = coreHost(hostID) {
            try await withCoreConnection(host) { transport in
                try await operation(HostHelperUsageHost(
                    services: transport.hostServices,
                    files: HostHelperFiles(host: transport.hostHelperHost, session: host.sessionName)))
            }
            return
        }
        if let host = tmuxHost(hostID) {
            let projectionPaths = (projections[hostID] as? TmuxConsoleProjection)?.host.storedTmuxPaths
            try await withTmuxConnection(host) { transport in
                let paths = await transport.hostFacts().paths ?? projectionPaths ?? host.storedTmuxPaths
                try await operation(HostHelperUsageHost(
                    services: transport.hostServices,
                    files: HostHelperFiles(
                        host: transport.hostHelperHost, tmuxSocket: host.tmuxSocketName,
                        tmuxPaths: paths)))
            }
            return
        }
        if let host = rexHost(hostID) {
            try await withRexHelperConnection(host) { helperHost, services, rexSocket in
                try await operation(HostHelperUsageHost(
                    services: services,
                    files: HostHelperFiles(host: helperHost, rexSocket: rexSocket)))
            }
            return
        }
        try await withNotificationTransport(for: hostID) { try await operation($0) }
    }

    func coreSeenMarks(on hostID: Host.ID) -> (core: String, marks: [String: HerdrCoreTurnState.Mark])? {
        if let core = (projections[hostID] as? HerdrCoreConsoleProjection)?.currentSeenMarks {
            return core
        }
        if let tmux = (projections[hostID] as? TmuxConsoleProjection)?.currentSeenMarks {
            return tmux
        }
        return (projections[hostID] as? RexConsoleProjection)?.currentSeenMarks
    }

    func canReachNotificationFiles(_ hostID: Host.ID) -> Bool {
        switch hostStatuses[hostID] {
        case .connected: true
        case .reconnecting(_, _, .herdrCoreNotRunning): coreHost(hostID) != nil
        case .reconnecting(_, _, .cmuxNotRunning): catalog.contains { $0.id == hostID && $0.serverKind == .cmux }
        case .reconnecting(_, _, .tmuxServerNotRunning): tmuxHost(hostID) != nil
        case .reconnecting(_, _, .rexServerNotRunning): rexHost(hostID) != nil
        default: false
        }
    }

    /// The server a tmux Host's socket answers with, while one does. Nil on any
    /// other Host.
    func tmuxServer(on hostID: Host.ID) -> TmuxServerStatus? {
        (projections[hostID] as? TmuxConsoleProjection)?.server
    }

    /// Whether links to this Host's loopback interface open in a preview,
    /// and its menus list Ports. A native Windows machine waits for a test
    /// there, as its Files do.
    func offersPortPreview(for hostID: Host.ID) -> Bool {
        connectPortPreview != nil && !isNativeWindows(hostID)
            && !capabilities(for: hostID).isNativeWindowsCore
            && catalog.contains { $0.id == hostID }
    }

    /// The connection a port preview keeps to this Host while it is open.
    /// Each dial reads the catalog again, so a route edited meanwhile is the
    /// one it takes.
    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? {
        guard let connectPortPreview, offersPortPreview(for: hostID) else { return nil }
        return PortPreviewLink { [weak self] in
            guard let host = await self?.catalogHost(hostID) else {
                throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
            }
            return try await connectPortPreview(host)
        }
    }

    /// A port preview of this Host: `target`'s page, or Ports alone when it
    /// is nil. `directory` is where the Agent or terminal it opens from works.
    func portPreviewSession(
        for hostID: Host.ID, directory: String?, target: PortPreviewTarget?
    ) -> PortPreviewSession? {
        guard let link = portPreviewLink(for: hostID), let host = catalogHost(hostID) else { return nil }
        return PortPreviewSession(link: link, hostName: host.machineName, directory: directory, target: target)
    }

    private func catalogHost(_ hostID: Host.ID) -> Host? {
        catalog.first { $0.id == hostID }
    }

    fileprivate func coreHost(_ hostID: Host.ID) -> Host? {
        catalog.first { $0.id == hostID && $0.serverKind == .herdrCore }
    }

    fileprivate func tmuxHost(_ hostID: Host.ID) -> Host? {
        catalog.first { $0.id == hostID && $0.serverKind == .tmux }
    }

    fileprivate func cmuxHost(_ hostID: Host.ID) -> Host? {
        catalog.first { $0.id == hostID && $0.serverKind == .cmux }
    }

    fileprivate func withCmuxHelperConnection<Value: Sendable>(
        _ host: Host,
        _ operation: @escaping @Sendable (any HostHelperHost, any HostServices) async throws -> Value
    ) async throws -> Value {
        if let live = (projections[host.id] as? CmuxConsoleProjection)?.transport, await live.isConnected {
            let helperHost = try await live.resolveHostHelperHost()
            let services = try await live.resolveHostServices()
            return try await operation(helperHost, services)
        }
        let link = try await connectCmux(host, CmuxViewportLedger())
        do {
            let helperHost = try await link.resolveHostHelperHost()
            let services = try await link.resolveHostServices()
            let value = try await operation(helperHost, services)
            try? await link.close()
            return value
        } catch {
            try? await link.close()
            throw error
        }
    }

    fileprivate func rexHost(_ hostID: Host.ID) -> Host? {
        catalog.first { $0.id == hostID && $0.serverKind == .rex }
    }

    private struct RexHelperLink: Sendable {
        let helperHost: any HostHelperHost
        let services: any HostServices
        let socket: RexSocket
    }

    fileprivate func withRexHelperConnection<Value: Sendable>(
        _ host: Host,
        _ operation: @escaping @Sendable (any HostHelperHost, any HostServices, RexSocket?) async throws -> Value
    ) async throws -> Value {
        let projection = projections[host.id] as? RexConsoleProjection
        let fallbackSocket = projection?.host.rexSocket ?? host.rexSocket
        if let session = projection?.session,
            let live = (try? await session.withConnection({ connection -> RexHelperLink? in
                guard await connection.transport.isConnected,
                    let helperHost = connection.transport.hostHelperHost,
                    let services = connection.transport.hostServices
                else { return nil }
                return RexHelperLink(
                    helperHost: helperHost, services: services, socket: connection.transport.socket)
            })) ?? nil
        {
            return try await operation(live.helperHost, live.services, live.socket)
        }
        let transport = try await connectCore(host)
        do {
            let value = try await operation(transport.hostHelperHost, transport.hostServices, fallbackSocket)
            try? await transport.close()
            return value
        } catch {
            try? await transport.close()
            throw error
        }
    }

    /// A core Host's connection for one operation: the Console's own while it
    /// has one, else one dialed for the operation, since a Helper answers
    /// whether or not a core runs.
    fileprivate func withCoreConnection<Value: Sendable>(
        _ host: Host,
        _ operation: @escaping @Sendable (any HerdrCoreTransport) async throws -> Value
    ) async throws -> Value {
        if let session = (projections[host.id] as? HerdrCoreConsoleProjection)?.session,
            let live = try? await session.withTransport({ $0 }), await live.isConnected
        {
            return try await operation(live)
        }
        let transport = try await connectCore(host)
        do {
            let value = try await operation(transport)
            try? await transport.close()
            return value
        } catch {
            try? await transport.close()
            throw error
        }
    }

    /// The tmux Hosts' equivalent: the Console's connection while it has one,
    /// else one dialed for the operation, since a Helper answers whether or not
    /// a tmux server runs.
    fileprivate func withTmuxConnection<Value: Sendable>(
        _ host: Host,
        _ operation: @escaping @Sendable (any TmuxTransport) async throws -> Value
    ) async throws -> Value {
        if let session = (projections[host.id] as? TmuxConsoleProjection)?.session,
            let live = try? await session.withTransport({ $0 }), await live.isConnected
        {
            return try await operation(live)
        }
        let transport = try await connectTmux(host)
        do {
            let value = try await operation(transport)
            try? await transport.close()
            return value
        } catch {
            try? await transport.close()
            throw error
        }
    }
}

extension ConsoleStore {
    /// A core Host's connection, from the catalog's credentials. As for the
    /// session factory, a key that still needs trusting is declined.
    static func sshCoreConnector(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) async throws -> any HerdrCoreTransport {
        { host in
            try await connector.connectCore(
                settings: consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays))
        }
    }

    /// The tmux Hosts' equivalent, with the same trust rules.
    static func sshTmuxConnector(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) async throws -> any TmuxTransport {
        { host in
            try await connector.connectTmux(
                settings: consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays))
        }
    }

    /// A Host's connection for a port preview, with the same trust rules.
    static func sshPortPreviewConnector(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) async throws -> any PortPreviewConnection {
        { host in
            try await connector.connectForPortPreview(
                settings: consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays))
        }
    }

    /// Which of a Host's routes, by index, reaches it now, under the
    /// Console's trust rules: a key that still needs trusting is declined
    /// (ADR 0058).
    static func sshRouteProbe(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host, [Int]) async -> Int? {
        { host, candidates in
            guard
                let settings = try? consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays)
            else { return nil }
            return await connector.reachableRoute(among: candidates, settings: settings)
        }
    }

    /// The production session factory: SSH transports built from the Host
    /// catalog's credentials. TOFU is restricted to already-trusted
    /// fingerprints; the Console never prompts.
    static func sshSessionFactory(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host, [EventSubscription]) -> EventsSession {
        { host, subscriptions in
            EventsSession(subscriptions: subscriptions) {
                try await connector.connect(
                    settings: consoleSettings(
                        for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays))
            }
        }
    }

    /// The herdr-core Hosts' equivalent, with the same trust rules.
    static func coreSessionFactory(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) -> HerdrCoreHostSession {
        { host in
            HerdrCoreHostSession {
                try await connector.connectCore(
                    settings: consoleSettings(
                        for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays))
            }
        }
    }

    /// The tmux Hosts' equivalent, with the same trust rules. Each connection
    /// starts from the paths the session holds, which it keeps as they move.
    static func tmuxSessionFactory(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) -> TmuxHostSession {
        { host in
            TmuxHostSession(storedPaths: host.storedTmuxPaths) { paths in
                var settings = try consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays)
                settings.tmuxPaths = paths
                return try await connector.connectTmux(settings: settings)
            }
        }
    }

    /// The Rex Hosts' equivalent, with the same trust rules. Each connection
    /// starts from the socket the session holds: the catalog's, then the one
    /// a connection found.
    static func sshCmuxConnector(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host, CmuxViewportLedger) async throws -> any CmuxTransport {
        { host, viewports in
            try await connector.connectCmux(settings: consoleSettings(
                for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays), viewports: viewports)
        }
    }

    static func rexSessionFactory(
        connector: any TransportConnector = SSHTransportConnector(),
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        credentials: HostCredentialsProvider = HostCredentialsProvider(),
        overlays: OverlayNetworkRuntime = .shared
    ) -> @Sendable (Host) -> RexHostSession {
        { host in
            RexHostSession(storedSocket: host.rexSocket) { socket, previous in
                var settings = try consoleSettings(
                    for: host, knownHosts: knownHosts, credentials: credentials, overlays: overlays)
                settings.rexSocket = socket
                return try await connector.connectRex(settings: settings, resuming: previous)
            }
        }
    }

    nonisolated private static func consoleSettings(
        for host: Host, knownHosts: any KnownHostsStore, credentials: HostCredentialsProvider,
        overlays: OverlayNetworkRuntime
    ) throws -> SSHTransportSettings {
        let resolved: SSHCredentials
        do {
            resolved = try credentials.credentials(for: host)
        } catch HostCredentialsError.passwordNotSet {
            throw TransportError.authenticationFailed
        }
        return SSHTransportSettings(
            host: host,
            credentials: resolved,
            hostKeyPolicy: HostKeyPolicy(knownHosts: knownHosts) { _ in false },
            overlays: overlays)
    }
}

// MARK: - gh on the Hosts (ADR 0065)
extension ConsoleStore: GitHubHostAccess {
    func isConnected(_ recordID: Host.ID) -> Bool {
        hostStatuses[recordID] == .connected && projections[recordID] != nil
    }

    /// A Rex Host reached by a Windows named pipe (ADR 0049) is one from
    /// its record: its connection reports no platform of its own.
    func isNativeWindows(_ recordID: Host.ID) -> Bool {
        catalog.first(where: { $0.id == recordID })?.rexSocket?.isWindowsPipe == true
            || hostPlatforms[recordID] == .nativeWindows
            || hostCoreKernels[recordID] == HerdrCoreLocator.windowsKernel
    }

    /// Straight to the desktop session on a connection whose gh needed it
    /// before; the exec first otherwise. A write is sent once. git always
    /// tries the exec first and leaves the route as it was: a fetch over
    /// ssh, or of a public repository, needs no desktop session where gh
    /// does.
    func runGitHub(_ request: GitHubCLIRequest, on recordID: Host.ID) async throws -> GitHubCLIOutcome {
        let projection = try projection(for: recordID)
        let generation = projection.transportGeneration
        let isGH = request.program == .gh
        let mode: GitHubCLIScript.Mode = isGH && gitHubDesktopRoutes[recordID] == generation ? .desktop : .auto
        let nonce = GitProbe.makeNonce()
        let result = try await projection.runGitHubScript(
            GitHubCLIScript.script(for: request, mode: mode, nonce: nonce), isMutation: request.isMutation)
        guard let outcome = GitHubCLIOutcome(stdout: result.stdout, nonce: nonce) else {
            throw GitHubCLIError.unreadableOutput
        }
        guard isGH, projections[recordID] === projection else { return outcome }
        switch outcome.run?.route {
        case .ran(.desktop):
            gitHubDesktopRoutes[recordID] = generation
        case .ran(.exec), .desktopUnavailable:
            gitHubDesktopRoutes[recordID] = nil
        case .desktopTimedOut, .failed, nil:
            break
        }
        return outcome
    }

    func runGitHubSeamScript(_ script: Data, on recordID: Host.ID) async throws -> GitExecResult {
        try await projection(for: recordID).runGitHubScript(script, isMutation: false)
    }

    func forgetGitHubRoutes(_ recordIDs: [Host.ID]) {
        for id in recordIDs { gitHubDesktopRoutes[id] = nil }
    }

    private func unreadObservation(for row: ConsoleAgent) -> UnreadAgentsStore.AgentObservation {
        guard let member = listMessageMember(for: row) else {
            return UnreadAgentsStore.AgentObservation(status: row.agent.status)
        }
        let summary = member.message
        let hasAssistantSummary: Bool
        switch summary?.kind {
        case .said, .ask, .error: hasAssistantSummary = true
        case .prompt, .none: hasAssistantSummary = false
        }
        // Ignore sub-second terminal `outputAt` ticks while an agent is actively working so
        // `UnreadAgentsStore.revision` does not churn every second across all views.
        let activityAt: Int64? = if row.agent.status == .working {
            summary.map { Int64($0.at) }
        } else {
            member.activityAt.map(Int64.init)
        }
        return UnreadAgentsStore.AgentObservation(
            status: row.agent.status,
            activityAt: activityAt,
            hasAssistantSummary: hasAssistantSummary)
    }

    func requestComposerReveal(for id: ConsoleAgent.ID) {
        pendingComposerRevealAgentIDs.insert(id)
        composerRevealRevision &+= 1
    }

    func takeComposerReveal(for id: ConsoleAgent.ID) -> Bool {
        pendingComposerRevealAgentIDs.remove(id) != nil
    }

    func deliverGitHubDraft(_ message: String, to id: ConsoleAgent.ID) async throws {
        try await deliverDraft(message, to: id)
        requestComposerReveal(for: id)
    }

    /// The Agents GitHub's Send to Agent offers on a Host: the live ones on
    /// any of its Servers whose Composer can send.
    func gitHubSendTargets(on records: [Host.ID]) -> [ConsoleAgent] {
        agents.filter { agent in
            records.contains(agent.hostID) && !isSavedChat(agent.id) && capabilities(for: agent.hostID).composerSend
        }
    }
}

// MARK: Swarms tab

extension ConsoleStore {
    fileprivate func makeSwarmTab() -> SwarmTabStore {
        SwarmTabStore(
            probe: { [weak self] hostID in
                guard let self else { throw TransportError.cancelled }
                return try await self.swarmCLIInstalled(on: hostID)
            },
            roomsClient: { [weak self] hostID in
                guard let self else { throw TransportError.cancelled }
                return try await self.requireSwarmRoomsClient(on: hostID)
            },
            makeSession: { [weak self] hostID, generation, launch in
                SwarmTerminalStore(
                    hostID: hostID, generation: generation, launch: launch,
                    runTerminal: { [weak self] request, handler in
                        guard let self else { throw TransportError.cancelled }
                        let terminal = try await self.attachSwarmBoard(on: hostID, request)
                        try await handler.runEndingSession(terminal)
                    })
            })
    }

    /// Tells the Swarms tab which Hosts are connected, and their generations. A Host on native
    /// Windows has no `/bin/sh` to ask or run the board in, so it is never asked.
    fileprivate func updateSwarmTab() {
        swarmTab.update(
            catalog.map { host in
                let capabilities = capabilities(for: host.id)
                var generation: UInt64?
                if let projection = projections[host.id], projection.status == .connected,
                    !projection.isAwaitingSnapshot, hostPlatforms[host.id] != .nativeWindows,
                    !capabilities.isNativeWindowsCore, !capabilities.isNativeWindowsTUI
                {
                    generation = projection.transportGeneration
                }
                return SwarmTabStore.Connection(hostID: host.id, name: host.hostName, generation: generation)
            })
    }

    /// Resolves a connected projection for `targetHostID`, falling back to any
    /// connected server record on the same `HostMachine.Connection` (for
    /// example, a connected `cmux` record on the same Mac while the selected
    /// `herdrCore` record is disconnected, since both share `~/.kevin/logs/`).
    func connectedLogStreamProjection(for targetHostID: Host.ID) -> (any ConsoleHostProjection)? {
        if let direct = projections[targetHostID],
            direct.status == .connected,
            !direct.isAwaitingSnapshot
        {
            return direct
        }
        guard let targetHost = projections[targetHostID]?.host ?? catalog.first(where: { $0.id == targetHostID }) else {
            return nil
        }
        let targetConnection = HostMachine.Connection(targetHost)
        return projections.values
            .filter {
                $0.status == .connected
                    && !$0.isAwaitingSnapshot
                    && HostMachine.Connection($0.host) == targetConnection
            }
            .min { $0.host.id.uuidString < $1.host.id.uuidString }
    }

    private func matchesRemoteLogTargetMachine(_ host: Host, targetHostID: Host.ID) -> Bool {
        if host.id == targetHostID { return true }
        guard let targetHost = projections[targetHostID]?.host ?? catalog.first(where: { $0.id == targetHostID }) else {
            return false
        }
        return HostMachine.Connection(host) == HostMachine.Connection(targetHost)
    }

    private func makeRemoteLogStreamer() -> RemoteLogStreamer {
        let streamer = RemoteLogStreamer(
            settings: .shared,
            spool: .shared,
            diagnostics: .shared)
        streamer.settings.onChanged = { [weak streamer] in
            streamer?.settingsDidChange()
        }
        streamer.withConnectedHostServices = { [weak self] hostID, operation in
            guard let self,
                let projection = self.connectedLogStreamProjection(for: hostID)
            else { return nil }
            if let rex = projection as? RexConsoleProjection {
                return try await rex.session.withConnection { connection -> Bool? in
                    guard let services = connection.transport.hostServices else { return nil }
                    return try await operation(services)
                }
            }
            return try await projection.withHostServices { services in
                try await operation(services)
            }
        }
        return streamer
    }

    // MARK: - In-app Bug Reporting

    /// Runs `operation` with `HostServices` on a currently connected Host.
    func withConnectedHostServices<T: Sendable>(
        for hostID: Host.ID,
        _ operation: @escaping @Sendable (any HostServices) async throws -> T
    ) async throws -> T {
        guard let projection = projections[hostID],
            projection.status == .connected,
            !projection.isAwaitingSnapshot
        else {
            throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
        }
        if let rex = projection as? RexConsoleProjection {
            return try await rex.session.withConnection { connection in
                guard let services = connection.transport.hostServices else {
                    throw TransportError.hostFeatureUnavailable(feature: String(localized: "Bug reports"))
                }
                return try await operation(services)
            }
        }
        return try await projection.withHostServices(operation)
    }

    /// Uploads a bug report bundle to `~/.kevin/bug-reports/<id>/` on `hostID`.
    func uploadBugReport(_ bundle: BugReportBundle, to hostID: Host.ID) async throws -> UploadedBugReport {
        try await withConnectedHostServices(for: hostID) { services in
            try await BugReportUploader.upload(bundle, using: services)
        }
    }

    /// Resolves the directory to use when creating a new `kevin` session on `hostID`.
    func resolveBugReportCreateDirectory(_ configuredDirectory: String, on hostID: Host.ID) async throws -> String {
        try await withConnectedHostServices(for: hostID) { services in
            try await BugReportUploader.resolveNewSessionDirectory(
                configuredDirectory: configuredDirectory,
                using: services)
        }
    }

    /// Launches a new Agent session for a bug report in `existingWorkspace` if
    /// present, or opens a new Workspace named `"kevin"` at `directory`.
    func launchBugReportSession(
        on hostID: Host.ID,
        existingWorkspace: ConsoleWorkspace?,
        directory: String,
        kind: SupportedAgentKind
    ) async throws -> ConsoleAgent.ID {
        let label = BugReportSettings.shared.sessionMatchQuery
        let agent: Agent
        if let workspace = existingWorkspace {
            let request = AgentLaunchRequest(
                kind: kind.rawValue,
                name: "\(label)-bug",
                workspaceID: workspace.id,
                cwd: directory.isEmpty ? nil : directory,
                tabLabel: "Bug Report")
            agent = try await startAgent(request, on: hostID)
        } else {
            let request = AgentLaunchRequest(
                kind: kind.rawValue,
                name: "\(label)-bug",
                cwd: directory,
                tabLabel: "Bug Report")
            let spec = NewWorkspaceSpec(directory: directory, label: label)
            agent = try await startAgentInNewWorkspace(request, workspace: spec, on: hostID)
        }
        let id = ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID)
        await waitForAgent(id, timeout: .seconds(12))
        // Give the fresh harness a brief moment to draw its initial input box.
        try? await Task.sleep(for: .milliseconds(1500))
        return id
    }

    /// Returns the non-empty Composer draft currently staged for `agentID`, if any.
    func stagedDraft(for agentID: ConsoleAgent.ID) -> String? {
        if let liveDraft = composerSessions[agentID]?.composer.draft {
            let trimmed = liveDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return liveDraft }
        }
        if let saved = composerDrafts.draft(for: agentID.hostID, paneID: agentID.paneID) {
            let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return saved }
        }
        return nil
    }

    /// Sends whatever draft is currently staged in `agentID`'s Composer using
    /// the direct terminal route when supported (bypassing working-turn Chat
    /// holds while still refusing blocked dialogs), and clears the draft on
    /// successful submission.
    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        guard let draft = stagedDraft(for: agentID) else {
            return .stagedInComposer(agentID, reason: String(localized: "No staged message in Composer."))
        }
        let outcome = await deliverAgentPrompt(draft, to: agentID, allowTerminalRoute: true)
        switch outcome {
        case .sent, .sentUncertain:
            clearStagedDraftIfUnchanged(draft, for: agentID)
        case .stagedInComposer:
            break
        }
        return outcome
    }

    /// Discards any Composer draft currently staged for `agentID` without
    /// sending it. Returns true if a non-empty draft was cleared.
    @discardableResult
    func clearStagedDraft(for agentID: ConsoleAgent.ID) -> Bool {
        guard stagedDraft(for: agentID) != nil else { return false }
        if let session = composerSessions[agentID],
            !session.composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            session.composer.replaceDraft(with: "")
        }
        composerDrafts.clearDraft(for: agentID.hostID, paneID: agentID.paneID)
        return true
    }

    private func clearStagedDraftIfUnchanged(_ sent: String, for agentID: ConsoleAgent.ID) {
        if let session = composerSessions[agentID], session.composer.draft == sent {
            session.composer.replaceDraft(with: "")
        }
        if composerDrafts.draft(for: agentID.hostID, paneID: agentID.paneID) == sent {
            composerDrafts.clearDraft(for: agentID.hostID, paneID: agentID.paneID)
        }
    }

    private func stageDraftIfNotAlreadyMatching(_ prompt: String, to agentID: ConsoleAgent.ID) async {
        if stagedDraft(for: agentID) == prompt { return }
        try? await deliverDraft(prompt, to: agentID)
    }

    /// Auto-sends a prompt directly to `agentID`, falling back to staging in
    /// that Agent's Composer draft if direct send is refused or unavailable.
    /// When `allowTerminalRoute` is true, submits any withheld paste first or
    /// sends on `.terminal` for headless-capable transports (`cmux`, `rex`) so
    /// confirmed sends and staged drafts can steer working sessions without
    /// bypassing blocked-dialog or foreground-process safety checks.
    func deliverAgentPrompt(
        _ prompt: String,
        to agentID: ConsoleAgent.ID,
        allowTerminalRoute: Bool = false
    ) async -> AgentDeliveryOutcome {
        await waitForAgent(agentID, timeout: .seconds(6))
        guard let target = agents.first(where: { $0.id == agentID }) else {
            return .stagedInComposer(agentID, reason: String(localized: "That Agent is no longer listed."))
        }
        let hostID = target.hostID
        let corePin = self.corePin(on: hostID)
        if let sender = projections[hostID]?.checkedComposerSend(
            for: target.agent.paneID,
            keepingTo: corePin,
            live: { [weak self] in self?.projections[hostID] })
        {
            if allowTerminalRoute, let ticket = sender.withheldTicket {
                let withheldOutcome = await sender.submitWithheld(ticket: ticket, verifying: nil)
                switch withheldOutcome {
                case .submitted:
                    return .sent(agentID)
                case .outcomeUnknown:
                    return .sentUncertain(agentID)
                case .refused, .failed:
                    break
                }
            }
            let route: ComposerRoute =
                allowTerminalRoute && (sender is CmuxComposerSend || sender is RexComposerSend)
                ? .terminal : .chat
            let outcome = await sender.send(prompt, route: route, attach: nil)
            switch outcome {
            case .submitted:
                return .sent(agentID)
            case .outcomeUnknown:
                return .sentUncertain(agentID)
            case .refused(let refusal):
                await stageDraftIfNotAlreadyMatching(prompt, to: agentID)
                return .stagedInComposer(agentID, reason: refusal.message)
            case .failed(let detail):
                await stageDraftIfNotAlreadyMatching(prompt, to: agentID)
                return .stagedInComposer(agentID, reason: detail)
            }
        }
        do {
            _ = try await promptAgent(AgentPromptParams(target: target.agent.paneID, text: prompt), on: hostID)
            return .sent(agentID)
        } catch {
            await stageDraftIfNotAlreadyMatching(prompt, to: agentID)
            let reason = (error as? TransportError)?.presentation.message ?? String(describing: error)
            return .stagedInComposer(agentID, reason: reason)
        }
    }

    /// Bug Report wrapper over `deliverAgentPrompt`.
    func deliverBugReportPrompt(
        _ prompt: String,
        to agentID: ConsoleAgent.ID
    ) async -> BugReportAgentDeliveryOutcome {
        switch await deliverAgentPrompt(prompt, to: agentID, allowTerminalRoute: true) {
        case .sent(let id):
            return .sent(id)
        case .sentUncertain(let id):
            return .sentUncertain(id)
        case .stagedInComposer(let id, let reason):
            return .stagedInComposer(id, reason: reason)
        }
    }

    /// Launches a dedicated live Coordinator session on `config.hostID` using the
    /// exact same unified `AgentLaunchBuilder` pipeline as `StartAgentStore`,
    /// supporting harness selection, account aliases (e.g. `claude-rush`,
    /// `claude-sigint`, `agy-sigint`), model flags, and OMP advisor-off overlay.
    func launchCoordinatorHostSession(
        _ config: CoordinatorHostSessionLaunchConfig
    ) async throws -> ConsoleAgent.ID {
        let hostID = config.hostID
        let extraArgs: [String]
        switch StartAgentStore.parseArguments(StartAgentStore.normalizeSmartPunctuation(config.extraArgs)) {
        case .success(let parsed):
            extraArgs = parsed
        case .failure(let error):
            throw TransportError.malformedResponse(error.message)
        }

        // Resolve account alias (discovered wrapper or configured Host Account, or custom executable).
        let trimmedAlias = config.accountAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        var matchedAlias: AgentAccountAlias?
        var customExecutable: String?
        if !trimmedAlias.isEmpty {
            let discovered = (try? await availableAgentDiscovery(on: hostID))?.aliases ?? []
            matchedAlias = discovered.first {
                $0.kind == config.harness
                    && $0.name.caseInsensitiveCompare(trimmedAlias) == .orderedSame
            }
            if matchedAlias == nil {
                customExecutable = trimmedAlias
            }
        }

        // For OMP with advisor disabled, write ~/.cache/kevin/omp-coordinator-no-advisor.yml on the Host.
        var ompOverlayPath: String?
        if config.harness == .omp && config.disableAdvisor && !AgentLaunchBuilder.hasConfigFlag(in: extraArgs) {
            ompOverlayPath = try await prepareOMPNoAdvisorOverlay(on: hostID)
        }

        let existingWorkspaces = workspaces(for: hostID)
        let targetWorkspace = config.workspaceID.flatMap { id in
            existingWorkspaces.first(where: { $0.id == id })
        }
        let home = try? await remoteHomeDirectory(on: hostID)
        let configuredDefault = RecentLaunchStore().defaultDirectory
        let rawCWD = targetWorkspace?.launchDirectory
            ?? targetWorkspace?.checkoutPath
            ?? configuredDefault
            ?? home
        let resolvedCWD: String?
        if let rawCWD, !rawCWD.isEmpty {
            resolvedCWD = (try? LaunchPreset.expandingHome(rawCWD, home: home)) ?? rawCWD
        } else {
            resolvedCWD = nil
        }

        let spec = AgentHarnessLaunchSpec(
            kind: config.harness,
            name: "kev-coordinator",
            accountAlias: matchedAlias,
            customExecutableOverride: customExecutable,
            model: config.model.isEmpty ? nil : config.model,
            ompConfigOverlayPath: ompOverlayPath,
            extraArguments: extraArgs,
            workspaceID: targetWorkspace?.id,
            cwd: resolvedCWD,
            tabLabel: config.sessionTitle)

        let variable: String?
        if spec.needsAccountVariable {
            variable = try await accountVariable(for: config.harness, on: hostID)
        } else {
            variable = nil
        }

        let builtRequest: AgentLaunchRequest
        do {
            builtRequest = try AgentLaunchBuilder.buildRequest(spec, home: home, accountVariable: variable)
        } catch {
            throw TransportError.malformedResponse(error.message)
        }
        var coordinatorEnv = builtRequest.environment
        coordinatorEnv["KEVIN_COORDINATOR"] = "1"
        let request = AgentLaunchRequest(
            kind: builtRequest.kind,
            name: builtRequest.name,
            arguments: builtRequest.arguments,
            workspaceID: builtRequest.workspaceID,
            cwd: builtRequest.cwd,
            tabLabel: builtRequest.tabLabel,
            environment: coordinatorEnv,
            executableOverride: builtRequest.executableOverride)

        let started: Agent
        if targetWorkspace != nil {
            started = try await startAgent(request, on: hostID, recordAutoTrust: false)
        } else if let dir = resolvedCWD, !dir.isEmpty {
            let wsSpec = NewWorkspaceSpec(directory: dir, label: config.sessionTitle)
            started = try await startAgentInNewWorkspace(request, workspace: wsSpec, on: hostID)
        } else if let fallbackWorkspace = existingWorkspaces.first {
            let fallbackRequest = AgentLaunchRequest(
                kind: request.kind,
                name: request.name,
                arguments: request.arguments,
                workspaceID: fallbackWorkspace.id,
                cwd: fallbackWorkspace.launchDirectory ?? request.cwd,
                tabLabel: request.tabLabel,
                environment: request.environment,
                executableOverride: request.executableOverride)
            started = try await startAgent(fallbackRequest, on: hostID, recordAutoTrust: false)
        } else {
            throw TransportError.hostFeatureUnavailable(
                feature: String(localized: "No workspace or directory available on this Host."))
        }

        let agentID = ConsoleAgent.ID(hostID: hostID, paneID: started.paneID)
        await waitForAgent(agentID)
        return agentID
    }

    /// Attaches a foreground transcript viewer to a live Host Coordinator session
    /// so `snapshotHostSession` receives real-time streaming entries.
    func beginObservingHostSession(_ agentID: ConsoleAgent.ID) -> UUID? {
        guard let agent = agents.first(where: { $0.id == agentID })
            ?? chatDisplayAgents.first(where: { $0.id == agentID }),
            let program = ChatProgram(rawValue: agent.agent.kind),
            let chat = chatStore(for: agent, program: program)
        else { return nil }
        let viewerID = UUID()
        chat.show(viewerID)
        return viewerID
    }

    func endObservingHostSession(_ agentID: ConsoleAgent.ID, viewerID: UUID) {
        chatStores[agentID]?.hide(viewerID)
    }

    func snapshotHostSession(_ agentID: ConsoleAgent.ID) -> CoordinatorHostSessionSnapshot? {
        guard let agent = agents.first(where: { $0.id == agentID })
            ?? chatDisplayAgents.first(where: { $0.id == agentID })
        else { return nil }
        let chat = chatStores[agentID]
        let isFollowing: Bool
        if let chat, case .following = chat.conversation.phase {
            isFollowing = true
        } else {
            isFollowing = false
        }
        var mapped: [CoordinatorHostSessionEntry] = []
        if let rawEntries = chat?.conversation.transcript.entries {
            for entry in rawEntries {
                switch entry.content {
                case .user(let msg):
                    mapped.append(
                        CoordinatorHostSessionEntry(
                            id: entry.id.rawValue,
                            kind: .user,
                            text: msg.text,
                            toolLabel: nil,
                            isRunning: false))
                case .assistant(let msg):
                    mapped.append(
                        CoordinatorHostSessionEntry(
                            id: entry.id.rawValue,
                            kind: .assistant,
                            text: msg.text,
                            toolLabel: nil,
                            isRunning: false))
                case .tool(let tool):
                    let label = tool.title.isEmpty ? tool.name : "\(tool.name): \(tool.title)"
                    mapped.append(
                        CoordinatorHostSessionEntry(
                            id: entry.id.rawValue,
                            kind: .tool,
                            text: label,
                            toolLabel: label,
                            isRunning: tool.status == .running))
                default:
                    continue
                }
            }
        }
        let blockedPrompt: String? = {
            guard let item = actionQueue.items.first(where: { $0.agent.id == agentID }) else {
                return nil
            }
            switch item.prompt.state {
            case .dialog(let title, let summary, _, _, _, _, _, _):
                return summary.map { "\(title): \($0)" } ?? title
            case .generic(let title, let excerptText, _, _, _):
                return excerptText.isEmpty ? title : "\(title): \(excerptText)"
            case .needsTerminal(let reason):
                return reason
            case .failed(let message):
                return message
            case .idle, .loading:
                return nil
            }
        }()
        return CoordinatorHostSessionSnapshot(
            status: agent.agent.status,
            isFollowing: isFollowing,
            entries: mapped,
            blockedPrompt: blockedPrompt)
    }

    /// Launches a new Agent session inside an existing known `workspace` and
    /// returns immediately with its `ConsoleAgent.ID` without blocking on
    /// harness boot sleeps. Suppresses `autoTrustDirectory` when requested.
    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID {
        let directory = workspace.launchDirectory ?? workspace.checkoutPath
        let request = AgentLaunchRequest(
            kind: kind.rawValue,
            name: kind.rawValue,
            workspaceID: workspace.id,
            cwd: directory?.isEmpty == false ? directory : nil)
        let agent = try await startAgent(request, on: hostID, recordAutoTrust: !suppressAutoTrust)
        return ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID)
    }

    /// Headless stop for a live Agent: strictly gates `status == .working`
    /// before sending any interrupt keys, refuses `.blocked` without sending Esc,
    /// and awaits `interrupt.wait.window` before claiming `.stopped`.
    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome {
        guard let target = agents.first(where: { $0.id == agentID }) else {
            return .failed(String(localized: "That Agent is no longer listed."))
        }
        let initialStatus = target.agent.status
        switch initialStatus {
        case .blocked:
            return .blockedRequiresPromptAnswer
        case .working:
            break
        default:
            return .notRunning(currentStatus: initialStatus)
        }

        let hostID = target.hostID
        let paneID = target.agent.paneID
        let corePin = self.corePin(on: hostID)
        let interrupt = terminalInterrupt(
            for: target,
            keepingTo: corePin,
            attach: nil,
            pressEsc: { [weak self] in
                guard let self else { return .failed(String(localized: "Console closed.")) }
                do {
                    try await self.sendAgentKeys(["esc"], to: paneID, on: hostID, keepingTo: corePin)
                    return .sent
                } catch {
                    let message = (error as? TransportError)?.presentation.message ?? String(describing: error)
                    return .failed(message)
                }
            })
        guard let interrupt else {
            return .unsupportedWithoutOpenTerminal
        }
        let outcome = await interrupt.perform()
        switch outcome {
        case .failed(let message):
            return .failed(message)
        case .sentLeavingWork(let note):
            return .leftRunning(note)
        case .sent:
            let deadline = ContinuousClock.now + interrupt.wait.window
            while ContinuousClock.now < deadline {
                if let current = agents.first(where: { $0.id == agentID })?.agent.status,
                    current != .working
                {
                    return .stopped
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let current = agents.first(where: { $0.id == agentID })?.agent.status ?? .working
            return current != .working ? .stopped : .keysSent(currentStatus: current)
        }
    }

    /// Refreshes `ActionQueueStore` using the same live-agent set as
    /// `rebuildChatDisplayAgents()`.
    func refreshActionQueue() {
        syncActionQueue(
            displayedLive: agentsWithVisibleDialogs(),
            reconnectingHostIDs: currentReconnectingHostIDs())
    }

    /// Returns the full text of the latest assistant message for `agentID`
    /// (including cached transcripts) so Needs You triage can render the full
    /// response instead of the 180-character Agents-list preview.
    func latestAssistantMessageText(for agentID: ConsoleAgent.ID) -> String? {
        guard let entries = chatStores[agentID]?.conversation.transcript.entries, !entries.isEmpty else {
            return nil
        }
        for entry in entries.reversed() {
            if case .assistant(let msg) = entry.content {
                let text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    /// Read-only tail of an already-loaded `AgentChatStore`'s transcript without
    /// creating a store, touching cache priority, or mutating UI state.
    func recentChatTail(
        for agentID: ConsoleAgent.ID,
        maxEntries: Int = 6,
        maxBytes: Int = 2048
    ) -> [CoordinatorTranscriptSnippet]? {
        guard let chat = chatStores[agentID], !chat.conversation.isFromCache else { return nil }
        let entries = chat.conversation.transcript.entries
        guard !entries.isEmpty else { return [] }
        return Self.extractTranscriptSnippets(
            from: Array(entries.suffix(maxEntries)),
            maxBytes: maxBytes,
            includeTools: true,
            includeReasoning: true,
            newestFirst: true)
    }

    /// Loads a session's transcript on demand through Kevin's standard Chat
    /// transcript pipeline (Host Helper `transcript-index.sock`, SFTP disk
    /// transcripts, and local cache), paging backward through earlier history
    /// when `offset != nil` so the Coordinator can inspect an entire session.
    func loadSessionTranscript(
        for agentID: ConsoleAgent.ID,
        offset: Int?,
        limit: Int = 40,
        maxBytes: Int = 16_384,
        includeTools: Bool = true,
        includeReasoning: Bool = false
    ) async -> CoordinatorTranscriptPage? {
        guard let agent = agents.first(where: { $0.id == agentID })
            ?? chatDisplayAgents.first(where: { $0.id == agentID })
        else { return nil }
        guard let program = ChatProgram(rawValue: agent.agent.kind),
            let chat = chatStore(for: agent, program: program)
        else { return nil }

        let baselineSteps = chat.completedVisibleSteps
        let viewerID = UUID()
        chat.show(viewerID)
        defer { chat.hide(viewerID) }

        let initialDeadline = ContinuousClock.now + .seconds(8)
        let freshGraceDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < initialDeadline {
            if Task.isCancelled { return nil }
            let phase = chat.conversation.phase
            let hasEntries = !chat.conversation.transcript.entries.isEmpty
            let completedFreshStep = chat.completedVisibleSteps > baselineSteps
            let isStillLoadingInitial = chat.isReadingSavedCopy
                || chat.isPerformingForegroundInitialLoad
                || chat.isPerformingVisibleStep

            if !chat.isHostConnected {
                if !chat.isReadingSavedCopy { break }
                try? await Task.sleep(for: .milliseconds(80))
                continue
            }

            if completedFreshStep && !isStillLoadingInitial {
                if case .locating = phase {
                    try? await Task.sleep(for: .milliseconds(80))
                    continue
                }
                break
            }

            // If this Chat already has live (non-cached) entries loaded and
            // the refresh step is slow, don't stall beyond the grace window.
            if case .following = phase,
                hasEntries,
                !chat.conversation.isFromCache,
                ContinuousClock.now >= freshGraceDeadline
            {
                break
            }

            try? await Task.sleep(for: .milliseconds(80))
        }

        let needsFullHistory = offset != nil
        let targetCount = max(1, limit)
        let historyDeadline = ContinuousClock.now + .seconds(12)
        var pagesLoaded = 0
        while pagesLoaded < 24,
            ContinuousClock.now < historyDeadline,
            !Task.isCancelled,
            case .following = chat.conversation.phase,
            chat.conversation.older == .available
        {
            if !needsFullHistory && chat.conversation.transcript.entries.count >= targetCount {
                break
            }
            chat.loadOlder(automatic: false)
            let pageDeadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < pageDeadline,
                !Task.isCancelled,
                chat.conversation.older == .loading
            {
                try? await Task.sleep(for: .milliseconds(60))
            }
            pagesLoaded += 1
        }

        let sourceNote: String?
        if chat.conversation.isFromCache {
            sourceNote = "cached copy — live transcript not yet verified on Host"
        } else {
            switch chat.conversation.phase {
            case .following:
                sourceNote = nil
            case .locating:
                sourceNote = "still locating transcript on Host"
            case .unavailable(let reason):
                sourceNote = "transcript unavailable (\(reason.title))"
            }
        }

        let filteredEntries = Self.filteredTranscriptEntries(
            chat.conversation.transcript.entries,
            includeTools: includeTools,
            includeReasoning: includeReasoning)
        let total = filteredEntries.count
        let clampedLimit = max(1, min(limit, 100))
        let startIndex: Int
        if let offset {
            startIndex = max(0, min(offset, total))
        } else {
            startIndex = max(0, total - clampedLimit)
        }
        let window = Array(filteredEntries[startIndex..<min(total, startIndex + clampedLimit)])
        let newestFirst = offset == nil
        let snippets = Self.extractTranscriptSnippets(
            from: window,
            maxBytes: maxBytes,
            includeTools: includeTools,
            includeReasoning: includeReasoning,
            newestFirst: newestFirst)
        let pageStart: Int
        let pageEnd: Int
        if newestFirst {
            pageEnd = startIndex + window.count
            pageStart = max(startIndex, pageEnd - snippets.count)
        } else {
            pageStart = startIndex
            pageEnd = startIndex + snippets.count
        }
        return CoordinatorTranscriptPage(
            totalEntries: total,
            startIndex: pageStart,
            endIndex: pageEnd,
            hasEarlierOnDisk: chat.conversation.older == .available,
            sourceNote: sourceNote,
            entries: snippets)
    }

    /// Runs a bounded, read-only `search-sessions` query on a connected Host
    /// so the Coordinator can search historical Claude Code, OMP, Codex, and
    /// Antigravity CLI sessions via SQLite + FTS5.
    func searchHostSessions(
        _ request: CoordinatorSessionSearchRequest,
        on hostID: Host.ID
    ) async throws -> CoordinatorSessionSearchOutput {
        guard hostStatuses[hostID] == .connected else {
            return .unavailable("Host is not connected")
        }
        let script: Data
        switch CoordinatorSessionSearchScript.scriptData(for: request) {
        case .failure(let error):
            return .unavailable(error.message)
        case .success(let data):
            script = data
        }
        let hostProjection = try projection(for: hostID)
        let execResult = try await hostProjection.runGitHubScript(script, isMutation: false)
        let stdout = String(decoding: execResult.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = String(decoding: execResult.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if execResult.exitStatus == 127 || stdout.contains("__KEVIN_SEARCH_SESSIONS_NOT_INSTALLED__") {
            return .notInstalled
        }
        guard execResult.exitStatus == 0 else {
            let detail = stderr.isEmpty ? stdout : stderr
            return .unavailable(detail.isEmpty ? "exit status \(execResult.exitStatus)" : detail)
        }
        return .ok(stdout)
    }

    private static func filteredTranscriptEntries(
        _ entries: [ChatEntry],
        includeTools: Bool,
        includeReasoning: Bool
    ) -> [ChatEntry] {
        entries.filter { entry in
            switch entry.content {
            case .tool: return includeTools
            case .reasoning: return includeReasoning
            default: return true
            }
        }
    }

    static func extractTranscriptSnippets(
        from entries: [ChatEntry],
        maxBytes: Int,
        includeTools: Bool,
        includeReasoning: Bool,
        newestFirst: Bool
    ) -> [CoordinatorTranscriptSnippet] {
        var snippets: [CoordinatorTranscriptSnippet] = []
        var usedBytes = 0
        let orderedEntries = newestFirst ? Array(entries.reversed()) : entries
        for entry in orderedEntries {
            let (role, raw): (String, String)
            switch entry.content {
            case .user(let msg):
                (role, raw) = ("user", HarnessCoordinatorBackend.stripCoordinatorPreamble(from: msg.text))
            case .assistant(let msg):
                (role, raw) = ("assistant", msg.text)
            case .reasoning(let r):
                guard includeReasoning else { continue }
                (role, raw) = ("reasoning", r.text)
            case .tool(let t):
                guard includeTools else { continue }
                var summary = "\(t.name): \(t.title) (\(t.status.rawValue))"
                if let preview = t.preview?.text.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
                    let shortPreview = String(preview.prefix(240))
                    summary += "\n\(shortPreview)"
                }
                (role, raw) = ("tool", summary)
            case .plan(let p):
                (role, raw) = ("plan", p.filePath ?? p.text)
            case .questions(let q):
                (role, raw) = ("questions", "\(q.questions.count) question(s)")
            case .notice(let n):
                (role, raw) = ("notice", n.detail.map { "\(n.title) - \($0)" } ?? n.title)
            case .divider(let d):
                (role, raw) = ("divider", d.detail ?? d.kind.rawValue)
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let remaining = max(0, maxBytes - usedBytes)
            guard remaining > 0 else { break }
            let clipped = trimmed.utf8.count > remaining ? String(trimmed.prefix(remaining)) : trimmed
            snippets.append(CoordinatorTranscriptSnippet(role: role, text: clipped, entryID: entry.id.rawValue))
            usedBytes += clipped.utf8.count
        }
        return newestFirst ? snippets.reversed() : snippets
    }

    /// Convenience factory for the Report Bug sheet's store.
    func makeBugReportStore(request: BugReportRequest, hosts: [Host]) -> BugReportStore {
        let connected = Set(
            hosts.map(\.id).filter {
                hostStatuses[$0] == .connected && !hostsAwaitingSnapshot.contains($0)
            })
        return BugReportStore(
            request: request,
            hosts: hosts,
            connectedHostIDs: connected,
            agents: agents,
            savedAgentIDs: Set(savedChatEntries.keys),
            workspacesByHost: workspacesByHost,
            remoteLogHostID: remoteLogStreamer.settings.targetHostID,
            canStartAgentsForHost: { [weak self] hostID in
                self?.capabilities(for: hostID).startsAgents ?? false
            },
            uploadBundle: { [weak self] hostID, bundle in
                guard let self else { throw TransportError.cancelled }
                return try await self.uploadBugReport(bundle, to: hostID)
            },
            resolveCreateDirectory: { [weak self] hostID, configured in
                guard let self else { throw TransportError.cancelled }
                return try await self.resolveBugReportCreateDirectory(configured, on: hostID)
            },
            launchSession: { [weak self] hostID, workspace, directory, kind in
                guard let self else { throw TransportError.cancelled }
                return try await self.launchBugReportSession(
                    on: hostID, existingWorkspace: workspace, directory: directory, kind: kind)
            },
            deliverPrompt: { [weak self] prompt, agentID in
                guard let self else {
                    return .stagedInComposer(agentID, reason: String(localized: "Console closed."))
                }
                return await self.deliverBugReportPrompt(prompt, to: agentID)
            },
            settings: .shared,
            spool: .shared,
            diagnostics: .shared,
            includeOSLog: remoteLogStreamer.settings.includeOSLog)
    }

    /// Captures a pre-sheet `BugReportRequest` (window screenshot + full live app state).
    func makeBugReportRequest(
        activeAgent: ConsoleAgent?,
        hosts: [Host],
        session: AgentComposerSession? = nil
    ) -> BugReportRequest {
        let screenshot = BugReportScreenshot.captureKeyWindowPNG()
        let appState = BugReportBuilder.captureState(
            activeAgent: activeAgent,
            console: self,
            hosts: hosts,
            session: session)
        return BugReportRequest(activeAgent: activeAgent, screenshotPNG: screenshot, appState: appState)
    }

    /// Waits for the `+` menu dismissal animation to finish before capturing
    /// the screenshot and live app state so the menu never occludes the shot.
    func captureBugReportRequest(
        activeAgent: ConsoleAgent?,
        hosts: [Host],
        session: AgentComposerSession? = nil
    ) async -> BugReportRequest {
        let screenshot = await BugReportScreenshot.captureKeyWindowAfterMenuDismissalPNG()
        let appState = BugReportBuilder.captureState(
            activeAgent: activeAgent,
            console: self,
            hosts: hosts,
            session: session)
        return BugReportRequest(activeAgent: activeAgent, screenshotPNG: screenshot, appState: appState)
    }

    private func copyDiagnosticsToConnectedHosts() {
        copyDiagnostics(to: Array(projections.values))
    }

    /// Sends each connected Mac the crash and hang diagnostics it has not had, once each. Runs
    /// when a Host connects and when a report arrives. A copy that failed tries again in 30 seconds.
    private func copyDiagnostics(to current: [any ConsoleHostProjection]) {
        let logSettings = RemoteLogStreamSettings.shared
        let logTargetID = logSettings.isEnabled ? logSettings.targetHostID : nil
        for projection in current
        where projection.status == .connected && !projection.isAwaitingSnapshot {
            if let logTargetID, matchesRemoteLogTargetMachine(projection.host, targetHostID: logTargetID) {
                remoteLogStreamer.hostConnected(
                    projection.host.id,
                    generation: projection.transportGeneration,
                    matchesSelectedMachine: projection.host.id != logTargetID)
            }
            let hostKey = projection.host.id.uuidString
            let generation = projection.transportGeneration
            // A cmux Host is a Mac by definition; the other Servers report their kernel, and a Host
            // that has none yet is asked for a file only macOS has. A kernel that arrives later runs this again.
            let kernel: @MainActor () -> String? = {
                projection.host.serverKind == .cmux ? HerdrCoreLocator.macOSKernel : projection.kernel
            }
            guard diagnosticsSync.shouldAttempt(hostKey: hostKey, generation: generation, kernel: kernel()) else {
                continue
            }
            let sync = diagnosticsSync
            Task {
                let outcome: DiagnosticsHostSync.Outcome?
                if let rex = projection as? RexConsoleProjection {
                    outcome = try? await rex.session.withConnection { connection in
                        guard let services = connection.transport.hostServices else { return nil }
                        return await sync.copyPending(
                            hostKey: hostKey, generation: generation, kernel: kernel, services: services)
                    }
                } else {
                    outcome = try? await projection.withHostServices {
                        await sync.copyPending(hostKey: hostKey, generation: generation, kernel: kernel, services: $0)
                    }
                }
                if outcome?.needsRetry ?? true { retryDiagnosticsSoon() }
            }
        }
    }

    private func retryDiagnosticsSoon() {
        guard diagnosticsRetry == nil else { return }
        diagnosticsRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            diagnosticsRetry = nil
            copyDiagnosticsToConnectedHosts()
        }
    }

    /// Whether the swarm CLI is on the Host. A connected Host whose services cannot run it
    /// answers no, once; only a Host that is not connected has no answer to give.
    func swarmCLIInstalled(on hostID: Host.ID) async throws -> Bool {
        guard let client = try await requireSwarmRoomsClient(on: hostID) else { return false }
        return try await client.isInstalled()
    }

    /// The Host's swarm exec client; nil when its services cannot run one. Throws for a Host
    /// that is not connected.
    func requireSwarmRoomsClient(on hostID: Host.ID) async throws -> SwarmRoomsClient? {
        guard let projection = projections[hostID], projection.status == .connected else {
            throw TransportError.cancelled
        }
        if let rex = projection as? RexConsoleProjection {
            return try await rex.session.withConnection { $0.transport.hostServices?.swarmRoomsClient() }
        }
        return try await projection.withHostServices { $0.swarmRoomsClient() }
    }

    func attachSwarmBoard(on hostID: Host.ID, _ request: TerminalAttachRequest) async throws -> TerminalAttachSession {
        guard let projection = projections[hostID], projection.status == .connected else {
            throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
        }
        if let rex = projection as? RexConsoleProjection {
            let session = try await rex.session.withConnection {
                try await $0.transport.hostServices?.attachSwarmBoard(request)
            }
            guard let session else {
                throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
            }
            return session
        }
        return try await projection.withHostServices { try await $0.attachSwarmBoard(request) }
    }
}

protocol TranscriptIndexSocketHost: Sendable {
    var isConnected: Bool { get async }
    func openTranscriptIndexChannel(socketPath: String) async throws -> any HeelerSSHAPIChannel
}

extension TranscriptIndexSocketHost {
    var isConnected: Bool {
        get async { true }
    }
}

/// Reuses up to two concurrent persistent HTTP/1.1 keep-alive `direct-streamlocal`
/// channels per live transport + socket path, eliminating per-poll SSH channel
/// open/close RTTs, bounding every exchange (open + write + read loop + retry)
/// to one shared deadline, and preventing a slow `/v1/blob` from blocking
/// `/v1/health` or `/v1/since`.
actor TranscriptIndexChannelPool {
    private static let maxConcurrentChannels = 2
    private static let minimumRetryRemaining: Duration = .milliseconds(500)

    private struct Slot: Sendable {
        let bridgeID: ObjectIdentifier?
        let socketPath: String
        let channel: any HeelerSSHAPIChannel
        var leftover: Data
    }

    private struct PermitWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        var timeoutTask: Task<Void, Never>?
    }

    private var idleSlots: [Slot] = []
    private var activeCount = 0
    private var waiters: [PermitWaiter] = []

    func exchange(
        _ requestData: Data,
        timeout: Duration = .seconds(10),
        socketPath: String,
        over bridge: any TranscriptIndexSocketHost
    ) async throws -> Data {
        let deadline = ContinuousClock.now + max(timeout, .zero)
        try await acquirePermit(until: deadline)
        defer { releasePermit() }

        let bridgeID: ObjectIdentifier? = (type(of: bridge) is AnyClass)
            ? ObjectIdentifier(bridge as AnyObject)
            : nil

        let (existing, stale) = popMatchingSlot(bridgeID: bridgeID, socketPath: socketPath)
        for staleSlot in stale {
            Task { try? await staleSlot.channel.close(timeout: .seconds(1)) }
        }

        if let existing {
            do {
                return try await sendOnChannel(
                    existing.channel,
                    initialBuffer: existing.leftover,
                    requestData: requestData,
                    deadline: deadline,
                    bridgeID: bridgeID,
                    socketPath: socketPath)
            } catch is CancellationError {
                try? await existing.channel.close(timeout: .milliseconds(250))
                throw CancellationError()
            } catch TransportError.timedOut {
                try? await existing.channel.close(timeout: .milliseconds(250))
                throw TransportError.timedOut
            } catch {
                try? await existing.channel.close(timeout: .milliseconds(250))
                let remaining = deadline - ContinuousClock.now
                guard remaining >= Self.minimumRetryRemaining else {
                    throw TransportError.timedOut
                }
                guard await bridge.isConnected else {
                    throw TransportError.sshUnreachable(
                        detail: String(localized: "The Host is not connected."))
                }
                // Fall through and retry once on a brand-new channel within the shared deadline.
            }
        }

        let openRemaining = deadline - ContinuousClock.now
        guard openRemaining > .zero else {
            throw TransportError.timedOut
        }
        let fresh: any HeelerSSHAPIChannel
        do {
            fresh = try await AsyncDeadline.run(for: openRemaining) {
                let channel = try await bridge.openTranscriptIndexChannel(socketPath: socketPath)
                if Task.isCancelled {
                    try? await channel.close(timeout: .milliseconds(250))
                    throw CancellationError()
                }
                return channel
            }
        } catch is AsyncDeadlineError {
            throw TransportError.timedOut
        }
        do {
            return try await sendOnChannel(
                fresh,
                initialBuffer: Data(),
                requestData: requestData,
                deadline: deadline,
                bridgeID: bridgeID,
                socketPath: socketPath)
        } catch {
            try? await fresh.close(timeout: .milliseconds(250))
            throw error
        }
    }

    private func acquirePermit(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else {
            throw TransportError.timedOut
        }
        if activeCount < Self.maxConcurrentChannels {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if activeCount < Self.maxConcurrentChannels {
                    activeCount += 1
                    continuation.resume(returning: true)
                    return
                }
                let timeoutTask = Task { [weak self] in
                    guard (try? await Task.sleep(for: remaining)) != nil else { return }
                    await self?.cancelWaiter(waiterID)
                }
                waiters.append(PermitWaiter(id: waiterID, continuation: continuation, timeoutTask: timeoutTask))
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        if !granted {
            try Task.checkCancellation()
            throw TransportError.timedOut
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.timeoutTask?.cancel()
        removed.continuation.resume(returning: false)
    }

    private func releasePermit() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.timeoutTask?.cancel()
            next.continuation.resume(returning: true)
            return
        }
        if activeCount > 0 {
            activeCount -= 1
        }
    }

    private func popMatchingSlot(
        bridgeID: ObjectIdentifier?,
        socketPath: String
    ) -> (matched: Slot?, stale: [Slot]) {
        var matched: Slot?
        var stale: [Slot] = []
        var kept: [Slot] = []
        for slot in idleSlots {
            if bridgeID != nil, slot.bridgeID == bridgeID, slot.socketPath == socketPath {
                if matched == nil {
                    matched = slot
                } else {
                    kept.append(slot)
                }
            } else {
                stale.append(slot)
            }
        }
        idleSlots = kept
        return (matched, stale)
    }

    private func returnSlot(_ slot: Slot) -> (any HeelerSSHAPIChannel)? {
        if idleSlots.count < Self.maxConcurrentChannels {
            idleSlots.append(slot)
            return nil
        }
        return slot.channel
    }

    private func sendOnChannel(
        _ channel: any HeelerSSHAPIChannel,
        initialBuffer: Data,
        requestData: Data,
        deadline: ContinuousClock.Instant,
        bridgeID: ObjectIdentifier?,
        socketPath: String
    ) async throws -> Data {
        let writeRemaining = deadline - ContinuousClock.now
        guard writeRemaining > .zero else {
            try? await channel.close(timeout: .milliseconds(250))
            throw TransportError.timedOut
        }
        try await channel.write(requestData, timeout: writeRemaining)
        var buffer = initialBuffer
        while true {
            if let responseLength = ProjectedTranscriptClient.completeHTTP1ResponseLength(buffer) {
                let response = Data(buffer.prefix(responseLength))
                let remainder = Data(buffer.dropFirst(responseLength))
                if bridgeID != nil, !ProjectedTranscriptClient.http1ResponseRequestsClose(response) {
                    if let overflow = returnSlot(
                        Slot(bridgeID: bridgeID, socketPath: socketPath, channel: channel, leftover: remainder))
                    {
                        try? await overflow.close(timeout: .seconds(1))
                    }
                } else {
                    try? await channel.close(timeout: .seconds(1))
                }
                return response
            }
            let readRemaining = deadline - ContinuousClock.now
            guard readRemaining > .zero else {
                try? await channel.close(timeout: .milliseconds(250))
                throw TransportError.timedOut
            }
            guard let chunk = try await channel.read(maximumBytes: 64 * 1024, timeout: readRemaining),
                !chunk.isEmpty
            else {
                try? await channel.close(timeout: .milliseconds(500))
                if buffer.isEmpty {
                    throw TransportError.sshUnreachable(
                        detail: String(localized: "The transcript index socket closed."))
                }
                return buffer
            }
            buffer.append(chunk)
        }
    }

    func close() async {
        let slotsToClose = idleSlots
        idleSlots.removeAll()
        for existing in slotsToClose {
            try? await existing.channel.close(timeout: .seconds(1))
        }
    }
}

extension HeelerSSHTransport: TranscriptIndexSocketHost {
    func openTranscriptIndexChannel(socketPath: String) async throws -> any HeelerSSHAPIChannel {
        try await openRexDataChannel(socketPath: socketPath)
    }
}
