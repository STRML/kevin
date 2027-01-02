import GameController
import SwiftUI
import UIKit

struct ConsoleView: View {
    let hosts: HostStore
    let console: ConsoleStore
    let terminal: TerminalSettings
    let inputMode: AgentInputModeSettings
    let detailSurface: AgentDetailSurfaceSettings
    let appearance: AppAppearanceSettings
    let pushRegistration: PushRegistrationStore
    let notificationPreferences: NotificationPreferencesStore
    @Bindable var notificationRouter: AgentNotificationRouter
    let bannerStore: AgentNotificationBannerStore
    let liveActivities: HostLiveActivityCoordinator
    let activity: AppActivityCoordinator

    @State var selectedTerminal: ConsoleTerminal? = nil
    @State var titleRename: AgentTitleRenameStore? = nil
    @SceneStorage("console.list-tab") var sceneListTab = ""
    @AppStorage(AgentListMessagePreference.key) var showsLastMessage = AgentListMessagePreference.defaultValue
    @AppStorage(AgentListSwimlanePreference.key) var showsSwimlanes = AgentListSwimlanePreference.defaultValue
    @AppStorage("console.last-list-tab") var lastListTab: ConsoleTab = .agents
    @State var listTab: ConsoleTab? = nil
    @State var isSettingsTabSelected = false
    @State var isCoordinatorTabSelected = false
    @State var isQueueTabSelected = false
    @State var isUsageTabSelected = false
    @State var isSwarmsTabSelected = false
    @State var isGitHubTabSelected = false
    @State var isShowingGitHubListMenu = false
    @State var gitHubListMenuTitleFrame: CGRect? = nil
    @State var gitHubTerminalHostID: Host.ID? = nil
    @State var gitHubSelection: GitHubItemLink? = nil
    @State var gitHubSendRequest: GitHubSendRequest? = nil
    @State var gitHubWriteRequest: GitHubWriteSheetRequest? = nil
    @State var usageScopeHostID: Host.ID? = nil
    @State var usageMetric = AgentUsageMetric.cost
    @State var usageShowsLimits = false
    @State var usageLimitsRequested = false
    @State var isShowingUsageListMenu = false
    @State var usageListMenuTitleFrame: CGRect? = nil
    @State var isShowingHostsSheet = false
    @State var isShowingUsageSheet = false
    @State var isShowingGitHubSheet = false
    @State var isShowingSettingsSheet = false
    @State var pendingSettingsHost: (id: Host.ID, opensHostHelper: Bool)? = nil
    @State var opensHostsAfterSettings = false
    @State var opensUsageAfterSettings = false
    @State var opensGitHubAfterSettings = false
    /// Hosts/Usage/GitHub opened from Settings' row on an iPad, where closing it shows Settings again.
    @State var returnsToSettingsFromHosts = false
    @State var returnsToSettingsFromUsage = false
    @State var returnsToSettingsFromGitHub = false
    @State var isShowingListMenu = false
    @State var listMenuTitleFrame: CGRect? = nil
    @State var isStartingTerminal = false
    @State var terminalPresentation = TerminalListPresentationStore()
    @State var detailBar = NavigationBarBand()
    @State var agentShowingChanges: ConsoleAgent.ID? = nil
    @State var leavingSection: ConsoleWorkspaceSection.ID? = nil
    @State var foldingSection: ConsoleWorkspaceSection.ID? = nil
    @State var foldGeneration = 0
    @State var agentShowingChat: ConsoleAgent.ID? = nil
    @State var agentShellRoute: AgentShellRoute? = nil
    @State var rememberedSelections: [ConsoleTab: ParkedSelection] = [:]
    @State var detailCores = ConsoleDetailCores()
    @State var detailOpening = 0
    @State var hostsTabRequest: ConsoleHostsTabRequest? = nil
    @State var settingsTabGeneration = 0
    @State var startAgentRequest: StartAgentRequest? = nil
    @State var tabRename: TabRenameRequest? = nil
    @State var movePaneRequest: MovePaneRequest? = nil
    @State var handOffRequest: HandOffRequest? = nil
    @State var swimlaneSheetRequest: AgentSwimlaneSheetRequest? = nil
    @State var connectionDetailRequest: ConsoleConnectionDetailRequest? = nil
    @State var isShowingHostIssues = false
    @State var isShowingActionQueueTriage = false
    @State var isShowingCrossTranscriptSearch = false
    @State var isDuoInnerDisplay = false
    @State private var duoWindow = WindowReference()
    @State private var crossTranscriptSearchService = CrossTranscriptSearchService(
        cacheRoot: FileChatTranscriptCache.defaultRoot)
    @State var actionQueueTriageDetent: PresentationDetent = .large
    @State var isShowingSwarmsSheet = false
    @State var isShowingCoordinatorSheet = false
    @State var isShowingDirectDriveMode = false
    @State var launchCoordinatorInDriveMode = false
    @State var scopedAgentID: ConsoleAgent.ID? = nil
    @State var pendingCoordinatorOpenAgent: (id: ConsoleAgent.ID, surface: AgentDetailSurface?)? = nil
    @State private var queueSceneID = UUID()
    @State var hostIssuesLastFailures: [Host.ID: TransportError] = [:]
    @State var manualReconnectInFlightHostIDs: Set<Host.ID> = []
    @State var filterPopoverTab: ConsoleTab? = nil
    @State var agentSearchText = ""
    @State var terminalSearchText = ""
    @State var isAgentSearchPresented = false
    @State var isTerminalSearchPresented = false
    @FocusState var focusedSearch: ConsoleTab?
    @State var commandRegistry = ConsoleCommandRegistry()
    @State var tabCloseError: String? = nil
    @State var pendingTabClose: ConsoleAgent? = nil
    @State var pendingSavedChatRemoval: ConsoleAgent? = nil
    @State var listPresentation = ConsoleListPresentationStore()
    @State var keyboardHandoff = TerminalKeyboardHandoff(hardwareKeyboard: .system)
    @State var tabKeyboards = ConsoleKeyboardNavigation()
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()
    @State var keyboardInset = TerminalKeyboardInset()
    @State var splitVisibilities: [ConsoleTab: ConsoleSplitVisibilityState] = [:]
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.themeAppearance) var themeAppearance
    @Environment(\.themeColors) var themeColors
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.sceneWindow) var sceneWindow
    @Environment(InteractiveDemoSession.self) var demoSession: InteractiveDemoSession?
    @State var detailCrossfade = DetailCrossfade()
    @State var agentSwitcherScroll = TerminalAgentSwitcherScroll()
    @State var tabBarRequest = ConsoleTabBarBridge.Request()
    @State var compactPop = CompactPop()
    @State private var listPick: ConsoleListPick?
    @State var passTracker = ConsolePassTracker()
    @State var hiddenAgentsListCache = HiddenAgentsListCache()
    @State var agentListRowWidth: CGFloat?
    @Environment(\.openWindow) var openWindow
    @Environment(\.supportsMultipleWindows) var supportsMultipleWindows
    @Environment(\.agentSceneRouting) var sceneRouting
    @Environment(HostUpdatesStore.self) var hostUpdates: HostUpdatesStore?
    @Environment(CoordinatorController.self) var coordinator: CoordinatorController?

    init(
        hosts: HostStore,
        console: ConsoleStore,
        terminal: TerminalSettings,
        inputMode: AgentInputModeSettings,
        detailSurface: AgentDetailSurfaceSettings,
        appearance: AppAppearanceSettings,
        pushRegistration: PushRegistrationStore,
        notificationPreferences: NotificationPreferencesStore,
        notificationRouter: AgentNotificationRouter,
        bannerStore: AgentNotificationBannerStore,
        liveActivities: HostLiveActivityCoordinator,
        activity: AppActivityCoordinator,
        listPresentation: ConsoleListPresentationStore = ConsoleListPresentationStore()
    ) {
        self.hosts = hosts
        self.console = console
        self.terminal = terminal
        self.inputMode = inputMode
        self.detailSurface = detailSurface
        self.appearance = appearance
        self.pushRegistration = pushRegistration
        self.notificationPreferences = notificationPreferences
        self._notificationRouter = Bindable(wrappedValue: notificationRouter)
        self.bannerStore = bannerStore
        self.liveActivities = liveActivities
        self.activity = activity
        self._listPresentation = State(initialValue: listPresentation)
    }

    var hostFilter: Set<Host.ID> { listPresentation.hostFilter }

    var hostFilterBinding: Binding<Set<Host.ID>> {
        Binding(
            get: { listPresentation.hostFilter },
            set: { listPresentation.setHostFilter($0) })
    }

    var rowBuilderPass: Int {
        passTracker.rowPass(
            for: ConsoleRowBuilderStamp(
                console: ObjectIdentifier(console),
                hosts: ObjectIdentifier(hosts),
                horizontalSizeClass: horizontalSizeClass,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion,
                dynamicTypeSize: dynamicTypeSize,
                supportsMultipleWindows: supportsMultipleWindows,
                hasSceneRouting: sceneRouting != nil))
    }

    var detailBuilderPass: Int {
        passTracker.detailPass(
            for: ConsoleDetailBuilderStamp(
                console: ObjectIdentifier(console),
                hosts: ObjectIdentifier(hosts),
                terminalThemes: ObjectIdentifier(terminal.themes),
                inputMode: ObjectIdentifier(inputMode),
                detailSurface: ObjectIdentifier(detailSurface),
                activity: ObjectIdentifier(activity),
                currentTab: currentTab,
                horizontalSizeClass: horizontalSizeClass,
                colorScheme: colorScheme,
                themeAppearance: themeAppearance,
                reduceMotion: reduceMotion,
                dynamicTypeSize: dynamicTypeSize,
                scenePhase: scenePhase,
                supportsMultipleWindows: supportsMultipleWindows,
                hasSceneRouting: sceneRouting != nil,
                shellRoute: agentShellRoute))
    }

    var body: some View {
        let _ = PerfTrace.count("ConsoleView.body")
        tabs.environment(\.openFullAgentSettings, { isShowingSettingsSheet = true })
            .environment(\.talkToAgent, talkToAgentAction)
            .modifier(ConsoleDetailCoresRetention(cores: detailCores, held: heldDetails))
            .modifier(
                HostUpdatesPrompt(
                    updates: hostUpdates,
                    isAtRoot: usesSidebarNavigation || detailOnStage == nil,
                    isCovered: { isPresentingOverConsole }))
    }

    private var talkToAgentAction: (@MainActor (ConsoleAgent.ID) -> Void)? {
        guard coordinator?.settings.isEnabled == true else { return nil }
        return { id in openCoordinator(scopedAgentID: id) }
    }

    var hostUpdatesBadge: Text? {
        switch hostUpdates?.snapshot.badge {
        case .count(let count): Text(verbatim: "\(count)")
        case .failed: Text(verbatim: "!")
        case nil: nil
        }
    }

    private var tabs: some View {
        applyingPhase4Hooks(to: coreTabs)
    }

    private func applyingPhase4Hooks<Content: View>(to content: Content) -> some View {
        content
            .sheet(isPresented: $isShowingCrossTranscriptSearch) {
                CrossTranscriptSearchView(
                    service: crossTranscriptSearchService,
                    hostNames: Dictionary(uniqueKeysWithValues: hosts.hosts.map { ($0.id, $0.name) }),
                    hostFilter: hostFilter.isEmpty ? nil : hostFilter,
                    onSelect: { hit in
                        openAgentFromCrossTranscriptHit(hit)
                    })
            }
            .onAppear {
                consumeIntentDestination()
            }
            .onChange(of: KevinIntentNavigator.shared.request) { _, _ in
                consumeIntentDestination()
            }
            .onChange(of: console.pendingActionQueueRequestNonce) { _, _ in
                openActionQueueFromWidget()
            }
            .onChange(of: console.pendingBlockedJumpAgentID) { _, agentID in
                guard let agentID else { return }
                console.pendingBlockedJumpAgentID = nil
                openAgentFromQueue(agentID)
            }
            .background {
                WindowReader(
                    onWindow: { window in
                        duoWindow.attach(window)
                        let inner = window.isDuoInnerDisplay
                        if isDuoInnerDisplay != inner { isDuoInnerDisplay = inner }
                    },
                    onLayout: {
                        guard let window = duoWindow.window else { return }
                        let inner = window.isDuoInnerDisplay
                        if isDuoInnerDisplay != inner { isDuoInnerDisplay = inner }
                    })
            }
    }

    private var coreTabs: some View {
        applyingConsoleSheets(to: tabViewContent)
            .sheet(isPresented: $isShowingActionQueueTriage, onDismiss: {
                actionQueueTriageDetent = .large
            }) {
                ActionQueueTriageSheet(
                    store: console.actionQueue,
                    hostFilter: hostFilter,
                    terminal: terminal,
                    fullMessageText: { console.latestAssistantMessageText(for: $0) },
                    onOpenChat: { openAgentInChat($0) },
                    onOpenTerminal: { openAgentInTerminal($0) },
                    onDismissItem: { dismissActionQueueItem($0) })
                .presentationDetents([.large, .medium], selection: $actionQueueTriageDetent)
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $isShowingSwarmsSheet) {
                SwarmsTabView(
                    console: console,
                    terminal: terminal,
                    isSelected: isShowingSwarmsSheet && scenePhase == .active,
                    onDone: { isShowingSwarmsSheet = false })
            }
            .sheet(isPresented: $isShowingCoordinatorSheet, onDismiss: {
                launchCoordinatorInDriveMode = false
                scopedAgentID = nil
                if let pending = pendingCoordinatorOpenAgent {
                    pendingCoordinatorOpenAgent = nil
                    performOpenAgentFromCoordinator(pending.id, surface: pending.surface)
                }
            }) {
                if let coordinator {
                    CoordinatorChatView(
                        controller: coordinator,
                        console: console,
                        initialDriveMode: launchCoordinatorInDriveMode,
                        initialScopedAgentID: scopedAgentID,
                        onOpenAgent: { id, surface in
                            openAgentFromCoordinator(id, surface: surface)
                        })
                }
            }
            .fullScreenCover(isPresented: $isShowingDirectDriveMode, onDismiss: {
                scopedAgentID = nil
                if let pending = pendingCoordinatorOpenAgent {
                    pendingCoordinatorOpenAgent = nil
                    performOpenAgentFromCoordinator(pending.id, surface: pending.surface)
                }
            }) {
                if let coordinator {
                    let scope: CoordinatorAgentScope? = scopedAgentID.flatMap { id in
                        guard let agent = console.agents.first(where: { $0.id == id }) else { return nil }
                        return CoordinatorAgentScope(
                            id: agent.id,
                            label: agent.agent.displayName,
                            hostName: coordinator.hostName(for: agent.hostID))
                    }
                    CoordinatorDriveModeView(
                        controller: coordinator,
                        scope: scope,
                        onClearScope: { scopedAgentID = nil },
                        onExit: { isShowingDirectDriveMode = false }
                    )
                    .onAppear {
                        coordinator.onFocusAgent = { id, surface in
                            pendingCoordinatorOpenAgent = (id, surface)
                            isShowingDirectDriveMode = false
                        }
                    }
                }
            }
            .onChange(of: coordinator?.settings.isEnabled) { _, enabled in
                if enabled == false {
                    isShowingDirectDriveMode = false
                    isShowingSwarmsSheet = false
        isShowingCoordinatorSheet = false
                    isCoordinatorTabSelected = false
                }
            }
            .onOpenURL { url in
                guard let link = UsageWidgetLink.target(from: url) else { return }
                openUsage(link)
            }
            .modifier(ConsoleStatusBarModifier(scheme: terminalStatusBarColorScheme))
            .overlay(alignment: .top) {
                ConsoleNotificationBannerOverlay(
                    bannerStore: bannerStore,
                    console: console,
                    reduceMotion: reduceMotion
                ) { target, requiresKnownAgent in
                    openNotificationTarget(target, requiresKnownAgent: requiresKnownAgent)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    console.unread.flushPendingPersist()
                } else {
                    consumeIntentDestination()
                }
            }
            .onChange(of: listPick) {
                guard let pick = listPick else { return }
                pickFromList(pick.selection)
                if listPick == pick { listPick = nil }
            }
            .onChange(of: currentTab, initial: true) { _, tab in
                HangContext.set(.tab, tab.title)
            }
            .onChange(of: currentTab == .queue || isShowingActionQueueTriage, initial: true) { _, viewing in
                bannerStore.setViewingQueue(viewing, sceneID: queueSceneID)
            }
            .onDisappear {
                bannerStore.setViewingQueue(false, sceneID: queueSceneID)
            }
            .onChange(of: notificationRouter.path) { old, path in
                if agentShellRoute?.agentID != path.last { agentShellRoute = nil }
                guard !path.isEmpty else { return }
                bringAgentForward(
                    parking: old.last.map { .agent($0) } ?? selectedTerminal.map { .terminal($0) })
            }
            .onChange(of: notificationRouter.repeatLandings) {
                bringAgentForward(parking: parkedSelection)
            }
            .onChange(of: usesSidebarNavigation) { _, usesSidebar in
                guard usesSidebar else { return }
                if isSettingsTabSelected {
                    isShowingSettingsSheet = true
                    isSettingsTabSelected = false
                }
            }
            .onChange(of: hosts.consoleHosts, initial: true) { _, consoleHosts in
                guard !hosts.isAwaitingProtectedData,
                    hosts.catalogLoadError == nil,
                    hosts.coreCatalogLoadError == nil,
                    hosts.tmuxCatalogLoadError == nil,
                    hosts.rexCatalogLoadError == nil
                else { return }
                listPresentation.pruneHostFilter(keeping: consoleHosts)
            }
            .environment(\.consoleCommandRegistry, commandRegistry)
            .background {
                WindowReader(onWindow: { tabKeyboards.native.attach(to: $0) })
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .environment(\.consoleKeyboardNavigation, tabKeyboards)
            .environment(\.movesConsoleTabsForTyping, movesTabsForTyping)
            .environment(\.consoleTabs, tabsControl(selecting: currentTab))
            .environment(\.noteUserTyping, { [bannerStore] in bannerStore.noteUserTyping() })
            .focusedSceneValue(\.consoleCommandTarget, commandTarget)
    }

    private var tabViewContent: some View {
        TabView(selection: tabViewSelection) {
            Tab(ConsoleTab.agents.title, systemImage: "sparkles", value: ConsoleTab.agents) {
                splitView(for: usesSidebarNavigation ? shownListTab : .agents)
            }
            Tab(value: ConsoleTab.coordinator) {
                if let coordinator {
                    coordinatorTab(coordinator: coordinator)
                } else {
                    Color.clear
                }
            } label: {
                Label {
                    Text(coordinator?.settings.displayName ?? ConsoleTab.coordinator.title)
                } icon: {
                    Image(uiImage: CoordinatorTabIcon.image(for: coordinator?.settings))
                        .renderingMode(.original)
                }
            }
            .badge(coordinatorBadgeCount)
            .hidden(!tabVisibility.isShown(.coordinator))
            Tab(ConsoleTab.queue.title, systemImage: ConsoleTab.queue.symbol, value: ConsoleTab.queue) {
                ActionQueueTabView(
                    store: console.actionQueue,
                    hostFilter: hostFilter,
                    onOpenTriage: { isShowingActionQueueTriage = true },
                    onOpenAgent: { openAgentFromQueue($0) },
                    onOpenChat: { openAgentInChat($0) },
                    onOpenTerminal: { openAgentInTerminal($0) },
                    onDismiss: { dismissActionQueueItem($0) },
                    onDismissAllRead: { dismissAllActionQueueReadItems() },
                    onOpenCoordinator: coordinator?.settings.isEnabled == true
                        ? { openCoordinator(driveMode: false) }
                        : nil,
                    showsTabMenu: usesSidebarNavigation || movesTabsForTyping,
                    hidesTabBar: movesTabsForTyping || usesSidebarNavigation
                ) {
                    tabMenu(for: .queue)
                }
            }
            .badge(console.actionQueue.badgeCount)
            Tab(value: ConsoleTab.terminals) {
                if !usesSidebarNavigation {
                    splitView(for: .terminals)
                } else {
                    Color.clear.toolbarVisibility(.hidden, for: .tabBar)
                }
            } label: {
                Label(ConsoleTab.terminals.title, systemImage: "terminal")
                    .environment(\.symbolVariants, .none)
            }
            Tab(value: ConsoleTab.settings) {
                MainActorContent { settingsView() }
                    .id(settingsTabGeneration)
                    .toolbarVisibility(movesTabsForTyping || usesSidebarNavigation ? .hidden : .automatic, for: .tabBar)
            } label: {
                Label(ConsoleTab.settings.title, systemImage: ConsoleTab.settings.symbol)
                    .environment(\.symbolVariants, .none)
            }
            .badge(hostUpdatesBadge)
        }
        .onAppear {
            restoreListTab()
            keyboardHandoff.isCovered = { [sceneWindow] in Self.isPresenting(over: sceneWindow) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
            keyboardHandoff.keyboardCameUp()
        }
        .onChange(of: tabVisibility.isShown(.swarms)) { _, isShown in
            if !isShown { isSwarmsTabSelected = false }
        }
        .onChange(of: tabVisibility.isShown(.coordinator)) { _, isShown in
            if !isShown { isCoordinatorTabSelected = false }
        }
    }

    var selectedTab: Binding<ConsoleTab> {
        Binding(
            get: {
                if isSettingsTabSelected { return .settings }
                if isCoordinatorTabSelected, tabVisibility.isShown(.coordinator) { return .coordinator }
                if isQueueTabSelected { return .queue }
                if isSwarmsTabSelected, tabVisibility.isShown(.swarms) { return .swarms }
                return shownListTab
            },
            set: { requested in
                let destination = ConsoleTab.destination(
                    of: requested, visibility: tabVisibility, fallback: shownListTab)
                if destination.opensHosts {
                    isShowingHostsSheet = true
                    if usesSidebarNavigation { return }
                }
                if destination.opensUsage {
                    isShowingUsageSheet = true
                    if usesSidebarNavigation { return }
                }
                if destination.opensGitHub {
                    isShowingGitHubSheet = true
                    if usesSidebarNavigation { return }
                }
                if destination.opensSwarms {
                    isShowingSwarmsSheet = true
                    return
                }
                let tab = destination.tab
                let leavingList = shownListTab
                if tab != currentTab { focusedSearch = nil }
                isSettingsTabSelected = tab == .settings
                isCoordinatorTabSelected = tab == .coordinator
                isQueueTabSelected = tab == .queue
                isUsageTabSelected = false
                isSwarmsTabSelected = tab == .swarms
                isGitHubTabSelected = false
                guard tab.isList else { return }
                if tab != leavingList, horizontalSizeClass == .regular {
                    swapListSelection(from: leavingList, to: tab)
                }
                pinListTab(tab)
            })
    }

    var currentTab: ConsoleTab { selectedTab.wrappedValue }

    var tabViewSelection: Binding<ConsoleTab> {
        Binding(
            get: {
                let tab = currentTab
                return usesSidebarNavigation && tab.isList ? .agents : tab
            },
            set: { tab in
                guard !(usesSidebarNavigation && tab.isList) else { return }
                let wasAlreadyOnAgents = currentTab == .agents
                selectedTab.wrappedValue = tab
                if tab == .agents, horizontalSizeClass == .regular,
                    wasAlreadyOnAgents || notificationRouter.path.isEmpty
                {
                    withAnimation(reduceMotion ? nil : .snappy) {
                        splitVisibilities[.agents, default: ConsoleSplitVisibilityState()].showSidebar()
                    }
                }
            })
    }

    var usesSidebarNavigation: Bool {
        horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom == .pad
    }

    var tabVisibility: ConsoleTabVisibility {
        ConsoleTabVisibility(
            isGitHubEnabled: console.isGitHubEnabled,
            isUsageEnabled: console.isUsageEnabled,
            isSwarmsShown: console.swarmTab.isTabShown,
            isCoordinatorShown: coordinator?.settings.isEnabled == true)
    }

    var coordinatorBadgeCount: Int {
        coordinator?.tabBadgeCount ?? 0
    }

    /// Every tab the tab bar and the sidebar list, in order.
    var shownTabs: [ConsoleTab] { ConsoleTab.shown(tabVisibility) }

    /// A pick from the sidebar's menu or the compact list's tab menu. Settings
    /// is a sheet where the sidebar is the navigation, and a tab elsewhere.
    func selectTab(_ tab: ConsoleTab) {
        if tab == .settings, usesSidebarNavigation {
            showSettings()
        } else {
            switchList(to: tab)
        }
    }

    func switchList(to tab: ConsoleTab) {
        guard tab != currentTab else { return }
        let leaving = splitVisibility(for: currentTab)
        selectedTab.wrappedValue = tab
        splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
            .keepSidebar(from: leaving)
    }

    /// Closes Hosts for good, leaving Settings closed where Hosts came from it.
    func closeHostsSheet() {
        returnsToSettingsFromHosts = false
        isShowingHostsSheet = false
    }

    func closeUsageSheet() {
        returnsToSettingsFromUsage = false
        isShowingUsageSheet = false
    }

    func closeGitHubSheet() {
        returnsToSettingsFromGitHub = false
        isShowingGitHubSheet = false
    }

    /// Hosts opens over Settings, which stays the tab behind it.
    func showHosts() {
        if !usesSidebarNavigation { selectedTab.wrappedValue = .settings }
        isShowingHostsSheet = true
    }

    /// Usage opens as a sheet over Settings when enabled.
    func showUsage() {
        guard console.isUsageEnabled else { return }
        closeHostsSheet()
        closeGitHubSheet()
        if !usesSidebarNavigation { selectedTab.wrappedValue = .settings }
        isShowingUsageSheet = true
    }

    /// GitHub opens as a sheet over Settings when enabled.
    func showGitHub() {
        guard console.isGitHubEnabled else { return }
        closeHostsSheet()
        closeUsageSheet()
        if !usesSidebarNavigation { selectedTab.wrappedValue = .settings }
        isShowingGitHubSheet = true
    }

    func showSettings() {
        if usesSidebarNavigation {
            isShowingSettingsSheet = true
        } else {
            selectedTab.wrappedValue = .settings
        }
    }

    var shownListTab: ConsoleTab {
        listTab ?? ConsoleTab.restored(from: [sceneListTab, lastListTab.rawValue]).list
    }

    /// A saved Hosts selection, which no tab holds now, opens Settings with
    /// Hosts open, and the list it sat on stays the list.
    func restoreListTab() {
        guard listTab == nil else { return }
        let restored = ConsoleTab.restored(from: [sceneListTab, lastListTab.rawValue])
        pinListTab(restored.list)
        if restored.opensHosts { selectedTab.wrappedValue = .hosts }
    }

    func pinListTab(_ tab: ConsoleTab) {
        listTab = tab
        sceneListTab = tab.rawValue
        lastListTab = tab
    }

    func showAgentsList(parking parked: ParkedSelection?) {
        let shown = shownListTab
        guard shown != .agents else { return }
        if horizontalSizeClass == .regular { rememberedSelections[shown] = parked }
        pinListTab(.agents)
    }

    func bringAgentForward(parking parked: ParkedSelection?) {
        let ownsPresentation = startAgentRequest != nil || isStartingTerminal
            || connectionDetailRequest != nil || isShowingHostIssues
            || isShowingHostsSheet || isShowingUsageSheet || isShowingGitHubSheet
            || isShowingSettingsSheet || isShowingActionQueueTriage || isShowingSwarmsSheet || isShowingCoordinatorSheet
        if isPresentingOverConsole, !ownsPresentation {
            if isSettingsTabSelected { settingsTabGeneration += 1 }
        }
        showAgentsList(parking: parked)
        selectedTerminal = nil
        isSettingsTabSelected = false
        isQueueTabSelected = false
        isUsageTabSelected = false
        isSwarmsTabSelected = false
        isGitHubTabSelected = false
        startAgentRequest = nil
        isStartingTerminal = false
        connectionDetailRequest = nil
        isShowingHostIssues = false
        isShowingActionQueueTriage = false
        isShowingSwarmsSheet = false
        isShowingCoordinatorSheet = false
        closeHostsSheet()
        closeUsageSheet()
        closeGitHubSheet()
        pendingSettingsHost = nil
        isShowingSettingsSheet = false
    }

    var detailOnStage: ConsoleSelection? {
        if let id = notificationRouter.path.last { return .agent(id) }
        return selectedTerminal.map { .terminal($0.id) }
    }

    var heldDetails: Set<ConsoleSelection> {
        var held = Set(rememberedSelections.values.map(\.selection))
        if let detailOnStage { held.insert(detailOnStage) }
        return held
    }

    func openAnew(_ selection: ConsoleSelection) {
        if detailCores.openAnew(selection, console: console) { detailOpening += 1 }
    }

    var parkedSelection: ParkedSelection? {
        if let id = notificationRouter.path.last { return .agent(id) }
        return selectedTerminal.map { .terminal($0) }
    }

    func swapListSelection(from leaving: ConsoleTab, to arriving: ConsoleTab) {
        rememberedSelections[leaving] = parkedSelection
        switch rememberedSelections[arriving] {
        case .agent(let id)
        where console.agents.contains(where: { $0.id == id })
            || console.departedAgents.contains(where: { $0.id == id }) || isUnreported(id):
            selectedTerminal = nil
            notificationRouter.path = [id]
        case .terminal(let parked) where isRestorable(parked):
            notificationRouter.path = []
            selectedTerminal = console.terminals.first(where: { $0.id == parked.id }) ?? parked
        default:
            notificationRouter.path = []
            selectedTerminal = nil
        }
    }

    func isRestorable(_ parked: ConsoleTerminal) -> Bool {
        if let live = console.terminals.first(where: { $0.id == parked.id }) {
            return !live.isAgent
        }
        return isUnreported(ConsoleAgent.ID(hostID: parked.hostID, paneID: parked.paneID))
    }

    func isUnreported(_ id: ConsoleAgent.ID) -> Bool {
        MissingAgentPresentation(agentID: id, console: console, hosts: hosts).awaitsHost
    }

    func splitVisibility(for tab: ConsoleTab) -> ConsoleSplitVisibilityState {
        splitVisibilities[tab] ?? ConsoleSplitVisibilityState()
    }

    func splitVisibilityBinding(
        for tab: ConsoleTab, presentation: ConsoleSplitPresentation
    ) -> Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { splitVisibility(for: tab).visibility },
            set: {
                guard scenePhase != .background else { return }
                splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                    .systemDidChangeVisibility($0, presentation: presentation)
            })
    }

    var tabBarChromeScheme: ColorScheme? {
        horizontalSizeClass == .regular ? terminalStatusBarColorScheme : nil
    }

    var movesTabsForTyping: Bool {
        tabKeyboards.movesTabs(enabled: keySettings.navigationAtTopWhileTyping, nativeHeight: tabKeyboards.native.height)
    }

    var hidesTabBar: Bool {
        if movesTabsForTyping { return true }
        if usesSidebarNavigation { return true }
        if currentTab == .github { return gitHubShownSelection != nil }
        return horizontalSizeClass == .compact && selectedItem.wrappedValue != nil
    }

    func detailSurfaceEdges(for tab: ConsoleTab) -> Edge.Set {
        !sidebarFloatsOverDetail && horizontalSizeClass == .regular
            && splitVisibility(for: tab).isSidebarVisible != false
            ? [.vertical, .trailing] : .all
    }

    var sidebarFloatsOverDetail: Bool {
        if #available(iOS 26.0, *) { true } else { false }
    }

    func detailTopInset(for tab: ConsoleTab) -> CGFloat {
        splitVisibility(for: tab).isSidebarVisible == false ? detailBar.bottom : detailBar.top
    }

    func compactColumn(for tab: ConsoleTab) -> Binding<NavigationSplitViewColumn> {
        Binding(
            get: {
                guard let shown = pickedDetail else { return .sidebar }
                if let leaving = compactPop.leaving, leaving.tab == tab,
                    leaving.detail == shown
                {
                    return .sidebar
                }
                return .detail
            },
            set: { column in
                compactPop.leaving =
                    if column == .sidebar, horizontalSizeClass == .compact, let shown = pickedDetail {
                        CompactPop.Leaving(tab: tab, detail: shown)
                    } else {
                        nil
                    }
            })
    }

    func detailColumnDidDisappear(in tab: ConsoleTab) {
        let leaving = compactPop.leaving
        compactPop.leaving = nil
        guard let leaving, leaving.tab == tab, tab == currentTab,
            leaving.detail == detailOnStage, horizontalSizeClass == .compact
        else { return }
        clearSelection()
    }

    var commandTarget: ConsoleCommandTarget {
        ConsoleCommandTarget(
            registry: commandRegistry,
            context: {
                .init(
                    selection: !currentTab.isList
                        ? nil
                        : notificationRouter.path.last ?? selectedTerminal.map {
                            ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID)
                        },
                    agents: visibleAgentIDs,
                    isSearchFocused: focusedSearch != nil,
                    isCovered: startAgentRequest != nil || isStartingTerminal
                        || connectionDetailRequest != nil || isShowingHostIssues
                        || isShowingHostsSheet || isShowingUsageSheet || isShowingGitHubSheet
                        || isShowingSettingsSheet || isShowingActionQueueTriage
                        || isShowingSwarmsSheet || isShowingCoordinatorSheet || isPresentingOverConsole,
                    inputMode: inputMode.mode,
                    navigationAnchor: agentsListAnchor,
                    offersNewItem: offersNewItem(on: currentTab))
            },
            titles: ConsoleCommandTitles(
                listsTerminals: currentTab == .terminals,
                showsShell: currentTab.isList && notificationRouter.path.isEmpty
                    && selectedTerminal != nil),
            navigate: { id in
                if currentTab != .agents { selectedTab.wrappedValue = .agents }
                guard id != notificationRouter.path.last else { return }
                if commandRegistry.terminal?.isFocused == true
                    || commandRegistry.composer?.isFocused == true
                {
                    keyboardHandoff.arm(for: id)
                }
                notificationRouter.path = [id]
            },
            focusSearch: {
                let tab: ConsoleTab = currentTab == .terminals ? .terminals : .agents
                selectedTab.wrappedValue = tab
                if horizontalSizeClass == .regular {
                    splitVisibilities[tab, default: ConsoleSplitVisibilityState()].showSidebar()
                }
                if tab == .terminals {
                    isTerminalSearchPresented = true
                } else {
                    isAgentSearchPresented = true
                }
                focusedSearch = tab
            },
            newAgent: {
                if currentTab == .terminals {
                    isStartingTerminal = true
                } else {
                    startAgentRequest = StartAgentRequest()
                }
            },
            settings: { showSettings() },
            hosts: { presentHosts() },
            closeAgent: { clearSelection() })
    }

    var selectedItem: Binding<ConsoleSelection?> {
        Binding(
            get: {
                if let listPick { return listPick.selection }
                return listSelection(showing: detailOnStage)
            },
            set: {
                compactPop.leaving = nil
                listPick = ConsoleListPick(selection: $0)
            })
    }

    private var pickedDetail: ConsoleSelection? {
        if let listPick { return listPick.selection }
        return detailOnStage
    }

    private func listSelection(showing shown: ConsoleSelection?) -> ConsoleSelection? {
        guard let shown else { return nil }
        return horizontalSizeClass == .regular
            ? detailCores.listSelection(for: shown, console: console) : shown
    }

    private func pickFromList(_ selection: ConsoleSelection?) {
        switch selection {
        case .agent(let id): selectAgent(id)
        case .terminal(let id):
            if let terminal = console.terminals.first(where: { $0.id == id }) {
                selectTerminal(terminal)
            }
        case .leftBehind: break
        case nil: clearSelection()
        }
        if selection != nil { detailDidOpenFromSidebar() }
    }

    func detailDidOpenFromSidebar() {
        withAnimation(reduceMotion ? nil : .snappy) {
            splitVisibilities[currentTab]?.selectionDidOpenDetail()
        }
    }

    func openTerminal(
        _ terminal: ConsoleTerminal, from tab: ConsoleTab, bySidebar: Bool = false
    ) {
        if shownListTab == tab {
            selectTerminal(terminal)
            if bySidebar, currentTab == tab { detailDidOpenFromSidebar() }
        } else if horizontalSizeClass == .regular, !terminal.isAgent {
            rememberedSelections[tab] = .terminal(terminal)
        }
    }

    var isPresentingOverConsole: Bool {
        Self.isPresenting(over: sceneWindow)
    }

    static func isPresenting(over sceneWindow: WindowReference?) -> Bool {
        guard let presented = sceneWindow?.window?.rootViewController?.presentedViewController
        else { return false }
        return !(presented is UISearchController)
    }

    var agentsListAnchor: ConsoleAgent.ID? {
        guard currentTab != .agents else { return nil }
        if shownListTab == .agents { return notificationRouter.path.last }
        if case .agent(let id) = rememberedSelections[.agents] { return id }
        return nil
    }

    func shellRoute(over id: ConsoleAgent.ID) -> Binding<WorkspaceTerminalRoute?> {
        Binding(
            get: { agentShellRoute?.agentID == id ? agentShellRoute?.route : nil },
            set: { route in
                if let route {
                    agentShellRoute = AgentShellRoute(agentID: id, route: route)
                } else if agentShellRoute?.agentID == id {
                    agentShellRoute = nil
                }
            })
    }

    func selectAgent(_ id: ConsoleAgent.ID) {
        console.unread.opened(id)
        changeSelection {
            openAnew(.agent(id))
            showAgentsList(parking: parkedSelection)
            isSettingsTabSelected = false
            isCoordinatorTabSelected = false
            isQueueTabSelected = false
            isUsageTabSelected = false
            isSwarmsTabSelected = false
            isGitHubTabSelected = false
            selectedTerminal = nil
            notificationRouter.path = [id]
        }
    }

    /// Opens an agent from "Needs You" / Queue while preserving the user's
    /// current detail surface mode (Terminal or Chat).
    func openAgentFromQueue(_ id: ConsoleAgent.ID) {
        isShowingActionQueueTriage = false
        isShowingSwarmsSheet = false
        isShowingCoordinatorSheet = false
        selectAgent(id)
        detailDidOpenFromSidebar()
    }

    private func openActionQueueFromWidget() {
        isShowingSwarmsSheet = false
        isShowingCoordinatorSheet = false
        if tabVisibility.isShown(.queue) {
            selectTab(.queue)
        } else {
            isShowingActionQueueTriage = true
        }
    }

    private func consumeIntentDestination() {
        guard let destination = KevinIntentNavigator.shared.takeDestination() else { return }
        switch destination {
        case .driveMode:
            openCoordinator(driveMode: true)
        case .nextBlockedAgent:
            if let blocked = console.agents.first(where: { $0.agent.status == .blocked }) {
                openAgentFromQueue(blocked.id)
            } else {
                openActionQueueFromWidget()
            }
        case .usage:
            showUsage()
        }
    }

    private func openAgentFromCrossTranscriptHit(_ hit: CrossTranscriptSearchHit) {
        if let agent = console.agents.first(where: {
            $0.hostID == hit.hostID
                && ($0.agent.terminalID == hit.terminalID || $0.agent.paneID == hit.terminalID)
        }) {
            openAgentInChat(agent.id)
        }
    }

    /// A scoped Agent always opens the sheet, which carries the scope; the
    /// Coordinator tab keeps its own unscoped conversation view.
    func openCoordinator(driveMode: Bool = false, scopedAgentID: ConsoleAgent.ID? = nil) {
        if driveMode {
            isShowingSwarmsSheet = false
            isShowingCoordinatorSheet = false
            launchCoordinatorInDriveMode = false
            self.scopedAgentID = scopedAgentID
            isShowingDirectDriveMode = true
            return
        }
        if scopedAgentID == nil, tabVisibility.isShown(.coordinator) {
            isShowingSwarmsSheet = false
            isShowingCoordinatorSheet = false
            isShowingDirectDriveMode = false
            launchCoordinatorInDriveMode = false
            selectedTab.wrappedValue = .coordinator
            return
        }
        self.scopedAgentID = scopedAgentID
        launchCoordinatorInDriveMode = false
        isShowingCoordinatorSheet = true
    }

    func openAgentFromCoordinator(_ id: ConsoleAgent.ID, surface: AgentDetailSurface?) {
        if isShowingDirectDriveMode {
            pendingCoordinatorOpenAgent = (id, surface)
            isShowingDirectDriveMode = false
            return
        }
        if isShowingCoordinatorSheet {
            pendingCoordinatorOpenAgent = (id, surface)
            isShowingCoordinatorSheet = false
            return
        }
        performOpenAgentFromCoordinator(id, surface: surface)
    }

    private func performOpenAgentFromCoordinator(_ id: ConsoleAgent.ID, surface: AgentDetailSurface?) {
        isShowingSwarmsSheet = false
        isCoordinatorTabSelected = false
        switch surface {
        case .chat:
            openAgentInChat(id)
        case .terminal:
            openAgentInTerminal(id)
        case nil:
            openAgentFromQueue(id)
        }
    }

    func openAgentsListFromCoordinator() {
        isShowingSwarmsSheet = false
        isShowingCoordinatorSheet = false
        isCoordinatorTabSelected = false
        notificationRouter.path = []
        selectedTerminal = nil
        selectedTab.wrappedValue = .agents
    }

    func openAgentInChat(_ id: ConsoleAgent.ID) {
        isShowingActionQueueTriage = false
        detailSurface.select(.chat)
        selectAgent(id)
        detailDidOpenFromSidebar()
    }

    func openAgentInTerminal(_ id: ConsoleAgent.ID) {
        isShowingActionQueueTriage = false
        detailSurface.select(.terminal)
        selectAgent(id)
        detailDidOpenFromSidebar()
    }

    func dismissActionQueueItem(_ id: ConsoleAgent.ID) {
        withAnimation(reduceMotion ? nil : .snappy) {
            console.dismissActionQueueItem(id)
        }
    }

    func dismissAllActionQueueReadItems() {
        withAnimation(reduceMotion ? nil : .snappy) {
            console.actionQueue.dismissAllDismissable(filteredByHostIDs: hostFilter)
        }
    }

    func followMovedAgent(_ request: MovePaneRequest, to paneID: String) {
        guard paneID != request.paneID, notificationRouter.path.last == request.id else { return }
        selectAgent(ConsoleAgent.ID(hostID: request.hostID, paneID: paneID))
    }

    func selectTerminal(_ terminal: ConsoleTerminal) {
        if let agentID = terminal.agentID {
            selectAgent(agentID)
        } else {
            changeSelection {
                openAnew(.terminal(terminal.id))
                notificationRouter.path = []
                selectedTerminal = terminal
            }
        }
    }

    func clearSelection() {
        changeSelection {
            notificationRouter.path = []
            selectedTerminal = nil
        }
    }

    func changeSelection(_ change: () -> Void) {
        compactPop.leaving = nil
        let before = listSelection(showing: detailOnStage)
        change()
        let after = listSelection(showing: detailOnStage)
        guard let before, let after, before != after,
              let window = sceneWindow?.window
        else { return }
        detailCrossfade.beginSwap(in: window)
    }

    var terminalStatusBarColorScheme: ColorScheme? {
        terminalOwnsTopEdge ? stagedTerminalChromeScheme : nil
    }

    var terminalOwnsTopEdge: Bool {
        horizontalSizeClass != .regular
            || UIDevice.current.userInterfaceIdiom != .pad
            || sidebarFloatsOverDetail
            || splitVisibility(for: currentTab).isSidebarVisible != true
            || stagedTerminalChromeScheme.map { $0 == colorScheme } ?? true
    }

    func sidebarReveal(for tab: ConsoleTab) -> (@MainActor @Sendable () -> Void)? {
        guard horizontalSizeClass == .regular else { return nil }
        return { [splitVisibilities = $splitVisibilities, reduceMotion] in
            withAnimation(reduceMotion ? nil : .snappy) {
                splitVisibilities.wrappedValue[tab, default: ConsoleSplitVisibilityState()]
                    .showSidebar()
            }
        }
    }

    /// Tapping the already-selected Agents item on the bottom tab bar reveals
    /// the Agents sidebar on regular width (or pops back to the Agents list on
    /// compact width).
    func reselectAgentsTab() {
        guard currentTab == .agents else { return }
        if horizontalSizeClass == .regular {
            withAnimation(reduceMotion ? nil : .snappy) {
                splitVisibilities[.agents, default: ConsoleSplitVisibilityState()].showSidebar()
            }
        } else if !notificationRouter.path.isEmpty {
            clearSelection()
        }
    }

    var stagedTerminalChromeScheme: ColorScheme? {
        guard currentTab.isList else { return nil }
        if selectedTerminal != nil {
            return terminal.themes.selection(for: themeAppearance)
                .chromeColorScheme(for: themeAppearance)
        }
        guard let id = notificationRouter.path.last, agentShowingChanges != id,
            agentShowingChat != id
        else { return nil }
        let showsTerminalSurface = console.listedAgentIDs.contains(id)
            || console.departedAgents.contains(where: { $0.id == id })
        let showsTerminalSyncSurface = !showsTerminalSurface
            && MissingAgentPresentation(agentID: id, console: console, hosts: hosts)
                .renderingMode == .progress
        guard showsTerminalSurface || showsTerminalSyncSurface else { return nil }
        return terminal.themes.selection(for: themeAppearance)
            .chromeColorScheme(for: themeAppearance)
    }

    func openInNewWindow(_ agent: ConsoleAgent) {
        if sceneRouting?.directory.activateScene(presenting: agent.id) == true { return }
        openWindow(value: AgentRoute(agentID: agent.id))
    }

    func openNotificationTarget(_ target: AgentNotificationTarget, requiresKnownAgent: Bool) {
        if let sceneRouting {
            sceneRouting.open(target, requiresKnownAgent: requiresKnownAgent)
        } else {
            notificationRouter.open(target, requiresKnownAgent: requiresKnownAgent)
        }
    }
}

private struct ConsoleNotificationBannerOverlay: View {
    let bannerStore: AgentNotificationBannerStore
    let console: ConsoleStore
    let reduceMotion: Bool
    let onOpenTarget: (AgentNotificationTarget, Bool) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            if let banner = bannerStore.banner {
                let liveAgent = console.chatDisplayAgents.first { $0.id == banner.target.agentID }
                    ?? console.agents.first { $0.id == banner.target.agentID }
                AgentNotificationBannerView(
                    banner: banner,
                    agent: liveAgent,
                    actionQueue: console.actionQueue,
                    onDismiss: { bannerStore.dismiss() },
                    onPauseAutoDismiss: { bannerStore.pauseAutoDismiss() },
                    onResumeAutoDismiss: { bannerStore.resumeAutoDismiss(after: $0) }
                ) {
                    Task { @MainActor in
                        await bannerStore.open(banner) { target in
                            onOpenTarget(target, banner.rexRecipient != nil)
                        }
                    }
                }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: bannerStore.banner)
    }
}

private struct ConsoleListPick: Equatable {
    let id = UUID()
    let selection: ConsoleSelection?
}

extension EnvironmentValues {
    /// Opens the Coordinator scoped to one Agent; nil while the Coordinator
    /// is off, which hides Talk to This Agent.
    @Entry var talkToAgent: (@MainActor (ConsoleAgent.ID) -> Void)? = nil
}
