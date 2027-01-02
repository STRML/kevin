import SwiftUI
import UIKit

/// Agent detail's Chat surface (ADR 0024): the Agent's conversation, read
/// from the transcript its own program writes, in place of the terminal.
/// It never types into the Agent's PTY; the terminal stays retained per
/// ADR 0017 while Chat shows. The geometry, top chrome and Composer copy the
/// terminal's, so the two swap in place, but in system colors rather than
/// the terminal theme.
struct AgentChatSurfaceView: View {
    let agent: ConsoleAgent
    let program: ChatProgram
    private let console: ConsoleStore
    private let terminal: TerminalSettings
    private let hosts: [Host]
    /// The Composer and staging the terminal shares, so a draft or an
    /// upload carries across a surface switch.
    private let session: AgentComposerSession
    private var composer: AgentComposerStore { session.composer }
    private let keyboardHandoff: TerminalKeyboardHandoff
    private let keyboardInset: TerminalKeyboardInset
    /// Router truth: the detail shows, with Chat as its surface.
    private let isOnStage: () -> Bool
    private let onSwitch: (ConsoleAgent.ID) -> Void
    private let onClosed: () -> Void
    private let canOpenTerminal: Bool
    private let isOpeningTerminal: Bool
    private let openTerminal: () -> Void
    private let showChanges: (() -> Void)?
    /// Opens Files over this screen; nil hides the menu entry.
    private let showFiles: (() -> Void)?
    private let workspaceDrawer: WorkspaceTerminalDrawer?
    /// Swaps the detail back to the Agent terminal.
    private let selectSurface: (AgentDetailSurface) -> Void

    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()
    @State private var fallbackTimeline = ChatTimelineModel()
    private var activeTimeline: ChatTimelineModel { chat?.timeline ?? fallbackTimeline }
    @State private var skillsStore: SkillsPaneStore?
    @State private var closer: ClosePaneStore
    /// This view's token with the Chat store, which follows the
    /// conversation while any window shows it.
    @State private var viewerID = UUID()
    /// Waits, after a disappear, for the router to say Chat left.
    @State private var stageExit: Task<Void, Never>?
    @State private var floatingControls = ChatFloatingControlsState()
    @State private var entriesMemo = ChatTimelineEntriesMemo()
    @State private var feedSync = ChatTimelineFeedSync()
    @State private var surfaceSync = ChatSurfaceSyncMount()
    @State private var syncState = ChatSurfaceSyncState()
    /// The banners' height over the timeline's top edge.
    @State private var bannerHeight: CGFloat = 0
    /// Where the Composer and what sits on it begin, in the global space,
    /// and how far it is from there to the screen's bottom.
    @State private var bottomEdge = ChatTimelineBottomEdge()
    @State private var surfaceHeight: CGFloat = 0
    @State private var collapseRequest = 0
    @State private var jumpToLatestRequest = 0
    @State private var scrollToRowRequest = ChatScrollToRowRequest()
    @State private var findState = ChatFindState()
    /// Whether this Chat has offered the Workspace terminals drawer
    /// (`edgeHandleReserve`).
    @State private var hasOfferedWorkspaceDrawer = false
    @State private var composerKeyboardPresentation: AgentComposerKeyboardPresentation = .hidden
    /// Until the Composer has opened; see `condensesBackgroundWork`.
    @State private var isOpening = true
    /// Bumped to put the Composer's keyboard away before Files covers it.
    @State private var composerKeyboardDismissRequest = 0
    @State private var isConfirmingClose = false
    @State private var openCodeEditFlow: HarnessConfigEditFlow?
    @State private var extensionFlow: HeelersExtensionFlow?
    @State private var showsDroidHook = false
    @State private var ampInstall: AmpPluginInstallSheet.Request?
    @State private var closeRequest = AgentCloseRequest.closeAgent
    @State private var sharedModals = AgentSurfaceModalState()
    @State private var previewedFile: HostFilePreview?
    @State private var previewPace = HostFilePace()
    @State private var switchQuestion: SwitchQuestion?
    private var switchingSetting: AgentSettingOverrides.Setting? {
        get { session.settingOverrides.switchingSetting }
        nonmutating set { session.settingOverrides.switchingSetting = newValue }
    }
    private var isSwitchingSetting: Bool { switchingSetting != nil }
    @State private var welcomeModel: String?
    @State private var welcomeEffort: String?
    @State private var agyModels: [AgyModelCatalog.Choice] = []
    private var codexModelCatalog: CodexModelCatalog { chat?.codexModelCatalog ?? .fallback }
    @State private var permissionErrorMessage: String?
    /// The Workspace drawer's panel, while the back header's menu owns it.
    @State private var isHeaderDrawerOpen = false
    /// The Background Work strip's height over the staging bar; zero while
    /// it lists nothing.
    @State private var backgroundWorkHeight: CGFloat = 0
    @State private var isShowingBackgroundWork = false
    @State private var isShowingSwarm = false
    @State private var isChoosingConversation = false
    /// The row the Background Work sheet opened from.
    @State private var backgroundWorkFocus: String?
    /// This view's own window, for hosts without a scene root.
    @State private var mountedWindow = WindowReference()
    @State private var windowControlsHeight: CGFloat = 0
    @State private var checkAgain: ChatCheckAgainHold?
    @State private var checkAgainTask: Task<Void, Never>?
    /// Shared with the terminal: one reading preference across surfaces.
    @AppStorage("agent.back-header-expanded") private var isBackHeaderExpanded = false
    @AppStorage(ChatFoldSettings.defaultsKey) private var foldsFinishedTurns = ChatFoldSettings.defaultValue
    @AppStorage(ChatBackgroundWorkStyle.foldedDefaultsKey) private var foldsBackgroundWork = true
    @AppStorage(ChatTextSettings.sizeOffsetKey) private var storedChatSize = ChatTextSettings.defaultPercent
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @AppStorage(ChatTextSettings.useTerminalFontKey) private var useTerminalFont = false
    @AppStorage(ChatTextSettings.fontKey) private var chatFont = ChatFontOption.system
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.themeAppearance) private var themeAppearance
    /// The terminal's theme for this appearance, which Chat wears too.
    @Environment(\.themeColors) private var themeColors
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.portPreviewOpener) private var portPreview
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sceneWindow) private var sceneWindow
    @Environment(\.detailCrossfade) private var detailCrossfade
    @Environment(\.consoleHostFilter) private var hostFilter
    @Environment(\.revealDetailSidebar) private var revealDetailSidebar
    @Environment(\.talkToAgent) private var talkToAgent
    @Environment(\.showsDetailBackButton) private var showsBackButton
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    @Environment(\.detailTopChromeInset) private var topChromeInset
    @Environment(\.detailBarRow) private var barRow
    @Environment(\.portraitCoverHeaderFrame) private var portraitCoverHeaderFrame
    @Environment(\.duoTopCameraSideFrame) private var duoTopCameraSideFrame
    @Environment(\.isDuoInnerPortrait) private var isDuoInnerPortrait
    @State private var nextPillMaxX: CGFloat? = nil
    @State private var typingPromptPause = TypingPromptPause()
    @State private var reconnectGrace = ReconnectVisibilityGrace()
    @Environment(\.noteUserTyping) private var noteUserTyping
    @Environment(\.detailSurfaceEdges) private var surfaceEdges

    init(
        agent: ConsoleAgent,
        program: ChatProgram,
        console: ConsoleStore,
        terminal: TerminalSettings,
        hosts: [Host],
        session: AgentComposerSession,
        keyboardHandoff: TerminalKeyboardHandoff,
        keyboardInset: TerminalKeyboardInset,
        isOnStage: @escaping () -> Bool,
        onSwitch: @escaping (ConsoleAgent.ID) -> Void,
        onClosed: @escaping () -> Void,
        canOpenTerminal: Bool,
        isOpeningTerminal: Bool,
        openTerminal: @escaping () -> Void,
        showChanges: (() -> Void)?,
        showFiles: (() -> Void)? = nil,
        workspaceDrawer: WorkspaceTerminalDrawer?,
        selectSurface: @escaping (AgentDetailSurface) -> Void
    ) {
        self.agent = agent
        self.program = program
        self.console = console
        self.terminal = terminal
        self.hosts = hosts
        self.session = session
        self.keyboardHandoff = keyboardHandoff
        self.keyboardInset = keyboardInset
        self.isOnStage = isOnStage
        self.onSwitch = onSwitch
        self.onClosed = onClosed
        self.canOpenTerminal = canOpenTerminal
        self.isOpeningTerminal = isOpeningTerminal
        self.openTerminal = openTerminal
        self.showChanges = showChanges
        self.showFiles = showFiles
        self.workspaceDrawer = workspaceDrawer
        self.selectSurface = selectSurface
        // Chat lists only the skills its `/` menu sends, in the menu, the
        // Skills sheet and the tools keyboard alike.
        _skillsStore = State(
            initialValue: AgentTerminalView.makeSkillsStore(for: agent, console: console) {
                ChatCommandMenu.offers($0, for: program)
            })
        let paneID = agent.agent.paneID
        let hostID = agent.hostID
        let corePin = session.corePin
        _closer = State(
            initialValue: ClosePaneStore(paneTitle: AgentTerminalView.displayTitle(for: agent)) {
                [console] in
                try await console.closePane(paneID, on: hostID, keepingTo: corePin)
            })
        let initialMessages = session.composer.messages
        let initialStatuses = console.chatStore(for: agent, program: program)?.sendStatuses ?? [:]
        _syncState = State(
            initialValue: ChatSurfaceSyncState(
                hasPendingEchoes: !ChatComposerEchoes.pending(initialMessages, statuses: initialStatuses).isEmpty,
                isComposerSending: initialMessages.contains { $0.state == .sending }))
    }

    /// The Agent's Chat; nil while its Host is not in the catalog.
    private var chat: AgentChatStore? {
        console.chatStore(for: agent, program: program)
    }

    var body: some View {
        let _ = PerfTrace.count("AgentChatSurfaceView.body")
        let _ = ensureChatVisibleIfOnStage()
        let _ = surfaceSync.refreshContext(surfaceSyncContext)
        AgentDetailViewport(window: sceneWindow?.window ?? mountedWindow.window) {
            presentedSurface
                .environment(\.agentDisplayDensity, density)
                .environment(\.chatTextPercent, ChatTextSettings.percent(stored: storedChatSize))
        }
        .confirmationDialog(
            switchQuestion?.title ?? "", isPresented: switchQuestionShown, titleVisibility: .visible,
            presenting: switchQuestion
        ) { question in
            Button(question.yes) { answerSwitch(true) }
            Button("No, go back", role: .cancel) { answerSwitch(false) }
        } message: { question in
            Text(verbatim: question.detail)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
            if abs(height - surfaceHeight) > 0.5 { surfaceHeight = height }
        }
        // Keyboard avoidance is `TerminalKeyboardInset`'s, as on the
        // terminal, so swapping surfaces never changes the proposal.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        // Registered so the Composer's ⌘↩ has a surface to belong to; ⌘E
        // has nothing to toggle here.
        .modifier(ConsoleTerminalCommandRegistration(
            agentID: agent.id,
            isFocused: false,
            isPresenting: sharedModals.isPresenting
                || isConfirmingClose
                || isShowingBackgroundWork
                || isShowingSwarm
                || switchQuestion != nil
                || openCodeEditFlow != nil
                || extensionFlow != nil
                || showsDroidHook
                || ampInstall != nil
                || isChoosingConversation
                || previewedFile != nil
                || permissionErrorMessage != nil,
            isOnStage: { @MainActor in isOnStage() },
            toggleInputMode: nil,
            inputMode: .composer))
        .task { composer.open() }
        .onChange(of: isChatQuietlyRecovering, initial: true) { _, recovering in
            reconnectGrace.update(isRecovering: recovering)
        }
        .sheet(item: $openCodeEditFlow) { flow in
            OpenCodePluginEditSheet(flow: flow)
        }
    }

    private var presentedSurface: some View {
        lifecycleSurface
        .modifier(AgentSurfaceSheetsModifier(
            modals: $sharedModals,
            agent: agent,
            console: console,
            terminal: terminal,
            hosts: hosts,
            session: session,
            skills: skills,
            onInsertSkill: { composer.insertIntoDraft($0.chatInsertionText) },
            onSwitchAgent: { switchToAgent($0) },
            onDismissCloseFailure: { closer.dismissFailure() }))
        .sheet(isPresented: $isShowingBackgroundWork) {
            if let chat {
                ConsoleSheetContent(ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)) {
                    ChatBackgroundWorkSheet(
                        chat: chat, isHostConnected: isHostConnected, focus: backgroundWorkFocus,
                        sheetPresentation: $0)
                }
            }
        }
        .sheet(isPresented: $isShowingSwarm) {
            if let chat {
                ConsoleSheetContent(ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)) {
                    ChatSwarmSheet(
                        chat: chat, isHostConnected: isHostConnected, sheetPresentation: $0)
                }
            }
        }
        .sheet(isPresented: $isChoosingConversation) {
            if let chat {
                ChatCandidatePickerView(chat: chat, corePin: session.corePin)
            }
        }
        .fullScreenCover(item: $previewedFile) { preview in
            filePreview(preview)
        }
        .alert("Couldn't Change Setting", isPresented: Binding(
            get: { permissionErrorMessage != nil },
            set: { if !$0 { permissionErrorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(permissionErrorMessage ?? "")
        }
    }

    private func filePreview(_ preview: HostFilePreview) -> some View {
        let insert: () -> Void = {
            let usesWindowsFiles = console.capabilities(for: agent.hostID).offersWindowsFiles
            let path = agent.directory.map {
                HostFilesBrowser.reference(
                    to: preview.path,
                    from: usesWindowsFiles ? RemoteFilePath.windowsForSFTP($0) : $0)
            } ?? preview.path
            composer.insertIntoDraft(path)
            previewedFile = nil
        }
        return HostFilePreviewView(preview: preview, insertPath: showFiles == nil ? nil : insert)
            .onDisappear { preview.discard() }
    }

    /// Hides the Chat in place once the router says Chat left.
    private func watchStageExit() {
        stageExit?.cancel()
        stageExit = ChatStageExit.watch(isOnStage: isOnStage) { [chat, viewerID, composer, surfaceSync] in
            surfaceSync.stop()
            chat?.hide(viewerID)
            composer.voice.composerDidLeaveScreen()
            answerSwitch(false)
            cancelCheckAgain()
            stageExit = nil
        }
    }

    private var lifecycleSurface: some View {
        chatSurface
        .wearsTheme(chatThemeColors)
        .onAppear {
            isOpening = false
            closer.didReturnToScreen()
            stageExit?.cancel()
            stageExit = nil
            surfaceSync.start(surfaceSyncContext)
            if isOnStage() {
                // The outgoing surface may have paused the shared inset for
                // its tools dock.
                prepareComposerKeyboardPresentation(composerKeyboardPresentation)
                chat?.show(viewerID)
            }
            // The dissolve waits for the list's first positioned layout;
            // anything else is in place as it appears.
            if presentation != .timeline { detailCrossfade?.contentDidAppear() }
        }
        .onDisappear {
            closer.didLeaveScreen(
                reportingTo: console.outcomeReporter(
                    on: agent.hostID, title: String(localized: "Couldn't Close Agent")))
            // SwiftUI also hands out disappears nobody caused; the router
            // says whether Chat really left.
            watchStageExit()
        }
        .onChange(of: foldsFinishedTurns) { _, _ in
            surfaceSync.resync(surfaceSyncContext)
        }
        .onChange(of: agent.id) { _, _ in
            surfaceSync.resync(surfaceSyncContext)
        }
        .background {
            ChatComposerDraftObserver(
                composer: composer,
                chat: chat,
                skills: skills,
                typingPromptPause: typingPromptPause,
                noteUserTyping: noteUserTyping)
        }
        .onChange(of: chat.map(ObjectIdentifier.init)) {
            ChatStageEntry.chatDidChange(to: chat, viewer: viewerID, isOnStage: isOnStage())
            surfaceSync.resync(surfaceSyncContext)
            // A wait after a disappear holds the Chat it began with, so it
            // would hide only the ended one and leave this one reading.
            if stageExit != nil { watchStageExit() }
        }
        // The writer's lock can become readable after Chat has loaded the
        // session. Bind when its displayed draft owner becomes available.
        .onChange(of: chat?.composerSessionID, initial: true) { _, session in
            if program.pinsComposerToSession || chat?.tracksConversationDraft == true {
                composer.bindChatDraft(to: session, program: program)
            }
        }
        .onChange(of: chat?.conversationGeneration, initial: true) { _, generation in
            guard generation != nil else { return }
            welcomeModel = nil
            welcomeEffort = nil
        }
        .modifier(ComposerFollowWatch(chat: chat, composer: composer))
        .onChange(of: sharedModals.isPresenting) { _, isPresenting in
            if !isPresenting, composerKeyboardPresentation == .hidden {
                keyboardInset.reconcileDismissedIfNeeded()
            }
        }
        .onChange(of: showsBlockedCard) { _, isReplaced in
            if isReplaced { composer.voice.cancel() }
            guard isReplaced, composerKeyboardPresentation == .tools else { return }
            prepareComposerKeyboardPresentation(.hidden)
            composerKeyboardPresentation = .hidden
        }
        .task(id: "\(agent.hostID)-\(console.hostConnectionGenerations[agent.hostID] ?? 0)-\(isHostConnected)") {
            guard isHostConnected, let skills else { return }
            await waitForInitialTranscriptLoad()
            guard !Task.isCancelled else { return }
            await skills.loadIfNeeded()
        }
        .onChange(of: skillNames, initial: true) { _, names in
            chat?.skillsDidLoad(names)
            surfaceSync.resync(surfaceSyncContext)
        }
        .onChange(of: isHostConnected, initial: true) { _, isConnected in
            if isConnected { previewPace.reset() }
            chat?.hostConnectionChanged(isConnected)
        }
        // The transcript records the mode as snapshots, and not every change
        // (plan approval moves to auto unrecorded); the footer shows it live.
        // Coalesce screen reads and idle usage refresh behind the initial
        // transcript load so cold open never issues duplicate `readAgentScreen`
        // SSH execs before the transcript arrives.
        .task(id: "\(agent.id)-\(agent.agent.status)-\(chat?.agent.status.rawValue ?? "")-\(chat?.conversationGeneration ?? 0)-\(console.hostConnectionGenerations[agent.hostID] ?? 0)-\(console.hostStatuses[agent.hostID] == .connected)-\(console.isHostReadyForInput(agent.hostID))") {
            await refreshScreenAndIdleUsage()
        }
        .task(id: "\(program)-\(console.hostConnectionGenerations[agent.hostID] ?? 0)-\(console.isHostReadyForInput(agent.hostID))") {
            await loadAgyModels()
        }
    }

    // MARK: Layout

    private var themePalette: TerminalThemePalette {
        terminal.themes.selection(for: themeAppearance).palette(for: themeAppearance)
    }

    private var chromeColorScheme: ColorScheme {
        themeColors.colorScheme ?? themeAppearance
    }

    /// Chat-only Emerald OLED × Warm Obsidian theme, leaving Terminal, Sidebar,
    /// Agents, Queue, Swarms, and Settings untouched.
    private var chatThemeColors: ThemeColors {
        ChatVisualStyle.themeColors(for: chromeColorScheme)
    }

    private var isBoundAntigravity: Bool {
        program == .agy && console.capabilities(for: agent.hostID).requiresBoundAntigravity
    }

    private var isCheckingAntigravityConversation: Bool {
        chat != nil && isBoundAntigravity && console.awaitsAntigravityCheck(agent.id)
    }

    private var headerStatus: ChatCatchUp.Header {
        console.chatHeaderStatus(for: agent.hostID, hostName: agent.hostName,
            catchUp: chat?.catchUpPresentation ?? .none, checkingConversation: isCheckingAntigravityConversation)
    }

    private var showsChatInput: Bool {
        !console.capabilities(for: agent.hostID).readOnlyChatPrograms.contains(program)
    }

    private var chatSurface: some View {
        conversation
        .overlay(alignment: .bottom) { floatingTimelineControls }
        .overlay {
            if let workspaceDrawer {
                keyboardCarryingDrawer(workspaceDrawer).palette(themePalette)
                    .openedFromHeader($isHeaderDrawerOpen, panelTop: topInset + 8)
            }
        }
        // Above the staging bar, which stays next to the Composer it feeds.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            backgroundWorkStrip
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComposerStagingStatusBar(staging: session.staging)
                .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // On the chrome alone: the list keeps its frame and follows through
            // its bottom inset, as resizing it each frame is slow and leaves it
            // out of step with the edge it measures against. The tools dock is
            // not a keyboard that moves.
            //
            // Keyed on the Composer's own inputs, with Host telemetry and the
            // Agent switcher isolated to their own child slots so 1-second
            // transcript polls, scroll-state changes, and other Agents' status
            // updates never rebuild `AgentComposerView` or re-measure the draft.
            if showsChatInput {
                KeyedContent(key: composerChromeKey) { composerChrome }
                    .equatable()
                    // Its own background, so the fade rides every change of the
                    // Composer's place and height with it: the keyboard, the
                    // input's fold, the strip of work folding over it.
                    .background {
                        ChatBottomFade(color: chatThemeColors.background)
                            .ignoresSafeArea(.container, edges: .horizontal)
                    }
                    .keyboardLiftPadding(
                        keyboardInset, restingInset: composerKeyboardLayout.contentInset,
                        isEnabled: composerKeyboardPresentation != .tools)
            } else {
                AgentBottomControlBar(model: bottomBarModel, switcher: agentSwitcher, trailingPadding: 8)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)
                    .frame(height: AgentDisplayDensity.controlHeight)
                    .background(alignment: .top) {
                        Rectangle()
                            .fill(Color(uiColor: .separator))
                            .frame(height: 1 / max(displayScale, 1))
                    }
                    .background(ThemeVeil.strip.ignoresSafeArea(edges: .bottom))
            }
        }
        // The Composer's fold and the condensed background work change the
        // chrome's height with the keyboard. Out here, so the conversation
        // above them eases along instead of jumping to the final layout.
        .animation(
            reduceMotion ? nil : .spring(response: 0.266, dampingFraction: 1),
            value: condensesBackgroundWork)
        // Folding the background work by hand gives the conversation the
        // same room, the same way.
        .animation(
            reduceMotion ? nil : .spring(response: 0.266, dampingFraction: 1),
            value: foldsBackgroundWork)
        // In place at the system keyboard's last height, as on the terminal,
        // and shown only while the Composer has switched to it.
        .overlay(alignment: .bottom) {
            if showsChatInput, composerKeyboardPresentation != .hidden {
                let isToolsShown = composerKeyboardPresentation == .tools
                let toolsKey = ChatToolsKeyboardKey(
                    isToolsShown: isToolsShown,
                    height: composerKeyboardLayout.availableToolsHeight,
                    skillsID: skills.map(ObjectIdentifier.init),
                    snippetsID: ObjectIdentifier(terminal.snippets),
                    agentKeysID: isBoundAntigravity ? nil : ObjectIdentifier(session.agentKeys))
                KeyedContent(key: toolsKey) {
                    AgentChatToolsKeyboard(
                        insertText: { composer.insertIntoDraft($0) },
                        skills: skills.map { store in
                            TerminalSkillsContext(store: store) { sharedModals.viewingSkill = $0 }
                        },
                        snippets: terminal.snippets,
                        manageSnippets: { sharedModals.isManagingSnippets = true },
                        agentKeys: isBoundAntigravity ? nil : session.agentKeys,
                        height: composerKeyboardLayout.availableToolsHeight)
                    .customKeyboardForTabNavigation(isToolsShown)
                    .opacity(isToolsShown ? 1 : 0)
                    .disabled(!isToolsShown)
                    .allowsHitTesting(isToolsShown)
                    .accessibilityElement(children: isToolsShown ? .contain : .ignore)
                    .accessibilityHidden(!isToolsShown)
                }
                .equatable()
            }
        }
        .padding(.top, topInset)
        .overlay(alignment: .top) {
            AgentStatusBarScrim(
                color: chatThemeColors.background,
                style: AgentStatusBarScrimStyle.resolve(
                    statusBarInset: statusBarInset,
                    isDuoInnerPortrait: isDuoInnerPortrait,
                    isDuoOuterDisplay: fitsAgentDetailToWindow))
        }
        .overlay(alignment: .top) {
            ChatStickyUserMessageOverlay(
                controls: floatingControls,
                timeline: activeTimeline,
                showsTimeline: presentation == .timeline && !hidesConversation && checkAgain == nil && !findState.isPresented,
                placement: stickyHeaderPlacement,
                onTap: { rowID in
                    scrollToRowRequest = ChatScrollToRowRequest(
                        nonce: scrollToRowRequest.nonce &+ 1, rowID: rowID)
                })
        }
        .overlay(alignment: .top) {
            if findState.isPresented {
                ChatFindBarOverlay(
                    state: findState,
                    timeline: activeTimeline,
                    topPadding: max(statusBarInset, topInset) + 4,
                    onJump: { rowID in
                        scrollToRowRequest = ChatScrollToRowRequest(
                            nonce: scrollToRowRequest.nonce &+ 1, rowID: rowID)
                    })
            }
        }
        .agentDetailHiddenNavigationChrome(
            keyboardInset: keyboardInset,
            mountedWindow: mountedWindow,
            windowControlsHeight: $windowControlsHeight,
            surfaceBackground: chatThemeColors.background,
            surfaceEdges: surfaceEdges,
            showsBackButton: showsBackButton,
            portraitCoverHeaderFrame: portraitCoverHeaderFrame,
            controlPlacement: headerControlPlacement,
            palette: themePalette,
            isHeaderExpanded: $isBackHeaderExpanded)
    }

    /// The trajectory and scroll-to-latest controls float over the timeline without reserving a row.
    private var floatingTimelineControls: some View {
        ChatFloatingTimelineControlsOverlay(
            controls: floatingControls,
            timeline: activeTimeline,
            showsTimeline: presentation == .timeline,
            collapse: { collapseRequest += 1 },
            jumpToLatest: { jumpToLatestRequest += 1 })
        .onChange(of: workspaceDrawer != nil, initial: true) { _, offers in
            if offers, !hasOfferedWorkspaceDrawer { hasOfferedWorkspaceDrawer = true }
        }
    }

    /// How much further than their own margin Chat's rows keep from the
    /// trailing edge, for the Workspace terminals handle resting there. Kept
    /// while the back header is out and the handle hides, so folding the
    /// header does not re-measure every row, and once offered, through a
    /// reconnect that empties the Workspace's Terminals for a moment, so the
    /// rows do not re-wrap twice.
    private var edgeHandleReserve: CGFloat {
        guard workspaceDrawer != nil || hasOfferedWorkspaceDrawer else { return 0 }
        return max(0, WorkspaceTerminalDrawer.contentClearance - ChatTimelineMetrics.horizontalPadding)
    }

    /// The timeline runs edge to edge: under the status bar, the back
    /// header and the banners over its top, and under the Composer and the
    /// home indicator below. At rest its rows sit between them.
    private var conversation: some View {
        ZStack(alignment: .top) {
            ChatTimelineBodySlot(
                timeline: activeTimeline,
                syncState: syncState,
                collapseRequest: collapseRequest,
                jumpToLatestRequest: jumpToLatestRequest,
                scrollToRowRequest: scrollToRowRequest,
                topObstruction: topInset + headerObstruction + bannerHeight,
                stickyTopReferenceY: stickyHeaderPlacement.nestledVisualBottom,
                bottomEdge: bottomEdge,
                trailingReserve: edgeHandleReserve,
                textSize: dynamicTypeSize,
                textPercent: ChatTextSettings.percent(stored: storedChatSize),
                density: density,
                font: chatFont,
                reading: useTerminalFont ? .terminal(terminal.fonts.selection, points: Int(terminal.zoom.fontSize)) : .proportional,
                hidesFromAccessibility: presentation != .timeline,
                // Check Again's answer may fill the timeline under the held
                // placeholder; it shows when the hold eases to the answer.
                isHidden: hidesConversation || checkAgain != nil,
                topInset: topInset,
                showsLoadingRowsOverlay: presentation == .timeline,
                actions: timelineActions)
            if presentation != .timeline, presentation != .readFailed {
                GeometryReader { proxy in
                    ScrollView {
                        placeholder
                            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                // The scroll view reaches under the Composer, whose glass
                // shows what passes beneath: a placeholder taller than the
                // room the keyboard leaves ran under it. It still passes
                // under the header and banners above.
                .mask(alignment: .bottom) {
                    Rectangle().padding(.top, -(topInset + headerObstruction + bannerHeight))
                }
                .padding(.top, headerObstruction + bannerHeight)
            }
            banners
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                    if abs(height - bannerHeight) > 0.5 { bannerHeight = height }
                }
                .padding(.top, headerObstruction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { edge in
            bottomEdge.update(
                edge: edge, keyboardLift: keyboardLift,
                keyboardIsFalling: keyboardInset.keyboardRideTarget == 0)
        }
    }

    /// Whether the reason Chat shows takes the place of rows it keeps, such
    /// as OpenCode on its home screen: the placeholder over them has no
    /// background of its own.
    private var hidesConversation: Bool {
        if case .unavailable(let reason) = presentation { return reason.hidesConversation }
        return false
    }

    /// Controls moved to the bottom bar, so the top edge carries no header obstruction.
    private var headerObstruction: CGFloat { 0 }

    @ViewBuilder
    private var placeholder: some View {
        if chat?.isReadingSavedCopy == true, presentation != .timeline {
            ChatConversationSkeleton(caption: String(localized: "Loading conversation…"))
                .accessibilityIdentifier("chat.restoring-cache")
        } else {
            presentationPlaceholder
        }
    }

    @ViewBuilder
    private var presentationPlaceholder: some View {
        switch presentation {
        case .timeline, .readFailed:
            EmptyView()
        case .departed(let departure):
            ContentUnavailableView(
                departure.title, systemImage: departure.systemImage, description: Text(departure.explanation))
            .accessibilityIdentifier("chat.departed")
        case .locating:
            ChatLocatingView()
        case .readTimedOut:
            ChatReadTimeoutView(
                timeoutRetry: chat?.timeoutRetry, isChecking: checkAgain != nil,
                retryNow: { startCheckAgain() },
                showAgentTerminal: { showAgentTerminal() })
        case .awaitingHost:
            // The banner above says how the connection is going.
            ContentUnavailableView(
                "Nothing Saved Yet", systemImage: "tray",
                description: Text(
                    "Chat shows this conversation once its Host connects. This device hasn't saved any of it."))
            .accessibilityIdentifier("chat.awaitingHost")
        case .empty:
            ChatEmptyConversationView()
        case .unavailable(let reason) where reason.isAwaitingFirstMessage:
            // A new conversation: the Composer starts it.
            ChatEmptyConversationView(description: reason.explanation)
        case .unavailable(let reason):
            ChatUnavailableView(
                reason: reason, launchNotice: chat?.launchNotice, isChecking: checkAgain != nil,
                retry: { startCheckAgain() },
                showAgentTerminal: { showAgentTerminal() },
                chooseConversation: offersCandidates ? { isChoosingConversation = true } : nil,
                reviewEdit: openCodeEditAction,
                addExtension: { extensionFlow = console.heelersExtensionFlow(for: agent.id, keepingTo: session.corePin) },
                installDroidHook: console.capabilities(for: agent.hostID).offersDroidChatHook ? { showsDroidHook = true } : nil,
                installAmp: {
                    if let place = chat?.ampConnection?.location {
                        ampInstall = .init(place: place, updating: reason == .amp(.update))
                    }
                })
            .sheet(item: $extensionFlow) { flow in
                HeelersExtensionSheet(flow: flow)
            }
            .sheet(isPresented: $showsDroidHook) {
                DroidHookSheet(host: agent.hostName) { action in
                    try await console.configureDroidChatHook(action, on: agent.hostID, keepingTo: session.corePin)
                }
            }
            .sheet(item: $ampInstall) { request in
                if let connection = chat?.ampConnection {
                    AmpPluginInstallSheet(host: agent.hostName, account: hosts.first { $0.id == agent.hostID }?.username,
                                          place: request.place, updating: request.updating, connection: connection,
                                          installed: { chat?.retry() })
                }
            }
        case .disconnected:
            ContentUnavailableView {
                Label("Not Connected", systemImage: "wifi.slash")
            } description: {
                Text("Chat shows the conversation once this Agent's Host connects.")
            } actions: {
                Button("Reconnect") {
                    let hostID = agent.hostID
                    _ = console.requestChatReconnect(for: hostID)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("chat.reconnect")
            }
        }
    }

    private var openCodeEditAction: (() -> Void)? {
        guard !console.capabilities(for: agent.hostID).readOnlyChatPrograms.contains(.opencode) else { return nil }
        return { reviewOpenCodeEdit() }
    }

    private func reviewOpenCodeEdit() {
        openCodeEditFlow = console.openCodePluginEditFlow(for: agent.id, keepingTo: session.corePin)
    }

    /// Listing keeps to this detail's core, as everything it does on an address does.
    private var offersCandidates: Bool {
        (chat?.offersCandidates ?? false) && !console.hasLeftCore(session.corePin, on: agent.hostID)
    }

    /// Always present, so its measured height drops to zero with the last
    /// banner.
    private var banners: some View {
        let banners = bannerContent
        return VStack(spacing: 6) {
            if let id = chat?.droidSessionID {
                HStack(spacing: 6) {
                    Image(systemName: "number")
                    Text(verbatim: id)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .accessibilityLabel(Text("\(program.chatName) session \(id)"))
            }
            if let chat, let revision = chat.blocked.droidRevision, revision.session == chat.composerSessionID {
                @Bindable var draft = revision
                VStack(alignment: .leading) {
                    TextField(program == .devin ? String(localized: "Plan feedback") : String(localized: "Spec feedback"), text: $draft.text, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                    if let notice = revision.notice { Text(verbatim: notice).font(.caption) }
                    Button("Send Feedback") {
                        Task {
                            if await composer.sendDroidRevision(revision, policy: sendPolicy, readScreen: readAgentScreen),
                               chat.blocked.droidRevision === revision { chat.blocked.droidRevision = nil }
                        }
                    }
                    .disabled(revision.text.isEmpty || revision.isSending || revision.outcomeUnknown)
                }
                .padding(.horizontal, 12)
            }
            if let reason = chat?.blocked.droidStartupGuidance, chat?.droidSessionID == nil {
                Button(action: openTerminal) {
                    Label {
                        Text(verbatim: agent.hostName + " · " + agent.agent.paneID + "\n" + reason)
                            .font(.caption).multilineTextAlignment(.leading)
                    } icon: { Image(systemName: "terminal") }
                }
                .padding(.horizontal, 12)
            }
            ForEach(banners) { @Sendable banner in
                MainActorContent {
                    ChatBanner(
                        systemImage: banner.systemImage, text: banner.text,
                        showsProgress: banner.showsProgress, actionTitle: banner.actionTitle,
                        action: banner.action, secondaryActionTitle: banner.secondaryActionTitle,
                        secondaryAction: banner.secondaryAction, dismiss: banner.dismiss,
                        retryCountdown: banner.retryCountdown)
                }
            }
            ChatSyncingCachedBannerSlot(
                timeline: activeTimeline,
                isEligible: presentation == .timeline
                    && chat?.conversationChrome.isFromCache == true
                    && isHostConnected
                    && chat?.conversationChrome.readFailure == nil
                    && banners.isEmpty
                    && !reconnectGrace.isQuiet)
        }
        .chatContentColumn()
        .padding(.top, banners.isEmpty ? 0 : 6)
        .padding(.bottom, banners.isEmpty ? 0 : 2)
    }

    /// Main-actor isolated, and so Sendable for `banners`' `@Sendable`
    /// rows, like `AgentDetailHeaderAction` (#471).
    @MainActor
    private struct Banner: Identifiable {
        let id: String
        let systemImage: String
        let text: String
        var showsProgress = false
        var actionTitle: String?
        var action: (() -> Void)?
        var secondaryActionTitle: String?
        var secondaryAction: (() -> Void)?
        var dismiss: (() -> Void)?
        var retryCountdown: ChatRetryCountdown?
    }

    private var isChatQuietlyRecovering: Bool {
        if headerStatus.recoveryTitle != nil { return true }
        return presentation == .timeline
            && chat?.conversationChrome.isFromCache == true
            && isHostConnected
            && chat?.conversationChrome.readFailure == nil
    }

    private var bannerContent: [Banner] {
        let checking = isCheckingAntigravityConversation
        let suppressQuietConnectBanner = presentation == .timeline && reconnectGrace.isQuiet
        let lines = ChatBannerLine.lines(
            hostStatus: console.hostStatuses[agent.hostID], chrome: chat?.conversationChrome,
            hasPendingEchoes: syncState.hasPendingEchoes, launchNotice: chat?.visibleLaunchNotice,
            departure: console.chatDeparture(of: agent.id)
        ).filter { line in
            if checking, case .unavailable(.noSession, _) = line { return false }
            if suppressQuietConnectBanner, case .connecting(showingSavedMessages: true) = line {
                return false
            }
            return true
        }
        var banners = lines.map { line in
            var banner = Banner(
                id: line.id, systemImage: line.systemImage, text: line.text, showsProgress: line.showsProgress)
            switch line {
            case .connecting:
                // Only offer Reconnect while sleeping in retry backoff; avoid
                // restarting an active `.connecting` dial on repeat taps.
                if case .reconnecting = console.hostStatuses[agent.hostID] {
                    banner.actionTitle = String(localized: "Reconnect")
                    banner.action = {
                        let hostID = agent.hostID
                        _ = console.requestChatReconnect(for: hostID)
                    }
                }
            case .notConnected:
                banner.actionTitle = String(localized: "Reconnect")
                banner.action = {
                    let hostID = agent.hostID
                    _ = console.requestChatReconnect(for: hostID)
                }
            case .readFailure:
                banner.actionTitle = String(localized: "Retry")
                banner.action = { chat?.retry() }
            case .readTimedOut:
                banner.actionTitle = String(localized: "Retry Now")
                banner.action = { chat?.retry() }
                banner.retryCountdown = ChatRetryCountdown(nextAttempt: chat?.timeoutRetry?.nextAttempt)
            case .unavailable(let reason, _):
                if offersCandidates {
                    banner.actionTitle = ChatCandidatePickerView.title
                    banner.action = { isChoosingConversation = true }
                } else if !reason.isWaiting {
                    banner.actionTitle = AgentDetailSurface.terminal.showTitle
                    banner.action = { showAgentTerminal() }
                }
                if reason.offersOpenCodePluginEdit, let openCodeEditAction {
                    banner.secondaryActionTitle = OpenCodePluginEdit.offerTitle
                    banner.secondaryAction = openCodeEditAction
                }
            case .departure:
                banner.actionTitle = AgentDetailSurface.terminal.showTitle
                banner.action = { showAgentTerminal() }
            // The terminal shows nothing wrong, so the guide says what
            // is happening and how to fix it.
            case .launch(let notice):
                if let guide = notice.guideURL {
                    banner.actionTitle = String(localized: "Read More")
                    banner.action = { openURL(guide) }
                }
                banner.dismiss = {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                        chat?.dismissLaunchNotice()
                    }
                }
            }
            return banner
        }
        if chat?.ampConnection?.isReadOnly == true, chat?.displayedAmpBinding != nil {
            banners.append(Banner(id: "rex-amp-read-only", systemImage: "eye", text: AmpChatProblem.readOnly.explanation,
                actionTitle: AgentDetailSurface.terminal.showTitle, action: { showAgentTerminal() }))
        }
        return banners
    }

    // MARK: Conversation

    /// What Chat shows: Check Again holds what it showed while it looks.
    private var presentation: ChatSurfacePresentation {
        checkAgain?.presentation ?? livePresentation
    }

    private var livePresentation: ChatSurfacePresentation {
        if chat == nil, isHostConnected, isBoundAntigravity, console.awaitsAntigravityCheck(agent.id) {
            return .locating
        }
        return ChatSurfacePresentation(
            chrome: chat?.conversationChrome, hasPendingEchoes: syncState.hasPendingEchoes,
            isHostConnected: isHostConnected, checkingLaunch: chat?.isCheckingLaunch ?? false,
            departure: console.chatDeparture(of: agent.id))
    }

    private func startCheckAgain() {
        guard let chat, checkAgain == nil else { return }
        if isOnStage() { chat.show(viewerID) }
        let hold = ChatCheckAgainHold(presentation: presentation)
        withAnimation(ChatCheckAgainHold.animation) {
            checkAgain = hold
        }
        chat.retry()
        // Run outside `.task(id:)`: SwiftUI can send a spurious `onDisappear`
        // on iPhone without a matching `onAppear`, after which `.task` and
        // `.onChange` stop running while Chat stays on stage.
        checkAgainTask?.cancel()
        checkAgainTask = Task { @MainActor in
            await ChatCheckAgainHold.wait { !chat.isRetrying }
            guard !Task.isCancelled, checkAgain?.id == hold.id else { return }
            withAnimation(ChatCheckAgainHold.animation) { checkAgain = nil }
            checkAgainTask = nil
        }
    }

    private func cancelCheckAgain() {
        checkAgainTask?.cancel()
        checkAgainTask = nil
        checkAgain = nil
    }

    /// Check Again's look: what Chat showed when it was tapped, held with
    /// the button busy until the store has looked again and the look has
    /// shown for `minimum`, so a quick answer doesn't cut it short. At
    /// `limit` the hold ends whatever the store is doing.
    struct ChatCheckAgainHold {
        static let minimum: Duration = .milliseconds(800)
        static let limit: Duration = .seconds(8)
        /// Both into the look and out of it to the answer.
        static let animation = Animation.smooth(duration: 0.35)

        let id = UUID()
        let presentation: ChatSurfacePresentation

        @MainActor
        static func wait(
            minimum: Duration = Self.minimum,
            limit: Duration = Self.limit,
            poll: Duration = .milliseconds(50),
            until isAnswered: @MainActor () -> Bool
        ) async {
            let deadline = ContinuousClock.now + limit
            try? await Task.sleep(for: minimum)
            while !Task.isCancelled, !isAnswered(), ContinuousClock.now < deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                try? await Task.sleep(for: min(poll, max(.zero, remaining)))
            }
        }
    }

    /// What the timeline is rebuilt from; anything else it shows comes
    /// with these.
    fileprivate struct TimelineFeed: Equatable {
        var generation: Int
        var revision: Int
        var older: ChatOlderHistory
        var pending: [ChatPendingEcho]
        /// Blocked card answers the entries can't show by themselves.
        var history: BlockedHistory
        /// Output expanded rows read again.
        var outputs: ChatToolOutputs
        /// What decides whether a turn runs or folds.
        var signals: ChatTurnSignals
        var isReady: Bool
    }

    /// Recovers polling if `.onAppear` ran while `isOnStage()` was transiently
    /// false during a navigation or surface transition.
    private func ensureChatVisibleIfOnStage() {
        guard let chat, stageExit == nil, isOnStage(), !chat.viewerTokens.contains(viewerID) else { return }
        guard feedSync.beginShowRecovery() else { return }
        let viewer = viewerID
        let onStage = isOnStage
        let sync = feedSync
        Task { @MainActor in
            sync.endShowRecovery()
            guard onStage(), !chat.viewerTokens.contains(viewer) else { return }
            chat.show(viewer)
        }
    }

    private var surfaceSyncContext: ChatSurfaceSyncMount.Context {
        ChatSurfaceSyncMount.Context(
            console: console,
            agent: agent,
            program: program,
            composer: composer,
            viewerID: viewerID,
            isOnStage: isOnStage,
            fallbackTimeline: fallbackTimeline,
            entriesMemo: entriesMemo,
            feedSync: feedSync,
            syncState: syncState,
            foldsFinishedTurns: foldsFinishedTurns,
            sendRules: sendRules)
    }

    private var timelineActions: ChatTimelineActions {
        ChatTimelineActions(
            loadOlder: { chat?.loadOlder() },
            canLoadOlder: { chat?.canLoadOlder ?? false },
            loadNewer: { chat?.loadNewer() },
            loadOlderAutomatically: { chat?.loadOlder(automatic: true) },
            followingChanged: {
                floatingControls.isFollowing = $0
                chat?.followsTail = $0
            },
            firstPositionedLayout: {
                if let chat { ChatOpenTrace.mark(.firstLayout, chat.agentID) }
                detailCrossfade?.contentDidAppear()
            },
            loadOutput: { chat?.loadOutput($0) },
            missingOutputText: missingOutputText,
            loadImage: { [weak chat] path in
                guard let chat else { throw ChatImagePreviewError.unavailable }
                return try await chat.readImage(at: path)
            },
            previewFile: { [weak chat] path, title in
                guard let chat else { return }
                let files = chat.hostFiles.finishingEachRequest
                let written = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
                let name = RemoteHostPath.lastComponent(of: ChatImagePath.resolve(written, cwd: nil) ?? written)
                composerKeyboardDismissRequest += 1
                previewedFile?.discard()
                previewedFile = HostFilePreview(
                    path: path, name: name, displayTitle: title, size: nil, modified: nil,
                    files: files, hostID: agent.hostID, openedBy: agent.agent.terminalID,
                    cache: console.hostFileCache, pace: previewPace,
                    resolvePath: { try await chat.resolveHostPath(written, files: files) })
            },
            offersFiles: showFiles != nil,
            thumbnails: chat?.thumbnails,
            htmlPreviews: chat?.htmlPreviews,
            openHostLink: { [portPreview] link in
                guard let portPreview, portPreview.accepts(link) else { return false }
                // With the keyboard down, as Files opens.
                composerKeyboardDismissRequest += 1
                return portPreview.open(link)
            },
            collapseAvailabilityChanged: { floatingControls.canCollapseTrajectory = $0 },
            previousMessageAvailabilityChanged: { floatingControls.canJumpToPreviousMessage = $0 },
            stickyUserMessageChanged: { floatingControls.stickyUserMessage = $0 })
    }

    /// What an expanded row whose output was never read says until it can
    /// be: saved entries keep no tool output, and a row expanded before the
    /// transcript opens is read once it does.
    private var missingOutputText: String {
        guard console.hostStatuses[agent.hostID] == .connected else { return String(localized: "Output is available when connected.") }
        if case .unavailable = chat?.conversationChrome.phase { return ChatToolOutputFailure.gone.message }
        return String(localized: "Loading output…")
    }

    // MARK: Composer

    /// What every Skills entry here reads: nil hides them, the `/` menu's included.
    private var skills: SkillsPaneStore? {
        !isBoundAntigravity && console.capabilities(for: agent.hostID).readsProjects ? skillsStore : nil
    }

    /// The `/` menu: the Host's skills once loaded, plus `/compact`.
    private var commands: [ChatCommand] {
        guard !isBoundAntigravity else { return [] }
        return ChatCommandMenu.commands(
            skills: skills?.skills ?? [],
            agentIsIdle: ChatAgentActivity(agent.agent.status) == .idle,
            program: program)
    }

    private var skillNames: Set<String> {
        Set(skills?.skills.map(\.name) ?? [])
    }

    private var sendRules: ChatSendRules {
        ChatSendRules(program: program, commands: commands)
    }

    private var sendPolicy: ComposerDeliveryPolicy {
        var policy = ComposerDeliveryPolicy.chat(
            rules: sendRules, activity: agentActivity, readScreen: readAgentScreen, droidTarget: chat?.droidScreen.droidTarget,
            displayedDroidTarget: { [chat] in chat?.displayedDroidTarget }, confirmSession: confirmSession,
            heldSession: heldSession, sendConcern: sendConcern, willReadScreen: registerSends,
            conversation: conversationStamp, cardShown: { [chat] in chat?.blocked.replacesComposer == true },
            screenClearedBlocked: { [chat] in chat?.blocked.screenProvedLiveComposer == true })
        policy.sessionWrite = chat?.composerWriteCheck(for: composer)
        if let chat, chat.tracksConversationDraft, !program.pinsComposerToSession {
            policy.shownDraftOwner = { chat.composerSessionID }
        }
        if isBoundAntigravity {
            policy.restrictAntigravityToMessages()
        }
        if program == .amp {
            let connection = chat?.ampConnection
            let displayed = chat?.displayedAmpBinding
            policy.submitChat = { id, text in
                guard let connection else { return .refused(.inputNotReady(AmpChatProblem.changed.explanation)) }
                return await connection.send(id: id, text: text, target: displayed)
            }
            policy.verify = nil
            let hasFiles = !composer.imageAttachments.isEmpty
            policy.prependingPreflight { _ in
                hasFiles ? .inputNotReady(String(localized: "Send attachments from the Amp terminal.")) : nil
            }
        }
        // A status-line switch types into the same input line.
        let isSwitching = { isSwitchingSetting }
        let settle = settleUnansweredSwitch
        let session = session
        let isClaude = program == .claude
        policy.prependingPreflight { _ in
            if isSwitching() {
                return .inputNotReady(
                    isClaude
                        ? String(localized: "Claude Code is switching a setting. Try again in a moment.")
                        : String(
                            localized: "The Agent is switching a setting. Try again in a moment.",
                            comment: "Chat status when input is refused because the Agent is switching a setting."))
            }
            // Stop's follow-through types there too (agy's `/tasks`).
            if let hold = session.heldSend() { return hold }
            if let reason = await settle() { return .inputNotReady(reason) }
            return nil
        }
        return policy
    }

    /// Which conversation Chat follows, noted with a refusal.
    private var conversationStamp: (@MainActor () -> Int)? {
        guard let chat else { return nil }
        return { chat.followGeneration }
    }

    /// Whether the program still shows the conversation Chat shows, for a
    /// program that can leave it without herdr reporting it, and for any on a
    /// herdr-core Host. Without a store there is nothing to check with, so
    /// nothing is sent.
    private var confirmSession: (@MainActor () async -> String?)? {
        guard let chat else {
            let program = program
            return { AgentChatStore.uncheckedSessionReason(program) }
        }
        guard chat.confirmsSessionBeforeSend else { return nil }
        let composer = composer
        return { await chat.confirmSessionBeforeSend(for: composer) }
    }

    /// The refusal Chat already knows the check would give, before any await.
    private var heldSession: (@MainActor () -> String?)? {
        guard let chat else { return nil }
        return { chat.sessionRefusalBeforeCheck() }
    }

    /// Hands Chat the Composer's messages as a send's check starts, ahead
    /// of the change that follows the next render, so a new send's witness
    /// mark is on its way before the screen read.
    private var registerSends: @MainActor () -> Void {
        let chat = chat
        let composer = composer
        let rules = sendRules
        return { chat?.updateSends(ChatComposerEchoes.sentMessages(composer.messages, rules: rules)) }
    }

    /// What holds a send the input box would take: a screen showing
    /// another session, or a send the Agent recorded in another one.
    private var sendConcern: @MainActor (String, ANSIScreen) -> String? {
        let chat = chat
        return { text, screen in chat?.sendConcern(for: text, after: screen) }
    }

    /// What herdr reports the Agent doing when asked, not when this view
    /// last rendered.
    private var agentActivity: @MainActor () -> ChatAgentActivity {
        let agentID = agent.id
        return { [console] in
            ChatAgentActivity(console.agents.first { $0.id == agentID }?.agent.status)
        }
    }

    /// The Agent's screen through `agent.read`, for a send and for Stop.
    private var readAgentScreen: @MainActor () async throws -> ANSIScreen {
        let paneID = agent.agent.paneID
        let hostID = agent.hostID
        let chat = chat
        let corePin = session.corePin
        return { [console] in
            let screen = try await console.readAgentScreen(paneID, on: hostID, keepingTo: corePin)
            // A steer shown as returned may since have left the box.
            chat?.inputBoxWasRead(screen)
            return screen
        }
    }

    private var isSessionControlsEnabled: Bool {
        let status = agent.agent.status
        return (status == .idle || status == .done)
            && console.isHostReadyForInput(agent.hostID) && !isCheckingAntigravityConversation
            && !isSwitchingSetting && !syncState.isComposerSending && !session.agentKeys.isRunningQueuedWork
    }

    private var composerChromeKey: ComposerChromeKey {
        let showsBlocked = showsBlockedCard
        let blockedAllowance: CGFloat = showsBlocked ? blockedCardMaxHeight : 0
        let blockedFullAllowance: CGFloat = showsBlocked ? blockedCardFullMaxHeight : 0
        return ComposerChromeKey(
            agent: agent,
            program: program,
            chromeColorScheme: chromeColorScheme,
            availableToolsHeight: composerKeyboardLayout.availableToolsHeight,
            canBeginStaging: session.staging.canBegin,
            canOpenTerminal: canOpenTerminal,
            isOpeningTerminal: isOpeningTerminal,
            hasChanges: showChanges != nil,
            hasFiles: showFiles != nil,
            hasSkills: skills != nil,
            commands: commands,
            capabilities: console.capabilities(for: agent.hostID),
            removesSavedChat: console.isSavedChat(agent.id),
            isConfirmingClose: isConfirmingClose,
            closeRequest: closeRequest,
            sessionSettings: sessionSettings,
            isSessionControlsEnabled: isSessionControlsEnabled,
            switchingSettingRaw: switchingSetting?.rawValue,
            allowsBypassPermissions: session.settingOverrides.allowsBypassPermissions,
            agyModelsCount: agyModels.count,
            codexChoicesCount: codexModelCatalog.choices.count,
            showsBlockedCard: showsBlocked,
            blockedAllowance: blockedAllowance,
            blockedFullAllowance: blockedFullAllowance,
            keyboardPresentation: composerKeyboardPresentation,
            focusRequest: chat?.blocked.composerFocusRequest ?? 0,
            keyboardDismissRequest: composerKeyboardDismissRequest,
            keyboardIsLeaving: keyboardIsLeaving,
            hasSoftwareKeyboard: keyboardInset.height > 0,
            bottomSafeAreaInset: windowBottomSafeArea,
            windowHeight: windowBoundsHeight)
    }

    private var composerStatus: AgentStatus {
        if program == .devin, [.unknown, .idle, .done].contains(agent.agent.status),
           console.tmuxProjection(on: agent.hostID) != nil, chat?.hasActivePinnedTurn == true { return .working }
        return agent.agent.status
    }

    private var composerChrome: some View {
        let hostID = agent.hostID
        return AgentComposerView(
            store: composer,
            status: composerStatus,
            hostTelemetry: nil,
            hostTelemetryProvider: { [console] in
                HostTelemetryPresentation(
                    status: console.hostStatuses[hostID],
                    latency: console.hostLatencies[hostID])
            },
            changes: AgentDetailChanges(rows: console.rowChanges, agent: agent, open: showChanges),
            session: sessionSettings,
            sessionControls: sessionControls,
            chromeColorScheme: chromeColorScheme,
            switcher: TerminalAgentSwitcher(
                items: [],
                selectedID: agent.id,
                onSelect: switchToAgent,
                onTogglePin: { id in
                    console.togglePin(hostID: id.hostID, paneID: id.paneID)
                }),
            switcherProvider: { agentSwitcher },
            bottomBarProvider: { bottomBarModel },
            statusTitle: AgentDetailHeaderTitle(agent),
            statusOnOpenFiles: showFiles.map { openFiles in
                {
                    composerKeyboardDismissRequest += 1
                    openFiles()
                }
            },
            bottomSafeAreaInset: windowBottomSafeArea,
            windowHeight: windowBoundsHeight,
            keyboardHandoff: keyboardHandoff,
            keyboardHeight: composerKeyboardLayout.availableToolsHeight,
            hasSoftwareKeyboard: keyboardInset.height > 0,
            actions: composerActions,
            attachLinksPopover: AttachLinksPopover(
                origin: .composerChip, presentedOrigin: .constant(nil), links: [],
                open: { _ in }, copy: { _ in }),
            // The `/` menu takes the inline Skill suggestions' place; passing
            // the store lets the menu show loading/retry status while probing.
            skills: skills,
            keyboardPresentation: $composerKeyboardPresentation,
            prepareKeyboardPresentation: prepareComposerKeyboardPresentation,
            sendPolicy: sendPolicy,
            commandMenu: commands,
            snippets: terminal.snippets,
            fileCompletionProvider: { [chat, cwd = agent.agent.cwd] in
                ChatFilePathExtractor.extractPaths(
                    from: chat?.conversation.transcript.entries ?? [],
                    workspaceRoot: cwd)
            },
            openAgentTerminal: { showAgentTerminal() },
            inputReplacement: blockedCard,
            focusRequest: chat?.blocked.composerFocusRequest ?? 0,
            keyboardDismissRequest: composerKeyboardDismissRequest,
            collapsesWithoutKeyboard: true,
            keyboardIsLeaving: keyboardIsLeaving,
            interrupt: stopInterrupt)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
    }

    /// Yields briefly while a visible Chat is confirming its initial transcript
    /// or filling the first screen, so secondary SSH execs (`readAgentScreen`,
    /// `claudePermissionLaunch`, `agy models`) do not contend with the initial
    /// SFTP transcript open.
    private func waitForInitialTranscriptLoad() async {
        guard let chat else { return }
        let deadline = ContinuousClock.now + ConsoleStore.foregroundChatLoadYieldCap
        while !Task.isCancelled, ContinuousClock.now < deadline, chat.isPerformingForegroundInitialLoad {
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                return
            }
        }
    }

    /// Runs a Host script, so only where the Host runs them.
    private func loadAgyModels() async {
        guard program == .agy, console.capabilities(for: agent.hostID).readsProjects,
            console.isHostReadyForInput(agent.hostID)
        else { return }
        if agyModels.isEmpty {
            await waitForInitialTranscriptLoad()
            guard !Task.isCancelled, console.isHostReadyForInput(agent.hostID) else { return }
        }
        if let models = try? await console.fetchAgyModels(on: agent.hostID), !models.isEmpty {
            agyModels = models
        }
    }

    /// One confirmed snapshot for the title's model and the Composer's mode.
    private var sessionSettings: AgentSessionSettings? {
        guard let chat else { return nil }
        let chrome = chat.conversationChrome
        var model = override(.model) ?? chrome.model ?? welcomeModel
        if program == .agy, let raw = model,
            let choice = agyModels.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame })
        {
            model = choice.title
        } else if program == .codex, let raw = model {
            model = codexModelCatalog.displayTitle(for: raw)
        }
        let permissionMode = override(.permissionMode) ?? chrome.permissionMode
        let effort: String?
        if let overridden = override(.effort) {
            effort = overridden.isEmpty ? nil : overridden
        } else if let recorded = chrome.effort {
            effort = recorded
        } else if override(.model) == nil, chrome.model == nil {
            effort = welcomeEffort
        } else {
            effort = nil
        }
        return AgentSessionSettings(model: model, permissionMode: permissionMode, effort: effort)
    }

    private func override(_ setting: AgentSettingOverrides.Setting) -> String? {
        session.settingOverrides.value(setting, over: recordedSettings)
    }

    private func setOverride(_ setting: AgentSettingOverrides.Setting, _ value: String?) {
        session.settingOverrides.set(setting, value, over: recordedSettings)
    }

    /// The transcript's mode, model and effort, which the overrides stand over.
    private var recordedSettings: [String?] {
        let chrome = chat?.conversationChrome
        return [chrome?.permissionMode, chrome?.model, chrome?.effort]
    }

    /// Session settings switched from Chat's header or status line.
    private var sessionControls: AgentSessionControls? {
        let isEnabled = isSessionControlsEnabled
        switch program {
        case .claude:
            return AgentSessionControls(
                isEnabled: isEnabled,
                isSwitchingPermissionMode: switchingSetting == .permissionMode,
                allowsBypassPermissions: session.settingOverrides.allowsBypassPermissions,
                setPermissionMode: { target in switchSetting(.permissionMode) { await switchPermissionMode(to: target) } },
                setModel: { id in
                    switchSetting(.model) {
                        if let model = await typeCommand("/model \(id)", done: "Set model to", kept: "Kept model as") {
                            setOverride(.model, model)
                        }
                    }
                },
                setEffort: { level in
                    switchSetting(.effort) {
                        if await typeCommand("/effort \(level)", done: "Set effort level to", kept: "Kept effort level as") != nil {
                            setOverride(.effort, level)
                        }
                    }
                })
        case .agy:
            if isBoundAntigravity, chat == nil || console.isSavedChat(agent.id) { return nil }
            let choices = agyModels.isEmpty ? AgyModelCatalog.defaultChoices : agyModels
            guard !choices.isEmpty else { return nil }
            let current = sessionSettings
            let matched = choices.first { $0.matches(model: current?.model) }
            let efforts: [String]
            if let matched {
                efforts = matched.efforts
            } else if let effort = current?.effort, !effort.isEmpty {
                efforts = AgyModelCatalog.effortOrder
            } else {
                efforts = []
            }
            return AgentSessionControls(
                isEnabled: isEnabled,
                modelChoices: choices.map { (id: $0.id, title: $0.title) },
                effortChoices: efforts,
                modelMatches: { model, choiceID in
                    choices.first(where: { $0.id == choiceID })?.matches(model: model) == true
                },
                setPermissionMode: nil,
                setModel: { id in
                    let preferredEffort = sessionSettings?.effort
                    let slug = choices.first(where: { $0.id == id })?.slug(preferringEffort: preferredEffort) ?? id
                    switchSetting(.model) {
                        if let confirmed = await typeAgyCommand("/model \(slug)", kind: .model) {
                            let resolved = AgyModelCatalog.resolveDisplayLabel(confirmed.label, in: choices)
                            setOverride(.model, confirmed.footer?.model ?? resolved.model)
                            setOverride(.effort, (confirmed.footer != nil ? confirmed.footer?.effort : resolved.effort) ?? "")
                        }
                    }
                },
                setEffort: { level in
                    switchSetting(.effort) {
                        if let confirmed = await typeAgyCommand("/effort \(level)", kind: .effort) {
                            if let footer = confirmed.footer {
                                setOverride(.model, footer.model)
                                setOverride(.effort, footer.effort ?? "")
                            } else {
                                setOverride(.effort, confirmed.label.lowercased())
                            }
                        }
                    }
                })
        case .codex:
            let catalog = codexModelCatalog
            let activeModel = sessionSettings?.model
            return AgentSessionControls(
                isEnabled: isEnabled,
                modelChoices: catalog.choices.map { (id: $0.id, title: $0.title) },
                effortChoices: catalog.effortChoices(for: activeModel),
                modelMatches: { model, choiceID in
                    catalog.selectedChoiceID(for: model) == choiceID
                },
                setPermissionMode: nil,
                setModel: { id in
                    switchSetting(.model) {
                        if let confirmed = await typeCodexSettingCommand("/model \(id)") {
                            setOverride(.model, confirmed.model)
                            setOverride(.effort, confirmed.effort ?? "")
                        }
                    }
                },
                setEffort: { level in
                    switchSetting(.effort) {
                        if let confirmed = await typeCodexSettingCommand("/model --reasoning=\(level)") {
                            setOverride(.model, confirmed.model)
                            setOverride(.effort, confirmed.effort ?? "")
                        }
                    }
                })
        case .omp:
            let activeModel = sessionSettings?.model
            var choices = OMPSessionScreen.defaultModelChoices
            if let activeModel,
                OMPSessionScreen.isDisplaySafeModelLabel(activeModel),
                !choices.contains(where: { OMPSessionScreen.model(activeModel, matches: $0.id) })
            {
                choices.insert((id: activeModel, title: activeModel), at: 0)
            }
            return AgentSessionControls(
                isEnabled: isEnabled,
                modelChoices: choices,
                effortChoices: OMPSessionScreen.effortChoices,
                modelMatches: { model, choiceID in
                    OMPSessionScreen.model(model, matches: choiceID)
                },
                setPermissionMode: nil,
                setModel: { id in
                    // Keep scraped display labels display-only; only single-token model IDs may reach the PTY.
                    guard let command = OMPSessionScreen.modelCommand(for: id) else { return }
                    switchSetting(.model) {
                        if let confirmed = await typeOMPSettingCommand(command) {
                            if let model = confirmed.model { setOverride(.model, model) }
                            if let effort = confirmed.effort { setOverride(.effort, effort) }
                        }
                    }
                },
                setEffort: { level in
                    guard let command = OMPSessionScreen.thinkingCommand(for: level) else { return }
                    switchSetting(.effort) {
                        if let confirmed = await typeOMPSettingCommand(command) {
                            if let model = confirmed.model { setOverride(.model, model) }
                            setOverride(.effort, confirmed.effort ?? level)
                        }
                    }
                })
        default:
            return nil
        }
    }

    /// A Composer Send between its first check and its last key, which a
    /// switch would type into.
    private var isComposerSending: Bool {
        composer.messages.contains { $0.state == .sending }
    }

    /// Runs one status-line switch at a time, and none while a Send types.
    private func switchSetting(
        _ setting: AgentSettingOverrides.Setting, _ work: @escaping @MainActor () async -> Void
    ) {
        // A confirmation may close after a turn began; the menu's state is older.
        guard !isSwitchingSetting, !isComposerSending, !session.agentKeys.isRunningQueuedWork,
            agentActivity() == .idle
        else { return }
        switchingSetting = setting
        let settle = settleUnansweredSwitch
        Task {
            defer { switchingSetting = nil }
            if await settle() != nil {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            } else {
                await work()
            }
        }
    }

    /// After a switch whose paste or key got no answer: nothing goes until
    /// the Host answers a read, and then the user hears once that the
    /// command may still be in the Agent's input, as a Composer Send does.
    private var settleUnansweredSwitch: @MainActor () async -> String? {
        let overrides = session.settingOverrides
        let io = chat?.screenIO
        return {
            guard overrides.lastSwitchHasNoAnswer else { return nil }
            guard let io, (try? await io.readScreen()) != nil else {
                return String(localized: "The Host has not answered the last setting change.")
            }
            overrides.lastSwitchHasNoAnswer = false
            return String(localized: "The last setting command may still be in the Agent's input. Check the terminal.")
        }
    }

    /// Types one step of a switch. A refusal typed nothing; any other failure
    /// may still arrive, so it is kept until settled.
    private func typeSwitchStep(
        _ io: BlockedScreenIO, _ typing: BlockedScreenIO.Typing,
        whileShowing check: @escaping @Sendable (ANSIScreen) -> Bool
    ) async throws {
        do {
            try await io.type(typing, whileShowing: check)
        } catch let refusal as HerdrCoreChatTyping.Refusal {
            throw refusal
        } catch {
            session.settingOverrides.lastSwitchHasNoAnswer = true
            throw error
        }
    }

    /// Waits for initial transcript load, then refreshes idle header usage and
    /// performs the single coalesced screen read independently so a slow or
    /// polling usage worker cannot starve footer or input-box reads.
    private func refreshScreenAndIdleUsage() async {
        await waitForInitialTranscriptLoad()
        guard !Task.isCancelled else { return }
        let hostID = agent.hostID
        let console = self.console
        async let usageRefresh: Void = console.refreshIdleHeaderUsageIfConnected(for: hostID)
        await performCoalescedScreenRead()
        await usageRefresh
    }

    private func performCoalescedScreenRead() async {
        let didReadScreen = await readSessionSettingsFromScreen()
        guard !didReadScreen, !Task.isCancelled, !isSwitchingSetting, isOnStage(),
            console.isHostReadyForInput(agent.hostID)
        else { return }
        _ = try? await readAgentScreen()
    }

    /// The live footer and, before the first reply, the welcome banner. A new
    /// process can report Idle before painting; retry missing frames without keys.
    /// Returns true when at least one `readAgentScreen` call already ran.
    @discardableResult
    private func readSessionSettingsFromScreen() async -> Bool {
        let status = agent.agent.status
        guard !isSwitchingSetting else { return false }
        var didReadScreen = false
        switch program {
        case .claude:
            session.settingOverrides.refreshPermissionLaunch(nil, liveMode: nil)
            let foregroundStatus = chat?.agent.status ?? status
            guard foregroundStatus == .idle || foregroundStatus == .done, console.isHostReadyForInput(agent.hostID)
            else { return false }
            guard !Task.isCancelled, !isSwitchingSetting, isOnStage(),
                console.isHostReadyForInput(agent.hostID)
            else { return false }
            var mode: String?
            for attempt in 0..<10 {
                didReadScreen = true
                let screen = try? await readAgentScreen()
                guard !Task.isCancelled, !isSwitchingSetting, isOnStage() else { return didReadScreen }
                if let screen {
                    mode = AgentSessionSettings.permissionMode(onScreen: screen)
                    welcomeModel = AgentSessionSettings.welcomeModel(onScreen: screen)
                    if let mode {
                        setOverride(.permissionMode, mode)
                        session.settingOverrides.refreshPermissionLaunch(nil, liveMode: mode)
                        break
                    }
                }
                if attempt < 9 {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return didReadScreen }
                }
            }
            let launch = try? await console.claudePermissionLaunch(for: agent, corePin: session.corePin)
            guard !Task.isCancelled, !isSwitchingSetting else { return didReadScreen }
            session.settingOverrides.refreshPermissionLaunch(launch, liveMode: mode)
            return didReadScreen
        case .agy:
            guard console.isHostReadyForInput(agent.hostID), isOnStage() else { return false }
            let attempts = (status == .idle || status == .done) ? 10 : 1
            for attempt in 0..<attempts {
                didReadScreen = true
                let screen = try? await readAgentScreen()
                guard !Task.isCancelled, !isSwitchingSetting, isOnStage() else { return didReadScreen }
                if let screen {
                    let agy = AgyScreen(screen)
                    if let welcome = agy.welcomeModel {
                        welcomeModel = welcome.model
                        welcomeEffort = welcome.effort
                    }
                    if let footer = agy.footerModel {
                        setOverride(.model, footer.model)
                        setOverride(.effort, footer.effort ?? "")
                        break
                    }
                    if agy.welcomeModel != nil {
                        break
                    }
                }
                if attempt < attempts - 1 {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return didReadScreen }
                }
            }
            return didReadScreen
        case .codex:
            guard status == .idle || status == .done,
                console.isHostReadyForInput(agent.hostID),
                isOnStage(),
                chat?.conversation.transcript.model == nil
            else { return false }
            for attempt in 0..<10 {
                didReadScreen = true
                let screen = try? await readAgentScreen()
                guard !Task.isCancelled, !isSwitchingSetting, isOnStage(),
                    chat?.conversation.transcript.model == nil
                else { return didReadScreen }
                if let screen, let footer = CodexSessionScreen.footerSettings(onScreen: screen) {
                    welcomeModel = footer.model
                    welcomeEffort = footer.effort
                    break
                }
                if attempt < 9 {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return didReadScreen }
                }
            }
            return didReadScreen
        case .omp:
            guard console.isHostReadyForInput(agent.hostID), isOnStage() else { return false }
            let attempts = (status == .idle || status == .done) ? 10 : 1
            for attempt in 0..<attempts {
                didReadScreen = true
                let screen = try? await readAgentScreen()
                guard !Task.isCancelled, !isSwitchingSetting, isOnStage() else { return didReadScreen }
                if let screen, let footer = OMPSessionScreen.footerSettings(onScreen: screen) {
                    welcomeModel = footer.model
                    welcomeEffort = footer.effort
                    setOverride(.model, footer.model)
                    setOverride(.effort, footer.effort ?? "")
                    break
                }
                if attempt < attempts - 1 {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return didReadScreen }
                }
            }
            return didReadScreen
        default:
            return false
        }
    }

    /// Rechecks launch opt-in after confirmation, then lets the footer confirm
    /// every step. Missing modes stop at the original mode, never one key past it.
    private func switchPermissionMode(to target: String) async {
        guard let io = chat?.screenIO else { return }
        let overrides = session.settingOverrides
        let previous = overrides.permissionLaunch?.process
        let launch = try? await console.claudePermissionLaunch(for: agent, corePin: session.corePin)
        let screen = try? await io.readScreen()
        overrides.refreshPermissionLaunch(launch, liveMode: screen.flatMap { AgentSessionSettings.permissionMode(onScreen: $0) })
        guard previous == nil || previous == launch?.process else {
            permissionErrorMessage = String(localized: "The Agent's process changed. Open the permission menu again.")
            return
        }
        guard target != "bypassPermissions" || overrides.allowsBypassPermissions else {
            permissionErrorMessage = String(localized: "Bypass is not available for this session. No keys were sent.")
            return
        }
        let result = await ClaudePermissionMode.switchTo(
            target, readScreen: io.readScreen,
            press: { mode in
                if let launch {
                    let current = try await console.claudePermissionLaunch(for: agent, corePin: session.corePin)
                    guard current?.process == launch.process else { throw CancellationError() }
                }
                let currentScreen = try await io.readScreen()
                guard agentActivity() == .idle, !isComposerSending,
                    PreSendGate.check(currentScreen, program: .claude, activity: .idle) == .send,
                    AgentSessionSettings.permissionMode(onScreen: currentScreen) == mode
                else { throw CancellationError() }
                try await typeSwitchStep(io, .keys(["shift+tab"]), whileShowing: {
                    PreSendGate.check($0, program: .claude, activity: .idle) == .send
                        && AgentSessionSettings.permissionMode(onScreen: $0) == mode
                })
            },
            mayContinue: { isOnStage() && !isComposerSending && agentActivity() == .idle })
        if let shown = result.mode { setOverride(.permissionMode, shown) }
        overrides.refreshPermissionLaunch(launch, liveMode: result.mode)
        if result.feedbackTimedOut { overrides.lastSwitchHasNoAnswer = true }
        if !result.reachedTarget {
            if result.completedCycle, target == "bypassPermissions" { overrides.bypassWasMissingFromCycle() }
            permissionErrorMessage = result.completedCycle
                ? String(localized: "This session does not offer that mode. The original permission mode is restored.")
                : String(localized: "The terminal did not confirm the change. Check its current mode before trying again.")
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    /// Types `command` and Enter into the Agent, as the terminal would, then
    /// watches the screen. Only an input box read as empty gets the command,
    /// so a draft typed elsewhere is never submitted with it. Claude Code may
    /// ask "Switch model?" (the cache is lost); the same question is put to
    /// the user here, and their answer pressed there only while that question
    /// still shows. Returns the confirmed value, not the requested alias;
    /// `kept`, a No, or an unconfirmed command returns nil.
    private func typeCommand(_ command: String, done: String, kept: String) async -> String? {
        // A Blocked card's way in: on a herdr-core Host each step types only
        // while the process read last still holds the terminal and its check
        // passes on the screen it types over.
        if let reason = await confirmSession?() {
            permissionErrorMessage = reason
            return nil
        }
        guard let chat else { return nil }
        let io = chat.screenIO
        let generation = chat.conversationGeneration
        let activity = agentActivity
        do {
            let before = try await io.readScreen()
            guard PreSendGate.check(before, program: .claude, activity: activity()) == .send else {
                throw CancellationError()
            }
            let was = AgentSessionSettings.Outcome(of: command, done: done, kept: kept, on: before)
            // A turn may have begun while the screen was read.
            guard isOnStage(), chat.conversationGeneration == generation, activity() == .idle else { throw CancellationError() }
            try await typeSwitchStep(io, .paste(command + " "), whileShowing: { PreSendGate.check($0, program: .claude, activity: .idle) == .send })
            try await Task.sleep(for: .milliseconds(150))
            guard isOnStage(), chat.conversationGeneration == generation, activity() == .idle else { throw CancellationError() }
            try await typeSwitchStep(io, .keys(["enter"]), whileShowing: { screen in
                guard case .text(let typed) = InputBoxStateDetector.detect(screen, program: .claude) else { return false }
                return typed.trimmingCharacters(in: .whitespacesAndNewlines) == command
            })
            var asked = false
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                let screen = try await io.readScreen()
                guard isOnStage(), chat.conversationGeneration == generation else { throw CancellationError() }
                let outcome = AgentSessionSettings.Outcome(of: command, done: done, kept: kept, on: screen)
                if let answered = outcome.answered(since: was) {
                    if answered { return outcome.value }
                    break
                }
                if !asked, let question = SwitchQuestion(screen) {
                    asked = true
                    let yes = await withCheckedContinuation { switchQuestion = question.answering(with: $0) }
                    // Another client may have answered it meanwhile; keys
                    // then would land on whatever replaced it.
                    _ = try await io.readScreen()
                    guard isOnStage(), chat.conversationGeneration == generation else { throw CancellationError() }
                    // Yes is the highlighted first option; Esc is the TUI's go back.
                    // Enter picks Yes only while the selection is still on it.
                    try await typeSwitchStep(io, .keys([yes ? "enter" : "esc"]), whileShowing: { screen in
                        guard let now = SwitchQuestion(screen) else { return false }
                        return now == question && (!yes || now.yesIsFocused)
                    })
                    guard yes else { return nil }
                }
            }
        } catch {}
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        return nil
    }

    /// Types an Antigravity CLI `/model <slug>` or `/effort <level>` command
    /// into an empty idle input box. The trailing space dismisses agy's `/`
    /// autocomplete popup so Enter executes the typed command rather than the
    /// popup's selection; confirmation is read from the `> /model` or
    /// `> /effort` block above the input box plus the updated live footer.
    private func typeAgyCommand(
        _ command: String, kind: AgyScreen.SettingCommand
    ) async -> (label: String, footer: AgyScreen.FooterModel?)? {
        if let reason = await confirmSession?() {
            permissionErrorMessage = reason
            return nil
        }
        guard let chat, !session.agentKeys.isRunningQueuedWork else { return nil }
        let io = chat.screenIO
        let generation = chat.conversationGeneration
        let activity = agentActivity
        do {
            let before = try await io.readScreen()
            guard PreSendGate.check(before, program: .agy, activity: activity()) == .send else {
                throw CancellationError()
            }
            let was = AgyScreen.CommandOutcome(of: kind, on: before)
            guard isOnStage(), chat.conversationGeneration == generation,
                !session.agentKeys.isRunningQueuedWork, activity() == .idle
            else { throw CancellationError() }
            if isBoundAntigravity {
                guard let writeCheck = chat.composerWriteCheck(for: composer) else { throw CancellationError() }
                let outcome = await console.sendBoundAntigravitySettingCommand(
                    command + " ", for: agent, keepingTo: session.corePin,
                    verifying: ComposerWriteVerification(session: writeCheck, droid: nil))
                switch outcome {
                case .submitted:
                    break
                case .outcomeUnknown:
                    session.settingOverrides.lastSwitchHasNoAnswer = true
                    throw CancellationError()
                case .refused(let refusal):
                    permissionErrorMessage = refusal.message
                    throw CancellationError()
                case .failed(let message):
                    permissionErrorMessage = message
                    throw CancellationError()
                }
            } else {
                try await typeSwitchStep(io, .paste(command + " "), whileShowing: {
                    PreSendGate.check($0, program: .agy, activity: .idle) == .send
                })
                try await Task.sleep(for: .milliseconds(150))
                guard isOnStage(), chat.conversationGeneration == generation,
                    !session.agentKeys.isRunningQueuedWork, activity() == .idle
                else { throw CancellationError() }
                try await typeSwitchStep(io, .keys(["enter"]), whileShowing: { screen in
                    guard case .text(let typed) = InputBoxStateDetector.detect(screen, program: .agy) else {
                        return false
                    }
                    return typed.trimmingCharacters(in: .whitespacesAndNewlines) == command
                })
            }
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                let screen = try await io.readScreen()
                guard isOnStage(), chat.conversationGeneration == generation else { throw CancellationError() }
                let outcome = AgyScreen.CommandOutcome(of: kind, on: screen)
                if let answered = outcome.answered(since: was) {
                    if answered, let label = outcome.value {
                        return (label, AgyScreen(screen).footerModel)
                    }
                    break
                }
            }
        } catch {}
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        return nil
    }

    private func typeCodexSettingCommand(_ command: String) async -> (model: String, effort: String?)? {
        if let reason = await confirmSession?() {
            permissionErrorMessage = reason
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return nil
        }
        guard let chat, !session.agentKeys.isRunningQueuedWork else { return nil }
        let io = chat.screenIO
        let generation = chat.conversationGeneration
        let activity = agentActivity
        do {
            let before = try await io.readScreen()
            guard PreSendGate.check(before, program: .codex, activity: activity()) == .send else {
                throw CancellationError()
            }
            guard isOnStage(), chat.conversationGeneration == generation,
                !session.agentKeys.isRunningQueuedWork, activity() == .idle
            else {
                throw CancellationError()
            }
            try await typeSwitchStep(
                io, .paste(command),
                whileShowing: { PreSendGate.check($0, program: .codex, activity: .idle) == .send })
            let checkTyped: @Sendable (ANSIScreen) -> Bool = { screen in
                guard case .text(let typed) = InputBoxStateDetector.detect(screen, program: .codex) else {
                    return false
                }
                return typed.trimmingCharacters(in: .whitespacesAndNewlines) == command
            }
            if io.typeWhileShowing == nil {
                var readyForEnter = false
                for _ in 0..<6 {
                    try await Task.sleep(for: .milliseconds(150))
                    let afterPaste = try await io.readScreen()
                    guard isOnStage(), chat.conversationGeneration == generation,
                        !session.agentKeys.isRunningQueuedWork, activity() == .idle
                    else {
                        throw CancellationError()
                    }
                    if checkTyped(afterPaste) {
                        readyForEnter = true
                        break
                    }
                    guard case .empty = InputBoxStateDetector.detect(afterPaste, program: .codex) else {
                        throw CancellationError()
                    }
                }
                guard readyForEnter else { throw CancellationError() }
            } else {
                try await Task.sleep(for: .milliseconds(150))
                guard isOnStage(), chat.conversationGeneration == generation,
                    !session.agentKeys.isRunningQueuedWork, activity() == .idle
                else {
                    throw CancellationError()
                }
            }
            try await typeSwitchStep(io, .keys(["enter"]), whileShowing: checkTyped)
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                let screen = try await io.readScreen()
                guard isOnStage(), chat.conversationGeneration == generation else { throw CancellationError() }
                switch CodexSessionScreen.switchOutcome(since: before, command: command, on: screen) {
                case .changed(let model, let effort):
                    return (model: model, effort: effort)
                case .failed(let message):
                    permissionErrorMessage = message
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    return nil
                case nil:
                    break
                }
            }
        } catch {}
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        return nil
    }

    private func typeOMPSettingCommand(_ command: String) async -> (model: String?, effort: String?)? {
        guard TerminalTextSafety.containsOnlySafeScalars(command),
              !TerminalTextSafety.isMultiline(command),
              OMPSessionScreen.isSafeCommand(command)
        else { return nil }
        if let reason = await confirmSession?() {
            permissionErrorMessage = reason
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return nil
        }
        guard let chat, !session.agentKeys.isRunningQueuedWork else { return nil }
        let io = chat.screenIO
        let generation = chat.conversationGeneration
        let activity = agentActivity
        do {
            let before = try await io.readScreen()
            guard PreSendGate.check(before, program: .omp, activity: activity()) == .send else {
                throw CancellationError()
            }
            guard isOnStage(), chat.conversationGeneration == generation,
                !session.agentKeys.isRunningQueuedWork, activity() == .idle
            else {
                throw CancellationError()
            }
            try await typeSwitchStep(
                io, .paste(command),
                whileShowing: { PreSendGate.check($0, program: .omp, activity: .idle) == .send })
            let checkTyped: @Sendable (ANSIScreen) -> Bool = { screen in
                // OMP opens a slash-command completion popup below `╰─` as soon as
                // `/model` or `/thinking` is pasted; ignore the overlay when verifying
                // the typed command in the prompt box.
                guard case .text(let typed) = PiInputBoxDetector.detect(
                    screen, program: .omp, ignoringOverlay: true)
                else {
                    return false
                }
                return typed.trimmingCharacters(in: .whitespacesAndNewlines) == command
            }
            if io.typeWhileShowing == nil {
                var readyForEnter = false
                for _ in 0..<6 {
                    try await Task.sleep(for: .milliseconds(150))
                    let afterPaste = try await io.readScreen()
                    guard isOnStage(), chat.conversationGeneration == generation,
                        !session.agentKeys.isRunningQueuedWork, activity() == .idle
                    else {
                        throw CancellationError()
                    }
                    if checkTyped(afterPaste) {
                        readyForEnter = true
                        break
                    }
                    guard case .empty = InputBoxStateDetector.detect(afterPaste, program: .omp) else {
                        throw CancellationError()
                    }
                }
                guard readyForEnter else { throw CancellationError() }
            } else {
                try await Task.sleep(for: .milliseconds(150))
                guard isOnStage(), chat.conversationGeneration == generation,
                    !session.agentKeys.isRunningQueuedWork, activity() == .idle
                else {
                    throw CancellationError()
                }
            }
            try await typeSwitchStep(io, .keys(["enter"]), whileShowing: checkTyped)
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                let screen = try await io.readScreen()
                guard isOnStage(), chat.conversationGeneration == generation else { throw CancellationError() }
                if let outcome = OMPSessionScreen.switchOutcome(since: before, command: command, on: screen) {
                    return outcome
                }
            }
        } catch {}
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        return nil
    }

    private var switchQuestionShown: Binding<Bool> {
        Binding(get: { switchQuestion != nil }, set: { if !$0 { answerSwitch(false) } })
    }

    private func answerSwitch(_ yes: Bool) {
        guard let question = switchQuestion else { return }
        switchQuestion = nil
        question.answer?.resume(returning: yes)
    }

    /// Chat's Stop: the program's Stop plan, in line with the Agent page's
    /// keys, as typed keys would arrive.
    private var stopInterrupt: AgentComposerInterrupt? {
        guard program != .amp else { return nil }
        return console.chatInterrupt(
            for: agent, program: program, keepingTo: session.corePin,
            context: stopContext, agentKeys: session.agentKeys,
            followThrough: program == .claude ? withdrawalFollowThrough : stopFollowThrough)
    }

    private var withdrawalFollowThrough: (@MainActor () -> ChatStopFollowThrough?)? {
        guard let chat else { return nil }
        let composer = composer
        let rules = sendRules
        return {
            guard let message = ClaudeStopWithdrawal.candidate(in: composer.messages) else { return nil }
            let withdrawal = ClaudeStopWithdrawal(text: rules.outgoingText(message.text), io: chat.screenIO)
            return {
                guard await withdrawal.clearReturnedPrompt() else { return nil }
                _ = await chat.readAgain(within: .seconds(2)) { chat.sendStatuses[message.id] == .recorded }
                chat.withdraw(message.id)
                composer.returnWithdrawnToDraft(message.id)
                return nil
            }
        }
    }

    /// Antigravity CLI's Stop also ends the commands the turn sent to the
    /// background, which its Esc leaves running (ADR 0024). When only
    /// Background Work keeps the Agent Working after its foreground turn
    /// already finished, there is no open foreground turn to place.
    private var stopFollowThrough: (@MainActor () -> ChatStopFollowThrough?)? {
        guard program == .agy, let chat else { return nil }
        let composer = composer
        return {
            guard chat.agent.status == .working else { return nil }
            guard
                let followThrough = AgyBackgroundTaskStop.followThrough(
                    reading: AgyBackgroundTaskStop.Transcript(chat: chat) {
                        ChatComposerEchoes.awaitsRecord(composer.messages, statuses: chat.sendStatuses)
                    },
                    io: chat.stopScreenIO, mayContinue: { !composer.messages.contains { $0.state == .sending } })
            else { return nil }
            return {
                let notice = await followThrough()
                chat.noteAgyBackgroundWorkMayHaveChanged()
                return notice
            }
        }
    }

    /// What a Stop guard reads: the screen, then herdr's status.
    private var stopContext: @MainActor () async throws -> ChatStopContext {
        let readScreen = readAgentScreen
        let activity = agentActivity
        return {
            let screen = try await readScreen()
            return ChatStopContext(screen: screen, activity: activity())
        }
    }

    /// Whether a Blocked card takes the Composer's place
    /// (`BlockedCardStore.replacesComposer`), unless the Agent has left its
    /// Terminal (ADR 0032). No program is left there to show a dialog,
    /// though the store can keep the card it showed, or read an Antigravity
    /// CLI for its trust prompt as the departure clears its status.
    private var showsBlockedCard: Bool {
        !isBoundAntigravity
            && showsChatInput
            && !typingPromptPause.isDeferringPrompt
            && chat?.blocked.replacesComposer == true
            && console.chatDeparture(of: agent.id) == nil
    }

    /// Total card height budget for the active Blocked prompt. Standard tall
    /// screens keep a generous ~45% share; compact landscape and Duo outer
    /// displays grant a larger modal fraction while keeping conversation
    /// context visible above the card.
    private var blockedCardMaxHeight: CGFloat {
        let bottomBarEstimate: CGFloat = 64
        let keyboardInsetHeight = composerKeyboardLayout.contentInset
        let available = max(0, surfaceHeight - keyboardInsetHeight - topInset - bottomBarEstimate - backgroundWorkHeight)
        let isCompactLandscape = verticalSizeClass == .compact || (surfaceHeight > 0 && surfaceHeight <= 520)
        let isDuoOuterOrShort = fitsAgentDetailToWindow || (surfaceHeight > 0 && surfaceHeight <= 700)
        let share: CGFloat =
            if isCompactLandscape {
                0.68
            } else if isDuoOuterOrShort {
                0.56
            } else {
                0.45
            }
        let minTopReserve: CGFloat = keyboardInsetHeight > 0 ? 12 : 56
        let cap = max(120, available - minTopReserve)
        let desired = (surfaceHeight - keyboardInsetHeight) * share - backgroundWorkHeight
        return min(cap, max(120, desired)).rounded()
    }

    /// Full-screen drawer height budget for multiple-choice questions and
    /// user-expanded blocked cards, reaching up to just under the top safe area
    /// while keeping the bottom bar and any active background-work strip clear.
    private var blockedCardFullMaxHeight: CGFloat {
        let bottomBarEstimate: CGFloat = 64
        let keyboardInsetHeight = composerKeyboardLayout.contentInset
        let available = max(0, surfaceHeight - keyboardInsetHeight - topInset - bottomBarEstimate - backgroundWorkHeight)
        let minTopReserve: CGFloat = keyboardInsetHeight > 0 ? 4 : 8
        return max(blockedCardMaxHeight, (available - minTopReserve).rounded())
    }

    /// A Blocked Agent's dialog, answered in the Composer's place, or a sign
    /// that Chat is reading it (`showsBlockedCard`).
    private var blockedCard: BlockedCardView? {
        guard let chat, showsBlockedCard else { return nil }
        return BlockedCardView(
            store: chat.blocked,
            // Leaves the conversation room above, keyboard up or not;
            // the Background Work line comes out of the card's share.
            maxHeight: blockedCardMaxHeight,
            fullMaxHeight: blockedCardFullMaxHeight,
            openTerminal: { showAgentTerminal() })
    }

    // MARK: Background Work

    /// Claude Code's Subagents and Workflows, over the Composer while the
    /// conversation shows. Always present, so its measured height drops to
    /// zero with the last row.
    private var backgroundWorkStrip: some View {
        VStack(spacing: 0) {
            if let feedDialog = console.pendingCmuxFeedDialog(for: agent), blockedCard == nil {
                CmuxFeedDialogCardView(dialog: feedDialog) { selections, mode in
                    try await console.replyToCmuxFeedDialog(feedDialog, on: agent.hostID, selections: selections, mode: mode)
                }
            }
            if let chat, presentation == .timeline {
                if let notice = chat.blocked.headsUp {
                    ClaudeHeadsUpNotice(shown: notice, store: chat.blocked)
                }
                BackgroundWorkInset(
                    chat: chat,
                    isHostConnected: isHostConnected,
                    isCondensed: condensesBackgroundWork,
                    isFolded: foldsBackgroundWork,
                    toggleFold: { foldsBackgroundWork.toggle() },
                    openSwarm: { isShowingSwarm = true }
                ) { focus in
                    backgroundWorkFocus = focus
                    isShowingBackgroundWork = true
                }
            }
        }
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
            if abs(height - backgroundWorkHeight) > 0.5 { backgroundWorkHeight = height }
        }
    }

    /// One line while the Composer is open or a Blocked card stands in its
    /// place: the Composer's own fold, inverted, from what this surface
    /// holds. Focus always moves the keyboard presentation off `.hidden`.
    /// A Composer that opens on a hardware keyboard is open from the first
    /// frame, as one that inherits a handoff is.
    private var condensesBackgroundWork: Bool {
        !AgentComposerCollapse.isCollapsed(
            isEnabled: true,
            isInputFocused: false,
            keyboardPresentation: composerKeyboardPresentation,
            inheritsKeyboard: keyboardHandoff.mode(for: agent.id) != nil
                || (isOpening && keyboardHandoff.opensFocused),
            hasInputReplacement: showsBlockedCard,
            keyboardIsLeaving: keyboardIsLeaving)
    }

    private var keyboardLift: CGFloat {
        keyboardInset.keyboardLift(
            restingInset: composerKeyboardLayout.contentInset,
            isEnabled: composerKeyboardPresentation != .tools)
    }

    private var keyboardIsLeaving: Bool {
        composerKeyboardPresentation == .hidden && keyboardInset.keyboardRideTarget > 0
    }

    private var isHostConnected: Bool {
        console.hostStatuses[agent.hostID] == .connected
    }

    private var composerActions: AgentComposerActions {
        let removesSavedChat = console.isSavedChat(agent.id)
        let offers = AgentDetailMenuOffers(
            capabilities: console.capabilities(for: agent.hostID), workspaceID: agent.agent.workspaceID,
            removesSavedChat: removesSavedChat)
        return AgentComposerActions(
            canBegin: session.staging.canBegin,
            attachLinkCount: 0,
            takePhoto: offers.attachments && program != .amp && CameraAccess.isAvailable
                ? {
                    Task { @MainActor in
                        switch await CameraAccess.request() {
                        case .authorized: sharedModals.isTakingPhoto = true
                        case .denied: sharedModals.isShowingCameraAccessAlert = true
                        case .unavailable: break
                        }
                    }
                } : nil,
            addImage: offers.attachments && program != .amp ? { sharedModals.isSelectingPhoto = true } : nil,
            pasteImage: offers.attachments && program != .amp
                ? { session.pasteClipboard() } : nil,
            pasteMedia: offers.attachments && program != .amp
                ? { session.pasteClipboard($0) } : nil,
            addFile: offers.attachments && program != .amp ? { sharedModals.isSelectingFile = true } : nil,
            showAttachLinks: {},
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
            showWorktreeDetails: nil,
            renameAgent: offers.renameAgent ? { sharedModals.isRenamingAgent = true } : nil,
            renameWorkspace: offers.renameWorkspace ? { sharedModals.isRenamingWorkspace = true } : nil,
            closeAgent: offers.close
                ? {
                    closeRequest = console.closeRequest(for: agent.id)
                    isConfirmingClose = true
                } : nil,
            backToConsole: { backToConsole() },
            showAgentTerminal: { showAgentTerminal() },
            closeConfirmation: offers.close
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

    private var agentSwitcher: TerminalAgentSwitcher {
        let items = PerfTrace.span("switcher.items") {
            TerminalAgentSwitcherItem.items(
                for: console.switcherAgents, onHosts: hostFilter, showing: agent.id,
                pins: console.pins,
                layout: { console.rowLayout(for: $0) })
        }
        return TerminalAgentSwitcher(
            items: items,
            selectedID: agent.id,
            onSelect: switchToAgent,
            onTogglePin: { id in
                console.togglePin(hostID: id.hostID, paneID: id.paneID)
            })
    }

    // MARK: Keyboard

    private var composerKeyboardLayout: AgentComposerKeyboardLayout {
        AgentComposerKeyboardLayout(
            currentHeight: keyboardInset.height,
            lastPresentedHeight: keyboardInset.lastPresentedHeight,
            presentation: composerKeyboardPresentation,
            softwareKeyboardDismissed: keyboardInset.isSoftwareKeyboardDismissed,
            keyboardHeight: keySettings.keyboardHeight, windowHeight: keyboardInset.windowHeight)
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

    /// Chat types only through its Composer, so a raised keyboard is the
    /// software one.
    private var keyboardIsUp: Bool { keyboardInset.height > 0 }

    /// The terminal takes over in place with the keyboard as Chat leaves it.
    private func showAgentTerminal() {
        cancelCheckAgain()
        if keyboardIsUp { keyboardHandoff.arm(for: agent.id, mode: .text) }
        selectSurface(.terminal)
    }

    /// The selection change rebuilds the detail; the next Agent's surface
    /// claims the keyboard as it comes up.
    private func switchToAgent(_ id: ConsoleAgent.ID) {
        guard id != agent.id else { return }
        if keyboardIsUp { keyboardHandoff.arm(for: id, mode: .text) }
        onSwitch(id)
    }

    private func armShellTerminalKeyboardHandoffIfKeyboardIsUp() {
        if keyboardIsUp {
            keyboardHandoff.armShellTerminal()
        } else {
            keyboardHandoff.cancelShellTerminal()
        }
    }

    private func keyboardCarryingDrawer(_ drawer: WorkspaceTerminalDrawer) -> WorkspaceTerminalDrawer {
        var carrying = drawer
        let onSelect = drawer.onSelect
        carrying.onSelect = { target in
            if let agentID = target.agentID {
                if agentID != agent.id, keyboardIsUp { keyboardHandoff.arm(for: agentID, mode: .text) }
            } else {
                armShellTerminalKeyboardHandoffIfKeyboardIsUp()
            }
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

    // MARK: Chrome

    /// The status bar height of the window this view is in.
    private var statusBarInset: CGFloat {
        (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.top ?? 0
    }

    private var windowBottomSafeArea: CGFloat {
        (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.bottom ?? 0
    }

    private var windowBoundsHeight: CGFloat {
        (sceneWindow?.window ?? mountedWindow.window)?.bounds.height ?? 0
    }

    private var topInset: CGFloat {
        max(statusBarInset, windowControlsHeight)
    }

    private var stickyHeaderPlacement: ChatStickyHeaderPlacement {
        let bounds = (sceneWindow?.window ?? mountedWindow.window)?.bounds ?? .zero
        return ChatStickyHeaderPlacement.resolve(
            windowBounds: bounds,
            statusBarInset: statusBarInset,
            topInset: topInset,
            headerObstruction: headerObstruction,
            bannerHeight: bannerHeight,
            cameraSideFrame: duoTopCameraSideFrame ?? portraitCoverHeaderFrame,
            isDuoInnerPortrait: isDuoInnerPortrait,
            isDuoOuterDisplay: fitsAgentDetailToWindow,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize)
    }

    private var bottomBarModel: AgentBottomControlBarModel {
        let onBackAction: (() -> Void)? = showsBackButton ? { dismiss() } : nil
        let onRevealAction: (() -> Void)? = showsBackButton ? nil : revealDetailSidebar.map { reveal in
            { reveal() }
        }
        let onOpenFilesAction: (@MainActor () -> Void)? = if let showFiles {
            {
                composerKeyboardDismissRequest += 1
                showFiles()
            }
        } else {
            nil
        }
        return AgentBottomControlBarModel(
            palette: themePalette,
            status: composerStatus,
            title: AgentDetailHeaderTitle(agent),
            connectionStatusTitle: reconnectGrace.isExtended ? headerStatus.recoveryTitle : nil,
            isQuietlyReconnecting: reconnectGrace.isQuiet,
            catchUp: headerStatus.catchUp,
            sessionSettings: sessionSettings,
            sessionControls: sessionControls,
            onBack: onBackAction,
            onRevealSidebar: onRevealAction,
            attentionCount: console.attentionCount(excluding: agent.id),
            actions: backHeaderActions,
            surfaceSwitch: terminalSurfaceSwitch,
            usageSummary: headerUsageSummary,
            onRefreshUsage: refreshHeaderUsage,
            onOpenFiles: onOpenFilesAction,
            sessionContextText: AgentSessionContextText.resolve(
                terminalStatusText: console.terminalStatusContextText(for: agent.id),
                transcriptContextTokens: chat?.conversationContextTokens))
    }

    /// At the same height as the terminal's, so swapping surfaces leaves
    /// the header's controls in place.
    private var backHeaderTop: CGFloat {
        AgentDetailHeader.backHeaderTop(
            portraitCoverHeaderFrame: portraitCoverHeaderFrame, outputTop: topInset, barRow: barRow)
    }

    private var headerSharesBar: Bool { AgentDetailHeader.levelsWithBar(barRow) }

    private var headerControlPlacement: AgentDetailHeaderControlPlacement {
        AgentDetailHeader.controlPlacement(barRow: barRow, usesVerticalToolbar: usesVerticalToolbar)
    }

    private var headerUsageSummary: AgentHeaderUsageSummary? {
        console.headerUsageSummary(for: agent, model: sessionSettings?.model)
    }

    private var refreshHeaderUsage: (@MainActor () -> Void)? {
        console.refreshHeaderUsageAction(for: agent)
    }

    private var terminalSurfaceSwitch: AgentDetailSurfaceSwitch {
        AgentDetailSurfaceSwitch(current: .chat) { _ in showAgentTerminal() }
    }

    @Environment(\.openAgentDisplay) private var openAgentDisplay

    private var backHeaderActions: [AgentDetailHeaderAction] {
        var actions = [
            AgentDetailHeaderAction(id: "find-in-chat", title: "Find in Chat", systemImage: "magnifyingglass") {
                findState.present()
                findState.updateRows(activeTimeline.latest.rows)
            },
            AgentDetailHeaderAction(id: "terminal-font", title: "Terminal font",
                                    systemImage: useTerminalFont ? "checkmark" : "textformat") {
                useTerminalFont.toggle()
            }
        ]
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
                composerKeyboardDismissRequest += 1
                showFiles()
            })
        }
        if let portPreview, portPreview.isOffered {
            actions.append(AgentDetailHeaderAction(id: "ports", title: "Ports", systemImage: PortPreviewCopy.symbol) {
                composerKeyboardDismissRequest += 1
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

    private var title: String {
        AgentTerminalView.displayTitle(for: agent)
    }

    private func performClose() async {
        await closer.confirmClose()
        switch closer.state {
        case .closed:
            onClosed()
        case .failed(let message):
            sharedModals.closeErrorMessage = message
        case .idle, .closing:
            break
        }
    }
}

/// Scroll-driven visibility flags for the floating Jump & Collapse controls,
/// kept in their own observable box so scrolling never invalidates
/// `AgentChatSurfaceView.body`.
@MainActor
@Observable
private final class ChatFloatingControlsState {
    var isFollowing = true
    var canJumpToPreviousMessage = false
    var canCollapseTrajectory = false
    var stickyUserMessage: ChatStickyUserMessage?
}

/// Tracks the last `TimelineFeed` delivered to `ChatTimelineModel` without
/// participating in SwiftUI `@Observable` invalidation, so `body` can schedule
/// a fallback sync if a spurious `onDisappear` disables `.onChange`.
@MainActor
private final class ChatTimelineFeedSync {
    private var syncedFeed: AgentChatSurfaceView.TimelineFeed?
    private var isRecoveringShow = false

    func shouldApply(_ feed: AgentChatSurfaceView.TimelineFeed) -> Bool {
        guard feed != syncedFeed else { return false }
        syncedFeed = feed
        return true
    }

    func beginShowRecovery() -> Bool {
        guard !isRecoveringShow else { return false }
        isRecoveringShow = true
        return true
    }

    func endShowRecovery() {
        isRecoveringShow = false
    }
}

/// Minimal `@Observable` state bridged from `ChatSurfaceSyncMount` to views
/// without subscribing `AgentChatSurfaceView.body` to `chat.conversation` or
/// `composer.messages`.
@MainActor
@Observable
private final class ChatSurfaceSyncState {
    var hasPendingEchoes: Bool
    var isComposerSending: Bool
    var followRequest = 0

    init(hasPendingEchoes: Bool = false, isComposerSending: Bool = false) {
        self.hasPendingEchoes = hasPendingEchoes
        self.isComposerSending = isComposerSending
    }
}

private struct ChatToolsKeyboardKey: Equatable, Sendable {
    let isToolsShown: Bool
    let height: CGFloat
    let skillsID: ObjectIdentifier?
    let snippetsID: ObjectIdentifier
    let agentKeysID: ObjectIdentifier?
}

/// Keeps `AgentChatStore` and `ChatTimelineModel` synchronized via
/// `withObservationTracking` from `.onAppear` until real stage exit, so new
/// messages still flow into the timeline without invalidating
/// `AgentChatSurfaceView.body` on every streaming transcript chunk.
@MainActor
private final class ChatSurfaceSyncMount {
    struct Context {
        let console: ConsoleStore
        let agent: ConsoleAgent
        let program: ChatProgram
        let composer: AgentComposerStore
        let viewerID: UUID
        let isOnStage: () -> Bool
        let fallbackTimeline: ChatTimelineModel
        let entriesMemo: ChatTimelineEntriesMemo
        let feedSync: ChatTimelineFeedSync
        let syncState: ChatSurfaceSyncState
        let foldsFinishedTurns: Bool
        let sendRules: ChatSendRules
    }

    private var context: Context?
    private var isActive = false
    private var token = 0
    private var observedChatID: ObjectIdentifier?
    private var lastSentMessages: [AgentChatStore.SentMessage] = []
    private var seenSentMessageIDs: Set<UUID>?
    private var lastRecordedSends: Set<UUID> = []

    func start(_ context: Context) {
        self.context = context
        guard !isActive else { return }
        isActive = true
        token &+= 1
        sync(token: token)
    }

    func refreshContext(_ context: Context) {
        self.context = context
    }

    func resync(_ context: Context) {
        self.context = context
        guard isActive else { return }
        token &+= 1
        sync(token: token)
    }

    func stop() {
        isActive = false
        token &+= 1
        observedChatID = nil
        lastSentMessages = []
        seenSentMessageIDs = nil
        lastRecordedSends = []
    }

    private func sync(token activeToken: Int) {
        guard isActive, activeToken == token, let context else { return }
        let snapshot = withObservationTracking {
            let currentChat = context.console.chatStore(for: context.agent, program: context.program)
            let hostStatus = context.console.hostStatuses[context.agent.hostID]
            let composerMessages = context.composer.messages
            let sendStatuses = currentChat?.sendStatuses ?? [:]
            let feed = Self.buildFeed(
                chat: currentChat,
                hostStatus: hostStatus,
                composerMessages: composerMessages,
                foldsFinishedTurns: context.foldsFinishedTurns)
            return (chat: currentChat, composerMessages: composerMessages, sendStatuses: sendStatuses, feed: feed)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.token == activeToken else { return }
                self.sync(token: activeToken)
            }
        }

        let currentChat = snapshot.chat
        let currentChatID = currentChat.map(ObjectIdentifier.init)
        let chatChanged = currentChatID != observedChatID
        if chatChanged {
            observedChatID = currentChatID
            lastSentMessages = []
            lastRecordedSends = []
            ChatStageEntry.chatDidChange(to: currentChat, viewer: context.viewerID, isOnStage: context.isOnStage())
        }
        if let currentChat, context.isOnStage(), !currentChat.viewerTokens.contains(context.viewerID) {
            currentChat.show(context.viewerID)
        }

        let hasPending = !snapshot.feed.pending.isEmpty
        if context.syncState.hasPendingEchoes != hasPending {
            context.syncState.hasPendingEchoes = hasPending
        }
        let isSendingMessage = snapshot.composerMessages.contains { $0.state == .sending }
        if context.syncState.isComposerSending != isSendingMessage {
            context.syncState.isComposerSending = isSendingMessage
        }

        let sent = ChatComposerEchoes.sentMessages(snapshot.composerMessages, rules: context.sendRules)
        if chatChanged || sent != lastSentMessages {
            lastSentMessages = sent
            currentChat?.updateSends(sent)
            let currentIDs = Set(sent.map(\.id))
            if let earlier = seenSentMessageIDs {
                if sent.contains(where: { !earlier.contains($0.id) }) {
                    context.syncState.followRequest &+= 1
                }
            }
            seenSentMessageIDs = currentIDs
        } else if seenSentMessageIDs == nil {
            seenSentMessageIDs = Set(sent.map(\.id))
        }

        let recorded = Set(snapshot.sendStatuses.filter { $0.value == .recorded }.keys)
        if recorded != lastRecordedSends {
            lastRecordedSends = recorded
            context.composer.settleUnknownOutcomes(recorded: recorded)
        }

        if context.feedSync.shouldApply(snapshot.feed) {
            let transcript = currentChat?.conversation.transcript
            let resolved = context.entriesMemo.resolve(
                generation: snapshot.feed.generation,
                revision: snapshot.feed.revision,
                history: snapshot.feed.history,
                outputs: snapshot.feed.outputs,
                rawEntries: transcript?.entries ?? [])
            let timeline = currentChat?.timeline ?? context.fallbackTimeline
            timeline.updateIfNeeded(
                conversation: snapshot.feed.generation,
                input: ChatTimelineInput(
                    entries: resolved.entries,
                    pending: snapshot.feed.pending,
                    older: snapshot.feed.older,
                    entriesRevision: resolved.entriesRevision),
                turns: transcript?.turns ?? [],
                precedingTurnEnd: transcript?.precedingTurnEnd,
                signals: snapshot.feed.signals,
                isReady: snapshot.feed.isReady)
        }
    }

    private static func buildFeed(
        chat: AgentChatStore?,
        hostStatus: EventsSessionStatus?,
        composerMessages: [AgentComposerStore.Message],
        foldsFinishedTurns: Bool
    ) -> AgentChatSurfaceView.TimelineFeed {
        guard let chat else {
            return AgentChatSurfaceView.TimelineFeed(
                generation: 0, revision: 0, older: .reachedStart, pending: [], history: BlockedHistory(),
                outputs: ChatToolOutputs(), signals: ChatTurnSignals(), isReady: false)
        }
        let conversation = chat.conversation
        let pending = ChatComposerEchoes.pending(composerMessages, statuses: chat.sendStatuses)
        var isReady = !conversation.transcript.entries.isEmpty || !pending.isEmpty
        if case .locating = conversation.phase {} else { isReady = true }
        let signals = ChatTurnSignals(
            activity: ChatAgentActivity(chat.agent.status),
            isBackgroundWorkRunning: chat.isBackgroundWorkRunningForTurns,
            foldsFinishedTurns: foldsFinishedTurns,
            isLive: ChatTurnSignals.isLive(hostStatus: hostStatus, conversation: conversation),
            olderAwaitsUser: conversation.olderAwaitsUser)
        return AgentChatSurfaceView.TimelineFeed(
            generation: chat.conversationGeneration,
            revision: conversation.revision,
            older: conversation.older,
            pending: pending,
            history: chat.blocked.history,
            outputs: chat.outputs,
            signals: signals,
            isReady: isReady)
    }
}

/// Memoizes marked `ChatEntry` overlays (`BlockedHistory` + `ChatToolOutputs`)
/// across `timelineFeed` updates so signal-only or pending-echo-only ticks skip
/// O(N) entry marking and O(N) `ChatTimelineInput` equality on `@MainActor`.
@MainActor
final class ChatTimelineEntriesMemo {
    private struct Key: Equatable {
        var generation: Int
        var revision: Int
        var history: BlockedHistory
        var outputs: ChatToolOutputs
    }

    /// Globally monotonic across view remounts so a freshly mounted
    /// `AgentChatSurfaceView` can never emit an `entriesRevision` that collides
    /// with a persisted `AgentChatStore.timeline` / `ChatRowBuilder` cache.
    private static var nextRevision = 0

    private var lastKey: Key?
    private var lastEntries: [ChatEntry] = []
    private var entriesRevision = 0

    func resolve(
        generation: Int,
        revision: Int,
        history: BlockedHistory,
        outputs: ChatToolOutputs,
        rawEntries: [ChatEntry]
    ) -> (entries: [ChatEntry], entriesRevision: Int) {
        let key = Key(generation: generation, revision: revision, history: history, outputs: outputs)
        if lastKey == key, lastEntries.count == rawEntries.count {
            return (lastEntries, entriesRevision)
        }
        Self.nextRevision &+= 1
        entriesRevision = Self.nextRevision
        let marked = outputs.marking(history.marking(rawEntries))
        lastKey = key
        lastEntries = marked
        return (marked, entriesRevision)
    }
}

private struct ComposerChromeKey: Equatable, Sendable {
    var agent: ConsoleAgent
    var program: ChatProgram
    var chromeColorScheme: ColorScheme
    var availableToolsHeight: CGFloat
    var canBeginStaging: Bool
    var canOpenTerminal: Bool
    var isOpeningTerminal: Bool
    var hasChanges: Bool
    var hasFiles: Bool
    var hasSkills: Bool
    var commands: [ChatCommand]
    var capabilities: HostCapabilities
    var removesSavedChat: Bool
    var isConfirmingClose: Bool
    var closeRequest: AgentCloseRequest
    var sessionSettings: AgentSessionSettings?
    var isSessionControlsEnabled: Bool
    var switchingSettingRaw: Int?
    var allowsBypassPermissions: Bool
    var agyModelsCount: Int
    var codexChoicesCount: Int
    var showsBlockedCard: Bool
    var blockedAllowance: CGFloat
    var blockedFullAllowance: CGFloat
    var keyboardPresentation: AgentComposerKeyboardPresentation
    var focusRequest: Int
    var keyboardDismissRequest: Int
    var keyboardIsLeaving: Bool
    var hasSoftwareKeyboard: Bool
    var bottomSafeAreaInset: CGFloat
    var windowHeight: CGFloat
}

private struct ChatFloatingTimelineControlsOverlay: View {
    let controls: ChatFloatingControlsState
    let timeline: ChatTimelineModel
    let showsTimeline: Bool
    let collapse: () -> Void
    let jumpToLatest: () -> Void

    var body: some View {
        let isReady = timeline.isReady
        ZStack(alignment: .bottom) {
            ChatJumpToLatestButton(
                isVisible: showsTimeline && isReady && !controls.isFollowing,
                action: jumpToLatest)
            HStack(alignment: .bottom, spacing: 0) {
                Spacer(minLength: 0)
                ChatCollapseTrajectoryButton(
                    isVisible: showsTimeline && isReady && controls.canCollapseTrajectory,
                    action: collapse)
            }
            .padding(.horizontal, ChatTimelineMetrics.horizontalPadding)
        }
        .padding(.bottom, 6)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
    }
}

/// Isolates sticky user prompt observation from `AgentChatSurfaceView.body` so
/// scrolling never invalidates the chat surface or Composer chrome.
private struct ChatStickyUserMessageOverlay: View {
    let controls: ChatFloatingControlsState
    let timeline: ChatTimelineModel
    let showsTimeline: Bool
    let placement: ChatStickyHeaderPlacement
    let onTap: (ChatRowID) -> Void

    var body: some View {
        let message = showsTimeline && timeline.isReady ? controls.stickyUserMessage : nil
        ChatStickyUserMessageBar(message: message, placement: placement, onTap: onTap)
    }
}

/// The timeline and its loading overlay. The controller observes the rows
/// itself, so streamed text re-evaluates no SwiftUI view.
private struct ChatTimelineBodySlot: View {
    let timeline: ChatTimelineModel
    let syncState: ChatSurfaceSyncState
    let collapseRequest: Int
    let jumpToLatestRequest: Int
    let scrollToRowRequest: ChatScrollToRowRequest
    let topObstruction: CGFloat
    let stickyTopReferenceY: CGFloat?
    let bottomEdge: ChatTimelineBottomEdge
    let trailingReserve: CGFloat
    let textSize: DynamicTypeSize
    let textPercent: Int
    let density: AgentDisplayDensity
    let font: ChatFontOption
    let reading: ChatReadingStyle
    let hidesFromAccessibility: Bool
    let isHidden: Bool
    let topInset: CGFloat
    let showsLoadingRowsOverlay: Bool
    let actions: ChatTimelineActions

    var body: some View {
        ZStack {
            ChatTimelineView(
                timelineModel: timeline,
                followRequest: syncState.followRequest,
                collapseRequest: collapseRequest,
                jumpToLatestRequest: jumpToLatestRequest,
                scrollToRowRequest: scrollToRowRequest,
                topObstruction: topObstruction,
                stickyTopReferenceY: stickyTopReferenceY,
                bottomEdge: bottomEdge,
                trailingReserve: trailingReserve,
                textSize: textSize,
                textPercent: textPercent,
                density: density,
                font: font,
                reading: reading,
                hidesFromAccessibility: hidesFromAccessibility,
                actions: actions)
            .padding(.top, -topInset)
            .ignoresSafeArea(.container, edges: .bottom)
            .opacity(isHidden ? 0 : 1)
            .allowsHitTesting(!isHidden)
            if showsLoadingRowsOverlay, !timeline.hasRows {
                ProgressView {
                    Text("Loading conversation…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .accessibilityIdentifier("chat.loading-rows")
            }
        }
    }
}

/// Isolates the cached-sync banner's `timeline.hasRows` observation
/// so live streaming never triggers banner rebuilds in `AgentChatSurfaceView`.
private struct ChatSyncingCachedBannerSlot: View {
    let timeline: ChatTimelineModel
    let isEligible: Bool

    var body: some View {
        if isEligible, timeline.hasRows {
            ChatBanner(
                systemImage: "arrow.triangle.2.circlepath",
                text: String(localized: "Syncing latest messages…"),
                showsProgress: true)
            .padding(.top, 6)
            .padding(.bottom, 2)
        }
    }
}

/// Parses Oh My Pi's live status band for model and thinking effort, and
/// detects model / thinking command completion on screen.
enum OMPSessionScreen: Sendable {
    static let defaultModelChoices: [(id: String, title: String)] = [
        ("opus", "Opus"),
        ("sonnet", "Sonnet"),
        ("haiku", "Haiku"),
        ("gpt-5.4", "GPT-5.4"),
        ("deepseek", "DeepSeek"),
        ("gemini", "Gemini"),
    ]

    static let effortChoices: [String] = ["off", "minimal", "low", "medium", "high", "xhigh"]

    static let knownEfforts: Set<String> = [
        "off", "minimal", "low", "medium", "high", "xhigh", "max",
    ]

    /// True when a scraped model label is safe to display in the menu (no control
    /// bytes or newlines), even if it is not a single-token `/model` argument.
    static func isDisplaySafeModelLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 160 else { return false }
        guard TerminalTextSafety.containsOnlySafeScalars(trimmed),
              !TerminalTextSafety.isMultiline(trimmed)
        else { return false }
        return trimmed.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// True only for strict single-token model identifiers safe to pass to `/model <id>`.
    /// Scraped display prose (e.g. `"GPT-5.6 Luna (ZenMux)"`) and control/multiline strings return false.
    static func isSafeModelCommandToken(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 128 else { return false }
        guard TerminalTextSafety.containsOnlySafeScalars(id),
              !TerminalTextSafety.isMultiline(id),
              let first = id.unicodeScalars.first,
              first.isASCII,
              (first.value >= 0x30 && first.value <= 0x39)
                || (first.value >= 0x41 && first.value <= 0x5A)
                || (first.value >= 0x61 && first.value <= 0x7A)
        else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            guard scalar.isASCII else { return false }
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                return true
            case 0x2D, 0x2E, 0x2F, 0x3A, 0x40, 0x5F: // - . / : @ _
                return true
            default:
                return false
            }
        }
    }

    static func modelCommand(for id: String) -> String? {
        guard isSafeModelCommandToken(id) else { return nil }
        return "/model \(id)"
    }

    static func thinkingCommand(for level: String) -> String? {
        guard effortChoices.contains(level) else { return nil }
        return "/thinking \(level)"
    }

    static func isSafeCommand(_ command: String) -> Bool {
        guard TerminalTextSafety.containsOnlySafeScalars(command),
              !TerminalTextSafety.isMultiline(command),
              command.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else { return false }
        if command.hasPrefix("/model ") {
            return isSafeModelCommandToken(String(command.dropFirst("/model ".count)))
        }
        if command.hasPrefix("/thinking ") {
            return effortChoices.contains(String(command.dropFirst("/thinking ".count)))
        }
        return false
    }

    static func model(_ model: String?, matches choiceID: String) -> Bool {
        guard let model, !model.isEmpty else { return false }
        let loweredModel = model.lowercased()
        let loweredChoice = choiceID.lowercased()
        if loweredModel == loweredChoice { return true }
        let normalizedModel = loweredModel.replacingOccurrences(of: "-", with: " ")
        let normalizedChoice = loweredChoice.replacingOccurrences(of: "-", with: " ")
        if normalizedModel == normalizedChoice { return true }
        if loweredModel.hasSuffix("/" + loweredChoice) { return true }
        let tokens = normalizedModel.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
        return tokens.contains(Substring(normalizedChoice))
    }

    /// Reads the active model name and optional thinking effort from Oh My Pi's
    /// status band above its `╰─` prompt (Nerd Font, Unicode, and plain presets).
    static func footerSettings(onScreen screen: ANSIScreen) -> (model: String, effort: String?)? {
        guard let bandRow = statusBandRow(in: screen) else { return nil }
        return parseStatusBandText(bandRow.trimmedText)
    }

    static func parseStatusBandText(_ text: String) -> (model: String, effort: String?)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let leftPart = stripGaugeSuffix(from: trimmed)
        let rawSegments = splitSegments(leftPart)
        guard !rawSegments.isEmpty else { return nil }

        var model: String?
        var effort: String?

        for (index, rawSegment) in rawSegments.enumerated() {
            let segment = rawSegment.trimmingCharacters(in: .whitespaces)
            guard !segment.isEmpty else { continue }
            if index == 0, isLeadingStatusBadge(segment) {
                continue
            }
            if isNonModelSegment(segment) {
                continue
            }
            if let standaloneEffort = parseStandaloneEffortSegment(segment) {
                if effort == nil { effort = standaloneEffort }
                continue
            }
            if model == nil {
                let parsed = parseModelSegment(segment)
                if let parsedModel = parsed.model, !parsedModel.isEmpty {
                    model = parsedModel
                    if let parsedEffort = parsed.effort {
                        effort = parsedEffort
                    }
                }
            }
        }
        guard let model, !model.isEmpty else { return nil }
        return (model: model, effort: effort)
    }

    static func switchOutcome(
        since before: ANSIScreen, command: String, on after: ANSIScreen
    ) -> (model: String?, effort: String?)? {
        if case .text(let typed) = InputBoxStateDetector.detect(after, program: .omp),
            typed.trimmingCharacters(in: .whitespacesAndNewlines) == command
        {
            return nil
        }
        let beforeFooter = footerSettings(onScreen: before)
        let afterFooter = footerSettings(onScreen: after)
        if let afterFooter,
            afterFooter.model != beforeFooter?.model || afterFooter.effort != beforeFooter?.effort
        {
            return (model: afterFooter.model, effort: afterFooter.effort)
        }
        let beforeLines = before.rows.map(\.trimmedText).filter { !$0.isEmpty }
        let afterLines = after.rows.map(\.trimmedText).filter { !$0.isEmpty }
        guard afterLines != beforeLines else { return nil }
        let beforeSet = Set(beforeLines)
        for line in afterLines.reversed() where !beforeSet.contains(line) {
            let lower = line.lowercased()
            for prefix in ["switched model to ", "model set to ", "switched to "] {
                if let range = lower.range(of: prefix) {
                    let value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if isDisplaySafeModelLabel(value) {
                        return (model: value, effort: afterFooter?.effort)
                    }
                }
            }
            for prefix in ["thinking level set to ", "thinking set to ", "thinking effort: ", "thinking: "] {
                if let range = lower.range(of: prefix) {
                    let token = String(line[range.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: \.isWhitespace)
                        .first
                        .map { String($0).lowercased() }
                    if let token, knownEfforts.contains(token) {
                        return (model: afterFooter?.model, effort: token)
                    }
                }
            }
        }
        return nil
    }

    private static func statusBandRow(in screen: ANSIScreen) -> ScreenRow? {
        if let detected = PiInputBoxDetector.ompStatusBandRow(in: screen) {
            return detected
        }
        let rows = screen.rows
        // Anchor strictly to the row immediately above OMP's `╰─` prompt so
        // arbitrary scrollback (e.g. Markdown tables) can never spoof the footer.
        if let prompt = rows.indices.last(where: { PiInputBoxDetector.isOMPPrompt(rows[$0]) }) {
            guard prompt > 0 else { return nil }
            let candidate = rows[prompt - 1]
            return isStatusBandCandidate(candidate) ? candidate : nil
        }
        // When no prompt row is visible, inspect only the bottom footer region
        // (at most the last 3 non-empty rows) using strict OMP band markers.
        let footerRows = rows.filter { !$0.trimmedText.isEmpty }.suffix(3)
        return footerRows.reversed().first { isStrictFooterBandCandidate($0) }
    }

    private static func isStatusBandCandidate(_ row: ScreenRow) -> Bool {
        if PiInputBoxDetector.isOMPStatusBand(row) { return true }
        let text = row.trimmedText
        guard text.contains("─"), text.range(of: #"\d{1,3}%"#, options: .regularExpression) != nil else {
            return false
        }
        return text.contains("\u{E0B1}") || text.contains(" > ") || text.contains(" | ")
    }

    private static func isStrictFooterBandCandidate(_ row: ScreenRow) -> Bool {
        if PiInputBoxDetector.isOMPStatusBand(row) { return true }
        let text = row.trimmedText
        guard text.contains("─"), text.range(of: #"\d{1,3}%"#, options: .regularExpression) != nil else {
            return false
        }
        return text.contains("\u{E0B1}")
            || text.hasPrefix("\u{E0B6}")
            || text.hasPrefix("π > ")
            || text.hasPrefix("π-")
    }

    private static func stripGaugeSuffix(from text: String) -> String {
        for marker in ["\u{E0B0}─", "▶─", "\u{E0B0}", "▶"] {
            if let range = text.range(of: marker) {
                return String(text[..<range.lowerBound])
            }
        }
        if let range = text.range(of: #"──+\s*\d{1,3}%"#, options: .regularExpression) {
            return String(text[..<range.lowerBound])
        }
        return text
    }

    private static func splitSegments(_ text: String) -> [String] {
        if text.contains("\u{E0B1}") {
            return text.components(separatedBy: "\u{E0B1}")
        }
        if text.contains(" > ") {
            return text.components(separatedBy: " > ")
        }
        if text.contains(" | ") {
            return text.components(separatedBy: " | ")
        }
        return [text]
    }

    private static func isLeadingStatusBadge(_ segment: String) -> Bool {
        if segment.hasPrefix("\u{E0B6}") || segment.hasPrefix("❓") { return true }
        if segment == "π" || segment.hasPrefix("π-") || segment.hasPrefix("π ") { return true }
        if let first = segment.unicodeScalars.first, (0x2800...0x28FF).contains(first.value) {
            return true
        }
        return false
    }

    private static func isNonModelSegment(_ segment: String) -> Bool {
        let nonModelPrefixes = [
            "\u{F014}", "\u{F126}", "\u{F067A}", "\u{F2D2}",
            "📁", "🗑", "⑂", "⎇", "/", "~", "…", "$",
        ]
        if nonModelPrefixes.contains(where: { segment.hasPrefix($0) }) {
            return true
        }
        if segment.lowercased().hasPrefix("plan ") || segment.lowercased() == "plan" {
            return true
        }
        return false
    }

    private static func parseStandaloneEffortSegment(_ segment: String) -> String? {
        let lower = segment.lowercased()
        if knownEfforts.contains(lower) { return lower }
        for prefix in ["thinking:", "effort:"] {
            if lower.hasPrefix(prefix) {
                let value = lower.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if knownEfforts.contains(value) { return value }
            }
        }
        return nil
    }

    private static func parseModelSegment(_ segment: String) -> (model: String?, effort: String?) {
        var remaining = segment.trimmingCharacters(in: .whitespaces)
        var effort: String?

        if let firstScalar = remaining.unicodeScalars.first, let glyphEffort = effortForGlyph(firstScalar) {
            effort = glyphEffort
            remaining = String(remaining.unicodeScalars.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        while let firstScalar = remaining.unicodeScalars.first, isLeadingDecorGlyph(firstScalar) {
            remaining = String(remaining.unicodeScalars.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !remaining.isEmpty else { return (nil, effort) }

        // Check explicit trailing effort forms: `Model (high)`, `Model [xhigh]`,
        // `Model · medium`, or `Model high` (only when matching a known level).
        if let open = remaining.lastIndex(of: "("), remaining.hasSuffix(")") {
            let inside = remaining[remaining.index(after: open)..<remaining.index(before: remaining.endIndex)]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if knownEfforts.contains(inside) {
                effort = inside
                remaining = String(remaining[..<open]).trimmingCharacters(in: .whitespaces)
            }
        } else if let open = remaining.lastIndex(of: "["), remaining.hasSuffix("]") {
            let inside = remaining[remaining.index(after: open)..<remaining.index(before: remaining.endIndex)]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if knownEfforts.contains(inside) {
                effort = inside
                remaining = String(remaining[..<open]).trimmingCharacters(in: .whitespaces)
            }
        } else if let dotRange = remaining.range(of: " · ", options: .backwards) {
            let trailing = String(remaining[dotRange.upperBound...]).trimmingCharacters(in: .whitespaces).lowercased()
            if knownEfforts.contains(trailing) {
                effort = trailing
                remaining = String(remaining[..<dotRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        } else {
            let parts = remaining.split(whereSeparator: \.isWhitespace).map(String.init)
            if parts.count >= 2, let last = parts.last?.lowercased(), knownEfforts.contains(last) {
                effort = last
                remaining = parts.dropLast().joined(separator: " ")
            }
        }

        return (remaining.isEmpty ? nil : remaining, effort)
    }

    private static func effortForGlyph(_ scalar: Unicode.Scalar) -> String? {
        switch scalar.value {
        case 0xF0A9E, 0x25D4: return "minimal" // nf-md-circle_slice_1, ◔
        case 0xF0A9F, 0x25D2: return "low"     // nf-md-circle_slice_2, ◒
        case 0xF0AA0, 0xF0AA1, 0x25D1: return "medium" // nf-md-circle_slice_3/4, ◑
        case 0xF0AA2, 0xF0AA3, 0x25D5: return "high"   // nf-md-circle_slice_5/6, ◕
        case 0xF0AA4, 0xF0AA5, 0x25CF: return "xhigh"  // nf-md-circle_slice_7/8, ●
        case 0xF0130, 0xF0765, 0x25CB: return "off"    // circle_outline, ○
        default: return nil
        }
    }

    private static func isLeadingDecorGlyph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD:
            return true
        case 0x25A0...0x25FF, 0x2B22, 0x2600...0x27BF:
            return true
        default:
            return false
        }
    }
}

private struct ComposerFollowWatch: ViewModifier {
    let chat: AgentChatStore?
    let composer: AgentComposerStore

    func body(content: Content) -> some View {
        content.onChange(of: chat?.followGeneration, initial: true) { _, generation in
            guard let generation else { return }
            composer.conversationDidChange(to: generation)
        }
    }
}

/// Observes `composer.draft` and `composer.composedDraft` in a leaf view so
/// keystrokes never invalidate `AgentChatSurfaceView.body` or update the timeline.
private struct ChatComposerDraftObserver: View {
    let composer: AgentComposerStore
    let chat: AgentChatStore?
    let skills: SkillsPaneStore?
    let typingPromptPause: TypingPromptPause
    let noteUserTyping: (@MainActor () -> Void)?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: composer.composedDraft) { _, draft in
                chat?.draftDidChange(to: draft)
            }
            .onChange(of: composer.draft) { oldDraft, newDraft in
                guard oldDraft != newDraft else { return }
                if newDraft.isEmpty {
                    typingPromptPause.cancel()
                } else {
                    typingPromptPause.noteTyping()
                    noteUserTyping?()
                }
            }
            .onChange(of: composer.draft.hasPrefix("/"), initial: true) { _, opensMenu in
                guard opensMenu, let skills else { return }
                Task { await skills.loadIfNeeded() }
            }
    }
}

/// Reads the Background Work itself, so a change redraws the strip, not the
/// whole surface.
private struct BackgroundWorkInset: View {
    let chat: AgentChatStore
    let isHostConnected: Bool
    let isCondensed: Bool
    let isFolded: Bool
    let toggleFold: () -> Void
    let openSwarm: () -> Void
    let open: (String?) -> Void

    var body: some View {
        // A finished row leaves by itself: one redraw at the moment it is due.
        let due = chat.backgroundWorkDismissals.expiries(in: chat.backgroundWork, at: .now)
        if due.isEmpty {
            strip(at: .now)
        } else {
            TimelineView(.explicit(due)) { context in
                strip(at: max(context.date, .now))
            }
        }
    }

    private func strip(at now: Date) -> some View {
        let work = chat.backgroundWorkDismissals.visible(chat.backgroundWork, at: now)
        let showsFinished = work.showsFinishedInStrip(
            agentStatus: chat.agent.status,
            isHostConnected: isHostConnected,
            hasOpenLastTurn: { chat.hasOpenLastTurn })
        return ChatBackgroundWorkStrip(
            work: work,
            isHostConnected: isHostConnected,
            isCondensed: isCondensed,
            showsFinishedWork: showsFinished,
            isFolded: isFolded,
            toggleFold: toggleFold,
            open: open,
            dismiss: { chat.dismissBackgroundWork($0) },
            swarm: chat.agySwarm,
            openSwarm: openSwarm)
    }
}

/// The conversation's way out at the bottom of the screen, as the background
/// of the Composer's layer. Rows pass beneath the Composer's glass and fade
/// into the theme's background as they near the screen's edge: nothing shows
/// where there are no rows, and no line where they stop. Below the Composer
/// it is that background down past the screen's edge, however far a keyboard
/// has raised the Composer. It takes its place and height from the layer it
/// backs, not from a measurement of it, so it cannot fall a frame behind
/// and leave the bottom of the screen bare while the chrome changes height.
private struct ChatBottomFade: View {
    let color: Color

    /// How much of the background covers rows at the Composer's bottom edge
    /// and below it.
    private static let floor: Double = 0.9
    /// How much covers them near the Composer's middle. Under half the floor,
    /// so rows keep most of their strength behind the input.
    private static let middle: Double = 0.36
    /// Further than any keyboard lifts the Composer; the window clips the rest.
    private static let tail: CGFloat = 1200

    var body: some View {
        LinearGradient(
            stops: [
                .init(color: color.opacity(0), location: 0),
                .init(color: color.opacity(Self.middle), location: 0.45),
                .init(color: color.opacity(Self.floor), location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
        .overlay(alignment: .bottom) {
            color.opacity(Self.floor)
                .frame(height: Self.tail)
                .alignmentGuide(.bottom) { $0[.top] }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Follows the Chat in place when the Console ends one and makes another, as
/// after a long time away when the Host reconnects, or makes the first only
/// once its Host is back after a relaunch. Chat otherwise follows only on
/// appear, so the Chat in place would never read and would stay loading
/// until Chat appeared again.
@MainActor
enum ChatStageEntry {
    static func chatDidChange(to chat: AgentChatStore?, viewer: UUID, isOnStage: Bool) {
        guard let chat, isOnStage else { return }
        chat.show(viewer)
    }
}

/// Hides Chat once the router says it left, after a disappear. SwiftUI also
/// hands out disappears nobody caused, and after one it may never report the
/// real departure, so a disappear while Chat is still on stage keeps checking
/// until it isn't, or until the view appears again and cancels the wait.
@MainActor
enum ChatStageExit {
    static func watch(
        isOnStage: @escaping () -> Bool,
        interval: Duration = .seconds(1),
        hide: @escaping () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            await Task.yield()
            while !Task.isCancelled {
                if !isOnStage() {
                    hide()
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }
}

/// Claude Code's "Switch model?" dialog as the screen shows it (2.1.319).
private struct SwitchQuestion: Equatable, Sendable {
    let title: String
    let detail: String
    let yes: String
    /// Whether the selection (`❯`) is on Yes, which Enter then picks.
    let yesIsFocused: Bool
    var answer: CheckedContinuation<Bool, Never>?

    init?(_ screen: ANSIScreen) {
        let rows = screen.rows.map { $0.text.trimmingCharacters(in: .whitespaces) }
        guard let top = rows.lastIndex(where: { $0.hasSuffix("?") && $0.hasPrefix("Switch ") }),
            let option = rows[top...].firstIndex(where: { $0.contains("Yes, switch to") })
        else { return nil }
        title = rows[top]
        detail = rows[(top + 1)..<option].filter { !$0.isEmpty }.joined(separator: " ")
        // "❯ 1. Yes, switch to Sonnet 5.5" → "Yes, switch to Sonnet 5.5"
        yes = rows[option].range(of: "Yes, switch to").map { String(rows[option][$0.lowerBound...]) } ?? "Yes"
        yesIsFocused = rows[option].hasPrefix("❯")
    }

    static func == (a: SwitchQuestion, b: SwitchQuestion) -> Bool {
        (a.title, a.detail, a.yes, a.yesIsFocused) == (b.title, b.detail, b.yes, b.yesIsFocused)
    }

    func answering(with continuation: CheckedContinuation<Bool, Never>) -> SwitchQuestion {
        var copy = self
        copy.answer = continuation
        return copy
    }
}

private struct ChatFindBarOverlay: View {
    @Bindable var state: ChatFindState
    let timeline: ChatTimelineModel
    let topPadding: CGFloat
    let onJump: (ChatRowID) -> Void

    var body: some View {
        ChatFindBar(
            state: state,
            rows: { timeline.latest.rows },
            onJump: onJump)
        .padding(.top, topPadding)
        .padding(.horizontal, 12)
        .onChange(of: timeline.state.revision) { _, _ in
            state.updateRows(timeline.latest.rows)
        }
    }
}

private struct ClaudeHeadsUpNotice: View {
    let shown: ClaudeHeadsUp.Shown
    let store: BlockedCardStore
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: shown.offer.heading).font(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: shown.offer.text)
            if let delivery = store.headsUpDelivery {
                AnswerDeliveryRow(delivery: delivery, store: store)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                .buttonStyle(.bordered)
                .disabled(store.headsUpAnswered || shown.localWrites < 0 || store.isDisarmed)
                if let error { Text(verbatim: error).foregroundStyle(.secondary) }
            }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .opacity(store.headsUpDelivery?.phase == .sent ? 0.68 : 1)
        .onChange(of: shown.offer, initial: true) { _, offer in
            error = nil
            UIAccessibility.post(notification: .announcement, argument: "\(offer.heading). \(offer.text)")
        }
    }

    @ViewBuilder private var actions: some View {
        ForEach(shown.offer.options, id: \.digit) { option in
            Button {
                Task {
                    do { try await store.answerHeadsUp(option.digit, shown: shown) }
                    catch {
                        if store.headsUp == shown {
                            self.error = ClaudeHeadsUp.feedback(for: error)
                        }
                    }
                }
            } label: { Text(verbatim: option.label) }
            .accessibilityIdentifier("chat.heads-up.\(option.digit)")
        }
    }
}
