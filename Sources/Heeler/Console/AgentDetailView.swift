import SwiftUI

/// The default Agent detail surface. Ghostty renders the live Attach stream.
/// Composer owns authored delivery by default; Direct Input (ADR 0016) is an
/// explicit opt-in that types the Attach PTY with the system keyboard. A
/// Claude Code or Codex Agent can show Chat in the terminal's place
/// (ADR 0024); the two are never mounted together.
struct AgentDetailView: View {
    let agent: ConsoleAgent
    private let console: ConsoleStore
    private let terminal: TerminalSettings
    private let inputMode: AgentInputModeSettings
    private let detailSurface: AgentDetailSurfaceSettings
    private let hosts: [Host]
    private let activity: AppActivityCoordinator
    private let keyboardHandoff: TerminalKeyboardHandoff
    private let keyboardInset: TerminalKeyboardInset
    private let isOnStage: () -> Bool
    private let isVisible: () -> Bool
    private let onSwitch: (ConsoleAgent.ID) -> Void
    private let onClosed: () -> Void
    private let onSelectTerminal: ((ConsoleTerminal) -> Void)?
    /// Told whether Changes is shown in place of the terminal, so the
    /// Console stops dressing the window's chrome for a terminal.
    private let onShowsChanges: ((Bool) -> Void)?
    /// Told whether Chat is shown in place of the terminal, for the same
    /// reason.
    private let onShowsChat: ((Bool) -> Void)?
    /// Bumped when a notification lands on this Agent while it is already
    /// on the path: a pushed Shell Terminal steps back to it.
    private let repeatLandings: Int
    private let notificationRouter: AgentNotificationRouter?
    /// This detail's own copy of the remembered surface, taken when it
    /// opens: a choice made in another window leaves this one alone.
    @State private var surface: AgentDetailSurface
    @State private var focus = AgentFocusCoordinator()
    @State private var mount = AgentDetailMount()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.themeColors) private var themeColors
    @State private var session: AgentComposerSession
    /// This detail's presence in `session`, outside a scene root.
    @State private var presenceToken = UUID()
    @State private var attach: AgentAttachStore?
    @State private var openTerminal: AgentOpenTerminalStore?
    @State private var changes: AgentChangesPresentation?
    /// Files, open in a sheet over this detail; nil while none is. It holds
    /// what the sheet has read, so closing the sheet discards it.
    @State private var files: HostFilesBrowser?
    @State private var retainedAgent: AgentTerminalCache.Entry?
    @State private var retentionOwnerID: UUID
    /// Lives as long as this detail does, which tells the cache whether a
    /// retained terminal hidden here will be wanted back.
    @State private var retentionHolder = AgentDetailRetentionHolder()
    /// `attach` is this detail's own viewer of a core Terminal another
    /// detail retains.
    @State private var isOwnViewer = false
    @State private var attachReference: AgentDetailAttachReference?
    private let permitsRetention: Bool
    @State private var isResolvingTerminal = false
    @State private var isChoosingTerminal = false
    @State private var terminalOpenFailure: String?
    @State private var createdTerminal = CreatedWorkspaceTerminal()
    /// A departure the Agent's terminal page made for another Agent that
    /// opens on Chat, while the keyboard goes down there. Held here, since
    /// this detail can put a fresh page in first (`.id` follows `attach`).
    @State private var departureAwaitingKeyboardHide: AgentTerminalView.AgentDeparture?
    /// A Shell Terminal pushed over this Agent by Open Terminal, so Back
    /// returns here; nil beside a list, where the list selects it instead.
    /// The Console holds it, so a detail SwiftUI remounts (a size-class
    /// change) keeps it; this detail's own copy stands in outside one.
    private let heldShellRoute: Binding<WorkspaceTerminalRoute?>?
    @State private var ownShellRoute: WorkspaceTerminalRoute?
    private var shellRouteSelection: Binding<WorkspaceTerminalRoute?> {
        heldShellRoute ?? $ownShellRoute
    }
    private var shellRoute: WorkspaceTerminalRoute? {
        get { shellRouteSelection.wrappedValue }
        nonmutating set { shellRouteSelection.wrappedValue = newValue }
    }
    /// The detail stands alone, pushed over its list, rather than beside it.
    @Environment(\.showsDetailBackButton) private var isPushedOverList
    /// Which window holds this Host's terminal channel; nil outside a scene
    /// root, where this detail always holds it.
    @Environment(\.agentSceneRouting) private var sceneRouting
    @Environment(\.sceneWindow) private var sceneWindow
    @Environment(\.detailCrossfade) private var detailCrossfade

    init(
        agent: ConsoleAgent,
        console: ConsoleStore,
        terminal: TerminalSettings,
        inputMode: AgentInputModeSettings,
        detailSurface: AgentDetailSurfaceSettings,
        hosts: [Host],
        activity: AppActivityCoordinator,
        keyboardHandoff: TerminalKeyboardHandoff,
        keyboardInset: TerminalKeyboardInset,
        stage: AgentDetailStage,
        onSwitch: @escaping (ConsoleAgent.ID) -> Void,
        onClosed: @escaping () -> Void,
        onSelectTerminal: ((ConsoleTerminal) -> Void)? = nil,
        onShowsChanges: ((Bool) -> Void)? = nil,
        onShowsChat: ((Bool) -> Void)? = nil,
        repeatLandings: Int = 0,
        notificationRouter: AgentNotificationRouter? = nil,
        shellRoute: Binding<WorkspaceTerminalRoute?>? = nil,
        composerSession: AgentComposerSession? = nil,
        attachStore: AgentAttachStore? = nil,
        openTerminalStore: AgentOpenTerminalStore? = nil,
        changesPresentation: AgentChangesPresentation? = nil
    ) {
        self.agent = agent
        self.console = console
        self.terminal = terminal
        self.inputMode = inputMode
        self.detailSurface = detailSurface
        _surface = State(
            initialValue: Self.openingChoice(
                for: agent.id, console: console, preferred: detailSurface.preferred))
        self.hosts = hosts
        self.activity = activity
        self.keyboardHandoff = keyboardHandoff
        self.keyboardInset = keyboardInset
        let isOnStage = stage.isOnStage
        self.isOnStage = isOnStage
        self.isVisible = stage.isVisible
        self.onSwitch = onSwitch
        self.onClosed = onClosed
        self.onSelectTerminal = onSelectTerminal
        self.onShowsChanges = onShowsChanges
        self.onShowsChat = onShowsChat
        self.repeatLandings = repeatLandings
        self.notificationRouter = notificationRouter
        heldShellRoute = shellRoute
        let session = composerSession ?? console.composerSession(for: agent)
        _session = State(initialValue: session)
        let ownerID = UUID()
        _retentionOwnerID = State(initialValue: ownerID)
        permitsRetention = attachStore == nil && openTerminalStore == nil
        _retainedAgent = State(initialValue: nil)
        _attach = State(initialValue: attachStore)
        _attachReference = State(initialValue: attachStore.map(AgentDetailAttachReference.init))
        _changes = State(initialValue: changesPresentation)
        _openTerminal = State(initialValue: openTerminalStore)
    }

    private func ensureAttachReference() -> AgentDetailAttachReference {
        if let attachReference { return attachReference }
        let reference = AgentDetailAttachReference(attach)
        reference.showsChat = effectiveSurface == .chat
        attachReference = reference
        return reference
    }

    private func ensureChanges() -> AgentChangesPresentation {
        if let changes { return changes }
        let presentation = AgentChangesPresentation.forAgentDetail(
            agentID: agent.id, hostID: agent.hostID, openingDirectory: agent.directory,
            console: console)
        changes = presentation
        return presentation
    }

    private func ensureOpenTerminal() -> AgentOpenTerminalStore {
        if let openTerminal { return openTerminal }
        let reference = ensureAttachReference()
        let corePin = session.corePin
        let hostID = agent.hostID
        let workspaceID = agent.agent.workspaceID
        let store = AgentOpenTerminalStore(
            agent: agent,
            transportGeneration: console.hostConnectionGenerations[hostID],
            isDetailOnStage: isOnStage,
            createTerminal: { [console] request in
                try await console.createShellTerminal(request, on: hostID)
            },
            runTerminal: console.terminalRunner(for: hostID, keepingTo: corePin),
            leaveAgent: { reference.store?.leaveForTerminalHandoff() ?? Task {} },
            // Back to Chat, nothing shows the Agent's terminal; it
            // rejoins when the terminal does.
            rejoinAgent: {
                guard !reference.showsChat else { return }
                reference.store?.rejoin()
            },
            recallTerminal: { [console] in
                console.recallShellTerminal(forWorkspaceID: workspaceID, on: hostID)
            },
            rememberTerminal: { [console] identity in
                console.rememberShellTerminal(identity, forWorkspaceID: workspaceID, on: hostID)
            },
            forgetTerminal: { [console] in
                console.forgetShellTerminal(forWorkspaceID: workspaceID, on: hostID)
            },
            verifyTerminal: { [console] identity in
                try await console.shellTerminalStillExists(identity, on: hostID)
            },
            closeRemoteTerminal: { [console] identity in
                try await console.closePane(identity.paneID, on: hostID, keepingTo: corePin)
            })
        openTerminal = store
        return store
    }

    /// Any Agent with a directory, whatever its worktree metadata: git resolves
    /// the Checkout on the Host, where this Host can run it.
    private var offersChanges: Bool {
        console.capabilities(for: agent.hostID).offersChanges(directory: agent.directory)
    }

    /// Any Agent with a directory SFTP can list, on a Host not known to be
    /// a native Windows machine.
    private var offersFiles: Bool {
        let capabilities = console.capabilities(for: agent.hostID)
        guard capabilities.offersWindowsFiles || console.hostPlatforms[agent.hostID] != .nativeWindows else {
            return false
        }
        return capabilities.offersFiles(directory: agent.directory)
    }

    private var sendsPreviewScreenshots: Bool {
        console.capabilities(for: agent.hostID).uploads
            && !(inputMode.isDirect && effectiveSurface == .terminal)
    }

    private func showChanges(directory: String? = nil) {
        notificationRouter?.userNavigated(in: agent.id)
        ensureChanges().open(directory: directory)
    }

    private func showFiles() {
        guard files == nil, let directory = agent.directory else { return }
        notificationRouter?.userNavigated(in: agent.id)
        let normalized =
            console.capabilities(for: agent.hostID).offersWindowsFiles
            ? RemoteFilePath.windowsForSFTP(directory)
            : directory
        files = HostFilesBrowser(
            files: console.chatHostFiles(for: agent.hostID), hostID: agent.hostID,
            openedBy: agent.agent.terminalID, cache: console.hostFileCache, agentDirectory: normalized,
            isHostConnected: console.hostStatuses[agent.hostID] == .connected)
    }

    /// Files closed, by its button, a swipe or a path sent to the message.
    private func closeFiles() {
        files?.close()
        files = nil
    }

    private var filesSheet: Binding<HostFilesBrowser?> {
        Binding(
            get: { files },
            set: { browser in
                if browser == nil { closeFiles() } else { files = browser }
            })
    }

    /// Text chosen elsewhere for the Agent's next message: into the
    /// terminal while Direct Input shows it, and into the Composer's draft
    /// otherwise, as Chat always writes.
    private func insertIntoMessage(_ text: String) {
        if inputMode.isDirect && effectiveSurface == .terminal {
            attach?.insertReference(text)
        } else {
            session.composer.insertIntoDraft(text)
        }
    }

    /// Reveals the Composer input box when GitHub Send staged a draft for this
    /// Agent while Direct Input or Chat's collapsed chrome would hide it.
    private func applyPendingComposerReveal(onAppear: Bool) {
        guard console.takeComposerReveal(for: agent.id) else { return }
        let wasDirect = inputMode.isDirect
        if wasDirect {
            inputMode.select(.composer)
        }
        if wasDirect || (onAppear && effectiveSurface == .chat) {
            keyboardHandoff.arm(for: agent.id)
        }
    }

    private var terminalAccess: HostTerminalAccess {
        console.capabilities(for: agent.hostID)
            .terminalAccess(sceneRouting?.terminalAccess(for: agent.hostID))
    }

    /// Whether Open Terminal has anywhere to go: a Shell Terminal already in
    /// this Workspace, or a new one on a Host that can start it.
    private var canOpenTerminal: Bool {
        guard terminalAccess == .holds else { return false }
        if console.capabilities(for: agent.hostID).startsTerminals {
            return !workspaceShells.isEmpty
                || (openTerminal?.canOpen ?? (agent.shellTerminalCreationRequest != nil))
        }
        return onSelectTerminal != nil && !workspaceShells.isEmpty
    }

    /// One per window, so a detail SwiftUI remounts, as a size-class change
    /// does, takes its predecessor's place instead of outliving it.
    private var presenceKey: UUID {
        sceneRouting?.sceneID ?? presenceToken
    }

    private var changesRoute: Binding<ChangesRoute<ChangesStore>?> {
        Binding(
            get: { changes?.store.map(ChangesRoute.init) },
            set: { if $0 == nil { changes?.close() } })
    }

    /// Changes' screens, the list and a diff pushed over it, report coming
    /// and going; Changes as a whole hold the chrome while any is shown.
    /// Whether they still read in the row's place is the router's truth, not
    /// SwiftUI's: a view pushed over the page leaves it selected, while
    /// another tab or Agent does not.
    private var changesScreenPresence: ChangesScreenPresence {
        ChangesScreenPresence(
            appeared: { [changes, onShowsChanges, isVisible] in
                guard let changes, changes.screenAppeared(), changes.store != nil else { return }
                onShowsChanges?(true)
                if isVisible() { changes.detailAppeared() }
            },
            disappeared: { [changes, onShowsChanges, isVisible] in
                guard let changes, changes.screenDisappeared() else { return }
                onShowsChanges?(false)
                if !isVisible() { changes.detailDisappeared() }
            })
    }

    /// The program whose transcript Chat would read; nil while this Agent
    /// cannot show Chat, which hides every way to it.
    private var chatProgram: ChatProgram? {
        console.chatProgram(for: agent, keepingTo: session.corePin)
    }

    /// The chosen surface, or the terminal while Chat is unavailable. The
    /// choice itself is kept, so Chat comes back once it is available again.
    private var effectiveSurface: AgentDetailSurface {
        chatProgram == nil ? .terminal : surface
    }

    /// What a detail opening on `agent` now shows first, for a screen it is
    /// about to replace.
    static func openingSurface(
        for agent: ConsoleAgent, console: ConsoleStore, preferred: AgentDetailSurface,
        keepingTo corePin: TerminalCorePin?
    ) -> AgentDetailSurface {
        guard console.chatProgram(for: agent, keepingTo: corePin) != nil else { return .terminal }
        return openingChoice(for: agent.id, console: console, preferred: preferred)
    }

    /// Whether `id`'s detail, opened in place of this one, starts on Chat
    /// rather than its terminal. An Agent on this Host keeps to this detail's
    /// core, as the Workspace drawer's do on a Shell Terminal; another Host's
    /// Agent has a core of its own.
    private func opensOnChat(_ id: ConsoleAgent.ID) -> Bool {
        guard let target = console.detailAgent(for: id) else { return false }
        return Self.openingSurface(
            for: target, console: console, preferred: detailSurface.preferred,
            keepingTo: id.hostID == agent.hostID ? session.corePin : nil) == .chat
    }

    /// A saved Chat entry's Host is not connected, so its terminal cannot
    /// attach: it opens on Chat without changing the preference.
    private static func openingChoice(
        for id: ConsoleAgent.ID, console: ConsoleStore, preferred: AgentDetailSurface
    ) -> AgentDetailSurface {
        // Asked while the Console builds this detail, so it must not read
        // every Agent: the Console would build the detail again with each
        // one's status change.
        console.isSavedChat(id) ? .chat : preferred
    }

    /// Poll quickly while waiting for an Antigravity session binding, then back
    /// off once bound to avoid unnecessary wakeups and SSH checks.
    static func antigravityPollInterval(isBound: Bool) -> Duration {
        isBound ? .seconds(15) : .seconds(2)
    }

    private var visibleAntigravityPane: ConsoleAgent.ID? {
        guard agent.agent.kind == ChatProgram.agy.rawValue, console.capabilities(for: agent.hostID).requiresBoundAntigravity,
              scenePhase == .active, showsAgentSurface, isOnStage() else { return nil }
        return agent.id
    }

    /// The terminal is on screen: no Shell Terminal, no Changes over it, and
    /// not Chat in its place.
    private var showsAgentTerminal: Bool {
        showsAgentSurface && effectiveSurface == .terminal
    }

    /// Chat is on screen in the terminal's place, with nothing over it.
    private var showsChatSurface: Bool {
        showsAgentSurface && effectiveSurface == .chat
    }

    /// Nothing stands over the Agent's own surface, Chat or terminal.
    private var showsAgentSurface: Bool {
        openTerminal?.shell == nil && changes?.store == nil && shellRoute == nil
    }

    /// Swaps Chat and the Agent terminal in place. A surface whose keyboard
    /// is up arms the handoff before calling this; only it knows.
    private func selectSurface(_ next: AgentDetailSurface) {
        notificationRouter?.userNavigated(in: agent.id)
        guard next != effectiveSurface, next == .terminal || chatProgram != nil else { return }
        if let window = sceneWindow?.window { detailCrossfade?.beginSwap(in: window) }
        surface = next
        detailSurface.select(next)
        attachReference?.showsChat = next == .chat
        // Claim the Host's channel before the terminal asks whether it
        // holds it, so the first build uses the retained Attach.
        sceneRouting?.chatSurfaceDidChange(agent: next == .chat ? agent.id : nil)
        if next == .terminal { applyTerminalAccess() }
    }

    private var pendingCardLanding: AgentNotificationRouter.CardLanding? {
        guard let ticket = notificationRouter?.cardLanding, ticket.agentID == agent.id,
              scenePhase == .active, isVisible(), chatProgram != nil,
              console.notificationCardReady(for: agent, keepingTo: session.corePin) else { return nil }
        return ticket
    }

    private func openNotificationCard(_ ticket: AgentNotificationRouter.CardLanding?) async {
        guard let ticket, let notificationRouter, let program = chatProgram else { return }
        let pin = session.corePin
        let priorChanges = changes?.store
        let priorFiles = files
        let priorShell = openTerminal?.shell
        var priorRoute = shellRoute
        func stillHere() -> Bool {
            scenePhase == .active && isVisible() && chatProgram == program
                && changes?.store === priorChanges && files === priorFiles
                && openTerminal?.shell === priorShell && shellRoute == priorRoute && openTerminal?.isOpening != true
        }
        guard stillHere(), console.notificationCardReady(for: agent, keepingTo: pin) else { return }
        let found = await notificationRouter.checkCard(ticket, for: agent.id, stillHere: stillHere) {
            // The normal repeat landing pops a pushed Shell Terminal. Apply it only when this
            // visible detail actually claims the tap, before the asynchronous observation.
            if priorRoute != nil, notificationRouter.takeShellReturn(for: agent.id, repeatLanding: repeatLandings) {
                shellRoute = nil
                priorRoute = nil
            }
            return await console.hasNotificationCard(for: agent, program: program, keepingTo: pin)
        }
        guard found, !Task.isCancelled, notificationRouter.cardLanding == ticket, stillHere(),
              let chat = console.chatStore(for: agent, program: program) else { return }
        chat.blocked.isCollapsed = false
        if files != nil { closeFiles() }
        changes?.close()
        shellRoute = nil
        surface = .chat
        if let openTerminal, openTerminal.shell != nil { await openTerminal.returnToAgent() }
    }

    enum TerminalAccessAction: Equatable {
        case prepareRetainedAndRejoin
        case releaseRetainedAndReplaceWithPrivateAttach
        case leaveExistingAttach
        case materializePrivateAttachAndLeave
    }

    nonisolated static func terminalAccessAction(
        access: HostTerminalAccess,
        hasRetainedAgent: Bool,
        hasAttach: Bool
    ) -> TerminalAccessAction {
        switch access {
        case .holds:
            return .prepareRetainedAndRejoin
        case .liveInAnotherWindow:
            if hasRetainedAgent {
                return .releaseRetainedAndReplaceWithPrivateAttach
            }
            return hasAttach ? .leaveExistingAttach : .materializePrivateAttachAndLeave
        }
    }

    private func applyTerminalAccess() {
        guard showsAgentTerminal, openTerminal?.isOpening != true else { return }
        switch Self.terminalAccessAction(
            access: terminalAccess,
            hasRetainedAgent: retainedAgent != nil,
            hasAttach: attach != nil)
        {
        case .prepareRetainedAndRejoin:
            prepareRetainedAgent()
            if attach == nil {
                let fallback = makePrivateAttach()
                attach = fallback
                ensureAttachReference().store = fallback
            }
            attach?.rejoin()
        case .releaseRetainedAndReplaceWithPrivateAttach:
            if let retainedAgent {
                console.agentTerminals.release(retainedAgent, ownerID: retentionOwnerID)
                self.retainedAgent = nil
            }
            let privateAttach = makePrivateAttach()
            attach = privateAttach
            ensureAttachReference().store = privateAttach
        case .leaveExistingAttach:
            attach?.leaveForTerminalHandoff()
        case .materializePrivateAttachAndLeave:
            let privateAttach = makePrivateAttach()
            attach = privateAttach
            ensureAttachReference().store = privateAttach
            privateAttach.leaveForTerminalHandoff()
        }
    }

    /// Closing a window changes nothing `isOnStage` reads.
    private var windowHasEnded: Bool {
        console.hasSceneEnded(sceneRouting?.sceneID, on: agent.hostID)
    }

    private func prepareRetainedAgent() {
        guard permitsRetention, isOnStage(), showsAgentTerminal, !windowHasEnded else { return }
        if let retainedAgent, retainedAgent.isRetained {
            console.agentTerminals.activate(retainedAgent, ownerID: retentionOwnerID, isPresented: { isOnStage() })
            return
        }
        // A core Terminal takes any number of viewers, so another window's
        // detail keeps the one it retains, and this one is a viewer of its own.
        // A Rex terminal shows in one window at a time, which the windows
        // take turns with (ADR 0056); its replacement in the same window
        // takes its entry over, as a core Terminal's does.
        let capabilities = console.capabilities(for: agent.hostID)
        let takesViewers = !capabilities.takeOver && !capabilities.terminalsShowInOneWindow
        let sceneID = capabilities.takeOver ? nil : sceneRouting?.sceneID
        if takesViewers,
            console.agentTerminals.isHeldByAnotherDetail(
                agent, ownerID: retentionOwnerID, sceneID: sceneID)
        {
            guard !isOwnViewer else { return }
            if retainedAgent == nil { attach?.leaveForTerminalHandoff() }
            retainedAgent = nil
            isOwnViewer = true
            let privateAttach = makePrivateAttach()
            attach = privateAttach
            ensureAttachReference().store = privateAttach
            if let sceneID { console.agentTerminals.addViewer(privateAttach, sceneID: sceneID) }
            return
        }
        if retainedAgent == nil { attach?.leaveForTerminalHandoff() }
        let entry = console.agentTerminals.acquire(
            agent: agent, console: console, ownerID: retentionOwnerID, sceneID: sceneID,
            holder: retentionHolder, corePin: session.corePin, isPresented: { isOnStage() })
        retainedAgent = entry
        isOwnViewer = false
        attach = entry.attach
        ensureAttachReference().store = entry.attach
    }

    nonisolated static func isPrivateAttachOnStage(
        isOnStage: Bool,
        hasSceneEnded: Bool,
        terminalAccess: HostTerminalAccess
    ) -> Bool {
        isOnStage && !hasSceneEnded && terminalAccess == .holds
    }

    private func makePrivateAttach() -> AgentAttachStore {
        let console = console
        let hostID = agent.hostID
        let paneID = agent.agent.paneID
        let sceneRouting = sceneRouting
        let sceneID = sceneRouting?.sceneID
        let isOnStage = isOnStage
        let corePin = session.corePin
        return AgentAttachStore(
            target: agent.agent.paneID,
            paneTitle: AgentTerminalView.displayTitle(for: agent),
            transportGeneration: console.hostConnectionGenerations[agent.hostID],
            isOnStage: {
                let access = console.capabilities(for: hostID)
                    .terminalAccess(sceneRouting?.terminalAccess(for: hostID))
                return Self.isPrivateAttachOnStage(
                    isOnStage: isOnStage(),
                    hasSceneEnded: console.hasSceneEnded(sceneID, on: hostID),
                    terminalAccess: access)
            },
            runTerminal: console.terminalRunner(for: agent.hostID, keepingTo: corePin),
            closePane: { [weak console] in
                guard let console else { throw CancellationError() }
                try await console.closePane(paneID, on: hostID, keepingTo: corePin)
            })
    }

    private var focusViewingState: AgentFocusCoordinator.ViewingState {
        let cell = console.focusCell(for: agent.id)
        return .init(
            agentID: agent.id,
            terminalID: cell.terminalID ?? agent.agent.terminalID,
            transportGeneration: console.hostConnectionGenerations[agent.hostID],
            status: cell.status,
            isHostReady: console.hostStatuses[agent.hostID] == .connected
                && !console.hostsAwaitingSnapshot.contains(agent.hostID),
            isSceneActive: scenePhase == .active,
            isOnStage: mount.hasAppeared && isOnStage(),
            showsShellTerminal: openTerminal?.shell != nil || openTerminal?.isOpening == true
                || shellRoute != nil || changes?.store != nil)
    }

    private func updateFocus() {
        let state = focusViewingState
        console.setAgentShown(
            state.showsAgent ? agent.id : nil, viewer: presenceToken, scene: sceneRouting?.sceneID)
        focus.update(state) { id in
            // A queued task can begin after selection or Shell ownership moved,
            // before SwiftUI has delivered the next onChange callback.
            guard focusViewingState == state else { throw CancellationError() }
            try await console.focusAgent(id.paneID, on: id.hostID)
        }
    }

    @Environment(\.openFullAgentSettings) private var openFullSettings
    @State private var showsDisplay = false
    @State private var opensSettingsAfterDisplay = false

    var body: some View {
        let _ = PerfTrace.count("AgentDetailView.body")
        Group {
            if let openTerminal, let shell = openTerminal.shell {
                ShellTerminalView(
                    store: shell,
                    agentID: agent.id,
                    terminal: terminal,
                    activity: activity,
                    isReturning: openTerminal.isReturning,
                    isClosingTerminal: openTerminal.isClosingTerminal,
                    onCloseTerminal: { openTerminal.closeTerminal() },
                    finishedMessage: console.terminalEndedMessage(keepingTo: session.corePin, on: agent.hostID),
                    hostName: hosts.first { $0.id == agent.hostID }?.displayName,
                    workspaceDrawer: workspaceDrawer,
                    keyboardHandoff: keyboardHandoff,
                    onPasteMedia: console.capabilities(for: agent.hostID).uploads
                        ? { [console, shell, hostID = agent.hostID, corePin = session.corePin] attachment in
                            console.pasteAttachmentIntoTerminal(
                                attachment, paneID: shell.identity.paneID, on: hostID, keepingTo: corePin,
                                pastePath: { shell.requestPaste($0, bracketedPaste: false) })
                        } : nil
                ) {
                    await openTerminal.returnToAgent()
                }
                .id(openTerminal.destination)
            } else if effectiveSurface == .chat, let chatProgram {
                // In a body of its own: the Workspace's terminals are read
                // from the Console's, which change with every Agent's
                // status. Chat is rebuilt only when its own inputs change.
                MainActorContent {
                    let drawer = workspaceDrawer
                    let canOpenTerminal = canOpenTerminal
                    let isOpeningTerminal = (openTerminal?.isOpening ?? false) || isResolvingTerminal
                    let offersChanges = offersChanges
                    let offersFiles = offersFiles
                    let isChatShown = showsChatSurface
                    KeyedContent(
                        key: AgentChatSurfaceKey(
                            agent: agent,
                            program: chatProgram,
                            hosts: hosts,
                            sessionID: ObjectIdentifier(session),
                            showsChatSurface: isChatShown,
                            isOpeningTerminal: isOpeningTerminal,
                            offersChanges: offersChanges,
                            offersFiles: offersFiles,
                            isPushedOverList: isPushedOverList,
                            drawer: drawer,
                            canOpenTerminal: canOpenTerminal)
                    ) {
                        AgentChatSurfaceView(
                            agent: agent,
                            program: chatProgram,
                            console: console,
                            terminal: terminal,
                            hosts: hosts,
                            session: session,
                            keyboardHandoff: keyboardHandoff,
                            keyboardInset: keyboardInset,
                            // Chat holds no terminal channel, so a detail that lost
                            // it to another window still shows Chat.
                            isOnStage: { isVisible() && showsChatSurface },
                            onSwitch: onSwitch,
                            onClosed: onClosed,
                            canOpenTerminal: canOpenTerminal,
                            isOpeningTerminal: isOpeningTerminal,
                            openTerminal: { openWorkspaceTerminal() },
                            showChanges: offersChanges ? { showChanges() } : nil,
                            showFiles: offersFiles ? { showFiles() } : nil,
                            workspaceDrawer: drawer,
                            selectSurface: { selectSurface($0) })
                    }
                    .equatable()
                    .usesAgentDetailToolbar()
                }
            } else if let attach {
                AgentTerminalView(
                    agent: agent,
                    console: console,
                    terminal: terminal,
                    inputMode: inputMode,
                    hosts: hosts,
                    activity: activity,
                    keyboardHandoff: keyboardHandoff,
                    keyboardInset: keyboardInset,
                    isOnStage: {
                        isOnStage() && showsAgentTerminal && terminalAccess == .holds
                    },
                    // A detail that lost its Host channel to another window
                    // is still on screen, and its sheets still cover commands.
                    isCommandOnStage: {
                        isVisible() && showsAgentTerminal
                    },
                    onSwitch: onSwitch,
                    onClosed: onClosed,
                    canOpenTerminal: canOpenTerminal,
                    isOpeningTerminal: (openTerminal?.isOpening ?? false) || isResolvingTerminal,
                    openTerminal: { openWorkspaceTerminal() },
                    showChanges: offersChanges ? { showChanges() } : nil,
                    showFiles: offersFiles ? { showFiles() } : nil,
                    showWorktreeChanges: { directory in
                        showChanges(directory: directory)
                    },
                    showChat: chatProgram == nil ? nil : { selectSurface(.chat) },
                    session: session,
                    attachStore: attach,
                    retainedSurface: retainedAgent?.surfaceRetention,
                    onRetainDeparture: retainedAgent.map { entry in
                        { keepingKeyboard in
                            console.agentTerminals.release(
                                entry, ownerID: retentionOwnerID, keepingKeyboard: keepingKeyboard)
                        }
                    },
                    workspaceDrawer: workspaceDrawer,
                    chatDepartures: AgentChatDepartures(
                        opensOnChat: { opensOnChat($0) },
                        awaitingKeyboardHide: $departureAwaitingKeyboardHide),
                    inheritsKeyboardHandoff: !permitsRetention || retainedAgent != nil || isOwnViewer)
                .usesAgentDetailToolbar()
                .id(ObjectIdentifier(attach))
            } else {
                Color.clear
                    .usesAgentDetailToolbar()
            }
        }
        .environment(\.openAgentDisplay, { showsDisplay = true })
        .sheet(isPresented: $showsDisplay, onDismiss: {
            if opensSettingsAfterDisplay {
                opensSettingsAfterDisplay = false
                openFullSettings?()
            }
        }) {
            AgentDisplaySheet(terminal: terminal, openSettings: openFullSettings.map { _ in
                {
                    opensSettingsAfterDisplay = true
                    showsDisplay = false
                }
            })
        }
        // Pushed as Hosts pushes a Host, so Back and the swipe are the
        // system's own; either one closes the presentation.
        .navigationDestination(item: changesRoute) { route in
            ChangesView(store: route.store)
                .environment(\.changesScreenPresence, changesScreenPresence)
                // A diff opened from Chat looks like Chat.
                .environment(
                    \.fileDiffTheme,
                    effectiveSurface == .chat ? themeColors : nil)
        }
        .sheet(item: filesSheet) { browser in
            HostFilesView(
                browser: browser,
                isHostConnected: console.hostStatuses[agent.hostID] == .connected
            ) { path in
                closeFiles()
                if let text = ChangesReference.insertion(path) { insertIntoMessage(text) }
            }
        }
        .portPreview(
            console: console, hostID: agent.hostID, directory: agent.directory,
            sendScreenshot: sendsPreviewScreenshots
                ? { picture in session.composer.enqueueImages([DataImageSelection(data: picture)]) }
                : nil)
        // Open Terminal on an iPhone: a short detour, so Back and the swipe
        // come back to this Agent rather than to the list.
        .navigationDestination(item: shellRouteSelection) { route in
            pushedTerminal(route)
        }
        .modifier(AgentKeyboardDeparture(
            awaitingHide: $departureAwaitingKeyboardHide,
            notificationCenter: keyboardInset.notificationCenter,
            complete: completeDeparture))
        .onAppear {
            mount.appear(activity: activity, state: { focusViewingState }, onUpdate: { updateFocus() })
            AgentDetailHangContext.set(detailHangContextLabel, owner: presenceToken)
            // A detail mounted afresh covers nothing, whatever the last one
            // in this window left behind.
            sceneRouting?.agentCoverDidChange(agent: shellRoute == nil ? nil : agent.id)
            applyPendingComposerReveal(onAppear: true)
            console.ensureHostPlatformsRequested()
            session.detailDidAppear(presenceKey)
            prepareRetainedAgent()
            if showsAgentTerminal, attach == nil {
                let fallback = makePrivateAttach()
                attach = fallback
                ensureAttachReference().store = fallback
            }
            updateFocus()
        }
        .onChange(of: console.composerRevealRevision) { _, _ in
            applyPendingComposerReveal(onAppear: false)
        }
        .task(id: pendingCardLanding) { [ticket = pendingCardLanding] in
            await openNotificationCard(ticket)
        }
        .task(id: visibleAntigravityPane) {
            guard visibleAntigravityPane != nil else { return }
            while !Task.isCancelled {
                await console.refreshAntigravityBinding(for: agent)
                let isBound = !console.isSavedChat(agent.id)
                    && !console.awaitsAntigravityCheck(agent.id)
                    && chatProgram == .agy
                do {
                    try await Task.sleep(for: Self.antigravityPollInterval(isBound: isBound))
                } catch {
                    return
                }
            }
        }
        .modifier(AgentFocusFeed(
            mount: mount,
            activity: activity,
            state: { focusViewingState },
            update: { updateFocus() }))
        .onDisappear {
            // The router's truth, not SwiftUI's: iPhone can send a spurious
            // disappear while the detail stays on stage, and then none when
            // Back really leaves, or push Changes/Shell over the detail.
            let key = presenceKey
            let session = session
            let focus = focus
            let console = console
            let viewer = presenceToken
            let sceneID = sceneRouting?.sceneID
            let agentID = agent.id
            let ownerID = retentionOwnerID
            mount.scheduleExit(isVisible: isVisible) {
                focus.leave()
                console.setAgentShown(nil, viewer: viewer, scene: sceneID)
                console.agentTerminals.release(agentID: agentID, ownerID: ownerID)
                session.detailDidDisappear(key)
                AgentDetailHangContext.clear(owner: viewer)
            }
        }
        .onChange(of: console.hostConnectionGenerations[agent.hostID]) { _, generation in
            prepareRetainedAgent()
            openTerminal?.transportGenerationDidChange(generation)
        }
        .onChange(of: activity.activationCount) { prepareRetainedAgent() }
        .modifier(AgentTerminalChoice(
            isPresented: $isChoosingTerminal,
            shells: { workspaceShells },
            offersNewTerminal: {
                agent.shellTerminalCreationRequest != nil
                    && console.capabilities(for: agent.hostID).startsTerminals
            },
            show: { showWorkspaceTerminal($0) },
            create: { createWorkspaceTerminal() }))
        .modifier(AgentStatusExplanationPresenter(console: console, agentID: agent.id))
        .alert("Couldn't Open Terminal", isPresented: Binding(
            get: { terminalOpenFailure != nil }, set: { if !$0 { terminalOpenFailure = nil } })
        ) {
            Button("OK", role: .cancel) { terminalOpenFailure = nil }
        } message: {
            Text(terminalOpenFailure ?? "")
        }
        // The same-Host handoff between windows rides the Attach store's own
        // leave and rejoin, the path the Shell Terminal handoff already
        // uses: the window that loses the channel releases its Attach, and
        // the one that gains it rejoins behind that release through the
        // Host's terminal serialization. A Shell Terminal in this window
        // keeps the channel, so neither applies while one is open.
        .onChange(of: terminalAccess, initial: true) {
            applyTerminalAccess()
        }
        // Back from Changes: the terminal left as it does for the Agent list,
        // so it comes back the same way, through retention and rejoin.
        .onChange(of: changes?.store == nil) { _, showsTerminal in
            onShowsChanges?(!showsTerminal)
            if showsTerminal {
                applyTerminalAccess()
                if let text = changes?.takePendingInsertion() { insertIntoMessage(text) }
                if let prompt = changes?.takePendingReviewPrompt() { session.composer.insertIntoDraft(prompt) }
            }
        }
        // Availability can move the surface too: Chat appears once the
        // Host's platform is known, and goes when the Agent stops being one
        // Chat can read.
        .onChange(of: effectiveSurface, initial: true) { previous, current in
            attachReference?.showsChat = current == .chat
            sceneRouting?.chatSurfaceDidChange(agent: current == .chat ? agent.id : nil)
            onShowsChat?(current == .chat && shellRoute == nil)
            if previous != current { applyTerminalAccess() }
        }
        // Back from a pushed Shell Terminal: the Agent's surface comes back
        // as it does from Changes. The terminal's chrome is the window's
        // while it stands over Chat.
        .onChange(of: shellRoute == nil) { _, showsAgent in
            onShowsChat?(effectiveSurface == .chat && showsAgent)
            sceneRouting?.agentCoverDidChange(agent: showsAgent ? nil : agent.id)
            AgentDetailHangContext.set(detailHangContextLabel, owner: presenceToken)
            if showsAgent { applyTerminalAccess() }
        }
        // A notification for this Agent, tapped while its Shell Terminal is
        // pushed, lands on the Agent rather than leaving the shell up.
        .onChange(of: repeatLandings) {
            guard shellRoute != nil,
                  notificationRouter?.takeShellReturn(for: agent.id, repeatLanding: repeatLandings) ?? true else { return }
            shellRoute = nil
        }
        // A window widened beside its list: the list selects the terminal
        // pushed while the detail stood alone.
        .onChange(of: isPushedOverList, initial: true) { _, pushedOverList in
            guard !pushedOverList, let route = shellRoute else { return }
            shellRoute = nil
            onSelectTerminal?(route.terminal)
        }
        .onChange(of: openTerminal?.shell != nil || openTerminal?.isOpening == true, initial: true) {
            _, showsShellTerminal in
            sceneRouting?.shellTerminalDidChange(agent: showsShellTerminal ? agent.id : nil)
            AgentDetailHangContext.set(detailHangContextLabel, owner: presenceToken)
            // Access that changed while a Shell Terminal was opening applies
            // once the detail is back on the Agent.
            applyTerminalAccess()
        }
        .onChange(of: effectiveSurface) { _, _ in
            AgentDetailHangContext.set(detailHangContextLabel, owner: presenceToken)
        }
        .alert(
            "Couldn't Open Terminal",
            isPresented: Binding(
                get: { openTerminal?.failure != nil },
                set: { if !$0 { openTerminal?.dismissFailure() } })
        ) {
            Button("OK", role: .cancel) { openTerminal?.dismissFailure() }
        } message: {
            Text(openTerminal?.failure?.message ?? "")
        }
        .alert(
            "Couldn't Close Terminal",
            isPresented: Binding(
                get: { openTerminal?.closeFailureMessage != nil },
                set: { if !$0 { openTerminal?.dismissCloseFailure() } })
        ) {
            Button("OK", role: .cancel) { openTerminal?.dismissCloseFailure() }
        } message: {
            Text(openTerminal?.closeFailureMessage ?? "")
        }
        .modifier(ConsoleDetailPresentationRegistration(
            agentID: agent.id,
            isPresenting: openTerminal?.failure != nil || openTerminal?.closeFailureMessage != nil
                || terminalOpenFailure != nil || isChoosingTerminal))
    }

    nonisolated static func detailHangContextLabel(
        hasShellRoute: Bool,
        showsOpenTerminal: Bool,
        effectiveSurface: AgentDetailSurface
    ) -> String {
        if hasShellRoute || showsOpenTerminal {
            return "ShellTerminal"
        }
        return effectiveSurface == .chat ? "AgentChat" : "AgentTerminal"
    }

    private var detailHangContextLabel: String {
        Self.detailHangContextLabel(
            hasShellRoute: shellRoute != nil,
            showsOpenTerminal: openTerminal?.shell != nil || openTerminal?.isOpening == true,
            effectiveSurface: effectiveSurface)
    }

    /// Routes a departure of the Agent's terminal page once the keyboard has
    /// gone down there.
    private func completeDeparture(_ departure: AgentTerminalView.AgentDeparture) {
        switch departure {
        case .switched(let id):
            onSwitch(id)
        case .drawer(let target, _):
            workspaceDrawer?.onSelect(target)
        }
    }

    /// Nil outside a Console that can select terminals (a scene root), and
    /// while the Workspace has nothing to switch to.
    private var workspaceDrawer: WorkspaceTerminalDrawer? {
        guard let onSelectTerminal else { return nil }
        let terminals = console.terminals(on: agent.hostID, workspaceID: agent.agent.workspaceID)
        guard !terminals.isEmpty else { return nil }
        return WorkspaceTerminalDrawer(
            terminals: terminals,
            selectedPaneID: openTerminal?.shell?.identity.paneID ?? agent.agent.paneID,
            edgeDock: terminal.edgeDock,
            onSelect: { target in
                if let agentID = target.agentID {
                    if agentID != agent.id { onSwitch(agentID) }
                    else if let openTerminal, openTerminal.shell != nil {
                        Task { await openTerminal.returnToAgent() }
                    }
                } else {
                    onSelectTerminal(target)
                }
            },
            onNewTerminal: agent.shellTerminalCreationRequest == nil
                || !console.capabilities(for: agent.hostID).startsTerminals
                ? nil : { createWorkspaceTerminal(fresh: true) },
            isCreatingTerminal: isResolvingTerminal)
    }

    private var workspaceShells: [ConsoleTerminal] {
        console.terminals(on: agent.hostID, workspaceID: agent.agent.workspaceID)
            .filter { !$0.isAgent }
    }

    private func openWorkspaceTerminal() {
        notificationRouter?.userNavigated(in: agent.id)
        guard onSelectTerminal != nil else { ensureOpenTerminal().open(); return }
        _ = createdTerminal.resolve(in: console.terminals, hostID: agent.hostID)
        if createdTerminal.identity != nil { createWorkspaceTerminal(); return }
        switch workspaceShells.count {
        case 0: createWorkspaceTerminal()
        case 1: showWorkspaceTerminal(workspaceShells[0])
        default: isChoosingTerminal = true
        }
    }

    /// Open Terminal's destination: pushed over this Agent when the detail
    /// stands alone, selected in the list beside it otherwise. The drawer's
    /// picks always go through the list.
    private func showWorkspaceTerminal(_ target: ConsoleTerminal) {
        notificationRouter?.userNavigated(in: agent.id)
        if isPushedOverList {
            shellRoute = WorkspaceTerminalRoute(terminal: target)
        } else {
            onSelectTerminal?(target)
        }
    }

    private func pushedTerminal(_ route: WorkspaceTerminalRoute) -> some View {
        WorkspaceTerminalDetailView(
            terminal: console.terminals.first(where: { $0.id == route.terminal.id })
                ?? route.terminal,
            console: console,
            corePin: session.corePin,
            settings: terminal,
            activity: activity,
            onSelectAgent: { id in
                if id == agent.id { shellRoute = nil } else { onSwitch(id) }
            },
            onSelectTerminal: { onSelectTerminal?($0) },
            isSelected: { [isVisible] in
                shellRoute?.terminal.id == route.terminal.id && isVisible()
            },
            keyboardHandoff: keyboardHandoff,
            agentSurface: detailSurface,
            backTitle: String(localized: "Back to Agent"),
            onBack: { shellRoute = nil })
        // A pushed screen takes the stack's environment, not this detail's,
        // and the Console sets Back inside the stack: without this the
        // terminal's header drew no Back, where a Terminals-tab push draws
        // one, and only the edge swipe returned to the Agent.
        .environment(\.showsDetailBackButton, isPushedOverList)
        // A pushed destination takes the stack's environment rather than the
        // Agent detail's. Read the system bar again so this Shell uses the
        // same side controls as one opened from the Terminals list.
        .readsVerticalToolbar()
    }

    /// Open Terminal routes back to the tab this detail already created;
    /// `fresh` (the drawer's New Terminal) asks for another one, unless the
    /// last creation has not reached the inventory yet, in which case it is
    /// still the retry path and must not create a duplicate. A created tab
    /// closed since is forgotten, and Open Terminal goes where it would have
    /// without it.
    private func createWorkspaceTerminal(fresh: Bool = false) {
        guard !isResolvingTerminal, let request = agent.shellTerminalCreationRequest else { return }
        notificationRouter?.userNavigated(in: agent.id)
        if createdTerminal.resolve(in: console.terminals, hostID: agent.hostID) != nil, fresh {
            createdTerminal.forget()
        }
        isResolvingTerminal = true
        Task { @MainActor in
            defer { isResolvingTerminal = false }
            do {
                if createdTerminal.identity != nil {
                    await console.refreshTerminalInventory(on: agent.hostID)
                    if createdTerminal.resolve(in: console.terminals, hostID: agent.hostID) == nil,
                        createdTerminal.identity == nil, !fresh, let shell = workspaceShells.first
                    {
                        if workspaceShells.count > 1 {
                            isChoosingTerminal = true
                        } else if isVisible() {
                            showWorkspaceTerminal(shell)
                        }
                        return
                    }
                }
                if createdTerminal.identity == nil {
                    createdTerminal.created(try await console.createShellTerminal(request, on: agent.hostID))
                }
                if let identity = createdTerminal.identity,
                    createdTerminal.resolve(in: console.terminals, hostID: agent.hostID) == nil
                {
                    _ = await console.waitForTerminal(identity, on: agent.hostID)
                }
                guard let target = createdTerminal.resolve(in: console.terminals, hostID: agent.hostID) else {
                    keyboardHandoff.cancelShellTerminal()
                    terminalOpenFailure = String(localized: "The terminal was created, but its Workspace hasn't refreshed yet. Try Open Terminal again to refresh it.")
                    return
                }
                // The user may have left or switched Agents while the new
                // tab waited to list; the next shell must not take the
                // keyboard this one was handed.
                guard isVisible() else {
                    keyboardHandoff.cancelShellTerminal()
                    return
                }
                showWorkspaceTerminal(target)
            } catch {
                keyboardHandoff.cancelShellTerminal()
                terminalOpenFailure = AgentOpenTerminalStore.presentation(for: error).message
            }
        }
    }
}

/// Follows what the detail tells the focus coordinator, from a body of its
/// own.
///
/// The state looks its Agent up among all of them. Read in the detail's
/// body it re-evaluated the detail, and the surface the detail builds, with
/// every Agent's status change.
private struct AgentFocusFeed: ViewModifier {
    let mount: AgentDetailMount
    let activity: AppActivityCoordinator
    let state: @MainActor () -> AgentFocusCoordinator.ViewingState
    let update: @MainActor () -> Void

    func body(content: Content) -> some View {
        let _ = mount.bind(activity: activity, state: state, onUpdate: update)
        content.onChange(of: state()) { update() }
    }
}

/// Open Terminal's choice among the Workspace's Shell Terminals, in a body of
/// its own for the reason `AgentFocusFeed` has one: the choices are read from
/// the Console's terminals, which change with every Agent's status.
private struct AgentTerminalChoice: ViewModifier {
    @Binding var isPresented: Bool
    let shells: @MainActor () -> [ConsoleTerminal]
    let offersNewTerminal: @MainActor () -> Bool
    let show: @MainActor (ConsoleTerminal) -> Void
    let create: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Open Terminal", isPresented: $isPresented, titleVisibility: .visible) {
            ForEach(shells()) { @Sendable target in
                Button(target.displayTitle + " · " + (target.tabLabel ?? String(localized: "Terminal"))) {
                    show(target)
                }
            }
            if offersNewTerminal() {
                Button("New Terminal") { create() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// What the detail hands Chat from the detail and Console; see `KeyedContent`.
struct AgentChatSurfaceKey: Equatable, Sendable {
    let agent: ConsoleAgent
    let program: ChatProgram
    let hosts: [Host]
    let sessionID: ObjectIdentifier
    let showsChatSurface: Bool
    let isOpeningTerminal: Bool
    let offersChanges: Bool
    let offersFiles: Bool
    let isPushedOverList: Bool
    let terminals: [ConsoleTerminal]?
    let selectedPaneID: String?
    let offersNewTerminal: Bool
    let isCreatingTerminal: Bool
    let canOpenTerminal: Bool

    @MainActor
    init(
        agent: ConsoleAgent,
        program: ChatProgram,
        hosts: [Host],
        sessionID: ObjectIdentifier,
        showsChatSurface: Bool,
        isOpeningTerminal: Bool,
        offersChanges: Bool,
        offersFiles: Bool,
        isPushedOverList: Bool,
        drawer: WorkspaceTerminalDrawer?,
        canOpenTerminal: Bool
    ) {
        self.agent = agent
        self.program = program
        self.hosts = hosts
        self.sessionID = sessionID
        self.showsChatSurface = showsChatSurface
        self.isOpeningTerminal = isOpeningTerminal
        self.offersChanges = offersChanges
        self.offersFiles = offersFiles
        self.isPushedOverList = isPushedOverList
        terminals = drawer?.terminals
        selectedPaneID = drawer?.selectedPaneID
        offersNewTerminal = drawer?.onNewTerminal != nil
        isCreatingTerminal = drawer?.isCreatingTerminal ?? false
        self.canOpenTerminal = canOpenTerminal
    }
}

/// The Shell Terminal tab an Agent detail created for Open Terminal, which
/// Open Terminal goes back to rather than create another, until the
/// inventory shows it closed. Before the inventory first lists it, its
/// absence is the inventory not having caught up.
struct CreatedWorkspaceTerminal: Equatable {
    private(set) var identity: ShellTerminalIdentity?
    private(set) var wasListed = false

    mutating func created(_ identity: ShellTerminalIdentity) {
        self.identity = identity
        wasListed = false
    }

    mutating func forget() {
        identity = nil
        wasListed = false
    }

    /// The created tab as `inventory` lists it. One listed before that no
    /// longer is was closed, and is forgotten.
    mutating func resolve(in inventory: [ConsoleTerminal], hostID: Host.ID) -> ConsoleTerminal? {
        guard let identity else { return nil }
        if let target = inventory.first(where: { $0.hostID == hostID && $0.terminalID == identity.terminalID }) {
            wasListed = true
            return target
        }
        if wasListed { forget() }
        return nil
    }
}

/// A terminal is identified by its pane; the snapshot stands in while the
/// inventory no longer lists it.
struct WorkspaceTerminalRoute: Hashable {
    let terminal: ConsoleTerminal

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.terminal.id == rhs.terminal.id }
    func hash(into hasher: inout Hasher) { hasher.combine(terminal.id) }
}

/// The Shell Terminal pushed over one Agent's detail, held by the Console.
struct AgentShellRoute: Equatable {
    let agentID: ConsoleAgent.ID
    let route: WorkspaceTerminalRoute
}

private final class AgentDetailRetentionHolder {}

/// Whether the detail is mounted on stage, for the focus state.
///
/// A push can appear the detail, disappear it and appear it again within one
/// frame, or on iPhone send a spurious `onDisappear` ~70 ms after appearing
/// with no matching `onAppear` (freezing SwiftUI's `.onChange`) and none on
/// the real Back. Tracking the router's `isVisible()` and `@Observable` focus
/// inputs here keeps focus and viewer state alive until the detail really leaves.
@MainActor
@Observable
final class AgentDetailMount {
    private struct PendingExit {
        let isVisible: () -> Bool
        let onExit: () -> Void
    }

    private(set) var hasAppeared = false
    @ObservationIgnored private var stageExit: Task<Void, Never>?
    @ObservationIgnored private var pendingExit: PendingExit?
    @ObservationIgnored private var observationGeneration: UInt64 = 0
    @ObservationIgnored private var activity: AppActivityCoordinator?
    @ObservationIgnored private var currentState: (() -> AgentFocusCoordinator.ViewingState)?
    @ObservationIgnored private var currentOnUpdate: (() -> Void)?

    /// Refreshes what a detail on stage observes from its latest body. The
    /// closures capture the detail, whose state owns this mount, so they are
    /// held only between `appear` and the exit: a detail that has left is
    /// evaluated again while it is hidden, and must not take them back.
    func bind(
        activity: AppActivityCoordinator,
        state: @escaping () -> AgentFocusCoordinator.ViewingState,
        onUpdate: @escaping () -> Void
    ) {
        guard hasAppeared else { return }
        self.activity = activity
        currentState = state
        currentOnUpdate = onUpdate
    }

    func appear(
        activity: AppActivityCoordinator,
        state: @escaping () -> AgentFocusCoordinator.ViewingState,
        onUpdate: @escaping () -> Void
    ) {
        stageExit?.cancel()
        stageExit = nil
        pendingExit = nil
        self.activity = activity
        currentState = state
        currentOnUpdate = onUpdate
        hasAppeared = true
        observationGeneration &+= 1
        track(generation: observationGeneration)
    }

    func scheduleExit(
        isVisible: @escaping () -> Bool,
        onExit: @escaping () -> Void
    ) {
        stageExit?.cancel()
        stageExit = nil
        if !isVisible() {
            pendingExit = nil
            disappear()
            onExit()
            return
        }
        pendingExit = PendingExit(isVisible: isVisible, onExit: onExit)
        stageExit = ChatStageExit.watch(isOnStage: isVisible) { [weak self] in
            self?.completeExit()
        }
    }

    private func completeExit() {
        guard let exit = pendingExit else { return }
        pendingExit = nil
        disappear()
        exit.onExit()
    }

    private func disappear() {
        stageExit?.cancel()
        stageExit = nil
        observationGeneration &+= 1
        hasAppeared = false
        // Kept past the exit they and this mount hold each other, and with
        // them the detail's hold on its retained terminal, for good.
        activity = nil
        currentState = nil
        currentOnUpdate = nil
    }

    private func track(generation: UInt64) {
        guard hasAppeared, observationGeneration == generation, let currentState else { return }
        _ = withObservationTracking {
            _ = activity?.activationCount
            _ = pendingExit?.isVisible()
            return currentState()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hasAppeared, self.observationGeneration == generation else { return }
                if let pendingExit = self.pendingExit, !pendingExit.isVisible() {
                    self.completeExit()
                    return
                }
                self.currentOnUpdate?()
                self.track(generation: generation)
            }
        }
    }
}

@MainActor
enum AgentDetailHangContext {
    private static var activeOwner: UUID?

    static func set(_ place: String, owner: UUID) {
        activeOwner = owner
        HangContext.set(.detail, place)
    }

    static func clear(owner: UUID) {
        guard activeOwner == owner else { return }
        activeOwner = nil
        HangContext.set(.detail, nil)
    }
}

@MainActor
private final class AgentDetailAttachReference {
    var store: AgentAttachStore?
    /// Chat shows in the terminal's place; read by the Shell Terminal
    /// return, which must not rejoin an Attach nothing shows.
    var showsChat = false
    init(_ store: AgentAttachStore?) { self.store = store }
}
