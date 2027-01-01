import Foundation
import HeelerSSH
import Observation
import UIKit

/// Kept outside ConsoleAgent so a message cannot enter other Agent indexes, saved Chat rows or activities.
@MainActor @Observable
final class AgentListMessageCell {
    /// Minimum delta (ms) before updating the `@Observable` display timestamp, so
    /// streaming terminal output does not invalidate row age labels every second.
    private static let displayOutputStrideMs = 15_000

    var value: CmuxAgentSummary?
    /// Exact millisecond timestamp for sorting and unread watermarks (non-reactive).
    @ObservationIgnored var outputAt: Int?
    /// Coarsened reactive timestamp for `AgentListMemberTime` ("now" / "1m" / ...).
    private(set) var displayOutputAt: Int?

    init(_ value: CmuxAgentSummary?, outputAt: Int? = nil) {
        self.value = value
        self.outputAt = outputAt
        self.displayOutputAt = outputAt
    }

    func setOutputAt(_ next: Int?) {
        outputAt = next
        guard let next else {
            if displayOutputAt != nil { displayOutputAt = nil }
            return
        }
        guard let current = displayOutputAt else {
            displayOutputAt = next
            return
        }
        if abs(next - current) >= Self.displayOutputStrideMs {
            displayOutputAt = next
        }
    }
}

struct AgentListMessageMember: Equatable, Sendable {
    let cell: AgentListMessageCell
    let status: AgentStatus
    let name: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cell === rhs.cell && lhs.status == rhs.status && lhs.name == rhs.name
    }

    @MainActor var message: CmuxAgentSummary? {
        guard let value = cell.value, value.kind != .ask || status == .blocked else { return nil }
        return value
    }

    /// The exact instant used for Recent Activity sorting and unread tracking.
    @MainActor var activityAt: Int? {
        message?.at ?? cell.outputAt ?? cell.value?.at
    }

    /// The display instant used for the row's minute-granularity age label.
    @MainActor var displayActivityAt: Int? {
        message?.at ?? cell.displayOutputAt ?? cell.value?.at
    }

    @MainActor static func workspacePreview(in members: [Self], collapsed: Bool) -> (text: String, date: Date)? {
        guard collapsed else { return nil }
        var newest: (name: String, message: CmuxAgentSummary)?
        for member in members {
            if let message = member.message, message.at > (newest?.message.at ?? -1) {
                newest = (member.name, message)
            }
        }
        guard let newest else { return nil }
        return (String(localized: "\(newest.name): \(newest.message.displayText)"), newest.message.date)
    }
}

extension CmuxAgentSummary {
    func listPreview(for program: String?) -> Self? {
        guard kind == .prompt, program == ChatProgram.agy.rawValue, text.hasPrefix("<USER_REQUEST>") else { return self }
        guard let request = AgyStep.userRequest(in: text, truncated: true), !request.text.isEmpty else { return nil }
        var words = request.text
        // fitLine flattens the standalone closing tag before cutting the wire line.
        // A cut inside that tag can leave " </U…" immediately after the user’s words.
        if !request.isComplete, words.last == "…",
           let separator = words.dropLast().lastIndex(of: " ") {
            let fragment = words[words.index(after: separator)..<words.index(before: words.endIndex)]
            if !fragment.isEmpty, "</USER_REQUEST>".hasPrefix(fragment) {
                words = String(words[..<separator]) + "…"
            }
        }
        return replacingText(words)
    }

    var displayText: String { kind == .prompt ? String(localized: "You: \(text)") : text }
    var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
}

@MainActor
final class CmuxConsoleProjection: ConsoleHostProjection {
    typealias Connect = @Sendable () async throws -> any CmuxTransport

    let host: Host
    let chatDeadline: Duration
    let chatLeaseLinger: Duration
    private let connect: Connect
    private let onChange: @MainActor @Sendable () -> Void
    private let onActivityChange: @MainActor @Sendable () -> Void
    private var run: Task<Void, Never>?
    private var revalidationTask: Task<Void, Never>?
    private var speculativeConnectTask: Task<any CmuxTransport, any Error>?
    private var staleRowsExpiry: Task<Void, Never>?
    private var activation = UUID()
    private var ended = false
    private(set) var transport: (any CmuxTransport)?
    private(set) var generation: Int?
    private(set) var connectionID = UUID()
    private(set) var inventory: CmuxInventory?
    private(set) var summaryCells: [String: AgentListMessageCell] = [:]
    private(set) var transportGeneration: UInt64 = 0
    private(set) var status: EventsSessionStatus?
    private(set) var standingFailure: TransportError?
    private(set) var workspaces: [ConsoleWorkspace] = []
    private(set) var terminalsByPane: [String: ConsoleTerminal] = [:]
    private(set) var agentsByPane: [String: ConsoleAgent] = [:]
    private(set) var lastKnownAgentsByPane: [String: ConsoleAgent] = [:]
    /// Newly launched agents held briefly until cmux inventory reports their
    /// foreground process, so `waitForAgent` opens the fresh pane immediately.
    struct PendingLaunchedAgent {
        let agent: Agent
        let workspaceLabel: String
        let expiresAt: ContinuousClock.Instant
        var sawTerminalInInventory = false
    }
    var pendingLaunchedAgents: [String: PendingLaunchedAgent] = [:]
    struct PaneSessionSignature: Equatable {
        let foregroundPID: Int?
        let foregroundExecutable: String?
        let foregroundStart: String?
        let agentSource: String?
        let agentKind: String?
        let tty: String?
        let cwd: String?
    }

    struct ChatHolderKey: Hashable {
        let connectionID: UUID
        let paneID: String
        let pid: Int
        let program: ChatProgram
        let start: String
    }

    /// Verified `CmuxChatHolder` cache keyed on immutable `(connectionID, paneID, pid, program, lstart)`
    /// so repeated `readScreen()` calls on the same live process skip redundant 3-RTT SSH `ps`/`perl` execs.
    var verifiedChatHolders: [ChatHolderKey: CmuxChatHolder] = [:]
    /// Cached `ClaudePermissionMode.Launch` keyed on the same immutable live process identity.
    var verifiedClaudePermissionLaunches: [ChatHolderKey: ClaudePermissionMode.Launch] = [:]
    private var inventoryWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// A Claude foreground process can leave and return between Chat reads.
    /// Its run follows the process on this connection across status reports.
    private(set) var claudeRuns: [String: (pid: Int, id: UUID)] = [:]
    private(set) var paneSessionRevisions: [String: UInt64] = [:]
    private(set) var paneSessionEpoch: UInt64 = 0
    private var paneSessionSignatures: [String: PaneSessionSignature] = [:]
    private(set) var sidebarRevision: UInt64 = 0
    private(set) var latency: Duration?
    let syncError: String? = nil
    let leakedEnvironmentNames: Set<String> = []
    let removedWorktreesByAgent: [ConsoleAgent.ID: WorktreeRemovalReceipt] = [:]
    let terminalLabelKeys: [String] = []
    let usesProcessBoundChat = true
    let kernel: String? = HerdrCoreLocator.macOSKernel
    let keepsDetailsToInventory = true
    /// What a view opened on this Host holds to. A pane is the same pane after
    /// a reconnect, so this outlives it: whether the pane carries on is for
    /// the first inventory after it to say, which holds for cmux restarting too.
    private let lineage = UUID()
    var inventoryCore: String? { inventory == nil ? nil : lineage.uuidString }
    var isAwaitingSnapshot: Bool { inventory == nil }
    var routeID: UUID? { transport?.routeID }
    var leftInventoryMessage: String { String(localized: "The cmux connection changed. Reopen the terminal from the list.") }
    var leftInventoryError: TransportError { .hostFeatureUnavailable(feature: leftInventoryMessage) }
    var unavailable: TransportError { .hostFeatureUnavailable(feature: String(localized: "This action on a cmux Host")) }

    /// One terminal this app holds attached, shared by whatever shows or types
    /// into it.
    @MainActor
    final class Surface {
        let id: String
        let generation: Int
        let connectionID: UUID
        let transport: any CmuxTransport
        struct Opened: Sendable {
            let attachment: CmuxAttachment
            let features: Set<String>
            let viewportApplied: Bool
        }

        let opening: Task<Opened, any Error>
        /// Nil until the loop's answer to `opening` is taken up. Screens and
        /// ends that arrive first wait under the attachment they name.
        var attachment: CmuxAttachment?
        /// What the script behind the attachment named in its answer; empty for an older one.
        var features: Set<String> = []
        var earlyGrids: [CmuxAttachment: (grid: CmuxGrid, sequence: Int)] = [:]
        var earlyEnds: [CmuxAttachment: CmuxDetachReason] = [:]
        var users: Set<UUID> = []
        var viewers: [UUID: CmuxPaneAttach] = [:]
        /// Viewers that have left the screen while staying retained.
        var hiddenViewers: Set<UUID> = []
        var hasVisibleViewer: Bool {
            viewers.keys.contains { !hiddenViewers.contains($0) }
        }
        let openingOwner: UUID?
        var openingViewportApplied = false
        var earlyViewportLosses: Set<CmuxAttachment> = []
        var sizeClaims = CmuxSizeClaims()
        var sizeWasSet = false
        let input: CmuxPaneInput
        let attachmentOrder: Int
        func position(_ sequence: Int) -> CmuxAnswerFence {
            .init(connection: connectionID, pane: id, attachment: attachmentOrder, sequence: sequence)
        }
        /// What Terminal views have been given to send to the pane.
        var localWrites: Int { input.tally.count }
        /// Whether some of it can still reach the program.
        var hasPendingInput: Bool { viewers.values.contains { $0.hasPendingInput } }
        var writes: CmuxWriteOrder { input.writes }

        /// Other views' positions and pending corrections were measured before this input.
        func willType(from user: UUID) {
            for (id, viewer) in viewers where id != user { viewer.invalidateScreenInput() }
        }
        var grid: CmuxGrid?
        /// The loop's number for `grid`.
        var gridSequence = 0
        private var gridWaiters: [UUID: (minSequence: Int, continuation: CheckedContinuation<Void, Never>)] = [:]

        func waitForGrid(minSequence: Int) async {
            if Task.isCancelled || (grid != nil && gridSequence >= minSequence) { return }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || (grid != nil && gridSequence >= minSequence) {
                        continuation.resume()
                    } else {
                        gridWaiters[waiterID] = (minSequence, continuation)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeGridWaiter(id: waiterID)
                }
            }
        }

        private func resumeGridWaiter(id: UUID) {
            gridWaiters.removeValue(forKey: id)?.continuation.resume()
        }

        func resumeGridWaiters(upTo sequence: Int) {
            let ready = gridWaiters.filter { $0.value.minSequence <= sequence }.map(\.key)
            for id in ready {
                gridWaiters.removeValue(forKey: id)?.continuation.resume()
            }
        }

        func resumeAllGridWaiters() {
            let pending = Array(gridWaiters.values)
            gridWaiters.removeAll()
            for entry in pending {
                entry.continuation.resume()
            }
        }

        init(id: String, generation: Int, connectionID: UUID, transport: any CmuxTransport,
             input: CmuxPaneInput, reopen: Bool, user: UUID, viewport: CmuxGrid.Size?, after prior: Task<Void, Never>?) {
            self.id = id
            self.input = input
            input.attachmentOrder += 1
            attachmentOrder = input.attachmentOrder
            self.generation = generation
            self.connectionID = connectionID
            self.transport = transport
            openingOwner = viewport == nil ? nil : user
            sizeWasSet = viewport != nil
            opening = Task {
                await prior?.value
                let command: CmuxCommand = if let viewport {
                    .attachWithViewport(surfaceID: id, reopen: reopen, columns: viewport.columns, rows: viewport.rows, take: true)
                } else {
                    .attach(surfaceID: id, reopen: reopen)
                }
                let reply = try await transport.send(command, generation: generation)
                guard let attachment = reply.attachment else { throw CmuxFailure.malformedResponse }
                return Opened(attachment: attachment, features: reply.features, viewportApplied: reply.viewportApplied)
            }
        }
    }

    static var disconnectedOnTheMac: TransportError {
        .hostFeatureUnavailable(feature: String(
            localized: "This device was disconnected from the terminal on the Mac. Open the terminal and tap Reattach to reconnect."))
    }

    static var inputTooLate: TransportError {
        .hostFeatureUnavailable(feature: String(
            localized: "cmux didn't take that input in time, so nothing after it was sent. Check the terminal, then tap Reattach."))
    }

    static var keepsEndingAttachments: TransportError {
        .hostFeatureUnavailable(feature: String(
            localized: "cmux keeps ending this terminal's connection. Tap Reattach to try again."))
    }

    /// How long a refused release waits before each further try.
    private static let releaseDelays: [Duration] = [.milliseconds(100), .milliseconds(400), .seconds(1), .seconds(2)]
    /// A pane is reattached on its own this often within the window, no more.
    private static let reattachLimit = 2
    private static let reattachWindow = Duration.seconds(30)

    /// How long stale rows stay visible across retryable reconnects before clearing.
    private static let staleRowsRetention = Duration.seconds(45)
    /// How long a view's retry waits for the Host to list its terminals again.
    private static let inventoryWait = Duration.seconds(60)
    /// How long a foreground or path-change liveness probe waits before redialing.
    static let defaultRevalidationProbeTimeout = Duration.milliseconds(1500)
    let revalidationProbeTimeout: Duration

    /// Uses the caller's custom timeout when overridden (e.g. fast tests),
    /// otherwise scales with measured link RTT via `ForegroundProbePolicy`.
    private var effectiveRevalidationProbeTimeout: Duration {
        if revalidationProbeTimeout != Self.defaultRevalidationProbeTimeout {
            return revalidationProbeTimeout
        }
        return ForegroundProbePolicy.timeout(latency: latency)
    }

    private var reattaches: [String: [ContinuousClock.Instant]] = [:]
    /// When the Host last sent anything: a screen, a list, or the line it sends every five seconds.
    private var lastHeard = ContinuousClock.now
    private var surfaces: [String: Surface] = [:]
    /// Terminals the Mac disconnected this device from. The Host refuses them
    /// until an attach says the user asked again.
    private var revoked: Set<String> = []
    private var detaching: [String: (UUID, Task<Void, Never>)] = [:]
    private var chatLingers: [String: (user: UUID, task: Task<Void, Never>)] = [:]
    var chatTypings: [String: CmuxChatTyping] = [:]
    var chatInputStates: [String: CmuxChatTyping.InputState] = [:]
    private var paneInputs: [String: CmuxPaneInput] = [:]

    init(host: Host, connect: @escaping Connect, chatDeadline: Duration = .seconds(10),
         revalidationProbeTimeout: Duration = CmuxConsoleProjection.defaultRevalidationProbeTimeout,
         chatLeaseLinger: Duration = .seconds(5),
         onActivityChange: @escaping @MainActor @Sendable () -> Void = {},
         onChange: @escaping @MainActor @Sendable () -> Void) {
        self.host = host
        self.chatDeadline = chatDeadline
        self.revalidationProbeTimeout = revalidationProbeTimeout
        self.chatLeaseLinger = chatLeaseLinger
        self.connect = connect
        self.onChange = onChange
        self.onActivityChange = onActivityChange
    }

    func start(isActive: Bool) {
        guard isActive, !ended, run == nil else { return }
        let token = UUID()
        activation = token
        status = .connecting
        onChange()
        run = Task { await follow(token) }
    }

    private func follow(_ token: UUID) async {
        var attempt = 0
        var hadHealthyInventory = false
        while activation == token && !Task.isCancelled {
            var opened: (any CmuxTransport)?
            let failure: TransportError
            do {
                let link: any CmuxTransport
                if let speculative = speculativeConnectTask {
                    speculativeConnectTask = nil
                    do {
                        link = try await speculative.value
                    } catch {
                        guard activation == token, !Task.isCancelled else { return }
                        link = try await connect()
                    }
                } else {
                    link = try await connect()
                }
                opened = link
                guard activation == token, !Task.isCancelled else { try? await link.close(); return }
                transport = link
                let events = try await link.events()
                for try await event in events {
                    guard activation == token, !Task.isCancelled else { break }
                    try consume(event)
                    if case .inventory = event {
                        attempt = 0
                        hadHealthyInventory = true
                    }
                }
                failure = .sshUnreachable(detail: String(localized: "The cmux connection closed."))
            } catch {
                failure = Self.transportError(error)
            }
            guard activation == token, !Task.isCancelled else { return }
            transport = nil
            invalidate(failure.isRetryable ? Self.closedUnderViews : failure, keepRowsBriefly: failure.isRetryable)
            standingFailure = failure
            attempt += 1
            let delay: Duration
            if attempt == 1 && hadHealthyInventory {
                hadHealthyInventory = false
                delay = .zero
            } else {
                delay = ReconnectPolicy.default.delay(beforeAttempt: attempt)
            }
            status = failure.isRetryable ? .reconnecting(attempt: attempt, delay: delay, failure: failure) : .failed(failure)
            onChange()
            if let opened { await opened.abandon() }
            guard activation == token, !Task.isCancelled else { return }
            guard failure.isRetryable else { run = nil; return }
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    nonisolated static func transportError(_ error: any Error) -> TransportError {
        if let error = error as? TransportError { return error }
        if let error = error as? CmuxFailure, case .unavailable(let failure) = error {
            switch failure.reason {
            case .notRunning: return .cmuxNotRunning
            case .refused, .authRequired: return .cmuxAccessRefused
            case .foreignSocket, .pythonMissing: return .hostFeatureUnavailable(feature: failure.message)
            case .socketError: return .channelFailed(detail: failure.message)
            }
        }
        return .channelFailed(detail: error.localizedDescription)
    }

    private func consume(_ event: CmuxEvent) throws {
        lastHeard = ContinuousClock.now
        switch event {
        case .connected(let next, _):
            let keepRows = generation == nil || generation == next
            invalidate(Self.closedUnderViews, keepRowsBriefly: keepRows)
            generation = next
            connectionID = UUID()
            transportGeneration &+= 1
            standingFailure = nil
            status = .connecting
        case .unavailable(let problem):
            let failure = Self.transportError(CmuxFailure.unavailable(problem))
            if !failure.isRetryable { throw failure }
            invalidate(Self.closedUnderViews, keepRowsBriefly: true)
            standingFailure = failure
            status = .reconnecting(attempt: 1, delay: ReconnectPolicy.default.initialDelay, failure: failure)
        case .inventory(let gen, let inventory) where generation == gen:
            PerfHotCounters.recordCmuxInventory()
            staleRowsExpiry?.cancel()
            staleRowsExpiry = nil
            let previous = self.inventory
            self.inventory = inventory
            resumeInventoryWaiters()
            if status == .connected, let previous, inventory.hasSameRows(as: previous),
               pendingLaunchedAgents.isEmpty,
               inventory.continuousAgentPanes?.isSuperset(of: claudeRuns.keys) != false {
                if updateSummaryCells(inventory) { onActivityChange() }
                return
            }
            let terminals = inventory.uniqueTerminals
            let rows = ConsolePaneRowBuilder(host: host, inventory: CmuxOrganization.snapshot(inventory))
            var agents = rows.agentRows(liveChange: { _ in nil })
            for (pane, row) in agents {
                guard let checkout = terminals[pane]?.consoleCheckout else { continue }
                var updated = ConsoleAgent(
                    hostID: row.hostID,
                    hostName: row.hostName,
                    agent: row.agent,
                    workspaceLabel: row.workspaceLabel,
                    repositoryCheckout: checkout,
                    backend: row.backend,
                    hostUsername: row.hostUsername,
                    tabLabel: row.tabLabel,
                    tabPosition: row.tabPosition,
                    workspaceTabCount: row.workspaceTabCount,
                    tabPaneCount: row.tabPaneCount,
                    snapshotOrder: row.snapshotOrder,
                    paneLabel: row.paneLabel)
                updated.startsTerminalsInWindowsDirectories = row.startsTerminalsInWindowsDirectories
                agents[pane] = updated
            }
            let paths = Dictionary(inventory.workspaces.compactMap { space in
                space.currentDirectory.map { (space.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let nextWorkspaces = rows.workspaceRows { paths[$0] }
            let nextTerminals = rows.terminalRows(agents: agents, liveChange: { _ in nil })
            let hadPendingAgents = !pendingLaunchedAgents.isEmpty
            let now = ContinuousClock.now
            for pane in Array(pendingLaunchedAgents.keys) {
                guard var pending = pendingLaunchedAgents[pane] else { continue }
                if agents[pane] != nil || now >= pending.expiresAt {
                    pendingLaunchedAgents.removeValue(forKey: pane)
                    continue
                }
                if let terminal = nextTerminals[pane] {
                    pending.sawTerminalInInventory = true
                    pendingLaunchedAgents[pane] = pending
                    let workspaceLabel = nextWorkspaces.first(where: { $0.id == terminal.workspaceID })?.label
                        ?? pending.workspaceLabel
                    var agent = pending.agent
                    if agent.cwd.isEmpty, !terminal.cwd.isEmpty {
                        agent = Agent(
                            terminalID: agent.terminalID, kind: agent.kind, title: agent.title, status: agent.status,
                            workspaceID: terminal.workspaceID, tabID: agent.tabID, paneID: agent.paneID,
                            cwd: terminal.cwd, revision: agent.revision, name: agent.name)
                    }
                    agents[pane] = ConsoleAgent(
                        hostID: host.id, hostName: host.displayName, agent: agent,
                        workspaceLabel: workspaceLabel,
                        repositoryCheckout: terminals[pane]?.consoleCheckout,
                        backend: .cmux, hostUsername: host.username,
                        tabLabel: terminal.tabLabel, tabPosition: terminal.tabPosition,
                        snapshotOrder: terminal.snapshotOrder, paneLabel: terminal.paneLabel)
                } else if pending.sawTerminalInInventory {
                    pendingLaunchedAgents.removeValue(forKey: pane)
                } else {
                    let workspaceLabel = nextWorkspaces.first(where: { $0.id == pending.agent.workspaceID })?.label
                        ?? pending.workspaceLabel
                    agents[pane] = ConsoleAgent(
                        hostID: host.id, hostName: host.displayName, agent: pending.agent,
                        workspaceLabel: workspaceLabel, repositoryCheckout: nil,
                        backend: .cmux, hostUsername: host.username)
                }
            }
            let nextTerminalsByPane = hadPendingAgents
                ? rows.terminalRows(agents: agents, liveChange: { _ in nil })
                : nextTerminals
            let droppedSurfaces = surfaces.keys.filter { nextTerminalsByPane[$0] == nil && !isPendingLaunch($0) }
            let terminalsChanged = terminalsByPane != nextTerminalsByPane
            let agentsChanged = agentsByPane != agents
            let workspacesChanged = workspaces != nextWorkspaces
            let sidebarChanged = terminalsChanged || agentsChanged || workspacesChanged
                || status != .connected
                || !droppedSurfaces.isEmpty
            // Equal rows keep their storage, which the store then compares at no cost.
            if terminalsChanged { terminalsByPane = nextTerminalsByPane }
            if agentsChanged { agentsByPane = agents }
            if workspacesChanged { workspaces = nextWorkspaces }
            let activityChanged = updateSummaryCells(inventory)
            updateClaudeRuns(inventory)
            updatePaneSessionRevisions(inventory, agents: agents)
            lastKnownAgentsByPane = agentsByPane
            for id in droppedSurfaces { drop(id, reason: TerminalProgramEnd.finished) }
            status = .connected
            if sidebarChanged {
                sidebarRevision &+= 1
            } else {
                if activityChanged { onActivityChange() }
                return
            }
        case .grid(let frame) where generation == frame.generation:
            guard let surface = surfaces[frame.surfaceID] else { return }
            guard var grid = try? frame.decodeGrid(CmuxGrid.self) else { return }
            if grid.surfaceID.isEmpty { grid.surfaceID = frame.surfaceID }
            guard grid.isFull, grid.surfaceID.caseInsensitiveCompare(surface.id) == .orderedSame else { return }
            guard let held = surface.attachment else {
                surface.earlyGrids[frame.attachment] = (grid, frame.sequence)
                return
            }
            if held == frame.attachment { show(grid, frame.sequence, on: surface) }
            return
        case .detached(let gen, _, .disconnected) where gen == generation:
            invalidate(Self.closedUnderViews, keepRowsBriefly: true)
            standingFailure = .cmuxNotRunning
            status = .reconnecting(attempt: 1, delay: ReconnectPolicy.default.initialDelay, failure: .cmuxNotRunning)
        case .detached(let gen, let attachment, let reason) where gen == generation:
            guard let surface = surfaces[attachment.surfaceID] else { return }
            guard let held = surface.attachment else {
                surface.earlyEnds[attachment] = reason
                return
            }
            guard held == attachment else { return }
            end(surface, reason)
        case .viewportLost(let gen, let attachment, _) where gen == generation:
            guard let surface = surfaces[attachment.surfaceID] else { return }
            if surface.attachment == nil {
                surface.earlyViewportLosses.insert(attachment)
            } else if surface.attachment == attachment {
                for loser in surface.sizeClaims.lose() { surface.viewers[loser]?.lostSize() }
            }
            return
        default: return
        }
        onChange()
    }

    @discardableResult
    private func updateSummaryCells(_ inventory: CmuxInventory) -> Bool {
        var activityChanged = false
        let terminals = inventory.uniqueTerminals
        var workspaceActivityByPane: [String: Int] = [:]
        for space in inventory.workspaces {
            guard let activity = space.lastActivityAt, activity.isFinite else { continue }
            let ms = Int((activity * 1000).rounded())
            guard (1...253_402_300_799_999).contains(ms) else { continue }
            for terminal in space.terminals where workspaceActivityByPane[terminal.id] == nil {
                workspaceActivityByPane[terminal.id] = ms
            }
        }
        for (pane, cell) in summaryCells where agentsByPane[pane] == nil {
            cell.value = nil
            cell.setOutputAt(nil)
            summaryCells.removeValue(forKey: pane)
        }
        for pane in agentsByPane.keys {
            let next = terminals[pane]?.summary?.listPreview(for: agentsByPane[pane]?.agent.kind)
            let outputAt = terminals[pane]?.outputAt ?? workspaceActivityByPane[pane]
            let previous = summaryCells[pane]?.value
            let previousOutputAt = summaryCells[pane]?.outputAt
            let outputBucketChanged = (previousOutputAt.map { $0 / 15_000 } != outputAt.map { $0 / 15_000 })
            if previous?.at != next?.at || (previous?.kind == .ask) != (next?.kind == .ask)
                || outputBucketChanged {
                activityChanged = true
            }
            if let cell = summaryCells[pane] {
                if cell.value != next { cell.value = next }
                if cell.outputAt != outputAt { cell.setOutputAt(outputAt) }
            } else {
                summaryCells[pane] = AgentListMessageCell(next, outputAt: outputAt)
            }
        }
        return activityChanged
    }

    private func updateClaudeRuns(_ inventory: CmuxInventory) {
        var runs: [String: (pid: Int, id: UUID)] = [:]
        for terminal in inventory.workspaces.lazy.flatMap(\.terminals) {
            guard let agent = agentsByPane[terminal.id]?.agent, agent.kind == ChatProgram.claude.rawValue,
                  let pid = terminal.foregroundPID, pid > 0 else { continue }
            if let current = claudeRuns[terminal.id], current.pid == pid,
               inventory.continuousAgentPanes?.contains(terminal.id) != false {
                runs[terminal.id] = current
            } else {
                runs[terminal.id] = (pid, UUID())
            }
        }
        claudeRuns = runs
    }

    /// Advances a pane's session revision only when that pane's own foreground
    /// process or agent identity changes, so unrelated workspace activity does not
    /// wake every retained `AgentChatStore` on the Host.
    private func updatePaneSessionRevisions(_ inventory: CmuxInventory, agents: [String: ConsoleAgent]) {
        var nextSignatures: [String: PaneSessionSignature] = [:]
        for terminal in inventory.workspaces.lazy.flatMap(\.terminals) {
            let sig = PaneSessionSignature(
                foregroundPID: terminal.foregroundPID,
                foregroundExecutable: terminal.foregroundExecutable,
                foregroundStart: terminal.foregroundStart,
                agentSource: terminal.agentSource,
                agentKind: agents[terminal.id]?.agent.kind,
                tty: terminal.tty,
                cwd: terminal.currentDirectory)
            nextSignatures[terminal.id] = sig
            let discontinuous = inventory.continuousAgentPanes?.contains(terminal.id) == false
            if paneSessionSignatures[terminal.id] != sig || discontinuous {
                paneSessionRevisions[terminal.id] = (paneSessionRevisions[terminal.id] ?? paneSessionEpoch) &+ 1
            }
        }
        for departed in paneSessionSignatures.keys where nextSignatures[departed] == nil {
            paneSessionRevisions[departed] = (paneSessionRevisions[departed] ?? paneSessionEpoch) &+ 1
        }
        paneSessionSignatures = nextSignatures
    }

    func displayedDialogFrame(_ id: ConsoleAgent.ID, program: ChatProgram) -> TerminalDialogFrame? {
        let pane = id.paneID
        guard status == .connected, agentsByPane[pane]?.agent.kind == program.rawValue,
              let surface = surfaces[pane], !surface.viewers.isEmpty, let attachment = surface.attachment,
              let grid = surface.grid, grid.showsLiveRows,
              let pid = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == pane })?.foregroundPID,
              pid > 0 else { return nil }
        let counted = surface.localWrites
        return TerminalDialogFrame(agent: id, connection: surface.connectionID, attachment: attachment, pid: pid,
                                   program: program, grid: grid, sequence: surface.gridSequence,
                                   io: terminalDialogIO(pane), claudeRun: claudeRuns[pane]?.id,
                                   localWrites: surface.hasPendingInput ? CmuxPaneInput.unsettled : counted)
    }

    private func show(_ grid: CmuxGrid, _ sequence: Int, on surface: Surface) {
        surface.grid = grid
        surface.gridSequence = sequence
        surface.resumeGridWaiters(upTo: sequence)
        for viewer in surface.viewers.values { viewer.receive(grid, sequence: sequence) }
    }

    /// Drops a surface the loop detached and says why. The loop also closes an
    /// attachment that a late attach replaced, so a pane still listed that has
    /// painted comes back.
    @discardableResult
    private func end(_ surface: Surface, _ reason: CmuxDetachReason) -> any Error {
        let error: any Error
        if reason == .revoked {
            revoked.insert(surface.id)
            error = Self.disconnectedOnTheMac
        } else if (terminalsByPane[surface.id] == nil && !isPendingLaunch(surface.id)) || surface.grid == nil {
            error = TerminalProgramEnd.finished
        } else if admitsReattach(surface.id) {
            error = TerminalProgramEnd.restarted
        } else {
            error = Self.keepsEndingAttachments
        }
        drop(surface.id, reason: error)
        return error
    }

    private func admitsReattach(_ id: String) -> Bool {
        let now = ContinuousClock.now
        var recent = reattaches[id, default: []].filter { now - $0 < Self.reattachWindow }
        guard recent.count < Self.reattachLimit else { return false }
        recent.append(now)
        reattaches[id] = recent
        return true
    }

    /// Takes up the loop's answer, with whatever arrived ahead of it.
    private func claim(_ opened: Surface.Opened, for surface: Surface) throws {
        guard surface.attachment == nil else { return }
        let attachment = opened.attachment
        surface.attachment = attachment
        surface.features = opened.features
        surface.openingViewportApplied = opened.viewportApplied
        if opened.viewportApplied, let owner = surface.openingOwner, !surface.earlyViewportLosses.contains(attachment) {
            let take = surface.sizeClaims.ask(owner)
            _ = surface.sizeClaims.confirm(take)
        }
        surface.earlyViewportLosses.removeAll()
        if let reason = surface.earlyEnds[attachment] { throw end(surface, reason) }
        revoked.remove(surface.id)
        if let early = surface.earlyGrids[attachment] { show(early.grid, early.sequence, on: surface) }
        surface.earlyGrids = [:]
        surface.earlyEnds = [:]
    }

    /// What a view's session ends with when the connection under it is lost or
    /// cmux stops: a loss it tries again after, as the terminal store does.
    private nonisolated static var closedUnderViews: TransportError {
        .sshUnreachable(detail: String(localized: "The cmux connection closed."))
    }

    private func invalidate(_ reason: any Error, keepRowsBriefly: Bool = false) {
        generation = nil
        inventory = nil
        claudeRuns.removeAll()
        verifiedChatHolders.removeAll()
        verifiedClaudePermissionLaunches.removeAll()
        resumeInventoryWaiters()
        paneSessionEpoch &+= 1
        paneSessionSignatures.removeAll()
        for pane in Array(paneSessionRevisions.keys) {
            paneSessionRevisions[pane] = (paneSessionRevisions[pane] ?? paneSessionEpoch) &+ 1
        }
        for id in Array(surfaces.keys) { drop(id, reason: reason) }
        for linger in chatLingers.values { linger.task.cancel() }
        chatLingers.removeAll()
        detaching.removeAll()
        chatTypings.removeAll()
        pendingLaunchedAgents.removeAll()
        let hasRowsToRetain = !workspaces.isEmpty || !agentsByPane.isEmpty
            || !terminalsByPane.isEmpty || !summaryCells.isEmpty
        if keepRowsBriefly && hasRowsToRetain {
            // Keep rows visible across retryable reconnects; `inventory == nil`
            // keeps `isAwaitingSnapshot` / `isAwaitingFreshSnapshot` true so all
            // writes stay gated until the first fresh `.inventory` reconciles them.
            if staleRowsExpiry == nil {
                staleRowsExpiry = Task { [weak self] in
                    guard (try? await Task.sleep(for: Self.staleRowsRetention)) != nil, !Task.isCancelled,
                          let self, self.inventory == nil else { return }
                    self.staleRowsExpiry = nil
                    self.clearRetainedRows()
                    self.sidebarRevision &+= 1
                    self.onChange()
                }
            }
        } else {
            staleRowsExpiry?.cancel()
            staleRowsExpiry = nil
            clearRetainedRows()
            if !keepRowsBriefly {
                latency = nil
            }
        }
        sidebarRevision &+= 1
    }

    private func clearRetainedRows() {
        for cell in summaryCells.values {
            cell.value = nil
            cell.setOutputAt(nil)
        }
        summaryCells.removeAll()
        agentsByPane.removeAll()
        terminalsByPane.removeAll()
        workspaces.removeAll()
    }

    private func drop(_ id: String, reason: any Error) {
        chatLingers.removeValue(forKey: id)?.task.cancel()
        guard let surface = surfaces.removeValue(forKey: id) else { return }
        // `opening` is left to finish: cancelling a command mid-line ends the
        // whole exec, and the loop or the new connection has dropped the pane.
        surface.resumeAllGridWaiters()
        for viewer in surface.viewers.values { viewer.finish(throwing: reason) }
        surface.viewers.removeAll()
        surface.hiddenViewers.removeAll()
        surface.users.removeAll()
    }

    func resume() async { start(isActive: true) }
    /// A dial on its way is left to finish; foregrounding probes live links
    /// non-blockingly and immediately redials failed or reconnecting hosts.
    func revalidate() async {
        switch status {
        case .failed, .reconnecting:
            abandonAndRetry()
        case .connected:
            startRevalidation(timeout: effectiveRevalidationProbeTimeout)
        default:
            break
        }
    }

    func handleNetworkPathChange() async {
        SSHConnection.clearDNSAddressCache()
        switch status {
        case .connected:
            startRevalidation(timeout: effectiveRevalidationProbeTimeout)
        case .reconnecting, .failed:
            abandonAndRetry()
        case .connecting, .suspended, .ended, nil:
            break
        }
    }

    private func cancelSpeculativeConnect() {
        guard let task = speculativeConnectTask else { return }
        speculativeConnectTask = nil
        task.cancel()
        Task {
            if let link = try? await task.value {
                await link.abandon()
            }
        }
    }

    private func startRevalidation(timeout: Duration) {
        guard let link = transport, status == .connected else { return }
        let token = activation
        revalidationTask?.cancel()
        cancelSpeculativeConnect()
        let hedgeDelay = ForegroundProbePolicy.hedgeDelay(latency: latency)
        let connectFn = connect
        revalidationTask = Task { [weak self] in
            let started = ContinuousClock.now
            var hedgeTask: Task<Void, Never>?
            if hedgeDelay < timeout {
                hedgeTask = Task { [weak self] in
                    do { try await Task.sleep(for: hedgeDelay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    guard self.activation == token, self.status == .connected else { return }
                    self.speculativeConnectTask = Task { try await connectFn() }
                }
            }
            let alive = await link.probe(timeout: timeout)
            hedgeTask?.cancel()
            let elapsed = started.duration(to: .now)
            guard !Task.isCancelled, let self else {
                self?.cancelSpeculativeConnect()
                return
            }
            guard self.activation == token, self.status == .connected else {
                self.cancelSpeculativeConnect()
                return
            }
            if alive {
                self.cancelSpeculativeConnect()
                self.latency = elapsed
            } else {
                self.abandonAndRetry(preservingSpeculativeConnect: true)
            }
        }
    }

    func suspend() async { await stop(.suspended) }
    func cancelConnecting() async { await stop(.suspended) }
    func retry() async { abandonAndRetry() }

    private func abandonAndRetry(preservingSpeculativeConnect: Bool = false) {
        let old = transport
        activation = UUID()
        revalidationTask?.cancel()
        revalidationTask = nil
        if !preservingSpeculativeConnect {
            cancelSpeculativeConnect()
        }
        run?.cancel()
        run = nil
        transport = nil
        invalidate(Self.closedUnderViews, keepRowsBriefly: true)
        standingFailure = nil
        status = .suspended
        onChange()
        if let old {
            Task { await old.abandon() }
        }
        start(isActive: true)
    }

    private func stop(_ state: EventsSessionStatus) async {
        let old = transport
        activation = UUID()
        revalidationTask?.cancel()
        revalidationTask = nil
        cancelSpeculativeConnect()
        run?.cancel()
        run = nil
        transport = nil
        invalidate(Self.closedUnderViews)
        standingFailure = nil
        status = state
        resumeInventoryWaiters()
        onChange()
        try? await old?.close()
    }

    func end() {
        ended = true
        // Mark the projection retired before another main-actor call can type.
        let old = transport
        activation = UUID()
        revalidationTask?.cancel()
        revalidationTask = nil
        cancelSpeculativeConnect()
        run?.cancel()
        run = nil
        transport = nil
        invalidate(Self.closedUnderViews)
        status = .ended
        resumeInventoryWaiters()
        Task { try? await old?.close() }
    }

    /// `reopen` says the user asked for this terminal, which alone undoes a
    /// disconnect from the Mac.
    func openSurface(_ id: String, user: UUID, reopen: Bool = false, viewport: CmuxGrid.Size? = nil) async throws -> Surface {
        guard let transport, let generation, status == .connected else { throw CmuxFailure.notConnected }
        guard terminalsByPane[id] != nil || isPendingLaunch(id) else { throw TerminalProgramEnd.finished }
        cancelChatLinger(for: id)
        let input = paneInputs[id] ?? CmuxPaneInput()
        paneInputs[id] = input
        let surface = surfaces[id] ?? Surface(id: id, generation: generation, connectionID: connectionID,
                                               transport: transport, input: input,
                                               reopen: reopen && revoked.contains(id), user: user, viewport: viewport, after: detaching[id]?.1)
        surfaces[id] = surface
        surface.users.insert(user)
        do {
            let opened = try await surface.opening.value
            try require(surface, user: user)
            try claim(opened, for: surface)
            try Task.checkCancellation()
            return surface
        } catch {
            await release(surface, user: user)
            throw attachFailure(error, of: id)
        }
    }

    /// A refused attach, in the words and cases the terminal views act on.
    private func attachFailure(_ error: any Error, of id: String) -> any Error {
        guard let failure = error as? CmuxFailure else { return error }
        let away = TransportError.sshUnreachable(detail: failure.localizedDescription)
        switch failure {
        case .notConnected, .deliveryUnknown:
            return away
        case .unavailable:
            return Self.transportError(failure)
        case .malformedResponse:
            return TransportError.channelFailed(detail: failure.localizedDescription)
        case .command(let command):
            switch command.code {
            case CmuxCommandError.Code.revoked:
                revoked.insert(id)
                return Self.disconnectedOnTheMac
            case CmuxCommandError.Code.notFound: return TerminalProgramEnd.finished
            case CmuxCommandError.Code.expired: return TransportError.timedOut
            case CmuxCommandError.Code.disconnected, CmuxCommandError.Code.stale, CmuxCommandError.Code.superseded:
                return away
            default: return TransportError.hostFeatureUnavailable(feature: failure.localizedDescription)
            }
        }
    }

    func attachment(of surface: Surface) throws -> CmuxAttachment {
        guard let attachment = surface.attachment else { throw CmuxFailure.notConnected }
        return attachment
    }

    func require(_ surface: Surface, user: UUID) throws {
        guard status == .connected, generation == surface.generation,
              surfaces[surface.id] === surface, surface.users.contains(user) else { throw CmuxFailure.notConnected }
    }

    func release(_ surface: Surface, user: UUID) async {
        guard surfaces[surface.id] === surface, surface.users.remove(user) != nil else { return }
        let wasViewer = surface.viewers.removeValue(forKey: user) != nil
        surface.hiddenViewers.remove(user)
        if !surface.users.isEmpty {
            if surface.sizeClaims.owner == user {
                surface.sizeClaims.giveUp(user)
                await clearUnclaimedSize(of: surface)
            } else if !wasViewer, surface.users.count == surface.viewers.count, !surface.viewers.isEmpty,
                      !surface.hasVisibleViewer, surface.sizeClaims.owner == nil,
                      let attachment = surface.attachment {
                // Re-pause the host loop after a Chat user finishes on a surface
                // whose only remaining users are retained hidden terminal viewers.
                _ = try? await surface.transport.send(.clearViewport(attachment), generation: surface.generation)
            }
            return
        }
        surfaces[surface.id] = nil
        let task = Task {
            guard let attachment = try? await surface.opening.value.attachment else { return }
            let reply = try? await Self.insisting {
                try await surface.transport.send(.detach(attachment), generation: surface.generation)
            }
            guard reply?.sizeReleased != true, surface.sizeWasSet else { return }
            _ = try? await Self.insisting {
                try await surface.transport.send(.clearViewport(attachment), generation: surface.generation)
            }
        }
        detaching[surface.id] = (user, task)
        await task.value
        if detaching[surface.id]?.0 == user { detaching[surface.id] = nil }
    }

    private func cancelChatLinger(for id: String) {
        guard let linger = chatLingers.removeValue(forKey: id) else { return }
        linger.task.cancel()
        surfaces[id]?.users.remove(linger.user)
    }

    /// Transfers a sole, size-less chat user onto a short-lived linger token so
    /// follow-up reads and writes reuse the live attach without detach+attach RTTs.
    /// Returns `true` when ownership moved to the linger timer; otherwise the caller
    /// releases `user` normally.
    func lingerChat(_ surface: Surface, user: UUID) -> Bool {
        guard chatLeaseLinger > .zero,
              status == .connected,
              generation == surface.generation,
              surfaces[surface.id] === surface,
              surface.attachment != nil,
              surface.grid != nil,
              !surface.sizeWasSet,
              surface.sizeClaims.owner == nil,
              surface.viewers.isEmpty,
              surface.users.count == 1,
              surface.users.contains(user)
        else { return false }

        surface.users.remove(user)
        let lingerUser = UUID()
        surface.users.insert(lingerUser)
        let paneID = surface.id
        chatLingers.removeValue(forKey: paneID)?.task.cancel()
        let delay = chatLeaseLinger
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self,
                  self.chatLingers[paneID]?.user == lingerUser else { return }
            self.chatLingers.removeValue(forKey: paneID)
            await self.release(surface, user: lingerUser)
        }
        chatLingers[paneID] = (user: lingerUser, task: task)
        return true
    }

    /// Asks again while the Host refuses only for being late or busy: giving
    /// something back is safe to repeat.
    private static func insisting(_ ask: @MainActor () async throws -> CmuxReply) async throws -> CmuxReply {
        for delay in releaseDelays {
            do {
                return try await ask()
            } catch let failure as CmuxFailure where failure.refusedForNow {
                try await Task.sleep(for: delay)
            }
        }
        return try await ask()
    }

    func terminalRunner() -> TerminalSessionRunner {
        { [weak self] request, handler in
            guard let self else { throw Self.closedUnderViews }
            try await self.runTerminal(request, handler)
        }
    }

    private func runTerminal(_ request: TerminalAttachRequest, _ handler: TerminalSessionHandler) async throws {
        try await untilInventory()
        guard let inventoryCore else { throw Self.closedUnderViews }
        guard handler.admitsCore(inventoryCore) else { throw TerminalProgramEnd.finished }
        let pane = request.target.identifier
        guard handler.admitsAgent(agentsByPane[pane]?.agent.kind, at: pane, askedAgain: request.userAskedAgain) else {
            throw TerminalProgramEnd.finished
        }
        let user = UUID()
        if request.userAskedAgain { reattaches[request.target.identifier] = nil }
        let fitsAtAttach = surfaces[pane] == nil && inventory?.attachViewport == true && handler.takesSizeOnOpen()
        let viewport = fitsAtAttach && CmuxPaneAttach.isUsableSize(request.cols, request.rows)
            ? CmuxGrid.Size(columns: request.cols, rows: request.rows) : nil
        let surface = try await openSurface(pane, user: user, reopen: request.userAskedAgain, viewport: viewport)
        // The Host may have listed another agent while the attach was out.
        guard handler.admitsAgent(agentsByPane[pane]?.agent.kind, at: pane, askedAgain: false) else {
            await release(surface, user: user)
            throw TerminalProgramEnd.finished
        }
        handler.transportDidBecomeReady(transportGeneration)
        let viewer = CmuxPaneAttach(surfaceID: surface.id, tally: surface.input.tally,
                                    paneHasPendingInput: { surface.hasPendingInput }, writeEdit: { [weak self] read in
            guard let self else { throw Self.closedUnderViews }
            do {
                try await surface.writes.inTurn {
                    try self.require(surface, user: user)
                    guard let text = try await read() else { return }
                    try self.require(surface, user: user)
                    surface.willType(from: user)
                    try await self.deliver(.input(self.attachment(of: surface), text: text, paste: false), to: surface)
                }
            } catch {
                throw self.attachFailure(error, of: surface.id)
            }
        }, write: { [weak self] input in
            guard let self else { throw Self.closedUnderViews }
            do {
                try self.require(surface, user: user)
                try await self.write(input, from: user, on: surface)
            } catch {
                throw self.attachFailure(error, of: surface.id)
            }
        }, scroll: { [weak self] input, withdrawal in
            guard let self else { throw Self.closedUnderViews }
            do {
                try self.require(surface, user: user)
                return try await self.write(input, from: user, on: surface, withdrawal: withdrawal)
            } catch {
                throw self.attachFailure(error, of: surface.id)
            }
        }, typedWrite: { [weak self] input in
            guard let self else { throw Self.closedUnderViews }
            do {
                try self.require(surface, user: user)
                return try await self.write(input, from: user, on: surface)
            } catch {
                throw self.attachFailure(error, of: surface.id)
            }
        }, predictionLocator: surface.features.contains(CmuxReply.Feature.typedFence.rawValue)
            ? CmuxEditorLocator.claude : nil,
        predictionProgram: { [weak self] in
            self?.agentsByPane[pane].flatMap { ChatProgram(rawValue: $0.agent.kind) }
        },
        isPredictable: { [weak self] in
            guard let program = self?.agentsByPane[pane].flatMap({ ChatProgram(rawValue: $0.agent.kind) })
            else { return false }
            return CmuxEditorLocator.locator(for: program) != nil
        },
        lastHeard: { [weak self] in self?.lastHeard ?? ContinuousClock.now.advanced(by: .seconds(-3600)) },
        release: { [weak self] in await self?.release(surface, user: user) })
        surface.viewers[user] = viewer
        let openingFit: TerminalSizeTake? = if surface.openingOwner == user && surface.openingViewportApplied {
            surface.sizeClaims.owner == user ? .taken : .refused
        } else { nil }
        let session = viewer.open(columns: request.cols, rows: request.rows, fitting: fitsAtAttach || handler.takesSizeOnOpen(),
                                  openingFit: openingFit)
        viewer.receive(surface.grid, sequence: surface.gridSequence)
        try await handler.runEndingSession(session)
    }

    private func resumeInventoryWaiters() {
        let pending = Array(inventoryWaiters.values)
        inventoryWaiters.removeAll()
        for continuation in pending { continuation.resume() }
    }

    private func resumeInventoryWaiter(id: UUID) {
        inventoryWaiters.removeValue(forKey: id)?.resume()
    }

    /// A view whose connection was lost comes back before the Host's terminals
    /// do. It waits for them, until the Host gives up or the wait does.
    private func untilInventory() async throws {
        let deadline = ContinuousClock.now + Self.inventoryWait
        while inventory == nil {
            switch status {
            case .failed(let failure)?: throw failure
            case .ended?: throw TransportError.sshUnreachable(detail: String(localized: "The Host is not connected."))
            default: break
            }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { throw TransportError.timedOut }
            let waiterID = UUID()
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: remaining)
                self?.resumeInventoryWaiter(id: waiterID)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || self.inventory != nil {
                        continuation.resume()
                    } else if case .failed = self.status {
                        continuation.resume()
                    } else if case .ended = self.status {
                        continuation.resume()
                    } else {
                        self.inventoryWaiters[waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeInventoryWaiter(id: waiterID)
                }
            }
            timeoutTask.cancel()
            try Task.checkCancellation()
        }
    }

    /// What the Host answered, for a scroll or typed input: its fence says which screens could show it.
    @discardableResult
    private func write(
        _ input: CmuxPaneAttach.Input, from user: UUID, on surface: Surface, withdrawal: CmuxCancellation? = nil
    ) async throws -> CmuxReply? {
        let owner = surface.sizeClaims.owner
        switch input {
        case .clearViewport:
            surface.hiddenViewers.insert(user)
            // While another viewer may hold the size, this one's stays unanswered.
            guard owner == nil || owner == user else { throw TerminalAttachInputError.notSent }
        case .viewport(_, _, take: true):
            surface.hiddenViewers.remove(user)
            surface.sizeWasSet = true
        case .viewport:
            // The Host sees one attachment for every view here, so another
            // view's take is refused by this check alone. A take still out may
            // yet fail and leave this view the owner, so it asks again later.
            guard owner == user else {
                if surface.sizeClaims.hasTakeOut { throw TerminalAttachInputError.notSent }
                throw CmuxPaneAttach.SizeLost()
            }
        case .text, .paste, .key, .scroll, .click: break
        }
        let command = try input.command(attachment(of: surface))
        let isTake = if case .viewport(_, _, take: true) = input { true } else { false }
        let take = isTake ? surface.sizeClaims.ask(user) : nil
        var answer: CmuxReply?
        do {
            switch input {
            case .viewport, .clearViewport: answer = try await deliver(command, to: surface)
            case .text, .paste, .key:
                answer = try await surface.writes.inTurn {
                    try self.require(surface, user: user)
                    surface.willType(from: user)
                    return try await self.deliver(command, to: surface)
                }
            case .click(let target, let sendBy):
                try await surface.writes.inTurn(holdingUntil: sendBy) {
                    try self.require(surface, user: user)
                    guard ContinuousClock.now < sendBy, surface.grid == target.grid, let view = surface.viewers[user],
                          view.acceptsQueuedClick(target) else { throw TerminalAttachInputError.notSent }
                    surface.willType(from: user)
                    try await self.deliver(command, to: surface)
                }
            case .scroll(_, _, _, let sendBy):
                answer = try await surface.writes.inTurn(holdingUntil: sendBy) {
                    if let sendBy, ContinuousClock.now >= sendBy { throw TerminalAttachInputError.notSent }
                    try self.require(surface, user: user)
                    // Asked after the wait for the pane's turn: the finger may have moved on.
                    if withdrawal?.isCancelled == true { throw TerminalAttachInputError.notSent }
                    surface.willType(from: user)
                    return try await self.deliver(command, to: surface, withdrawal: withdrawal)
                }
            }
        } catch let failure as CmuxFailure where failure.code == .notOwner {
            surface.sizeClaims.giveUp(user)
            if let take, surface.sizeClaims.refuse(take) == .unclaimed { await clearUnclaimedSize(of: surface) }
            throw CmuxPaneAttach.SizeLost()
        } catch let failure as CmuxFailure where failure.refusedForNow {
            // Nothing was sent. A size can be asked for again; a keystroke ends
            // the attach, so nothing queued behind it can follow.
            switch input {
            case .viewport:
                if let take, surface.sizeClaims.refuse(take) == .unclaimed {
                    await clearUnclaimedSize(of: surface)
                }
                throw TerminalAttachInputError.notSent
            case .clearViewport, .scroll, .click: throw TerminalAttachInputError.notSent
            case .text, .paste, .key: throw Self.inputTooLate
            }
        } catch {
            // The Host may have applied a size and never said so.
            if let take, surface.sizeClaims.confirm(take) == .unclaimed { await clearUnclaimedSize(of: surface) }
            throw attachFailure(error, of: surface.id)
        }
        if input == .clearViewport {
            surface.sizeClaims.giveUp(user)
            if surface.hasVisibleViewer, surfaces[surface.id] === surface, let attachment = surface.attachment {
                _ = try? await surface.transport.send(.settle(attachment), generation: surface.generation)
            }
        }
        guard let take else { return answer }
        switch surface.sizeClaims.confirm(take) {
        // The earlier viewer's size is gone only once the Host has answered.
        case .lost(let loser): surface.viewers[loser]?.lostSize()
        case .unclaimed: await clearUnclaimedSize(of: surface)
        case .settled: break
        }
        return answer
    }

    /// The Host may hold a size that no view here claims. Releasing the
    /// attachment gives it back where this is refused.
    private func clearUnclaimedSize(of surface: Surface) async {
        guard let attachment = surface.attachment else { return }
        _ = try? await surface.transport.send(.clearViewport(attachment), generation: surface.generation)
        if surface.hasVisibleViewer, surfaces[surface.id] === surface {
            _ = try? await surface.transport.send(.settle(attachment), generation: surface.generation)
        }
    }

    @discardableResult
    private func deliver(
        _ command: CmuxCommand, to surface: Surface, withdrawal: CmuxCancellation? = nil
    ) async throws -> CmuxReply {
        try await surface.transport.send(command, generation: surface.generation, withdrawal: withdrawal)
    }

    func notifyProjectionChanged() {
        onChange()
    }

    private func isPendingLaunch(_ id: String) -> Bool {
        guard let pending = pendingLaunchedAgents[id] else { return false }
        return ContinuousClock.now < pending.expiresAt && !pending.sawTerminalInInventory
    }

    func registerPendingLaunchedAgent(_ agent: Agent, workspaceLabel: String) {
        pendingLaunchedAgents[agent.paneID] = PendingLaunchedAgent(
            agent: agent,
            workspaceLabel: workspaceLabel,
            expiresAt: ContinuousClock.now + .seconds(30))
        if agentsByPane[agent.paneID] == nil {
            let row = ConsoleAgent(
                hostID: host.id, hostName: host.displayName, agent: agent,
                workspaceLabel: workspaceLabel, repositoryCheckout: nil,
                backend: .cmux, hostUsername: host.username)
            agentsByPane[agent.paneID] = row
            lastKnownAgentsByPane[agent.paneID] = row
            sidebarRevision &+= 1
            onChange()
        }
    }

    func refreshTerminalInventory() async {
        guard let transport, let generation else { return }
        _ = try? await transport.send(.refresh, generation: generation)
    }
    func refreshSidebarMetadata() async {}

    func titleRenameSessionToken(paneID: String) -> String? {
        guard let core = inventoryCore, let agent = agentsByPane[paneID]?.agent else { return nil }
        let sig = paneSessionSignatures[paneID]
        let pidPart = sig?.foregroundPID.map(String.init) ?? ""
        let startPart = sig?.foregroundStart ?? ""
        let sourcePart = sig?.agentSource ?? ""
        return "cmux:\(core):\(paneID):\(agent.kind):\(pidPart):\(startPart):\(sourcePart)"
    }

    func titleRenameAgentInfo(paneID: String) async throws -> Agent {
        guard status == .connected, inventoryCore != nil else {
            throw CmuxFailure.notConnected
        }
        guard let live = agentsByPane[paneID]?.agent else {
            throw AgentTitleRenameError(
                message: String(localized: "The Agent is no longer running in this Terminal."),
                confirmedFailure: true)
        }
        return live
    }

    func titleRenamePrompt(_ text: String, paneID: String) async throws {
        let corePin = TerminalCorePin(joined: inventoryCore)
        guard let sender = checkedComposerSend(for: paneID, keepingTo: corePin, live: { [weak self] in self }) else {
            throw CmuxFailure.notConnected
        }
        let outcome = await sender.send(text, route: .chat, attach: nil)
        if let error = AgentTitleRenameError.fromCheckedSend(outcome) {
            throw error
        }
        await refreshTerminalInventory()
    }
    func setShownAgents(_ paneIDs: Set<String>) {}
    func focusAgent(_ paneID: String) async throws {}
    func paneExists(_ paneID: String) async throws -> Bool {
        guard !isAwaitingSnapshot else { throw CmuxFailure.notConnected }
        return terminalsByPane[paneID] != nil || isPendingLaunch(paneID)
    }
}

private extension CmuxInventory.Terminal {
    var consoleCheckout: RepositoryCheckout? {
        guard let repoName = repoName?.trimmingCharacters(in: .whitespacesAndNewlines), !repoName.isEmpty,
              let repoRoot = repoRoot?.trimmingCharacters(in: .whitespacesAndNewlines), !repoRoot.isEmpty,
              let checkoutPath = checkoutPath?.trimmingCharacters(in: .whitespacesAndNewlines), !checkoutPath.isEmpty
        else { return nil }
        return RepositoryCheckout(
            repoKey: repoRoot,
            repoName: repoName,
            repoRoot: repoRoot,
            checkoutPath: checkoutPath,
            isLinkedWorktree: isLinkedWorktree)
    }
}

private extension CmuxFailure {
    /// The Host sent nothing, and may well take the same command later.
    var refusedForNow: Bool { code == .expired || code == .busy }
}

extension CmuxViewportLedger {
    /// The Host remembers a disconnect and retires an earlier loop by this
    /// name, so it outlives the app's launches. It is the device's own: a backup
    /// restored elsewhere must not give two devices one name.
    @MainActor static func persisted(for host: Host.ID, in defaults: UserDefaults = .standard,
                                     device: UUID? = nil) -> CmuxViewportLedger {
        let device = device ?? UIDevice.current.identifierForVendor
        let key = "cmux.client.\(host.uuidString).\(device?.uuidString ?? "")"
        let client = defaults.string(forKey: key) ?? UUID().uuidString.lowercased()
        defaults.set(client, forKey: key)
        return CmuxViewportLedger(client: client)
    }
}

/// Which view here holds a pane's size. The Host sees one attachment for all of
/// them, so only this tells them apart. A view owns the size from the moment it
/// asks, and a refused take leaves it with whoever the Host last gave it to. The
/// Host applies takes in the order asked, so one answered after a later one has
/// nothing left to give. A loss heard while a take is out may have come before it
/// was applied or after, so no such take gives anyone the size.
struct CmuxSizeClaims {
    enum Answer: Equatable {
        case settled
        /// This view no longer has the size.
        case lost(UUID)
        /// The Host may hold a size that no view claims.
        case unclaimed
    }

    private var holder: UUID?
    /// Takes sent and not yet answered, oldest first.
    private var out: [(take: Int, user: UUID)] = []
    private var asked = 0
    /// The newest take the Host is known to have applied.
    private var applied = 0
    /// The newest take asked when a loss was last heard.
    private var doubted = 0
    /// A take in doubt was answered and no later one has taken the size since.
    private var mayHoldUnclaimed = false

    private var passed: Int { max(applied, doubted) }
    var owner: UUID? { out.last(where: { $0.take > passed })?.user ?? holder }
    var hasTakeOut: Bool { out.contains { $0.take > passed } }

    mutating func ask(_ user: UUID) -> Int {
        asked += 1
        out.append((asked, user))
        return asked
    }

    /// The Host applied `take`, or may have.
    mutating func confirm(_ take: Int) -> Answer {
        guard let index = out.firstIndex(where: { $0.take == take }) else { return .settled }
        let user = out.remove(at: index).user
        // Its view heard of the loss when it was.
        guard take > doubted else {
            mayHoldUnclaimed = holder == nil
            return releaseWhereNobodyCan()
        }
        guard take > applied else { return user == owner ? .settled : .lost(user) }
        applied = take
        mayHoldUnclaimed = false
        let before = holder
        holder = user
        guard let before, before != user else { return .settled }
        return .lost(before)
    }

    /// The Host applied nothing for `take`.
    mutating func refuse(_ take: Int) -> Answer {
        out.removeAll { $0.take == take }
        return releaseWhereNobodyCan()
    }

    /// `unclaimed`, once, where a size may be held and no take still out can
    /// claim it.
    private mutating func releaseWhereNobodyCan() -> Answer {
        guard mayHoldUnclaimed, owner == nil else { return .settled }
        mayHoldUnclaimed = false
        return .unclaimed
    }

    mutating func giveUp(_ user: UUID) {
        if holder == user { holder = nil }
    }

    /// Another client of the Host took the size from all of them. Returns every
    /// view that held it or has a take out.
    mutating func lose() -> Set<UUID> {
        var losers = Set(out.map { $0.user })
        if let holder { losers.insert(holder) }
        holder = nil
        doubted = asked
        return losers
    }
}

/// What outlives a pane's attachments: how much Terminal views have typed into
/// it, and the order its writes leave in.
@MainActor
final class CmuxPaneInput {
    fileprivate var attachmentOrder = 0
    /// Typing, pastes and the wheel, which can move a list's selection.
    let tally = TerminalInputTally()
    let writes = CmuxWriteOrder()
    /// A count no pane reaches, for a read that nothing may rest on.
    static let unsettled = -1
}

/// Runs writes to one pane one after another, in the order they asked, each
/// after the one ahead is answered or past its hold. Two calls into the Host's
/// session could otherwise be taken in either order, and a check made before one
/// of them would not hold by the time it left.
@MainActor
final class CmuxWriteOrder {
    private var tail: Task<Void, Never>?

    /// `holdingUntil` is for a write the Host's session drops unless it has
    /// left by then, so nothing sent from that instant on can go ahead of it.
    func inTurn<Value>(
        holdingUntil expiry: ContinuousClock.Instant? = nil, _ write: @MainActor () async throws -> Value
    ) async throws -> Value {
        let ahead = tail
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        tail = Task { for await _ in finished {} }
        defer { finish.finish() }
        await ahead?.value
        let lapse = expiry.map { expiry in
            Task {
                try? await Task.sleep(until: expiry, clock: .continuous)
                finish.finish()
            }
        }
        defer { lapse?.cancel() }
        return try await write()
    }
}
