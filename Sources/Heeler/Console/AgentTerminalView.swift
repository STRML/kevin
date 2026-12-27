import SwiftUI
import UIKit

/// Stable in-process seam for exercising Agent-detail behavior without relying
/// on hosted SwiftUI accessibility. iOS 26 does not materialize those elements
/// without an assistive client; button wiring remains UI-test coverage.
@MainActor
final class AgentTerminalInteractionProbe {
    private var switchAgentAction: ((ConsoleAgent.ID) -> Void)?
    private var selectInputModeAction: ((AgentInputMode) -> Void)?
    private var sendQuickKeyAction: ((AgentQuickKey) -> Void)?
    private var toggleDirectKeyboardAction: (() -> Void)?
    private var switchDirectKeyboardAction: (() -> Void)?
    private var jumpOlderAction: (() -> Void)?
    private var jumpNewerAction: (() -> Void)?
    private var stopAgentAction: (() -> Void)?
    private(set) var directInputChromeMountCount = 0

    var isConnected: Bool { selectInputModeAction != nil }

    @discardableResult
    func selectInputMode(_ mode: AgentInputMode) -> Bool {
        guard let selectInputModeAction else { return false }
        selectInputModeAction(mode)
        return true
    }

    @discardableResult
    func sendQuickKey(_ key: AgentQuickKey) -> Bool {
        guard let sendQuickKeyAction else { return false }
        sendQuickKeyAction(key)
        return true
    }

    @discardableResult
    func toggleDirectKeyboard() -> Bool {
        guard let toggleDirectKeyboardAction else { return false }
        toggleDirectKeyboardAction()
        return true
    }

    @discardableResult
    func switchDirectKeyboard() -> Bool {
        guard let switchDirectKeyboardAction else { return false }
        switchDirectKeyboardAction()
        return true
    }

    @discardableResult
    func jumpOlderMessage() -> Bool {
        guard let jumpOlderAction else { return false }
        jumpOlderAction()
        return true
    }

    @discardableResult
    func jumpNewerMessage() -> Bool {
        guard let jumpNewerAction else { return false }
        jumpNewerAction()
        return true
    }

    /// Viewport frames delivered to the jump controller through Agent detail's
    /// production `onViewportTextChanged` seam.
    private(set) var messageJumpViewportFrames: [String] = []

    /// Latest frame retained by ``AgentMessageJumpWiring`` after a viewport
    /// delivery — proves the production path reached the wiring, not only a
    /// probe tap beside it.
    private var messageJumpLastViewportFrame: (() -> String?)?

    var lastMessageJumpViewportFrame: String? {
        messageJumpLastViewportFrame?()
    }

    @discardableResult
    func switchAgent(_ id: ConsoleAgent.ID) -> Bool {
        guard let switchAgentAction else { return false }
        switchAgentAction(id)
        return true
    }

    /// The Composer's Stop, as its button runs it.
    @discardableResult
    func stopAgent() -> Bool {
        guard let stopAgentAction else { return false }
        stopAgentAction()
        return true
    }

    fileprivate func connect(
        selectInputMode: @escaping (AgentInputMode) -> Void,
        switchAgent: @escaping (ConsoleAgent.ID) -> Void,
        stopAgent: @escaping () -> Void
    ) {
        selectInputModeAction = selectInputMode
        switchAgentAction = switchAgent
        stopAgentAction = stopAgent
    }

    fileprivate func connectMessageJump(
        jumpOlder: @escaping () -> Void,
        jumpNewer: @escaping () -> Void,
        lastViewportFrame: @escaping () -> String?
    ) {
        jumpOlderAction = jumpOlder
        jumpNewerAction = jumpNewer
        messageJumpLastViewportFrame = lastViewportFrame
    }

    fileprivate func messageJumpDidReceiveViewportText(_ text: String) {
        messageJumpViewportFrames.append(text)
    }

    fileprivate func directInputChromeDidAppear(
        sendQuickKey: @escaping (AgentQuickKey) -> Void,
        toggleDirectKeyboard: @escaping () -> Void,
        switchDirectKeyboard: (() -> Void)?
    ) {
        directInputChromeMountCount += 1
        sendQuickKeyAction = sendQuickKey
        toggleDirectKeyboardAction = toggleDirectKeyboard
        switchDirectKeyboardAction = switchDirectKeyboard
    }

    fileprivate func disconnect() {
        selectInputModeAction = nil
        switchAgentAction = nil
        stopAgentAction = nil
        sendQuickKeyAction = nil
        toggleDirectKeyboardAction = nil
        switchDirectKeyboardAction = nil
        jumpOlderAction = nil
        jumpNewerAction = nil
        messageJumpLastViewportFrame = nil
        messageJumpViewportFrames = []
        directInputChromeMountCount = 0
    }

    fileprivate func directInputChromeDidDisappear() {
        directInputChromeMountCount = max(0, directInputChromeMountCount - 1)
        guard directInputChromeMountCount == 0 else { return }
        sendQuickKeyAction = nil
        toggleDirectKeyboardAction = nil
        switchDirectKeyboardAction = nil
    }

    fileprivate func updateSwitchDirectKeyboard(_ action: (() -> Void)?) {
        guard directInputChromeMountCount > 0 else { return }
        switchDirectKeyboardAction = action
    }
}

@MainActor
private final class WeakAgentTerminalInteractionProbe {
    weak var value: AgentTerminalInteractionProbe?

    init(_ value: AgentTerminalInteractionProbe) {
        self.value = value
    }
}

/// The live Ghostty surface used by Agent detail. Composer mode keeps the
/// terminal display-only and routes authored text through the local draft;
/// Direct Input (ADR 0016) enables Ghostty local input so the system keyboard
/// types the live Attach PTY while the Composer card stays hidden.
struct AgentTerminalView: View {
    let agent: ConsoleAgent
    private let console: ConsoleStore
    private let terminal: TerminalSettings
    private let inputMode: AgentInputModeSettings
    /// The Host catalog. The new-agent sheet keeps its Host picker for the
    /// Console's own entry point even though this screen pre-selects one, and
    /// Worktree Details reads this Agent's Host's herdr session from it.
    private let hosts: [Host]
    private let activity: AppActivityCoordinator
    /// Keeps the keyboard up across the terminal rebuild an Agent switch
    /// forces; owned by the Console so it survives that rebuild.
    private let keyboardHandoff: TerminalKeyboardHandoff
    /// False for the placeholder Agent detail builds before its retained
    /// terminal is prepared; see `AgentComposerView.inheritsKeyboardHandoff`.
    private let inheritsKeyboardHandoff: Bool
    /// How much of the bottom edge the keyboard covers. Console-owned for the
    /// same reason as the handoff: a switch that inherits a raised keyboard
    /// must lay the terminal out at the right height on its first frame.
    private let keyboardInset: TerminalKeyboardInset
    /// Router truth used to distinguish a real navigation from SwiftUI's
    /// same-screen disappear/appear churn.
    private let isOnStage: () -> Bool
    /// Whether this screen's presentations gate the window's keyboard
    /// commands; defaults to `isOnStage`.
    private let isCommandOnStage: () -> Bool
    /// Opens another Agent from the terminal's switcher strip. The owner moves
    /// the selection, exactly as a tap in the Agent list would.
    private let onSwitch: (ConsoleAgent.ID) -> Void
    /// Leaves the screen after a confirmed close. A callback rather than
    /// `dismiss`: as a split view's detail root this view has nothing to
    /// dismiss — the owner clears the sidebar selection instead, which also
    /// pops the collapsed stack on iPhone.
    private let onClosed: () -> Void
    private let canOpenTerminal: Bool
    private let isOpeningTerminal: Bool
    private let openTerminal: () -> Void
    /// Opens Changes in place of this screen; nil hides the menu entry.
    private let showChanges: (() -> Void)?
    /// Opens Files over this screen; nil hides the menu entry.
    private let showFiles: (() -> Void)?
    /// Opens Changes for a Worktree directory after its sheet has dismissed.
    private let showWorktreeChanges: ((String) -> Void)?
    /// Swaps this screen for Chat in place; nil for an Agent without Chat,
    /// which hides the switcher button and the menu entry.
    private let showChat: (() -> Void)?
    private let session: AgentComposerSession
    private var composer: AgentComposerStore { session.composer }
    private let interactionProbe: WeakAgentTerminalInteractionProbe?
    private let retainedSurface: TerminalSurfaceRetention?
    /// Called with whether the next screen takes the keyboard over, so the
    /// retained surface knows not to dismiss it on the way out.
    private let onRetainDeparture: ((_ keepingKeyboard: Bool) -> Void)?
    /// Edge-docked Workspace navigation; nil where the detail cannot route
    /// to other terminals.
    private let workspaceDrawer: WorkspaceTerminalDrawer?
    /// Which other Agents' screens open on Chat rather than their terminal,
    /// and where a departure for one waits for the keyboard to go down; nil
    /// counts every Agent as opening on its terminal. See `leave(_:)`.
    private let chatDepartures: AgentChatDepartures<AgentDeparture>?

    /// Another Agent's screen this one leaves for: one picked in the switcher
    /// strip or started from the new-agent sheet, or an Agent row picked in
    /// the Workspace drawer.
    enum AgentDeparture: Equatable {
        case switched(ConsoleAgent.ID)
        case drawer(ConsoleTerminal, agentID: ConsoleAgent.ID)

        var agentID: ConsoleAgent.ID {
            switch self {
            case .switched(let id), .drawer(_, agentID: let id): id
            }
        }
    }

    /// Bumped to put the Composer's keyboard away.
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()
    @State private var composerKeyboardDismissRequest = 0
    /// Follows the Agent's own session file for the usage strip (#325),
    /// retained on `ConsoleStore` across view switches so returning to an omp
    /// session resumes from its last offset instead of re-reading from byte 0.
    private var sessionUsage: AgentSessionUsageStore {
        console.sessionUsageStore(for: agent.id)
    }
    @State private var attach: AgentAttachStore

    /// Nil for agent kinds without a skills source catalog.
    @State private var skillsStore: SkillsPaneStore?
    @State private var keyboardControl = TerminalKeyboardControl()
    @State private var clickConfirmation = TerminalClickConfirmation()
    @State private var messageJump: AgentMessageJumpWiring
    @State private var composerKeyboardPresentation: AgentComposerKeyboardPresentation = .hidden
    /// Keeps Composer mounted while its visible system keyboard moves to the
    /// terminal. Direct Input becomes the rendered mode only after the
    /// terminal confirms first-responder ownership.
    @State private var composerToDirectHandoffID: UUID?
    /// Keeps Direct Input active while the newly mounted Composer takes over
    /// its visible software keyboard.
    @State private var directToComposerHandoffID: UUID?
    /// This view's handoff after the destination responder has accepted it but
    /// before that responder's own keyboard frame settles. The inset is shared
    /// by the Console, so ownership must never be inferred from its active ID.
    @State private var settlingKeyboardHandoffID: UUID?
    /// Direct Input's tools dock, separate from Composer focus presentation.
    @State private var usesDirectToolsKeyboard = false
    /// Keeps reverse-handoff preloading from adopting Composer's taller layout
    /// before Composer actually owns keyboard input.
    @State private var directInputChromeHeight: CGFloat?
    /// Holds `.system` presentation across the Tools→iOS coalesce window so
    /// the terminal does not expand then shrink while UIKit re-shows the
    /// software keyboard. Cleared once `keyboardInset.height` becomes positive
    /// (or on resign / mode change). Never set for bare first-responder /
    /// hardware.
    @State private var expectsDirectSystemKeyboard = false
    /// Survives same-screen terminal replacement so a raised Direct Input
    /// keyboard is reclaimed without raising one that was down.
    @State private var directKeyboardIntent = DirectInputKeyboardIntent()
    @State private var sharedModals = AgentSurfaceModalState()
    @State private var isConfirmingClose = false
    @State private var closeRequest = AgentCloseRequest.closeAgent
    @State private var isShowingWorktree = false
    @State private var worktreeStore: WorktreeDetailStore?
    @State private var worktreeChangesHandoff = WorktreeChangesHandoff()
    @State private var attachLinksOrigin: AttachLinksOrigin?
    @State private var previewedMedia: TerminalHostMediaPreview?
    @State private var previewedVideoFile: HostFilePreview?
    @State private var mediaPreviewPace = HostFilePace()
    @State private var reconnectGrace = ReconnectVisibilityGrace()
    @State private var reconnectSnapshot: UIView?
    @State private var terminalSnapshotHost = TerminalSnapshotHostBox()
    @State private var hasRenderedLiveFrame = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.themeAppearance) private var themeAppearance
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.portPreviewOpener) private var portPreview
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The scene root's window, known before this screen first renders.
    @Environment(\.sceneWindow) private var sceneWindow
    @Environment(\.detailCrossfade) private var detailCrossfade
    @Environment(\.consoleHostFilter) private var hostFilter
    @Environment(\.revealDetailSidebar) private var revealDetailSidebar
    @Environment(\.talkToAgent) private var talkToAgent
    @Environment(\.showsDetailBackButton) private var showsBackButton
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    /// Whether the back header is out, or folded into its one button.
    /// Folded until the user shows it, so it covers no output by default,
    /// then remembered across Agents as a reading preference.
    @AppStorage("agent.back-header-expanded") private var isBackHeaderExpanded = false
    /// The Workspace drawer's panel, while the back header's menu owns it.
    @State private var isHeaderDrawerOpen = false
    /// Where a terminal that keeps its own size, a Rex Agent's, shows the
    /// notice that another device set it (ADR 0053): away from where the
    /// output ends.
    @State private var sizeNoticeEdge: VerticalEdge = .top
    /// Where the message-jump buttons sit, for the drawer handle to clear.
    @State private var messageJumpFrame: CGRect?
    /// Where the Attach Links button sits, for the drawer handle to clear.
    @State private var attachLinksFrame: CGRect?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// This view's own window, for hosts without a scene root.
    @State private var mountedWindow = WindowReference()
    @Environment(\.detailTopChromeInset) private var topChromeInset
    @Environment(\.detailBarRow) private var barRow
    @Environment(\.portraitCoverHeaderFrame) private var portraitCoverHeaderFrame
    @Environment(\.isDuoInnerPortrait) private var isDuoInnerPortrait
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    @State private var nextPillMaxX: CGFloat? = nil
    @Environment(\.noteUserTyping) private var noteUserTyping
    @Environment(\.detailSurfaceEdges) private var surfaceEdges
    /// The window's own controls over this screen's top-leading corner, on
    /// a windowed iPad; see `onWindowControlsHeightChange`.
    @State private var windowControlsHeight: CGFloat = 0
    /// Nil outside a scene root, where this screen always holds its Host's
    /// terminal channel.
    @Environment(\.agentSceneRouting) private var sceneRouting

    private var isDirectInput: Bool { inputMode.isDirect }

    /// The status bar height of the window this terminal is in. Another
    /// window's inset is wrong under Stage Manager, where windows sit at
    /// different distances from the status bar.
    private var statusBarInset: CGFloat {
        (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.top ?? 0
    }

    init(
        agent: ConsoleAgent,
        console: ConsoleStore,
        terminal: TerminalSettings,
        inputMode: AgentInputModeSettings,
        hosts: [Host],
        activity: AppActivityCoordinator,
        keyboardHandoff: TerminalKeyboardHandoff,
        keyboardInset: TerminalKeyboardInset,
        isOnStage: @escaping () -> Bool,
        isCommandOnStage: (() -> Bool)? = nil,
        onSwitch: @escaping (ConsoleAgent.ID) -> Void,
        onClosed: @escaping () -> Void,
        canOpenTerminal: Bool = false,
        isOpeningTerminal: Bool = false,
        openTerminal: @escaping () -> Void = {},
        showChanges: (() -> Void)? = nil,
        showFiles: (() -> Void)? = nil,
        showWorktreeChanges: ((String) -> Void)? = nil,
        showChat: (() -> Void)? = nil,
        session: AgentComposerSession,
        attachStore: AgentAttachStore? = nil,
        retainedSurface: TerminalSurfaceRetention? = nil,
        onRetainDeparture: ((_ keepingKeyboard: Bool) -> Void)? = nil,
        workspaceDrawer: WorkspaceTerminalDrawer? = nil,
        chatDepartures: AgentChatDepartures<AgentDeparture>? = nil,
        inheritsKeyboardHandoff: Bool = true,
        interactionProbe: AgentTerminalInteractionProbe? = nil
    ) {
        self.agent = agent
        self.console = console
        self.terminal = terminal
        self.inputMode = inputMode
        self.hosts = hosts
        self.activity = activity
        self.keyboardHandoff = keyboardHandoff
        self.inheritsKeyboardHandoff = inheritsKeyboardHandoff
        self.keyboardInset = keyboardInset
        _usesDirectToolsKeyboard = State(
            initialValue: inputMode.isDirect && keyboardHandoff.mode(for: agent.id) == .controls)
        self.isOnStage = isOnStage
        self.isCommandOnStage = isCommandOnStage ?? isOnStage
        self.onSwitch = onSwitch
        self.onClosed = onClosed
        self.canOpenTerminal = canOpenTerminal
        self.isOpeningTerminal = isOpeningTerminal
        self.openTerminal = openTerminal
        self.showChanges = showChanges
        self.showFiles = showFiles
        self.showWorktreeChanges = showWorktreeChanges
        self.showChat = showChat
        self.session = session
        self.interactionProbe = interactionProbe.map(WeakAgentTerminalInteractionProbe.init)
        self.retainedSurface = retainedSurface
        self.onRetainDeparture = onRetainDeparture
        self.workspaceDrawer = workspaceDrawer
        self.chatDepartures = chatDepartures
        _attach = State(
            initialValue: attachStore ?? AgentAttachStore(
                target: agent.agent.paneID,
                paneTitle: Self.displayTitle(for: agent),
                transportGeneration: console.hostConnectionGenerations[agent.hostID],
                isOnStage: isOnStage,
                runTerminal: console.terminalRunner(for: agent.hostID, keepingTo: session.corePin)
            ) {
                try await console.closePane(agent.agent.paneID, on: agent.hostID, keepingTo: session.corePin)
            })
        _skillsStore = State(initialValue: Self.makeSkillsStore(for: agent, console: console))
        _messageJump = State(
            initialValue: AgentMessageJumpWiring(
                profile: .forAgentKind(agent.agent.kind)))
    }

    /// What every Skills entry here reads: nil hides them, the Keys keyboard's
    /// tab included. Read here because this Host's platform may be unknown when
    /// the store is made.
    private var skills: SkillsPaneStore? {
        console.capabilities(for: agent.hostID).readsProjects ? skillsStore : nil
    }

    /// The Skills pane's store, or nil when this agent's kind has no skills
    /// source catalog. Captures its context once, on purpose: the project
    /// root is `skillsProjectRoot` when the store is made, never the pane's
    /// live foreground cwd.
    /// `include` narrows what the store lists.
    static func makeSkillsStore(
        for agent: ConsoleAgent, console: ConsoleStore,
        include: @escaping (AgentSkill) -> Bool = { _ in true }
    ) -> SkillsPaneStore? {
        guard let kind = SupportedAgentKind(rawValue: agent.agent.kind) else { return nil }
        let sources = SkillSourceCatalog.sources(for: kind)
        guard !sources.isEmpty else { return nil }
        let projectRoot = agent.skillsProjectRoot
        return SkillsPaneStore(
            commandPrefixes: sources.map(\.commandPrefix), include: include
        ) { [console] forceRefresh in
            try await console.fetchSkills(
                kind: kind,
                projectRoot: projectRoot,
                on: agent.hostID,
                forceRefresh: forceRefresh)
        }
    }

    /// Follows the Agent's session file for the usage strip (#325).
    ///
    /// The interval is deliberately unhurried: the figures are a running total
    /// a reader glances at, not a live meter, and every refresh costs a round
    /// trip. An Agent with no session file on the Host clears the strip and
    /// stops, so nothing polls for a figure that cannot arrive.
    private struct SessionUsageFollowKey: Equatable {
        let agentID: ConsoleAgent.ID
        let kind: String
        let path: String?
        let isActive: Bool
        let isConnected: Bool
    }

    private var sessionUsageFollowKey: SessionUsageFollowKey {
        SessionUsageFollowKey(
            agentID: agent.id,
            kind: agent.agent.kind,
            path: agent.sessionFilePath,
            isActive: agent.agent.status == .working || agent.agent.status == .blocked,
            isConnected: console.hostStatuses[agent.hostID] == .connected)
    }

    private func followSessionUsage() async {
        let path: String?
        if let direct = agent.sessionFilePath {
            path = direct
        } else {
            path = await console.resolveOMPSessionFilePath(for: agent)
        }
        guard !Task.isCancelled else { return }
        guard let path else {
            sessionUsage.clear()
            return
        }
        let isActive = agent.agent.status == .working || agent.agent.status == .blocked
        let read = console.sessionFileReader(for: agent.hostID)
        let summarize = console.sessionUsageSummarizer(for: agent.hostID)
        let resolveContextWindow = console.modelContextWindowResolver(for: agent.hostID)
        var catchUpDelayMs: UInt64 = 100
        while !Task.isCancelled {
            await sessionUsage.refresh(
                path: path,
                read: read,
                summarize: summarize,
                resolveContextWindow: resolveContextWindow)
            if sessionUsage.fileIsMissing || (!isActive && sessionUsage.isCaughtUp) {
                return
            }
            do {
                if sessionUsage.isCaughtUp {
                    catchUpDelayMs = 100
                    try await Task.sleep(for: .seconds(Self.sessionUsageInterval))
                } else {
                    try await Task.sleep(for: .milliseconds(catchUpDelayMs))
                    catchUpDelayMs = min(catchUpDelayMs * 2, UInt64(Self.sessionUsageInterval * 1000))
                }
            } catch {
                return
            }
        }
    }

    private static let sessionUsageInterval: Double = 5
    /// The terminal surface's own space, which its edge controls report in.
    private static let surfaceSpace = "agent-terminal-surface"

    private var terminalScreen: TerminalScreenView {
        var screen = TerminalScreenView(feed: attach.terminalFeed)
        if agent.backend == .cmux, let session = attach.input.readySession {
            screen.dialogSource = TerminalDialogSource(session: session, frame: {
                guard isOnStage(), attach.terminalStatus == .live, attach.input.isEnabled,
                      attach.input.readySession == session else { return nil }
                return console.terminalDialogFrame(for: agent)
            }, focusInput: {
                if !isDirectInput { applyInputMode(.direct) }
                showDirectSystemKeyboard()
                keyboardControl.requestKeyboard()
            })
        }
        screen.inputController = attach.input
        screen.retention = retainedSurface
        #if DEBUG
        screen.onSurfaceAttached = {
            attach.terminalSurfaceDidAttach()
        }
        #endif
        screen.onSizeChanged = { cols, rows in
            attach.viewDidResize(cols: cols, rows: rows)
        }
        screen.canDeliverSizeReport = { attach.canAcceptResize }
        screen.onViewportTextChanged = { [noticeEdge = $sizeNoticeEdge, agentID = agent.id] text in
            attach.viewportTextDidChange(text)
            messageJump.deliverViewportText(text)
            interactionProbe?.value?.messageJumpDidReceiveViewportText(text)
            let edge = TerminalSizeNotice.edge(forViewport: text)
            if edge != noticeEdge.wrappedValue { noticeEdge.wrappedValue = edge }
            if let reading = TerminalStatusUsage.parse(viewportText: text) {
                console.noteTerminalStatusUsage(reading, for: agentID)
            }
        }
        screen.onSend = { keystrokes in
            noteUserTyping?()
            attach.send(keystrokes)
        }
        screen.onScroll = { sequence, rows in
            attach.scroll(sequence, rows: rows)
        }
        screen.onScrollDragBegan = { attach.beginScrollDrag() }
        screen.onPaste = { text, bracketed in
            attach.requestPaste(text, bracketedPaste: bracketed)
        }
        if console.capabilities(for: agent.hostID).uploads {
            let hostID = agent.hostID
            let paneID = agent.agent.paneID
            let corePin = session.corePin
            screen.onPasteMedia = { [console, attach] attachment in
                console.pasteAttachmentIntoTerminal(
                    attachment, paneID: paneID, on: hostID, keepingTo: corePin,
                    pastePath: { attach.requestPaste($0, bracketedPaste: false) })
            }
        }
        screen.keyboardControl = keyboardControl
        screen.clickConfirmation = clickConfirmation
        screen.scrollControl = messageJump.scrollControl
        // Agent input is natural-language authored text in both Composer and
        // Direct Input. Matching the Composer's sentence case lets UIKit
        // retain one Apple keyboard context across the responder transfer
        // (only the Composer autocorrects); Shell terminals keep the
        // command-oriented defaults.
        screen.textInputStyle = .naturalLanguage
        screen.initialKeyboardMode = usesDirectToolsKeyboard ? .controls : .text
        // Keep the destination terminal enabled until Composer-to-Direct has
        // fully settled. The reverse handoff must disable this outgoing
        // terminal as soon as Composer accepts first responder.
        // Recovery gates what reaches the Host in the input controller. It
        // must not touch first responder: a slow reply cannot take the keyboard.
        screen.isLocalInputEnabled = isDirectInput || composerToDirectHandoffID != nil
        screen.isRemoteScrollEnabled = attach.input.isEnabled && attach.terminalStatus == .live
        screen.claimsKeyboard = {
            [
                keyboardHandoff,
                inheritsKeyboardHandoff,
                agent,
                inputMode,
                directKeyboardIntent,
                composerToDirectHandoffID,
                keyboardInset,
                usesDirectToolsKeyboard,
            ] in
            if composerToDirectHandoffID != nil {
                return directKeyboardIntent.wantsKeyboard
            }
            guard inputMode.isDirect else { return false }
            // The shared inset can still be paused by the outgoing Agent.
            // Adopt this surface's mode before UIKit sends its first frame.
            if usesDirectToolsKeyboard {
                keyboardInset.pauseHeightCapture()
            } else {
                keyboardInset.resumeHeightCapture()
            }
            // A placeholder build leaves the one-shot for the real screen.
            guard inheritsKeyboardHandoff else { return directKeyboardIntent.wantsKeyboard }
            // An iPad tools dock stands without a responder; the token is
            // still consumed so it cannot raise a later surface.
            if usesDirectToolsKeyboard, TerminalKeyboardMode.controlsReleaseFirstResponder {
                _ = keyboardHandoff.consume(agent.id)
                return false
            }
            if keyboardHandoff.consume(agent.id) {
                directKeyboardIntent.setWantsKeyboard(true)
                return true
            }
            // No handoff, but a hardware keyboard: the terminal opens taking
            // its keys, as the keyboard button would leave it.
            if keyboardHandoff.opensFocused {
                directKeyboardIntent.setWantsKeyboard(true)
                return true
            }
            // Same-screen pipeline replacement: reclaim only while Direct
            // Input still owns raised intent. Cold persisted Direct stays down.
            return directKeyboardIntent.wantsKeyboard
        }
        screen.keyboardHandoffID = composerToDirectHandoffID
        screen.isKeyboardHandoffCurrent = { id in
            isOnStage()
                && keyboardInset.activeResponderHandoffID == id
                && composerToDirectHandoffID == id
        }
        screen.onKeyboardHandoffResult = { id, succeeded in
            guard composerToDirectHandoffID == id else { return }
            if succeeded {
                settlingKeyboardHandoffID = id
                // The terminal that accepted is the one the request was
                // delivered to; its leash starts with the request.
                keyboardInset.acceptResponderHandoff(
                    id, destinationTimeout: HeelerTerminalView.keyboardTransitionFallbackDelay)
                applyInputMode(.direct, preservingKeyboardHandoff: true)
            } else {
                cancelKeyboardHandoff(id)
            }
        }
        screen.onKeyboardHandoffEnded = { id, outcome in
            switch outcome {
            case .settled, .timedOut:
                endKeyboardHandoff(id)
            case .cancelled:
                cancelKeyboardHandoff(id)
            }
        }
        screen.theme = terminal.themes.terminalTheme(for: themeAppearance)
        screen.displayColors = terminal.themes.colors(for: themeAppearance)
        screen.fontSize = terminal.zoom.fontSize
        screen.hostColumnCap = attach.hostColumnCap
        screen.fontFamily = terminal.fonts.familyName
        screen.onFontSizeChanged = { fontSize in terminal.zoom.setFontSize(fontSize) }
        screen.onOpenHostMedia = { path in openHostMedia(at: path) }
        return screen
    }

    var body: some View {
        AgentDetailViewport(window: sceneWindow?.window ?? mountedWindow.window) {
            lifecycleSurface
        }
        // Keyboard avoidance is owned by `TerminalKeyboardInset`. The fixed
        // geometry reader must ignore UIKit's keyboard safe area itself;
        // otherwise replacing the system keyboard changes the proposal that
        // reaches Ghostty even when our explicit inset is unchanged.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        // Keyed on the path, not the Agent: herdr hands a pane a new session
        // file when the Agent starts a fresh session, and the loop must follow
        // it instead of re-reading a file nothing writes to any more.
        .task(id: sessionUsageFollowKey) { await followSessionUsage() }
        .task(id: "\(agent.hostID)-\(console.hostStatuses[agent.hostID] == .connected)") {
            await console.refreshIdleHeaderUsageIfConnected(for: agent.hostID)
            if console.hostStatuses[agent.hostID] == .connected, let skills {
                await skills.loadIfNeeded()
            }
        }
        .modifier(ConsoleTerminalCommandRegistration(
            agentID: agent.id,
            isFocused: keyboardControl.isFirstResponder,
            isPresenting: sharedModals.isPresenting
                || isConfirmingClose
                || isShowingWorktree
                || attachLinksOrigin != nil
                || attach.pendingPaste != nil
                || attach.pasteErrorMessage != nil
                || attach.attachLinkOpenFailure != nil
                || previewedMedia != nil
                || previewedVideoFile != nil,
            isOnStage: { @MainActor in isCommandOnStage() },
            toggleInputMode: { selectInputMode(inputMode.isDirect ? .composer : .direct) }))
        .task { composer.open() }
    }

    private var presentedSurface: some View {
        terminalSurface
        .modifier(AgentSurfaceSheetsModifier(
            modals: $sharedModals,
            agent: agent,
            console: console,
            terminal: terminal,
            hosts: hosts,
            session: session,
            skills: skills,
            onInsertSkill: { composer.insertIntoDraft($0.insertionText) },
            onSwitchAgent: { switchToAgent($0) },
            onDismissCloseFailure: { attach.close.dismissFailure() }))
        .sheet(isPresented: $isShowingWorktree, onDismiss: {
            worktreeChangesHandoff.openChangesAfterDismissal { directory in
                showWorktreeChanges?(directory)
            }
        }) {
            if let worktreeStore {
                WorktreeDetailView(
                    store: worktreeStore,
                    reportAfterLeaving: console.outcomeReporter(
                        on: agent.hostID, title: String(localized: "Couldn't Remove Worktree"))
                ) { _ in
                    isShowingWorktree = false
                }
                .modifier(ConsoleSheetPresentationModifier(
                    presentation: ConsoleSheetPresentation(
                        horizontalSizeClass: horizontalSizeClass)))
            }
        }
        .sheet(
            isPresented: Binding(
                get: { attach.pendingPaste != nil },
                set: { if !$0 { attach.cancelPaste() } })
        ) {
            pasteReviewSheet
        }
        .sheet(item: $previewedMedia) { item in
            TerminalHostImagePreviewSheet(
                item: item,
                loadImage: { path in
                    try await loadHostMediaData(at: path)
                },
                onDone: { previewedMedia = nil }
            )
            .presentationDetents([.large])
            .ignoresSafeArea()
        }
        .fullScreenCover(item: $previewedVideoFile) { preview in
            HostFilePreviewView(preview: preview)
                .onDisappear { preview.discard() }
        }
    }

    private var alertSurface: some View {
        presentedSurface
        .alert(
            "Paste Blocked",
            isPresented: Binding(
                get: { attach.pasteErrorMessage != nil },
                set: { if !$0 { attach.clearPasteError() } })
        ) {
            Button("OK", role: .cancel) {
                attach.clearPasteError()
            }
        } message: {
            Text(attach.pasteErrorMessage ?? "")
        }
        .alert(
            "Couldn't Open Link",
            isPresented: Binding(
                get: { attach.attachLinkOpenFailure != nil },
                set: { if !$0 { attach.dismissAttachLinkOpenFailure() } })
        ) {
            Button("Copy Link") {
                attach.copyFailedAttachLink {
                    UIPasteboard.general.string = $0
                }
            }
            Button("Cancel", role: .cancel) {
                attach.dismissAttachLinkOpenFailure()
            }
        } message: {
            Text(
                attach.attachLinkOpenFailure?.message
                    ?? String(localized: "This link couldn't be opened."))
        }
    }

    private var lifecycleSurface: some View {
        alertSurface
        .onChange(of: activity.activationCount, initial: true) { _, _ in
            handleActivation()
        }
        .onChange(of: console.hostConnectionGenerations[agent.hostID]) { _, generation in
            mediaPreviewPace.reset()
            armDirectKeyboardClaimIfNeeded()
            attach.transportGenerationDidChange(generation)
        }
        // Paired with the leave below: SwiftUI hands out onDisappear for
        // removals the user never made, and the state that comes back is the
        // one that left. Rejoining is what makes that survivable — and both
        // calls must stay synchronous, because the spurious pair can land in
        // one transaction and rejoin() can only undo a leave it can see.
        .onAppear {
            // The build before retention swaps `attach` in is a placeholder;
            // the dissolve waits for the one with the surface.
            if inheritsKeyboardHandoff { detailCrossfade?.contentDidAppear() }
            interactionProbe?.value?.connect(
                selectInputMode: { mode in selectInputMode(mode) },
                switchAgent: { id in switchToAgent(id) },
                stopAgent: { stopFromProbe() })
            interactionProbe?.value?.connectMessageJump(
                jumpOlder: { jumpToOlderMessage() },
                jumpNewer: { jumpToNewerMessageOrLive() },
                lastViewportFrame: { messageJump.lastViewportFrame })
            composer.bindAttachInput(attach.input)
            bindImagePasteIntoInput()
            // Arm before rejoin so a full pipeline replacement can claim the
            // keyboard while Direct Input still owns raised intent.
            if isOnStage() {
                prepareComposerKeyboardPresentation(
                    isDirectInput
                        ? (usesDirectToolsKeyboard ? .tools : .hidden)
                        : composerKeyboardPresentation)
                armDirectKeyboardClaimIfNeeded()
                attach.setTerminalViewed(true)
            }
            attach.rejoin()
            attach.close.didReturnToScreen()
        }
        .onDisappear {
            composer.pastesImagesIntoInput = nil
            attach.close.didLeaveScreen(
                reportingTo: console.outcomeReporter(
                    on: agent.hostID, title: String(localized: "Couldn't Close Agent")))
            interactionProbe?.value?.disconnect()
            messageJump.resetSession()
            if let onRetainDeparture {
                let keepingKeyboard = keyboardHandoff.isArmed
                if !isOnStage() {
                    onRetainDeparture(keepingKeyboard)
                } else {
                    Task { @MainActor in
                        await Task.yield()
                        guard !isOnStage() else { return }
                        onRetainDeparture(keepingKeyboard)
                    }
                }
            } else {
                attach.leave()
            }
            Task { @MainActor in
                await Task.yield()
                guard !isOnStage() else { return }
                composer.voice.composerDidLeaveScreen()
                directKeyboardIntent.setWantsKeyboard(false)
                keyboardControl.dismissKeyboard()
                usesDirectToolsKeyboard = false
                expectsDirectSystemKeyboard = false
                keyboardHandoff.cancel(for: agent.id)
                cancelKeyboardHandoffs()
            }
        }
        .onChange(of: inputMode.isDirect) { _, isDirect in
            // Direct Input writes straight to the PTY; there is no draft
            // for Voice Input's text to wait in.
            if isDirect { composer.voice.cancel() }
        }
        .background {
            TerminalComposerDraftObserver(composer: composer, noteUserTyping: noteUserTyping)
        }
        .onChange(of: agent.agent.status) { _, status in
            // A new turn may have pushed the conversation past the screen;
            // re-offer Up if an earlier walk had found nothing above.
            if status == .working {
                messageJump.noteConversationGrew()
            }
        }
        .onChange(of: attach.terminalStatus, initial: true) { oldStatus, newStatus in
            if newStatus == .live {
                hasRenderedLiveFrame = true
                if connectionRecoveryTitle == nil, reconnectSnapshot != nil {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        reconnectSnapshot = nil
                    }
                }
            } else if case .ended = newStatus {
                reconnectSnapshot = nil
            } else if newStatus == .finished {
                reconnectSnapshot = nil
            } else if oldStatus == .live, reconnectSnapshot == nil {
                reconnectSnapshot = terminalSnapshotHost.captureSnapshot()
            }
        }
        .onChange(of: isTerminalRecovering, initial: true) { _, recovering in
            reconnectGrace.update(isRecovering: recovering)
            if !recovering, attach.terminalStatus == .live, reconnectSnapshot != nil {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    reconnectSnapshot = nil
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, attach.terminalStatus == .live, reconnectSnapshot == nil {
                reconnectSnapshot = terminalSnapshotHost.captureSnapshot()
            }
        }
        .onChange(of: attach.terminalID) { _, _ in
            if hasRenderedLiveFrame, reconnectSnapshot == nil {
                reconnectSnapshot = terminalSnapshotHost.captureSnapshot()
            }
            messageJump.resetSession()
            cancelKeyboardHandoffs()
            guard isDirectInput else { return }
            expectsDirectSystemKeyboard = false
            keyboardControl.setKeyboardMode(usesDirectToolsKeyboard ? .controls : .text)
            prepareComposerKeyboardPresentation(usesDirectToolsKeyboard ? .tools : .hidden)
            // Do not re-arm TerminalKeyboardHandoff here: claimsKeyboard already
            // consumed any pre-armed token or reclaimed via same-screen intent.
            // Arming again leaves a stale one-shot that can raise a dismissed
            // keyboard on a later replacement.
        }
        #if DEBUG
        // A fresh terminal ID means a new Attach pipeline, including a
        // foreground recovery. Mark its visible detail edge separately from
        // outer SwiftUI appearance, which does not run for that replacement.
        .onChange(of: attach.terminalID, initial: true) { _, _ in
            attach.terminalDidBecomeVisible()
            recordSwitcherAvailabilityIfPossible()
        }
        // The switcher consumes this snapshot-derived input. Waiting until the
        // selected Agent is present avoids treating an empty/stale projection
        // as availability.
        .onChange(of: console.agents) { _, _ in
            recordSwitcherAvailabilityIfPossible()
        }
        #endif
        .onChange(of: keyboardControl.isFirstResponder) { _, isUp in
            guard isDirectInput else { return }
            if isUp {
                keyboardHandoff.keyboardCameUp()
                // On iPad the tools dock stands without a responder, so a tap
                // on the terminal's input row asks for the system keyboard.
                guard usesDirectToolsKeyboard, toolsDockReleasesFocus else { return }
                showDirectSystemKeyboard()
                return
            }
            // Tools→iOS keeps first responder across the coalesce window; a
            // real dismiss resigns and must drop the pre-show `.system` hold.
            expectsDirectSystemKeyboard = false
        }
        .onChange(of: keyboardInset.height) { _, height in
            // Release the Tools→iOS pre-show hold only after the software
            // keyboard has actually appeared. Clearing while height is still
            // zero would dip through `.hidden`; clearing once height is
            // positive keeps `.system` via the live measurement. A later
            // hardware-keyboard hide can then drop to zero inset cleanly.
            guard isDirectInput, expectsDirectSystemKeyboard, height > 0 else { return }
            expectsDirectSystemKeyboard = false
        }
    }

    private var agentSwitcher: TerminalAgentSwitcher {
        TerminalAgentSwitcher(
            items: TerminalAgentSwitcherItem.items(
                for: console.switcherAgents.filter { console.savedChatEntries[$0.id] == nil }, onHosts: hostFilter, showing: agent.id,
                pins: console.pins,
                layout: { console.rowLayout(for: $0) }),
            selectedID: agent.id,
            onSelect: switchToAgent,
            onTogglePin: { id in
                console.togglePin(hostID: id.hostID, paneID: id.paneID)
            })
    }

    #if DEBUG
    private func recordSwitcherAvailabilityIfPossible() {
        guard console.agents.contains(where: { $0.id == agent.id }) else { return }
        attach.agentSnapshotSwitcherDidBecomeAvailable()
    }
    #endif

    private var terminalKeysContext: TerminalKeysContext {
        TerminalKeysContext(
            settings: terminal,
            skills: skills.map { store in
                TerminalSkillsContext(store: store) { skill in
                    sharedModals.viewingSkill = skill
                }
            }
        ) {
            sharedModals.isManagingSnippets = true
        }
    }

    /// Read inside the view body so it follows `ConsoleStore`'s observation:
    /// a fresh keepalive measurement re-renders this row and nothing else.
    /// No request of its own — the Host's connection measured this already.
    private var hostTelemetry: HostTelemetryPresentation? {
        HostTelemetryPresentation(
            status: console.hostStatuses[agent.hostID],
            latency: console.hostLatencies[agent.hostID])
    }

    /// The Agent's list store, so the status line shows the row's totals
    /// and opens Changes when tapped.
    private var statusChanges: AgentDetailChanges {
        AgentDetailChanges(rows: console.rowChanges, agent: agent, open: showChanges)
    }

    private var directInputPresentation: AgentDirectInputPresentation {
        AgentDirectInputPresentation.resolve(
            usesToolsKeyboard: usesDirectToolsKeyboard,
            expectsSystemKeyboard: expectsDirectSystemKeyboard,
            currentHeight: keyboardInset.height,
            lastPresentedHeight: keyboardInset.lastPresentedHeight,
            keyboardHeight: keySettings.keyboardHeight, windowHeight: keyboardInset.windowHeight)
    }

    private var activeKeyboardPresentation: AgentComposerKeyboardPresentation {
        if isDirectInput, directToComposerHandoffID == nil {
            return directInputPresentation.keyboardPresentation
        }
        return composerKeyboardPresentation
    }

    private var composerKeyboardLayout: AgentComposerKeyboardLayout {
        if isDirectInput {
            // Single seam: never rebuild layout beside the resolved presentation.
            return directInputPresentation.layout
        }
        return AgentComposerKeyboardLayout(
            currentHeight: keyboardInset.height,
            lastPresentedHeight: keyboardInset.lastPresentedHeight,
            presentation: composerKeyboardPresentation,
            softwareKeyboardDismissed: keyboardInset.isSoftwareKeyboardDismissed,
            keyboardHeight: keySettings.keyboardHeight, windowHeight: keyboardInset.windowHeight)
    }

    /// On a cmux Host an image staged from this page goes into the Agent's
    /// input as its path, in place of a pill that Chat would send.
    private func bindImagePasteIntoInput() {
        guard hosts.first(where: { $0.id == agent.hostID })?.serverKind == .cmux else { return }
        let hostID = agent.hostID
        let paneID = agent.agent.paneID
        let corePin = session.corePin
        composer.pastesImagesIntoInput = { [console] path in
            try await console.pasteImagePathIntoInput(path, paneID: paneID, on: hostID, keepingTo: corePin)
        }
    }

    /// `anchorsClose` is true for the one input chrome on screen; during the
    /// Direct-to-Composer handoff both are mounted and Direct Input shows.
    private func composerActions(anchorsClose: Bool) -> AgentComposerActions {
        let capabilities = console.capabilities(for: agent.hostID)
        let removesSavedChat = console.isSavedChat(agent.id)
        let offers = AgentDetailMenuOffers(
            capabilities: capabilities, workspaceID: agent.agent.workspaceID, removesSavedChat: removesSavedChat)
        return AgentComposerActions(
            canBegin: session.staging.canBegin,
            attachLinkCount: attach.attachLinks.count,
            takePhoto: offers.attachments && CameraAccess.isAvailable
                ? {
                    Task { @MainActor in
                        switch await CameraAccess.request() {
                        case .authorized: sharedModals.isTakingPhoto = true
                        case .denied: sharedModals.isShowingCameraAccessAlert = true
                        case .unavailable: break
                        }
                    }
                } : nil,
            addImage: offers.attachments ? { sharedModals.isSelectingPhoto = true } : nil,
            pasteImage: offers.attachments
                ? { session.pasteClipboard() } : nil,
            addFile: offers.attachments ? { sharedModals.isSelectingFile = true } : nil,
            showAttachLinks: { attachLinksOrigin = .composerChip },
            openTerminal: canOpenTerminal
                ? {
                    armShellTerminalKeyboardHandoffIfKeyboardIsUp()
                    openTerminal()
                } : nil,
            isOpeningTerminal: isOpeningTerminal,
            showChanges: showChanges,
            startAgent: offers.newAgent ? { sharedModals.isStartingAgent = true } : nil,
            manageSnippets: { sharedModals.isManagingSnippets = true },
            showSkills: skills != nil ? { sharedModals.isShowingSkillsPicker = true } : nil,
            showWorktreeDetails: agent.isLinkedWorktree && capabilities.worktrees
                ? {
                    if let checkout = agent.repositoryCheckout {
                        worktreeStore = makeWorktreeStore(checkout: checkout)
                        isShowingWorktree = true
                    }
                } : nil,
            renameAgent: offers.renameAgent ? { sharedModals.isRenamingAgent = true } : nil,
            renameWorkspace: offers.renameWorkspace ? { sharedModals.isRenamingWorkspace = true } : nil,
            closeAgent: offers.close
                ? {
                    closeRequest = console.closeRequest(for: agent.id)
                    isConfirmingClose = true
                } : nil,
            backToConsole: { backToConsole() },
            showChat: showChat.map { showChat in
                {
                    // Chat takes over in place, so a raised keyboard moves
                    // to its Composer rather than going down.
                    armSameAgentKeyboardHandoffIfKeyboardIsUp()
                    showChat()
                }
            },
            closeConfirmation: anchorsClose && offers.close
                ? AgentCloseConfirmation(
                    title: title,
                    isPresented: $isConfirmingClose,
                    request: closeRequest,
                    removeSavedChat: { if console.removeSavedChat(agent) { onClosed() } },
                    closeAgent: { Task { await performClose() } })
                : nil,
            removesSavedChat: removesSavedChat,
            reportBug: {
                Task { @MainActor in
                    sharedModals.bugReportRequest = await console.captureBugReportRequest(
                        activeAgent: agent, hosts: hosts, session: session)
                }
            },
            talkToAgent: talkToAgent == nil ? nil : { [id = agent.id] in talkToAgent?(id) })
    }

    /// The More menu's Back to Console: the sidebar beside a detail that
    /// stands next to its list, the list otherwise.
    private func backToConsole() {
        if let revealDetailSidebar { revealDetailSidebar() } else { dismiss() }
    }

    private func makeWorktreeStore(checkout: RepositoryCheckout) -> WorktreeDetailStore {
        let hostID = agent.hostID
        let host = hosts.first(where: { $0.id == hostID })
        let workspaceID = agent.agent.workspaceID
        let request = WorktreeRemovalRequest(
            identity: WorktreeIdentity(
                hostID: hostID, workspaceID: workspaceID, checkout: checkout))
        let handoff = worktreeChangesHandoff
        let openWorktreeChanges: ((String) -> Void)? = showWorktreeChanges.map { _ in
            { directory in
                isShowingWorktree = handoff.stage(directory)
            }
        }
        return WorktreeDetailStore(
            request: request,
            workspaceLabel: agent.workspaceLabel ?? checkout.repoName,
            checkout: checkout,
            sessionName: host?.sessionName ?? "",
            endpoint: host?.herdrEndpoint,
            list: { [console] workspaceID in
                try await console.listWorktrees(
                    forWorkspaceID: workspaceID, on: hostID)
            },
            remove: { [console, corePin = session.corePin] request in
                try await console.removeWorktree(request, on: hostID, keepingTo: corePin)
            },
            hasWorkingAgent: { [console] in
                console.agents.contains {
                    $0.hostID == hostID
                        && $0.agent.workspaceID == workspaceID
                        && $0.agent.status == .working
                }
            },
            showChanges: openWorktreeChanges,
            readRemovalRisk: host?.serverKind == .herdrCore || host?.serverKind == .tmux
                ? { [console] request in
                    try await console.worktreeRemovalRisk(request, on: hostID)
                }
                : nil,
            otherWorkspaces: host?.serverKind == .herdrCore
                ? { [console] in console.workspaceLabels(sharingCheckoutOf: request.identity) }
                : nil)
    }

    private var terminalSurface: some View {
        ZStack {
            terminalScreen
                .portPreviewLinks(portPreview) { hideKeyboard() }
                .id(attach.terminalID)
        }
        .background {
            TerminalSnapshotAnchorView(hostBox: terminalSnapshotHost)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // A terminal that keeps its own size, a Rex Agent's, says when
        // another device set it, as its Terminals screen does (ADR 0053).
        // Over the output, under the floating buttons, the status dialog,
        // the drawer and the back header.
        .modifier(TerminalSizeNoticeOverlay(
            store: attach, palette: themePalette,
            colorScheme: terminal.themes.selection(for: themeAppearance)
                .chromeColorScheme(for: themeAppearance),
            edge: sizeNoticeEdge,
            top: 8,
            bottom: 8, isHidden: isHeaderDrawerOpen))
        // Above alternateScreenBottomRegion; only the buttons take hits —
        // see MessageJumpChromeContainer.
        .overlay {
            messageJumpChrome
        }
        .overlay(alignment: .bottomTrailing) {
            attachLinksChrome
        }
        .overlay { statusOverlay }
        // Above the floating buttons and the status dialog: the open panel
        // covers them, and an ended terminal's dim would take every touch
        // meant for the handle, when the next step is often another of the
        // Workspace's terminals.
        .overlay {
            if let workspaceDrawer {
                keyboardCarryingDrawer(workspaceDrawer).palette(themePalette)
                    .clearing([messageJumpFrame, attachLinksFrame].compactMap { $0.map { $0.minY...$0.maxY } })
                    .openedFromHeader($isHeaderDrawerOpen, panelTop: 8)
            }
        }
        .coordinateSpace(.named(Self.surfaceSpace))
        // Inside the bottom insets, so the column spans the terminal's own height, above the
        // keyboard, and the terminal's width shrinks by the column's (the fit reads that width).
        .safeAreaInset(edge: .trailing, spacing: 0) {
            edgeKeyColumn
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                AgentUsageStrip(
                    model: sessionUsage.usage.model,
                    contextText: sessionUsage.contextText,
                    costText: sessionUsage.usage.costText,
                    rateText: sessionUsage.showsTokenRate ? sessionUsage.usage.rateText : nil,
                    isReserved: false,
                    palette: themePalette,
                    dividerEdge: .top)
                ComposerStagingStatusBar(staging: session.staging)
            }
            .ridesKeyboard(
                keyboardInset, layoutInset: composerKeyboardLayout.contentInset,
                isEnabled: composerRidesKeyboard)
        }
        // Below the keyboard's own inset, so the strip rides above the
        // keyboard while it is up and rests on the screen's edge once it is
        // down. It outlives the keyboard on purpose: an Agent is worth
        // switching to whether or not the user is typing.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            inputChrome
                .overlay(alignment: .top) {
                    TerminalClickConfirmationBar(confirmation: clickConfirmation)
                        .alignmentGuide(.top) { $0[.bottom] }
                }
                .ridesKeyboard(
                    keyboardInset, layoutInset: composerKeyboardLayout.contentInset,
                    isEnabled: composerRidesKeyboard)
        }
        // Not SwiftUI's keyboard avoidance: it retracts in two stages and the
        // terminal would resize twice per dismissal. See TerminalKeyboardInset.
        .modifier(
            AgentTerminalKeyboardInsetModifier(
                height: composerKeyboardLayout.contentInset))
        // This dock is always present at the system keyboard's last complete
        // height. In iOS mode it is transparent behind the system keyboard;
        // in Tools mode it is already in place when UIKit removes its native
        // candidate row, so no intermediate gap is ever exposed.
        .overlay(alignment: .bottom) {
            if activeKeyboardPresentation != .hidden {
                let isToolsShown = activeKeyboardPresentation == .tools
                AgentToolsKeyboard(
                    insertText: insertToolsText,
                    context: terminalKeysContext,
                    keyboardControl: keyboardControl,
                    inputMode: inputMode.mode,
                    height: composerKeyboardLayout.availableToolsHeight,
                    quickKeysEnabled: true,
                    sendQuickKey: sendAgentQuickKey)
                .customKeyboardForTabNavigation(isToolsShown)
                .opacity(isToolsShown ? 1 : 0)
                .disabled(!isToolsShown)
                .allowsHitTesting(isToolsShown)
                .accessibilityElement(children: isToolsShown ? .contain : .ignore)
                .accessibilityHidden(!isToolsShown)
            }
        }
        .padding(.top, terminalTopInset)
        .overlay(alignment: .top) {
            if isDuoInnerPortrait || fitsAgentDetailToWindow {
                AgentStatusBarScrim(
                    color: terminal.themes.selection(for: themeAppearance)
                        .surfaceBackground(for: themeAppearance),
                    style: AgentStatusBarScrimStyle.resolve(
                        statusBarInset: statusBarInset,
                        isDuoInnerPortrait: isDuoInnerPortrait,
                        isDuoOuterDisplay: fitsAgentDetailToWindow))
            }
        }
        .agentDetailHiddenNavigationChrome(
            keyboardInset: keyboardInset,
            mountedWindow: mountedWindow,
            windowControlsHeight: $windowControlsHeight,
            surfaceBackground: terminal.themes.selection(for: themeAppearance)
                .surfaceBackground(for: themeAppearance),
            surfaceEdges: surfaceEdges,
            showsBackButton: showsBackButton,
            portraitCoverHeaderFrame: portraitCoverHeaderFrame,
            toolbarColorScheme: terminal.themes.selection(for: themeAppearance)
                .chromeColorScheme(for: themeAppearance),
            controlPlacement: headerControlPlacement,
            palette: themePalette,
            isHeaderExpanded: $isBackHeaderExpanded)
    }

    private var headerControlPlacement: AgentDetailHeaderControlPlacement {
        AgentDetailHeader.controlPlacement(barRow: barRow, usesVerticalToolbar: usesVerticalToolbar)
    }

    private var terminalTopInset: CGFloat {
        AgentTerminalTopInset.resolve(
            statusBarInset: statusBarInset,
            windowControlsHeight: windowControlsHeight,
            isDuoInnerPortrait: isDuoInnerPortrait,
            isDuoOuterDisplay: fitsAgentDetailToWindow)
    }

    private var bottomBarModel: AgentBottomControlBarModel {
        let onBackAction: (() -> Void)? = showsBackButton ? { dismiss() } : nil
        let onRevealAction: (() -> Void)? = showsBackButton ? nil : revealDetailSidebar.map { reveal in
            { reveal() }
        }
        let onOpenFilesAction: (@MainActor () -> Void)? = if let showFiles {
            {
                hideKeyboard()
                showFiles()
            }
        } else {
            nil
        }
        return AgentBottomControlBarModel(
            palette: themePalette,
            status: agent.agent.status,
            title: AgentDetailHeaderTitle(agent),
            connectionStatusTitle: reconnectGrace.isExtended ? connectionRecoveryTitle : nil,
            isQuietlyReconnecting: reconnectGrace.isQuiet,
            onBack: onBackAction,
            onRevealSidebar: onRevealAction,
            attentionCount: console.attentionCount(excluding: agent.id),
            actions: backHeaderActions,
            surfaceSwitch: chatSurfaceSwitch,
            usageSummary: headerUsageSummary,
            onRefreshUsage: refreshHeaderUsage,
            onOpenFiles: onOpenFilesAction,
            sessionContextText: sessionUsage.contextText ?? console.terminalStatusContextText(for: agent.id))
    }

    private var backHeaderTop: CGFloat {
        AgentDetailHeader.backHeaderTop(
            portraitCoverHeaderFrame: portraitCoverHeaderFrame, outputTop: terminalTopInset, barRow: barRow)
    }

    private var headerUsageSummary: AgentHeaderUsageSummary? {
        console.headerUsageSummary(for: agent, model: sessionUsage.usage.model)
    }

    private var refreshHeaderUsage: (@MainActor () -> Void)? {
        console.refreshHeaderUsageAction(for: agent)
    }

    @Environment(\.openAgentDisplay) private var openAgentDisplay

    private var backHeaderActions: [AgentDetailHeaderAction] {
        var actions: [AgentDetailHeaderAction] = []
        if let openAgentDisplay {
            actions.append(AgentDetailHeaderAction(id: "display", title: "Display", systemImage: "textformat.size",
                                                   perform: { openAgentDisplay() }))
        }
        if workspaceDrawer != nil {
            actions.append(AgentDetailHeaderAction(
                id: "terminals", title: "Terminals", systemImage: "apple.terminal.on.rectangle"
            ) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    isBackHeaderExpanded = true
                    isHeaderDrawerOpen.toggle()
                }
            })
        }
        if let showChanges {
            actions.append(AgentDetailHeaderAction(
                id: "changes", title: "Changes", systemImage: "arrow.triangle.branch", perform: showChanges))
        }
        if let showFiles {
            actions.append(AgentDetailHeaderAction(id: "files", title: "Files", systemImage: "folder") {
                hideKeyboard()
                showFiles()
            })
        }
        if let portPreview, portPreview.isOffered {
            actions.append(AgentDetailHeaderAction(id: "ports", title: "Ports", systemImage: PortPreviewCopy.symbol) {
                hideKeyboard()
                portPreview.showPorts()
            })
        }
        if console.offersTitleRename(for: agent) {
            actions.append(AgentDetailHeaderAction(id: "rename", title: "Rename", systemImage: "pencil") {
                sharedModals.titleRename = console.titleRenameStore(for: agent)
            })
        }
        if console.offersHandOff(for: agent) {
            actions.append(AgentDetailHeaderAction(id: "hand-off", title: "Hand Off", systemImage: HandOffCopy.symbol) {
                sharedModals.handOffRequest = HandOffRequest(source: agent)
            })
        }
        let offers = AgentDetailMenuOffers(
            capabilities: console.capabilities(for: agent.hostID), workspaceID: agent.agent.workspaceID,
            removesSavedChat: console.isSavedChat(agent.id))
        if console.capabilities(for: agent.hostID).renamesExistingTabs, !console.isSavedChat(agent.id) {
            actions.append(AgentDetailHeaderAction(
                id: "rename-tab", title: "Rename Tab", systemImage: "rectangle.and.pencil.and.ellipsis"
            ) {
                sharedModals.tabRename = TabRenameRequest(hostID: agent.hostID, tabID: agent.agent.tabID,
                                                          label: agent.tabLabel ?? "", instance: session.corePin.joined)
            })
        }
        if offers.movePane {
            actions.append(AgentDetailHeaderAction(id: "move-pane", title: "Move to Workspace", systemImage: MovePaneCopy.symbol) {
                sharedModals.movePaneRequest = MovePaneRequest(agent: agent, instance: session.corePin.joined)
            })
        }
        if offers.copyPaneID, let paneID = console.capabilities(for: agent.hostID).copyablePaneID(agent.agent.paneID) {
            actions.append(AgentDetailHeaderAction(
                id: "copy-pane-id", title: "Copy Pane ID", systemImage: PaneIDCopy.symbol, subtitle: paneID
            ) {
                PaneIDCopy.copy(paneID)
            })
        }
        return actions
    }

    /// Direct Input keeps its own keyboard handling, and the tools dock is
    /// not a keyboard that moves.
    private var composerRidesKeyboard: Bool {
        !isDirectInput && directToComposerHandoffID == nil && composerKeyboardPresentation != .tools
    }

    private func prepareComposerKeyboardPresentation(
        _ presentation: AgentComposerKeyboardPresentation
    ) {
        switch presentation {
        case .tools:
            keyboardInset.pauseHeightCapture()
        case .hidden:
            keyboardInset.resumeHeightCapture()
            keyboardInset.reconcileDismissedIfNeeded()
        case .system:
            keyboardInset.resumeHeightCapture()
            keyboardInset.expectSoftwareKeyboard()
        }
        if composerKeyboardPresentation == .tools, presentation != .tools {
            keyboardInset.skipKeyboardRideLeavingToolsDock()
        }
    }

    @ViewBuilder
    private var inputChrome: some View {
        if isDirectInput, directToComposerHandoffID == nil {
            directInputChrome
        } else if directToComposerHandoffID == nil {
            composerChrome
        } else {
            ZStack(alignment: .bottom) {
                composerChrome
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityHidden(true)
                // Composer is mounted underneath so its UITextView can take
                // first responder, but the visible chrome keeps describing
                // the terminal that still owns hardware input until then.
                directInputChrome
            }
            .frame(height: directInputChromeHeight, alignment: .bottom)
            .clipped()
        }
    }

    private var directInputChrome: some View {
        AgentDirectInputChrome(
            context: AgentDirectInputChromeContext(
                presentation: .init(
                    textPercent: terminal.zoom.percent,
                    status: agent.agent.status,
                    hostTelemetry: hostTelemetry,
                    changes: statusChanges,
                    chromeColorScheme: terminal.themes.selection(for: themeAppearance)
                        .chromeColorScheme(for: themeAppearance),
                    isKeyboardUp: directSwitcherKeyboardIsUp,
                    isToolsKeyboardPresented: usesDirectToolsKeyboard,
                    bottomBar: bottomBarModel),
                interactions: .init(
                    switcher: agentSwitcher,
                    actions: composerActions(anchorsClose: true),
                    toggleKeyboard: toggleDirectKeyboard,
                    switchKeyboard: directKeyboardSwitchAction,
                    keyboardControl: keyboardControl, sendQuickKey: sendAgentQuickKey,
                    paste: { text in keyboardControl.paste(text) },
                    pasteImage: console.capabilities(for: agent.hostID).uploads
                        ? { [console, attach, hostID = agent.hostID, paneID = agent.agent.paneID, corePin = session.corePin] selection in
                            console.pasteAttachmentIntoTerminal(
                                .image(selection), paneID: paneID, on: hostID, keepingTo: corePin,
                                pastePath: { attach.requestPaste($0, bracketedPaste: false) })
                        } : nil,
                    showComposer: { selectInputMode(.composer) },
                    restoreComposerThen: restoreComposerThen)))
            .onAppear {
                interactionProbe?.value?.directInputChromeDidAppear(
                    sendQuickKey: { key in sendAgentQuickKey(key) },
                    toggleDirectKeyboard: { toggleDirectKeyboard() },
                    switchDirectKeyboard: presentedDirectKeyboardSwitchAction)
            }
            .onDisappear { interactionProbe?.value?.directInputChromeDidDisappear() }
            .onChange(of: isDirectKeyboardSwitchPresented) { _, _ in
                interactionProbe?.value?.updateSwitchDirectKeyboard(
                    presentedDirectKeyboardSwitchAction)
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { height in
                directInputChromeHeight = height
            }
    }

    /// The quick keys when they sit along the terminal's right edge. The bottom row hides itself then.
    @ViewBuilder private var edgeKeyColumn: some View {
        if isDirectInput {
            AgentTerminalKeyStrip(
                surface: .directInput, percent: terminal.zoom.percent, keyboardControl: keyboardControl,
                sendKey: sendAgentQuickKey,
                paste: { text in keyboardControl.paste(text) },
                pasteImage: console.capabilities(for: agent.hostID).uploads
                    ? { [console, attach, hostID = agent.hostID, paneID = agent.agent.paneID, corePin = session.corePin] selection in
                        console.pasteAttachmentIntoTerminal(
                            .image(selection), paneID: paneID, on: hostID, keepingTo: corePin,
                            pastePath: { attach.requestPaste($0, bracketedPaste: false) })
                    } : nil,
                customKeyboard: usesDirectToolsKeyboard, restoresInParent: true, placement: .rightEdge) {
                    AgentDirectInputMoreMenu(
                        actions: composerActions(anchorsClose: true), restoreComposerThen: restoreComposerThen)
                }
        } else {
            AgentTerminalKeyStrip(
                surface: .agentComposer, percent: terminal.zoom.percent, keyboardControl: keyboardControl,
                sendKey: sendAgentQuickKey, paste: composer.insertIntoDraft,
                customKeyboard: composerKeyboardPresentation == .tools, restoresInParent: true,
                placement: .rightEdge) { EmptyView() }
        }
    }

    /// This window's Attach, since another window can show the same Agent's Composer.
    private var sendPolicy: ComposerDeliveryPolicy {
        session.terminalSendPolicy(attach: attach, kind: agent.agent.kind)
    }

    private var composerChrome: some View {
        AgentComposerView(
            store: composer,
            status: agent.agent.status,
            hostTelemetry: hostTelemetry,
            changes: statusChanges,
            chromeColorScheme: terminal.themes.selection(for: themeAppearance)
                .chromeColorScheme(for: themeAppearance),
            switcher: agentSwitcher,
            bottomBarProvider: { bottomBarModel },
            statusTitle: AgentDetailHeaderTitle(agent),
            statusOnOpenFiles: showFiles.map { openFiles in
                {
                    hideKeyboard()
                    openFiles()
                }
            },
            bottomSafeAreaInset: (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.bottom ?? 0,
            windowHeight: (sceneWindow?.window ?? mountedWindow.window)?.bounds.height ?? 0,
            keyboardHandoff: keyboardHandoff,
            inheritsKeyboardHandoff: inheritsKeyboardHandoff,
            keyboardHeight: composerKeyboardLayout.availableToolsHeight,
            hasSoftwareKeyboard: keyboardInset.height > 0,
            actions: composerActions(anchorsClose: directToComposerHandoffID == nil),
            attachLinksPopover: attachLinksPopover(from: .composerChip),
            skills: skills,
            keyboardPresentation: $composerKeyboardPresentation,
            prepareKeyboardPresentation: prepareComposerKeyboardPresentation,
            modeControl: composerModeControl,
            keyboardHandoffID: directToComposerHandoffID,
            isKeyboardHandoffCurrent: { id in
                isOnStage()
                    && keyboardInset.activeResponderHandoffID == id
                    && directToComposerHandoffID == id
            },
            onFirstResponderRequest: composerFirstResponderRequest,
            onKeyboardHandoffSettled: composerKeyboardHandoffSettled,
            sendPolicy: sendPolicy,
            keyboardDismissRequest: composerKeyboardDismissRequest,
            collapsesWithoutKeyboard: false,
            terminalKeys: {
                AgentTerminalKeyStrip(
                    surface: .agentComposer, percent: terminal.zoom.percent, keyboardControl: keyboardControl,
                    sendKey: sendAgentQuickKey, paste: composer.insertIntoDraft,
                    customKeyboard: composerKeyboardPresentation == .tools, restoresInParent: true) { EmptyView() }
            },
            interrupt: stopInterrupt,
            offersSend: console.capabilities(for: agent.hostID).composerSend)
    }

    /// The Composer's Stop: one Esc over the Attach PTY, or on a core Host the
    /// core's own interrupt, or nil to keep Send (`ConsoleStore.terminalInterrupt`).
    private var stopInterrupt: AgentComposerInterrupt? {
        console.terminalInterrupt(for: agent, keepingTo: session.corePin, attach: attach) { interruptAgent() }
    }

    /// The interaction probe's Stop, as the Composer's button runs it: the
    /// same interrupt and wait, and nothing when there is no interrupt.
    private func stopFromProbe() {
        guard let interrupt = stopInterrupt else { return }
        composer.stop.stop(waiting: interrupt.wait, using: interrupt.perform)
    }

    /// Attached to the control itself: a popover on the whole detail anchors
    /// to the detail's bounds and floats detached from the chip on iPad.
    private func attachLinksPopover(from origin: AttachLinksOrigin) -> AttachLinksPopover {
        AttachLinksPopover(
            origin: origin,
            presentedOrigin: $attachLinksOrigin,
            links: attach.attachLinks,
            open: { link in openAttachLink(link) },
            copy: { link in UIPasteboard.general.string = link.target },
            previews: { [portPreview] link in portPreview?.accepts(link.url) ?? false })
    }

    /// Chat and this terminal, for an Agent that has Chat. Chat always uses
    /// the Composer, so leaving Direct Input this way keeps the saved mode.
    private var chatSurfaceSwitch: AgentDetailSurfaceSwitch? {
        composerActions(anchorsClose: false).showChat.map { showChat in
            AgentDetailSurfaceSwitch(current: .terminal) { _ in showChat() }
        }
    }

    private var composerModeControl: TerminalAgentSwitcherModeControl {
        .button(
            systemImage: AgentDirectInputPresentation.messageBoxSymbol,
            accessibilityLabel: AgentDirectInputPresentation.messageBoxLabel,
            accessibilityHint: AgentDirectInputPresentation.messageBoxHint,
            action: { selectInputMode(.direct) })
    }

    /// Switcher toggle glyph: first responder or tools, not software inset alone.
    private var directSwitcherKeyboardIsUp: Bool {
        keyboardControl.isKeyboardUp || usesDirectToolsKeyboard || keyboardInset.height > 0
    }

    private var directKeyboardSwitchAction: (() -> Void)? {
        guard isDirectKeyboardSwitchAvailable else { return nil }
        return { switchDirectKeyboard() }
    }

    private var presentedDirectKeyboardSwitchAction: (() -> Void)? {
        guard isDirectKeyboardSwitchPresented else { return nil }
        return directKeyboardSwitchAction
    }

    private var isDirectKeyboardSwitchPresented: Bool {
        directSwitcherKeyboardIsUp && isDirectKeyboardSwitchAvailable
    }

    private var isDirectKeyboardSwitchAvailable: Bool {
        composerKeyboardLayout.availableToolsHeight > 0
            || keyboardInset.lastPresentedHeight > 0
            || keyboardControl.isKeyboardUp
    }

    /// Tools author into the active input surface without adding Enter or
    /// restoring the hidden Composer. Reuse Snippet validation and paste framing.
    private func insertToolsText(_ text: String) {
        if isDirectInput {
            guard let terminal = keyboardControl.terminal else { return }
            keyboardControl.noteReliableInputBegan()
            attach.insertSnippet(text, bracketedPaste: terminal.usesBracketedPaste)
        } else {
            composer.insertIntoDraft(text)
        }
    }

    /// Esc is a known key, not a raw `0x1B` that might start CSI/SS3.
    /// With no modifiers armed this stays on the attach fast path
    /// byte-for-byte; armed ⌃/⌥ (#270) routes through the control so the
    /// next key's bytes carry the xterm modifier and consume the one-shot.
    private func sendAgentQuickKey(_ key: AgentQuickKey) {
        if key == .escape, keyboardControl.pendingModifiers.isEmpty {
            keyboardControl.noteReliableInputBegan()
            if console.recordsHeelerAnswers(on: agent.hostID),
                TmuxConsoleProjection.toolsEscapeDeclines(kind: agent.agent.kind, status: agent.agent.status)
            {
                let agent = agent
                let attach = attach
                let console = console
                Task {
                    guard await attach.sendEscapeKeyAcknowledged() else { return }
                    await console.recordHeelerAnswer(declines: true, for: agent)
                }
                return
            }
            attach.sendEscapeKey()
            return
        }
        keyboardControl.sendQuickKey(key)
    }

    /// The Composer's Stop: Esc on the attach fast path, always plain. An
    /// armed ⌃/⌥ stays for the key it was armed for.
    private func interruptAgent() -> AgentInterruptOutcome {
        keyboardControl.noteReliableInputBegan()
        return attach.sendEscapeKey()
            ? .sent : .failed(String(localized: "The terminal isn't connected, so Esc wasn't sent."))
    }

    private func selectInputMode(_ mode: AgentInputMode) {
        guard mode != inputMode.mode else { return }
        guard composerToDirectHandoffID == nil,
              directToComposerHandoffID == nil,
              settlingKeyboardHandoffID == nil
        else { return }
        if mode == .direct, composerKeyboardPresentation == .system {
            directKeyboardIntent.setWantsKeyboard(true)
            keyboardControl.setKeyboardMode(.text)
            let id = keyboardInset.beginDestinationOwnedResponderHandoff(
                currentHeight: currentWindowKeyboardHeight
            ) { expiredID in
                cancelKeyboardHandoff(expiredID)
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                composerToDirectHandoffID = id
            }
            return
        }
        if mode == .composer,
           isDirectInput,
           keyboardControl.isFirstResponder,
           !usesDirectToolsKeyboard
        {
            let id = keyboardInset.beginResponderHandoff(
                currentHeight: currentWindowKeyboardHeight
            ) { expiredID in
                cancelKeyboardHandoff(expiredID)
            }
            keyboardHandoff.arm(for: agent.id)
            composerKeyboardPresentation = .system
            directToComposerHandoffID = id
            return
        }
        applyInputMode(mode)
    }

    private func applyInputMode(
        _ mode: AgentInputMode,
        preservingKeyboardHandoff: Bool = false
    ) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch mode {
            case .direct:
                if !preservingKeyboardHandoff {
                    prepareComposerKeyboardPresentation(.hidden)
                    composerToDirectHandoffID = nil
                }
                composerKeyboardPresentation = .hidden
                usesDirectToolsKeyboard = false
                expectsDirectSystemKeyboard = false
                keyboardControl.setKeyboardMode(.text)
                inputMode.select(.direct)
            case .composer:
                directToComposerHandoffID = nil
                usesDirectToolsKeyboard = false
                expectsDirectSystemKeyboard = false
                directKeyboardIntent.setWantsKeyboard(false)
                keyboardControl.setKeyboardMode(.text)
                if !preservingKeyboardHandoff {
                    keyboardControl.dismissKeyboard()
                    keyboardInset.resumeHeightCapture()
                }
                inputMode.select(.composer)
                // Composer onAppear consumes this and focuses the draft.
                if !preservingKeyboardHandoff {
                    keyboardHandoff.arm(for: agent.id)
                }
            }
        }
        switch mode {
        case .direct:
            UIAccessibility.post(
                notification: .announcement,
                argument: String(localized: "Keyboard. Typing into the Agent."))
            if !keyboardControl.isFirstResponder {
                Task { @MainActor in
                    await Task.yield()
                    guard isOnStage(), isDirectInput else { return }
                    directKeyboardIntent.setWantsKeyboard(true)
                    keyboardControl.requestKeyboard()
                }
            }
        case .composer:
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Composer."))
        }
    }

    /// Drops this view's handoff and releases the inset's freeze. A switch
    /// the destination already accepted stands. The inset's guard calls this
    /// after it has released and reconciled the freeze itself, so for an
    /// accepted handoff this only clears the view's state.
    private func cancelKeyboardHandoff(_ id: UUID) {
        let destinationAccepted = settlingKeyboardHandoffID == id
        var ownsHandoff = false
        if composerToDirectHandoffID == id {
            composerToDirectHandoffID = nil
            if !destinationAccepted {
                directKeyboardIntent.setWantsKeyboard(false)
            }
            ownsHandoff = true
        }
        if directToComposerHandoffID == id {
            directToComposerHandoffID = nil
            keyboardHandoff.cancel(for: agent.id)
            ownsHandoff = true
        }
        if settlingKeyboardHandoffID == id {
            settlingKeyboardHandoffID = nil
            ownsHandoff = true
        }
        guard ownsHandoff else { return }
        keyboardInset.cancelResponderHandoff(
            id, currentHeight: currentWindowKeyboardHeight)
    }

    private func currentWindowKeyboardHeight() -> CGFloat? {
        guard let window = keyboardControl.terminal?.window else { return nil }
        return keyboardInset.keyboardHeight(in: window)
    }

    private func cancelKeyboardHandoffs() {
        if let id = composerToDirectHandoffID
            ?? directToComposerHandoffID
            ?? settlingKeyboardHandoffID
        {
            cancelKeyboardHandoff(id)
        }
    }

    private func composerFirstResponderRequest(_ id: UUID, _ succeeded: Bool) {
        guard directToComposerHandoffID == id else { return }
        guard succeeded else {
            cancelKeyboardHandoff(id)
            return
        }
        settlingKeyboardHandoffID = id
        // The Composer has no timeout of its own; the inset's is its.
        keyboardInset.acceptResponderHandoff(id)
        applyInputMode(.composer, preservingKeyboardHandoff: true)
    }

    private func composerKeyboardHandoffSettled(_ id: UUID) {
        endKeyboardHandoff(id)
    }

    private func endKeyboardHandoff(_ id: UUID) {
        guard settlingKeyboardHandoffID == id else { return }
        settlingKeyboardHandoffID = nil
        if composerToDirectHandoffID == id {
            composerToDirectHandoffID = nil
        }
        keyboardInset.endResponderHandoff(
            id, currentHeight: currentWindowKeyboardHeight)
    }

    private func restoreComposerThen(_ action: @escaping () -> Void) {
        selectInputMode(.composer)
        Task { @MainActor in
            await Task.yield()
            action()
        }
    }

    private func toggleDirectKeyboard() {
        guard isOnStage() else { return }
        if usesDirectToolsKeyboard || keyboardControl.isKeyboardUp {
            hideDirectKeyboard()
            keyboardHandoff.keyboardWasPutAway()
        } else {
            keyboardHandoff.keyboardCameUp()
            directKeyboardIntent.setWantsKeyboard(true)
            keyboardControl.requestKeyboard()
        }
    }

    private func hideDirectKeyboard() {
        if usesDirectToolsKeyboard {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                usesDirectToolsKeyboard = false
                expectsDirectSystemKeyboard = false
                keyboardInset.resumeHeightCapture()
                keyboardControl.setKeyboardMode(.text)
            }
        } else {
            expectsDirectSystemKeyboard = false
        }
        directKeyboardIntent.setWantsKeyboard(false)
        keyboardControl.dismissKeyboard()
    }

    /// See `TerminalKeyboardMode.controlsReleaseFirstResponder`.
    private var toolsDockReleasesFocus: Bool {
        TerminalKeyboardMode.controlsReleaseFirstResponder
    }

    private func switchDirectKeyboard() {
        guard isOnStage() else { return }
        guard !usesDirectToolsKeyboard else {
            showDirectSystemKeyboard()
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            expectsDirectSystemKeyboard = false
            keyboardInset.pauseHeightCapture()
            usesDirectToolsKeyboard = true
            keyboardControl.setKeyboardMode(.controls)
        }
        if toolsDockReleasesFocus {
            directKeyboardIntent.setWantsKeyboard(false)
            keyboardControl.dismissKeyboard()
        } else {
            directKeyboardIntent.setWantsKeyboard(true)
            keyboardControl.requestKeyboard()
        }
    }

    /// Tools → iOS keyboard. Holds `.system` through UIKit's coalesce window
    /// so content inset stays at lastPresentedHeight instead of dipping to
    /// zero. On iPad the dock released first responder, so the keyboard is
    /// requested again unless the tap that raised it already did.
    private func showDirectSystemKeyboard() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            expectsDirectSystemKeyboard = true
            keyboardInset.resumeHeightCapture()
            usesDirectToolsKeyboard = false
            keyboardControl.setKeyboardMode(.text)
        }
        directKeyboardIntent.setWantsKeyboard(true)
        if toolsDockReleasesFocus, !keyboardControl.isFirstResponder {
            keyboardControl.requestKeyboard()
        }
    }

    private func armDirectKeyboardClaimIfNeeded() {
        guard isDirectInput else { return }
        guard AgentDirectInputPresentation.shouldClaimKeyboard(
            wantsKeyboard: directKeyboardIntent.wantsKeyboard,
            isKeyboardUp: keyboardControl.isKeyboardUp,
            usesToolsKeyboard: usesDirectToolsKeyboard,
            softwareKeyboardHeight: keyboardInset.height)
        else { return }
        // Same-screen replacements read this intent directly. Arming another
        // one-shot here would survive consumption and reopen a later visit.
        directKeyboardIntent.setWantsKeyboard(true)
    }

    private func handleActivation() {
        let afterPossibleSuspension = activity.lastAbsenceMayHaveSuspended
        if afterPossibleSuspension {
            armDirectKeyboardClaimIfNeeded()
        }
        attach.didBecomeActive(
            activation: activity.activationCount,
            afterPossibleSuspension: afterPossibleSuspension)
    }

    private func openHostMedia(at path: String) {
        hideKeyboard()
        let name = RemoteHostPath.lastComponent(of: path)
        let title = name.isEmpty ? path : name
        if ChatImageLink.mediaKind(for: path) == .video {
            let files = console.chatHostFiles(for: agent.hostID, agentID: agent.id).finishingEachRequest
            let directory = agent.directory
            previewedVideoFile?.discard()
            previewedVideoFile = HostFilePreview(
                path: path,
                name: title,
                displayTitle: title,
                size: nil,
                modified: nil,
                files: files,
                hostID: agent.hostID,
                openedBy: agent.agent.terminalID,
                cache: console.hostFileCache,
                pace: mediaPreviewPace,
                resolvePath: {
                    try await Self.resolveHostMediaPath(path, directory: directory, files: files)
                })
            return
        }
        previewedMedia = TerminalHostMediaPreview(path: path, title: title)
    }

    private func loadHostMediaData(at path: String) async throws -> Data {
        guard console.hostStatuses[agent.hostID] == .connected else {
            throw ChatImagePreviewError.unavailable
        }
        let files = console.chatHostFiles(for: agent.hostID, agentID: agent.id)
        let resolved = try await Self.resolveHostMediaPath(path, directory: agent.directory, files: files)
        let kept = ChatImagePreviewReader.Kept(
            cache: console.hostFileCache,
            hostID: agent.hostID,
            opener: agent.agent.terminalID)
        return try await ChatImagePreviewReader.read(path: resolved, files: files, kept: kept)
    }

    private static func resolveHostMediaPath(
        _ path: String,
        directory: String?,
        files: ChatHostFiles
    ) async throws -> String {
        if path.hasPrefix("/") { return path }
        let home = path.hasPrefix("~/") ? try await files.home() : nil
        guard let resolved = ChatImagePath.resolve(path, cwd: directory, home: home) else {
            throw ChatImagePreviewError.invalidPath
        }
        return RemoteFilePath.windowsForSFTP(resolved)
    }

    private func openAttachLink(_ link: AttachLink) {
        let openURL = openURL
        let portPreview = portPreview
        attach.openAttachLink(link) { url in
            guard !Task.isCancelled else { return false }
            // A page on the Host's own loopback interface: the browser
            // would look for it on this device.
            if let portPreview, portPreview.accepts(url) {
                hideKeyboard()
                return portPreview.open(url)
            }
            let (results, continuation) = AsyncStream<Bool>.makeStream(
                bufferingPolicy: .bufferingNewest(1))
            openURL(url) { accepted in
                continuation.yield(accepted)
                continuation.finish()
            }
            return await withTaskCancellationHandler {
                for await accepted in results {
                    return accepted
                }
                return false
            } onCancel: {
                continuation.finish()
            }
        }
    }

    /// Opens another Agent from the switcher strip or the new-agent sheet;
    /// see `leave(_:)`.
    private func switchToAgent(_ id: ConsoleAgent.ID) {
        guard id != agent.id else { return }
        leave(.switched(id))
    }

    /// Another Agent's screen takes this one over. The selection change
    /// rebuilds this screen from scratch: an Agent that opens on its terminal
    /// claims the keyboard through the handoff as it comes up, and one that
    /// opens on Chat comes in once the keyboard has gone down here, brought
    /// in by the detail around this screen (`AgentKeyboardDeparture`).
    private func leave(_ departure: AgentDeparture) {
        chatDepartures?.awaitingKeyboardHide.wrappedValue = nil
        guard departure.agentID != agent.id, let chatDepartures,
              chatDepartures.opensOnChat(departure.agentID), keyboardIsUpForHandoff
        else {
            armAgentKeyboardHandoffIfKeyboardIsUp(for: departure.agentID)
            complete(departure)
            return
        }
        // A focused Composer's own switcher arms the handoff before it asks
        // for the switch.
        keyboardHandoff.cancel(for: departure.agentID)
        // A hardware keyboard, or a tools dock without a responder, leaves
        // nothing for UIKit to animate. Waiting is set before the hide.
        let animatesHide = keyboardInset.height > 0
        if animatesHide { chatDepartures.awaitingKeyboardHide.wrappedValue = departure }
        hideKeyboard()
        if !animatesHide { complete(departure) }
    }

    /// Routes a departure that has nothing to wait for.
    private func complete(_ departure: AgentDeparture) {
        switch departure {
        case .switched(let id):
            onSwitch(id)
        case .drawer(let target, _):
            workspaceDrawer?.onSelect(target)
        }
    }

    /// Hides whichever keyboard is up, the tools dock included, as the
    /// switcher row's keyboard button does.
    private func hideKeyboard() {
        if isDirectInput {
            hideDirectKeyboard()
        } else {
            composerKeyboardDismissRequest += 1
        }
    }

    /// Whether leaving this screen should bring the keyboard up on the next
    /// one. The strip and drawer outlive the keyboard, so a move made with
    /// the keyboard down must not raise one on the other side. Direct Input
    /// may keep first responder with a hardware keyboard and a zero inset.
    private var keyboardIsUpForHandoff: Bool {
        isDirectInput
            ? AgentDirectInputPresentation.shouldClaimKeyboard(
                wantsKeyboard: directKeyboardIntent.wantsKeyboard,
                isKeyboardUp: keyboardControl.isKeyboardUp,
                usesToolsKeyboard: usesDirectToolsKeyboard,
                softwareKeyboardHeight: keyboardInset.height)
            : keyboardInset.height > 0
    }

    private func armAgentKeyboardHandoffIfKeyboardIsUp(for id: ConsoleAgent.ID) {
        guard id != agent.id, keyboardIsUpForHandoff else { return }
        keyboardHandoff.arm(
            for: id, mode: isDirectInput && usesDirectToolsKeyboard ? .controls : .text)
    }

    /// For Chat replacing this screen on the same Agent. Chat always types
    /// through its Composer, so the keyboard it inherits is the text one.
    private func armSameAgentKeyboardHandoffIfKeyboardIsUp() {
        guard keyboardIsUpForHandoff else { return }
        keyboardHandoff.arm(for: agent.id, mode: .text)
    }

    /// A Shell Terminal opened from here comes up with the keyboard in the
    /// state this screen leaves it: up stays up, down stays down.
    private func armShellTerminalKeyboardHandoffIfKeyboardIsUp() {
        if keyboardIsUpForHandoff {
            keyboardHandoff.armShellTerminal()
        } else {
            keyboardHandoff.cancelShellTerminal()
        }
    }

    /// The drawer's routes rebuild this screen or replace it with a Shell
    /// Terminal; each captures the keyboard state before it leaves, and an
    /// Agent leaves as a switch does (`leave(_:)`).
    private func keyboardCarryingDrawer(_ drawer: WorkspaceTerminalDrawer) -> WorkspaceTerminalDrawer {
        var carrying = drawer
        let onSelect = drawer.onSelect
        carrying.onSelect = { target in
            if let agentID = target.agentID {
                leave(.drawer(target, agentID: agentID))
                return
            }
            armShellTerminalKeyboardHandoffIfKeyboardIsUp()
            onSelect(target)
        }
        if let onNewTerminal = drawer.onNewTerminal {
            carrying.onNewTerminal = {
                armShellTerminalKeyboardHandoffIfKeyboardIsUp()
                onNewTerminal()
            }
        }
        return carrying
    }

    private func performClose() async {
        if await attach.confirmClose() {
            onClosed()
        } else {
            sharedModals.closeErrorMessage = attach.closeFailureMessage
        }
    }

    /// The dialog wears the terminal's theme, not the system's.
    private var themePalette: TerminalThemePalette {
        terminal.themes.selection(for: themeAppearance).palette(for: themeAppearance)
    }

    private var messageJumpAvailability: MessageJumpControlAvailability {
        MessageJumpControlAvailability.evaluate(
            isAlternateScreen: messageJump.scrollControl.isAlternateScreen,
            canScrollRemoteContent: messageJump.scrollControl.canScrollRemoteContent,
            reach: messageJump.reach,
            runningDirection: messageJump.runningDirection)
    }

    @ViewBuilder
    private var attachLinksChrome: some View {
        if isDirectInput,
           let links = AgentComposerLinkPresentation(count: attach.attachLinks.count)
        {
            Button {
                attachLinksOrigin = .floatingButton
            } label: {
                Image(systemName: "link")
                    .font(.system(size: 15, weight: .semibold))
                    .opacity(TerminalFloatingButtonStyle.iconOpacity)
            }
            .buttonStyle(TerminalFloatingButtonStyle(highlight: themePalette.foreground))
            .background {
                TerminalFloatingControlBackground(palette: themePalette)
            }
            .foregroundStyle(themePalette.foreground)
            .hoverEffect(.highlight)
            .accessibilityLabel("Attach Links")
            .accessibilityValue(links.accessibilityValue)
            .modifier(attachLinksPopover(from: .floatingButton))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.surfaceSpace)) } action: {
                attachLinksFrame = $0
            }
            .onDisappear { attachLinksFrame = nil }
            .padding(.trailing, MessageJumpPlacement.trailingPadding)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var messageJumpChrome: some View {
        let canJumpToBottomWhileRunning = messageJumpAvailability.showsNewer
            && messageJump.runningDirection == .newer
        MessageJumpChromeOverlay(
            availability: messageJumpAvailability,
            runningDirection: messageJump.runningDirection,
            palette: themePalette,
            minimumBottomInset: isDirectInput && !attach.attachLinks.isEmpty
                ? MessageJumpControlView.buttonSize + 16 : 0,
            edgeFraction: terminal.edgeDock.fraction(for: .messageJump),
            onOlder: { jumpToOlderMessage() },
            onNewer: { jumpToNewerMessageOrLive() },
            onJumpToBottom: { jumpToLiveBottom() },
            onDock: { terminal.edgeDock.setFraction($0, for: .messageJump) },
            // Reported from UIKit layout, so the state changes after it.
            onFrameChange: { frame in Task { @MainActor in messageJumpFrame = frame } })
        // Hit-test while enabled, or while Down is walking so a second tap
        // immediately upgrades to Jump to Bottom.
        .allowsHitTesting(messageJumpAvailability.isEnabled || canJumpToBottomWhileRunning)
    }

    private func jumpToOlderMessage() {
        let availability = messageJumpAvailability
        guard availability.isEnabled, availability.showsOlder else { return }
        messageJump.runJump(.older) { session in
            // Entry generation/cancellation already checked inside runJump
            // before this body is entered.
            _ = await self.messageJump.jumpOlder(in: session)
        }
    }

    /// Walks toward live one user message at a time. When no newer message
    /// remains, finishes the trip with ``returnToLive()`` so the same button
    /// covers both "next message" and "back to live" (issue #268). The follow-up
    /// is abandoned if the Attach session was replaced while `jump` was awaited.
    private func jumpToNewerMessageOrLive() {
        let availability = messageJumpAvailability
        guard availability.isEnabled, availability.showsNewer else { return }
        messageJump.runJump(.newer) { session in
            _ = await self.messageJump.jumpNewerOrLive(in: session)
        }
    }

    /// Double-tap or hold on Down: cancels any in-flight walk, snaps local
    /// scrollback to bottom, sends `End`, and drains any remaining remote
    /// scroll-back at full viewport speed.
    private func jumpToLiveBottom() {
        let availability = messageJumpAvailability
        guard availability.showsNewer else { return }
        messageJump.runJump(.newer) { session in
            _ = await self.messageJump.jumpToBottom(in: session)
        }
    }

    private var connectionRecoveryTitle: String? {
        if attach.terminalStatus == .reconnecting { return String(localized: "Reconnecting…") }
        return console.connectionRecoveryTitle(for: agent.hostID)
    }

    private var isTerminalRecovering: Bool {
        if connectionRecoveryTitle != nil { return true }
        switch attach.terminalStatus {
        case .waitingForSize, .connecting, .reconnecting:
            return true
        case .live, .ended, .restarting, .finished, .stopped:
            return false
        }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if let away = LiveInAnotherWindowPresentation(
            access: console.capabilities(for: agent.hostID)
                .terminalAccess(sceneRouting?.terminalAccess(for: agent.hostID)))
        {
            // Ahead of the terminal status: this window released its Attach
            // on purpose, so its stopped terminal says nothing useful.
            TerminalStatusDialog(
                systemImage: away.systemImage,
                title: away.title,
                message: away.message,
                palette: themePalette
            ) {
                if away.showsTakeOver {
                    Button(LiveInAnotherWindowPresentation.takeOverTitle) {
                        sceneRouting?.takeOverTerminal(for: agent.hostID)
                    }
                    .buttonStyle(.terminalStatusPrimary)
                }
            }
        } else if let snapshot = reconnectSnapshot, isTerminalRecovering {
            TerminalReconnectSnapshotBridge(snapshot: snapshot)
                .transition(.opacity)
                .allowsHitTesting(false)
        } else if isTerminalRecovering, reconnectGrace.isQuiet {
            TerminalReconnectSkeleton(palette: themePalette)
                .transition(.opacity)
        } else if connectionRecoveryTitle == nil,
            let presentation = TerminalStatusPresentation(status: attach.terminalStatus)
        {
            switch presentation.kind {
            case .connecting:
                HostLinkStatus(
                    link: presentation.hostLink,
                    hostName: hosts.first { $0.id == agent.hostID }?.displayName,
                    title: presentation.title,
                    detail: presentation.message,
                    theme: terminal.themes.selection(for: themeAppearance),
                    appearance: themeAppearance,
                    backdrop: true)
            case .ended:
                TerminalStatusDialog(
                    systemImage: "cable.connector.slash",
                    title: presentation.title,
                    message: presentation.message,
                    palette: themePalette,
                    dimsBackground: presentation.dimsBackground
                ) {
                    Button("Reattach") { attach.retryTerminal() }
                        .buttonStyle(.terminalStatusPrimary)
                }
            case .finished:
                TerminalStatusDialog(
                    systemImage: "stop.circle",
                    title: String(localized: "Agent Ended"),
                    message: console.agentEndedMessage(of: agent.id, keepingTo: session.corePin)
                        ?? presentation.message,
                    palette: themePalette,
                    dimsBackground: presentation.dimsBackground)
            }
        } else {
            // .live needs nothing, and .stopped only reaches the view while the
            // screen is on its way off stage (see `AgentAttachStore.terminalStatus`).
            EmptyView()
        }
    }

    @ViewBuilder
    private var pasteReviewSheet: some View {
        if let review = attach.pendingPaste {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        "\(review.lineCount) lines, \(review.characterCount) characters")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(review.preview)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .background(.quaternary, in: .rect(cornerRadius: 10))
                }
                .padding()
                .navigationTitle("Review Paste")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { attach.cancelPaste() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Paste") { attach.confirmPaste() }
                            .disabled(!attach.canConfirmPaste)
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var title: String {
        Self.displayTitle(for: agent)
    }

    static func displayTitle(for agent: ConsoleAgent) -> String {
        agent.agent.title.isEmpty ? agent.agent.displayName : agent.agent.title
    }
}

/// The control an Attach Links popover belongs to. Only the control that
/// opened the list presents it, so a mode switch that briefly shows both
/// controls cannot present the list twice.
enum AttachLinksOrigin: Equatable {
    case composerChip
    case floatingButton

    func presents(_ presented: AttachLinksOrigin?) -> Bool {
        presented == self
    }

    /// The presented origin after this control's popover reports dismissal.
    func dismissing(_ presented: AttachLinksOrigin?) -> AttachLinksOrigin? {
        presented == self ? nil : presented
    }
}

struct AttachLinksPopover: ViewModifier {
    let origin: AttachLinksOrigin
    @Binding var presentedOrigin: AttachLinksOrigin?
    let links: [AttachLink]
    let open: (AttachLink) -> Void
    let copy: (AttachLink) -> Void
    /// Whether a link opens in the Port Preview: a page on the Host itself.
    var previews: (AttachLink) -> Bool = { _ in false }

    func body(content: Content) -> some View {
        content.popover(
            isPresented: Binding(
                get: { origin.presents(presentedOrigin) },
                set: { if !$0 { presentedOrigin = origin.dismissing(presentedOrigin) } })
        ) {
            AttachLinksView(links: links, open: open, copy: copy, previews: previews)
                // Regular width keeps the popover; only compact size classes adapt.
                .presentationCompactAdaptation(.sheet)
        }
    }
}

private struct AttachLinksView: View {
    let links: [AttachLink]
    let open: (AttachLink) -> Void
    let copy: (AttachLink) -> Void
    let previews: (AttachLink) -> Bool

    var body: some View {
        NavigationStack {
            List(links) { @Sendable link in
                MainActorContent {
                    Button {
                        open(link)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(link.host)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(link.target)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(link.host)
                    .accessibilityValue(link.target)
                    .accessibilityHint(
                        previews(link) ? Text("Opens in a preview") : Text("Opens in your default browser"))
                    .accessibilityAction(named: "Copy Link") {
                        copy(link)
                    }
                    .contextMenu {
                        Button("Copy Link", systemImage: "doc.on.doc") {
                            copy(link)
                        }
                    }
                }
            }
            .navigationTitle("Attach Links")
            .navigationBarTitleDisplayMode(.inline)
        }
        .frame(idealWidth: 460, idealHeight: 520)
    }
}

struct AgentTerminalKeyboardInsetModifier: ViewModifier {
    let height: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.bottom, height)
    }
}

private struct TerminalHostMediaPreview: Identifiable, Equatable, Sendable {
    let id = UUID()
    let path: String
    let title: String
}

/// Hosts `ChatImagePreviewController` inside a sheet so tapping a Host image
/// path or OSC 8 `file://` media link in Terminal mode opens the same zoomable
/// viewer used in Chat mode.
private struct TerminalHostImagePreviewSheet: UIViewControllerRepresentable {
    let item: TerminalHostMediaPreview
    let loadImage: ChatImagePreviewController.Loader
    let onDone: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = ChatImagePreviewController(
            path: item.path,
            displayTitle: item.title,
            onDone: onDone,
            animatesImages: true,
            loadImage: loadImage)
        let navigation = UINavigationController(rootViewController: preview)
        navigation.sheetPresentationController?.prefersScrollingExpandsWhenScrolledToEdge = false
        return navigation
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
}

/// Observes `composer.draft` in a leaf view so keystrokes in the Composer never
/// invalidate the surrounding `AgentTerminalView.body`.
private struct TerminalComposerDraftObserver: View {
    let composer: AgentComposerStore
    let noteUserTyping: (@MainActor () -> Void)?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: composer.draft) { oldDraft, newDraft in
                if oldDraft != newDraft, !newDraft.isEmpty {
                    noteUserTyping?()
                }
            }
    }
}
