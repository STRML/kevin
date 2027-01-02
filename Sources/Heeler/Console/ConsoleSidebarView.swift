import SwiftUI
import UIKit

extension ConsoleView {
    func hostList(onDone: (@MainActor () -> Void)? = nil) -> some View {
        HostListView(
            store: hosts,
            initialHostID: hostsTabRequest?.hostID,
            opensHostHelper: hostsTabRequest?.opensHostHelper ?? false,
            usageStore: { console.agentUsageStoreIfRead(for: $0) },
            openUsage: { openUsage(for: $0) },
            connectionStatuses: console.hostStatuses,
            standingFailures: console.hostStandingFailures,
            latencies: console.hostLatencies,
            routeIDs: console.hostRouteIDs,
            syncIssues: console.hostSyncErrors,
            coreEnvironmentNotices: console.hostCoreEnvironmentNotices,
            harnessEdits: console,
            manualReconnectInFlightHostIDs: manualReconnectInFlightHostIDs,
            retryConnection: { await reconnectHost($0) },
            reconnectHost: { await reconnectMachine($0) },
            stopConnecting: { await console.cancelHostConnection($0) },
            onDone: onDone)
        .id(hostsTabRequest?.id)
    }

    func settingsView(onDone: (@MainActor () -> Void)? = nil) -> some View {
        SettingsView(
            terminal: terminal,
            appearance: appearance,
            pushRegistration: pushRegistration,
            notificationPreferences: notificationPreferences,
            liveActivities: liveActivities,
            console: console,
            hosts: hosts.integratedHosts,
            rowLayoutHosts: hosts.rowLayoutHosts,
            onHostAdded: { openHostFromSettings($0) },
            openHostHelper: { openHostFromSettings($0, opensHostHelper: true) },
            openHosts: { openHostsFromSettings() },
            openUsage: { openUsageFromSettings() },
            openGitHub: { openGitHubFromSettings() },
            hostsBadge: hostUpdatesBadge,
            onDone: onDone)
    }

    func openHostFromSettings(_ id: Host.ID, opensHostHelper: Bool = false) {
        if isShowingSettingsSheet {
            pendingSettingsHost = (id, opensHostHelper)
            isShowingSettingsSheet = false
        } else {
            presentHosts(id, opensHostHelper: opensHostHelper)
        }
    }

    /// The sidebar menu's badge: Action Queue items wait under Queue, Host updates under Settings, bells under Swarms.
    func tabBadge(_ tab: ConsoleTab) -> Text? {
        switch tab {
        case .coordinator:
            coordinatorBadgeCount > 0 ? Text(coordinatorBadgeCount, format: .number) : nil
        case .queue:
            console.actionQueueBadgeCount > 0 ? Text(console.actionQueueBadgeCount, format: .number) : nil
        case .settings: hostUpdatesBadge
        case .swarms: console.swarmTab.unseenBells > 0 ? Text(console.swarmTab.unseenBells, format: .number) : nil
        default: nil
        }
    }

    @ViewBuilder
    func gitHubTab(onDone: (@MainActor () -> Void)? = nil) -> some View {
        if onDone != nil {
            GitHubTabView(
                store: console.gitHub, path: gitHubPath, terminals: gitHubTerminals, send: gitHubSend,
                write: gitHubWrite, onDone: onDone)
        } else if usesSidebarNavigation {
            let shown = gitHubShownSelection
            NavigationSplitView {
                GitHubListScreen(store: console.gitHub, terminals: gitHubTerminals, selection: gitHubSelectionID)
                    .environment(\.isSidebarColumn, true)
                    .modifier(SidebarListChrome(
                        shown: .github, lists: shownTabs,
                        isPresented: $isShowingGitHubListMenu, titleFrame: $gitHubListMenuTitleFrame,
                        select: selectTab, badge: tabBadge))
            } detail: {
                NavigationStack {
                    if let shown {
                        GitHubItemScreen(
                            store: console.gitHub, host: shown.host, item: shown.item, send: gitHubSend,
                            write: gitHubWrite
                        )
                        .id(shown.item.id)
                    } else {
                        ContentUnavailableView {
                            Label(ConsoleTab.github.title, systemImage: ConsoleTab.gitHubSymbol)
                        } description: {
                            Text("The pull requests and issues that involve you, as gh reads them on your Hosts.")
                        }
                    }
                }
                .readableColumn()
            }
            .background {
                ConsoleTabBarBridge(chromeScheme: nil, hidesBar: true, request: tabBarRequest)
            }
            .toolbarVisibility(.hidden, for: .tabBar)
        } else {
            GitHubTabView(
                store: console.gitHub, path: gitHubPath, terminals: gitHubTerminals, send: gitHubSend,
                write: gitHubWrite
            ) {
                tabMenu(for: .github)
            }
                .background {
                    ConsoleTabBarBridge(chromeScheme: nil, hidesBar: hidesTabBar, request: tabBarRequest)
                }
                .toolbarVisibility(hidesTabBar ? .hidden : .automatic, for: .tabBar)
        }
    }

    var gitHubShownSelection: GitHubItemLink? {
        gitHubSelection.flatMap { $0.host.id == console.gitHub.selectedHost?.id ? $0 : nil }
    }

    var gitHubPath: Binding<[GitHubItemLink]> {
        Binding(
            get: { gitHubShownSelection.map { [$0] } ?? [] },
            set: { gitHubSelection = $0.last })
    }

    var gitHubSelectionID: Binding<GitHubItem.ID?> {
        Binding(
            get: { gitHubShownSelection?.item.id },
            set: { id in
                guard let id else {
                    gitHubSelection = nil
                    return
                }
                guard let host = console.gitHub.selectedHost, let item = console.gitHub.listItem(id, on: host) else {
                    return
                }
                gitHubSelection = GitHubItemLink(host: host, item: item)
            })
    }

    var gitHubSend: GitHubSendLink {
        GitHubSendLink { gitHubSendRequest = $0 }
    }

    var gitHubWrite: GitHubWriteLink {
        GitHubWriteLink { gitHubWriteRequest = $0 }
    }

    var gitHubTerminals: GitHubTerminalLink {
        let offered = hosts.consoleHosts.offeringNewItem(
            listsTerminals: true, capabilities: { console.capabilities(for: $0) })
        return GitHubTerminalLink(
            record: { host in offered.first { host.records.contains($0.id) }?.id },
            open: { id in
                gitHubTerminalHostID = id
                isStartingTerminal = true
            })
    }

    func leaveGitHub() {
        closeGitHubSheet()
        if isGitHubTabSelected { selectedTab.wrappedValue = shownListTab }
        isShowingGitHubListMenu = false
        gitHubSelection = nil
        gitHubSendRequest = nil
        gitHubWriteRequest = nil
    }

    var usageEntries: [AgentUsageHostEntry] {
        console.agentUsageEntries(for: hosts.integratedHosts)
    }

    var usageScope: Binding<Host.ID?> {
        Binding(
            get: {
                guard let id = usageScopeHostID, let machine = hosts.machine(containing: id) else {
                    return usageScopeHostID
                }
                return usageEntries.first { machine.contains($0.id) }?.id
            },
            set: { usageScopeHostID = $0 })
    }

    func usageTab(onDone: (@MainActor () -> Void)? = nil) -> some View {
        usageTabContent(onDone: onDone)
            .environment(\.hostAccounts, HostAccountsProvider { [console] in console.hostAccountsStore(for: $0) })
            .environment(\.usageConsole, console)
    }

    @ViewBuilder
    func usageTabContent(onDone: (@MainActor () -> Void)? = nil) -> some View {
        if let onDone {
            AgentUsageTabView(
                entries: usageEntries, scopeHostID: usageScope, metric: $usageMetric,
                limitsRequested: $usageLimitsRequested, onDone: onDone)
        } else if usesSidebarNavigation {
            NavigationSplitView {
                AgentUsageSidebar(entries: usageEntries, scopeHostID: usageScope, metric: usageMetric)
                    .modifier(SidebarListChrome(
                        shown: .usage, lists: shownTabs,
                        isPresented: $isShowingUsageListMenu, titleFrame: $usageListMenuTitleFrame,
                        select: selectTab, badge: tabBadge))
            } detail: {
                NavigationStack {
                    AgentUsageDashboard(
                        entries: usageEntries, scopeHostID: usageScope, metric: $usageMetric,
                        showsLimits: $usageShowsLimits, limitsRequested: $usageLimitsRequested,
                        allowsColumns: true)
                        .navigationTitle(
                            usageScope.wrappedValue.flatMap { id in usageEntries.first { $0.id == id }?.name }
                                ?? String(localized: "All Hosts"))
                        .toolbarTitleDisplayMode(.inlineLarge)
                }
            }
            .background {
                ConsoleTabBarBridge(chromeScheme: nil, hidesBar: true, request: tabBarRequest)
            }
            .toolbarVisibility(.hidden, for: .tabBar)
        } else {
            AgentUsageTabView(
                entries: usageEntries, scopeHostID: usageScope, metric: $usageMetric,
                limitsRequested: $usageLimitsRequested
            ) {
                tabMenu(for: .usage)
            }
        }
    }

    func openUsage(for hostID: Host.ID) {
        usageScopeHostID = hostID
        closeHostsSheet()
        isShowingSettingsSheet = false
        showUsage()
    }

    func openUsage(_ link: UsageWidgetLink.Target) {
        guard console.isUsageEnabled else { return }
        let hostID = link.hostID.flatMap { id in hosts.consoleHosts.contains { $0.id == id } ? id : nil }
        usageScopeHostID = hostID
        closeHostsSheet()
        isShowingSettingsSheet = false
        usageLimitsRequested = link.showsLimits && hostID != nil
        showUsage()
    }

    func leaveUsage() {
        closeUsageSheet()
        if isUsageTabSelected { selectedTab.wrappedValue = shownListTab }
        usageScopeHostID = nil
        usageShowsLimits = false
        usageLimitsRequested = false
        isShowingUsageListMenu = false
    }

    @ViewBuilder
    func coordinatorTab(coordinator: CoordinatorController) -> some View {
        if horizontalSizeClass == .regular || usesSidebarNavigation {
            GeometryReader { geometry in
                let presentation = ConsoleSplitPresentation(
                    horizontalSizeClass: horizontalSizeClass,
                    size: geometry.size,
                    safeAreaInsets: geometry.safeAreaInsets,
                    isDuoInnerDisplay: isDuoInnerDisplay)
                NavigationSplitView(
                    columnVisibility: splitVisibilityBinding(for: .coordinator, presentation: presentation)
                ) {
                    sidebarLists(showing: .agents, splitTab: .coordinator)
                        .background { ConsoleSplitWidthBridge(presentation: presentation) }
                        .environment(\.isSidebarColumn, presentation.usesRegularColumns)
                        .environment(\.consoleListShowsDisclosure, !presentation.usesRegularColumns)
                        .navigationTitle(ConsoleTab.agents.title)
                        .navigationSplitViewColumnWidth(
                            min: presentation.sidebarWidth.minimum,
                            ideal: presentation.sidebarWidth.ideal,
                            max: presentation.sidebarWidth.maximum)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { toolbar(for: .agents) }
                        .toolbar(removing: usesSidebarNavigation ? .title : nil)
                        .bottomBar(
                            isShown: usesSidebarNavigation || horizontalSizeClass == .regular,
                            keyboardInset: tabKeyboards.native
                        ) {
                            if usesSidebarNavigation {
                                sidebarFooter(for: .agents)
                            } else if horizontalSizeClass == .regular {
                                wideSidebarListMenus(for: .agents)
                            }
                        }
                        .toolbar(removing: usesSidebarNavigation ? .sidebarToggle : nil)
                        .modifier(SplitColumnTheme(
                            colors: presentation.usesRegularColumns ? themeColors : nil, fill: \.raised))
                } detail: {
                    CoordinatorChatView(
                        controller: coordinator,
                        console: console,
                        isEmbeddedInTab: true,
                        showsTabMenu: usesSidebarNavigation || movesTabsForTyping,
                        hidesTabBar: movesTabsForTyping || usesSidebarNavigation,
                        onOpenAgent: { id, surface in
                            openAgentFromCoordinator(id, surface: surface)
                        }
                    ) {
                        tabMenu(for: .coordinator)
                    }
                }
                .navigationSplitViewStyle(.automatic)
                .onChange(of: presentation, initial: true) { _, presentation in
                    guard scenePhase != .background else { return }
                    splitVisibilities[.coordinator, default: ConsoleSplitVisibilityState()]
                        .update(from: presentation)
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase != .background else { return }
                    splitVisibilities[.coordinator, default: ConsoleSplitVisibilityState()]
                        .update(from: presentation)
                }
            }
            .ignoresSafeArea(.container, edges: horizontalSizeClass == .regular ? .top : [])
            .background {
                ConsoleTabBarBridge(
                    chromeScheme: nil,
                    hidesBar: movesTabsForTyping || usesSidebarNavigation,
                    request: tabBarRequest)
            }
            .toolbarVisibility(
                movesTabsForTyping || usesSidebarNavigation ? .hidden : .automatic,
                for: .tabBar)
        } else {
            CoordinatorChatView(
                controller: coordinator,
                console: console,
                isEmbeddedInTab: true,
                showsTabMenu: movesTabsForTyping,
                hidesTabBar: movesTabsForTyping,
                onOpenAgent: { id, surface in
                    openAgentFromCoordinator(id, surface: surface)
                },
                onOpenAgentsList: {
                    openAgentsListFromCoordinator()
                }
            ) {
                tabMenu(for: .coordinator)
            }
        }
    }

    func splitView(for tab: ConsoleTab) -> some View {
        GeometryReader { geometry in
            let presentation = ConsoleSplitPresentation(
                horizontalSizeClass: horizontalSizeClass,
                size: geometry.size,
                safeAreaInsets: geometry.safeAreaInsets,
                isDuoInnerDisplay: isDuoInnerDisplay)
            let measuresDetailBar = horizontalSizeClass == .regular || movesTabsForTyping
            NavigationSplitView(
                columnVisibility: splitVisibilityBinding(for: tab, presentation: presentation),
                preferredCompactColumn: compactColumn(for: tab)
            ) {
                sidebarLists(showing: tab)
                    .background { ConsoleSplitWidthBridge(presentation: presentation) }
                    .environment(\.isSidebarColumn, presentation.usesRegularColumns)
                    .environment(\.consoleListShowsDisclosure, !presentation.usesRegularColumns)
                    .navigationTitle(tab.title)
                    .navigationSplitViewColumnWidth(
                        min: presentation.sidebarWidth.minimum,
                        ideal: presentation.sidebarWidth.ideal,
                        max: presentation.sidebarWidth.maximum)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { toolbar(for: tab) }
                    .toolbar(removing: usesSidebarNavigation ? .title : nil)
                    .bottomBar(
                        isShown: usesSidebarNavigation || horizontalSizeClass == .regular,
                        keyboardInset: tabKeyboards.native
                    ) {
                        if usesSidebarNavigation {
                            sidebarFooter(for: tab)
                        } else if horizontalSizeClass == .regular {
                            wideSidebarListMenus(for: tab)
                        }
                    }
                    .toolbar(removing: usesSidebarNavigation ? .sidebarToggle : nil)
                    .modifier(SplitColumnTheme(
                        colors: presentation.usesRegularColumns ? themeColors : nil, fill: \.raised))
            } detail: {
                if tab == currentTab {
                    NavigationStack {
                        MainActorContent { detail(in: tab) }
                            .readsVerticalToolbar()
                            .environment(
                                \.detailTopChromeInset,
                                horizontalSizeClass == .regular ? detailTopInset(for: tab) : 0)
                            .environment(
                                \.detailBarRow, measuresDetailBar ? detailBar : nil)
                            .environment(\.detailSurfaceEdges, detailSurfaceEdges(for: tab))
                            .environment(\.revealDetailSidebar, sidebarReveal(for: tab))
                            .environment(\.consoleHostFilter, hostFilter)
                            .environment(\.agentSwitcherScroll, agentSwitcherScroll)
                            .environment(
                                \.showsDetailBackButton, !presentation.usesRegularColumns)
                            .toolbar {
                                if usesSidebarNavigation,
                                    splitVisibility(for: tab).isSidebarVisible == false
                                {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button("Show Sidebar", systemImage: "sidebar.left") {
                                            withAnimation(reduceMotion ? nil : .snappy) {
                                                splitVisibilities[
                                                    tab, default: ConsoleSplitVisibilityState()
                                                ].showSidebar()
                                            }
                                        }
                                    }
                                }
                            }
                            .background {
                                if measuresDetailBar {
                                    NavigationBarTopReader { detailBar = $0 }
                                }
                            }
                            .modifier(SplitColumnTheme(
                                colors: presentation.usesRegularColumns ? themeColors : nil,
                                fill: \.background))
                            .overlay(alignment: .top) {
                                if horizontalSizeClass == .regular, !terminalOwnsTopEdge {
                                    Color(uiColor: .systemBackground)
                                        .frame(height: detailBar.top)
                                        .ignoresSafeArea(.container, edges: .top)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                    .toolbarVisibility(hidesTabBar ? .hidden : .automatic, for: .tabBar)
                    .onDisappear { detailColumnDidDisappear(in: tab) }
                }
            }
            .navigationSplitViewStyle(.automatic)
            .environment(\.detailCrossfade, detailCrossfade)
            .onChange(of: presentation, initial: true) { _, presentation in
                guard scenePhase != .background else { return }
                splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                    .update(from: presentation)
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .background else { return }
                splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                    .update(from: presentation)
            }
            .onChange(of: tab) { _, tab in
                splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                    .update(from: presentation)
            }
        }
        .ignoresSafeArea(.container, edges: horizontalSizeClass == .regular ? .top : [])
        .background {
            ConsoleTabBarBridge(
                chromeScheme: tabBarChromeScheme,
                hidesBar: hidesTabBar,
                request: tabBarRequest,
                onReselectAgentsTab: { reselectAgentsTab() })
        }
        .toolbarVisibility(hidesTabBar ? .hidden : .automatic, for: .tabBar)
    }

    nonisolated static func isSidebarListShown(
        list: ConsoleTab,
        showingTab tab: ConsoleTab,
        visibilityTab: ConsoleTab,
        currentTab: ConsoleTab,
        isSidebarVisible: Bool?
    ) -> Bool {
        guard tab == list, isSidebarVisible != false else { return false }
        return visibilityTab == .coordinator ? currentTab == .coordinator : currentTab.isList
    }

    @ViewBuilder
    func sidebarLists(showing tab: ConsoleTab, splitTab: ConsoleTab? = nil) -> some View {
        let visibilityTab = splitTab ?? tab
        if usesSidebarNavigation {
            let isSidebarVisible = splitVisibility(for: visibilityTab).isSidebarVisible
            ZStack {
                ForEach([ConsoleTab.agents, .terminals], id: \.self) { @Sendable list in
                    MainActorContent {
                        let isShown = Self.isSidebarListShown(
                            list: list,
                            showingTab: tab,
                            visibilityTab: visibilityTab,
                            currentTab: currentTab,
                            isSidebarVisible: isSidebarVisible)
                        sidebar(for: list)
                            .environment(\.isSidebarListShown, isShown)
                            .modifier(SidebarListShown(isShown: tab == list))
                    }
                }
            }
            .searchable(
                text: tab == .terminals ? $terminalSearchText : $agentSearchText,
                isPresented: tab == .terminals
                    ? $isTerminalSearchPresented : $isAgentSearchPresented,
                placement: .consoleList,
                prompt: tab == .terminals ? String(localized: "Search Terminals") : String(localized: "Search Agents"))
            .searchFocused($focusedSearch, equals: tab)
            .sidebarSearchDrawer(following: tab)
            .overlay {
                GeometryReader { proxy in
                    let anchor = SidebarListMenu.anchor(
                        under: listMenuTitleFrame, in: proxy.frame(in: .global))
                    Color.clear
                        .frame(width: 1, height: 1)
                        .popover(isPresented: $isShowingListMenu, arrowEdge: .top) {
                            SidebarListChoices(
                                shown: tab, lists: shownTabs,
                                isPresented: $isShowingListMenu, select: selectTab, badge: tabBadge)
                        }
                        .position(anchor)
                }
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
            }
        } else {
            let isTabShown = currentTab == tab
                || (currentTab == .coordinator && tab == .agents && horizontalSizeClass == .regular)
            let isCompactDetailOpen = horizontalSizeClass != .regular
                && ((tab == .agents && !notificationRouter.path.isEmpty)
                    || (tab == .terminals && selectedTerminal != nil))
            let isRegularSidebarHidden = horizontalSizeClass == .regular
                && splitVisibility(for: visibilityTab).isSidebarVisible == false
            sidebar(for: tab)
                .environment(\.isSidebarListShown, isTabShown && !isCompactDetailOpen && !isRegularSidebarHidden)
        }
    }

    @ViewBuilder
    func sidebar(for tab: ConsoleTab) -> some View {
        switch tab {
        case .agents:
            ConsoleAgentsSidebarHost { isShown in
                agentsContent(isSidebarShown: isShown)
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    ConsoleAgentsSidebarHost { isShown in
                        if isShown { agentHostIssueCornerOverlay }
                    }
                }
                .modifier(ConsoleListSearch(
                    text: $agentSearchText, isPresented: $isAgentSearchPresented,
                    focus: $focusedSearch, tab: .agents,
                    prompt: "Search Agents", showsField: !usesSidebarNavigation))
        case .terminals:
            if hosts.consoleHosts.isEmpty {
                noHostsView
            } else {
                MainActorContent {
                    let terminalIssues = visibleTerminalHostIssues
                    TerminalListView(
                        hosts: hosts.consoleHosts,
                        console: console,
                        presentation: terminalPresentation,
                        filteredHostIDs: hostFilter,
                        searchQuery: terminalSearchText,
                        selection: selectedItem,
                        onOpen: { openTerminal($0, from: .terminals, bySidebar: true) },
                        onOpenHost: { openHostIssue($0) },
                        onShowHostIssues: { isShowingHostIssues = true },
                        onNewTerminal: { isStartingTerminal = true },
                        onRetryHostIssues: { retryVisibleHostIssues(terminalIssues) },
                        isRetryingHostIssues: isRetryingAnyHost(in: terminalIssues))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    MainActorContent { terminalHostIssueCornerOverlay }
                }
                .modifier(ConsoleListSearch(
                    text: $terminalSearchText, isPresented: $isTerminalSearchPresented,
                    focus: $focusedSearch, tab: .terminals,
                    prompt: "Search Terminals", showsField: !usesSidebarNavigation))
            }
        case .coordinator, .queue, .github, .usage, .swarms, .hosts, .settings:
            EmptyView()
        }
    }

    var filtersByHost: Bool { Self.hostFilterChoices(in: hosts).count > 1 }

    func offersFilters(for tab: ConsoleTab) -> Bool {
        !hosts.consoleHosts.isEmpty && (tab == .agents || filtersByHost)
    }

    var foldsListFilters: Bool {
        !usesSidebarNavigation && dynamicTypeSize >= .xxLarge
    }

    func filterIsPresented(for tab: ConsoleTab) -> Binding<Bool> {
        Binding(
            get: { filterPopoverTab == tab },
            set: { shown in
                if shown {
                    filterPopoverTab = tab
                } else if filterPopoverTab == tab {
                    filterPopoverTab = nil
                }
            })
    }

    func filterChoices(for tab: ConsoleTab) -> some View {
        ConsoleListFilterChoices(
            hosts: Self.hostFilterChoices(in: hosts), hostFilter: hostFilterBinding,
            agentStatuses: tab == .agents ? listPresentation : nil,
            counts: statusFilterCounts,
            unreadCount: tab == .agents ? unreadFilterCount : 0,
            onMarkAllRead: tab == .agents ? { markAllAgentsRead() } : nil,
            order: tab == .agents ? Binding(get: { console.switcherOrder }, set: { console.setSwitcherOrder($0) }) : nil)
            .presentationCompactAdaptation(.popover)
    }

    func filterButton(for tab: ConsoleTab, arrowEdge: Edge = .top) -> some View {
        let isFiltered = !hostFilter.isEmpty || (tab == .agents && listPresentation.hasAgentFilter)
        return Button {
            filterPopoverTab = tab
        } label: {
            Label(
                tab == .agents ? "Filter Agents" : "Filter by Host",
                systemImage: isFiltered
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
        }
        .accessibilityValue(isFiltered ? "Filtered" : "All")
        .popover(
            isPresented: filterIsPresented(for: tab),
            attachmentAnchor: .rect(.bounds),
            arrowEdge: arrowEdge
        ) {
            filterChoices(for: tab)
        }
    }

    @ViewBuilder
    func presentationMenu(for tab: ConsoleTab, arrowEdge: Edge = .top) -> some View {
        if tab == .terminals {
            Menu {
                Picker("Terminal presentation", selection: terminalPresentationBinding) {
                    ForEach(TerminalListPresentationMode.allCases) { @Sendable mode in
                        Label(mode.title, systemImage: mode.systemImage).tag(mode)
                    }
                }
                if foldsListFilters, offersFilters(for: tab) {
                    Section {
                        Button("Filter by Host", systemImage: "line.3.horizontal.decrease.circle") {
                            filterPopoverTab = tab
                        }
                    }
                }
            } label: {
                Label("Presentation", systemImage: terminalPresentation.mode.systemImage)
            }
            .accessibilityLabel("Terminal list presentation")
            .accessibilityValue(terminalPresentation.mode.title)
            .popover(
                isPresented: foldsListFilters ? filterIsPresented(for: tab) : .constant(false),
                attachmentAnchor: .rect(.bounds),
                arrowEdge: arrowEdge
            ) {
                filterChoices(for: tab)
            }
        } else {
            Menu {
                Picker("Presentation", selection: presentationModeBinding) {
                    ForEach(ConsoleListPresentationMode.allCases) { @Sendable mode in
                        Label(mode.title, systemImage: mode.systemImage).tag(mode)
                    }
                }
                Section {
                    Button("Mark All Read", systemImage: "checkmark.circle") {
                        markAllAgentsRead()
                    }
                    .disabled(!hasUnreadAgents)
                    .accessibilityIdentifier("agents.menu.mark-all-read")
                }
                if foldsListFilters, offersFilters(for: tab) {
                    Section {
                        Button("Filter Agents", systemImage: "line.3.horizontal.decrease.circle") {
                            filterPopoverTab = tab
                        }
                    }
                }
            } label: {
                Label("Presentation", systemImage: listPresentation.mode.systemImage)
            }
            .accessibilityLabel("Agent list presentation")
            .accessibilityValue(listPresentation.mode.title)
            .popover(
                isPresented: foldsListFilters ? filterIsPresented(for: tab) : .constant(false),
                attachmentAnchor: .rect(.bounds),
                arrowEdge: arrowEdge
            ) {
                filterChoices(for: tab)
            }
        }
    }

    @ToolbarContentBuilder
    func toolbar(for tab: ConsoleTab) -> some ToolbarContent {
        if tab == .agents {
            ToolbarItemGroup(placement: .topBarLeading) {
                ConsoleTabsMenu(control: tabsControl(selecting: tab)) {
                    Button("Search Chats", systemImage: "magnifyingglass") {
                        isShowingCrossTranscriptSearch = true
                    }
                    Button("Hosts", systemImage: ConsoleTab.hosts.symbol, action: showHosts)
                    if console.isUsageEnabled {
                        Button(ConsoleTab.usage.title, systemImage: ConsoleTab.usage.symbol, action: showUsage)
                    }
                    if console.isGitHubEnabled {
                        Button(ConsoleTab.github.title, systemImage: ConsoleTab.gitHubSymbol, action: showGitHub)
                    }
                }
                if !usesSidebarNavigation, horizontalSizeClass != .regular {
                    if showsCoordinatorToolbarButton, let coordinator {
                        CoordinatorToolbarButton(
                            controller: coordinator,
                            onOpenChat: { openCoordinator(driveMode: false) },
                            onOpenDriveMode: { openCoordinator(driveMode: true) }
                        )
                        .hoverEffect(.highlight)
                    }
                    if hasNeedsYouToolbarItems {
                        ActionQueueToolbarButton(
                            store: console.actionQueue,
                            hostFilter: hostFilter,
                            onOpenTriage: { isShowingActionQueueTriage = true }
                        )
                        .hoverEffect(.highlight)
                    }
                }
            }
        } else if usesSidebarNavigation {
            ToolbarItem(placement: .topBarLeading) {
                SidebarListMenu(
                    shown: tab, lists: shownTabs,
                    isPresented: $isShowingListMenu, frame: $listMenuTitleFrame)
            }
            .toolbarItemBackground(.hidden)
        } else if horizontalSizeClass != .regular || movesTabsForTyping {
            // In the bar, above the keyboard: the tab bar below is not reachable
            // while one is up.
            ToolbarItem(placement: .topBarLeading) {
                tabMenu(for: tab)
            }
        }
        if !usesSidebarNavigation, horizontalSizeClass != .regular, tab == .agents, console.swarmTab.isTabShown {
            ToolbarItem(placement: .primaryAction) {
                swarmsToolbarButton.hoverEffect(.highlight)
            }
        }
        if !usesSidebarNavigation, horizontalSizeClass != .regular,
           offersFilters(for: tab), !foldsListFilters {
            ToolbarItem(placement: .primaryAction) {
                filterButton(for: tab).hoverEffect(.highlight)
            }
        }
        if !usesSidebarNavigation, horizontalSizeClass != .regular, !hosts.consoleHosts.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                presentationMenu(for: tab).hoverEffect(.highlight)
            }
        }
        if usesSidebarNavigation {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 0) {
                    if tab == .agents, hasNeedsYouToolbarItems {
                        ActionQueueToolbarButton(
                            store: console.actionQueue,
                            hostFilter: hostFilter,
                            onOpenTriage: { isShowingActionQueueTriage = true })
                            .padding(.trailing, 4)
                    }
                    if tab == .agents, showsCoordinatorToolbarButton, let coordinator {
                        CoordinatorToolbarButton(
                            controller: coordinator,
                            onOpenChat: { openCoordinator(driveMode: false) },
                            onOpenDriveMode: { openCoordinator(driveMode: true) })
                    }
                    if tab == .agents, console.swarmTab.isTabShown {
                        swarmsToolbarButton
                    }
                    if !hosts.consoleHosts.isEmpty { newItemButton(for: tab) }
                    Button("Hide Sidebar", systemImage: "sidebar.left") {
                        withAnimation(reduceMotion ? nil : .snappy) {
                            splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                                .hideSidebar()
                        }
                    }
                }
                .buttonStyle(SidebarIconButtonStyle())
            }
            .toolbarItemBackground(.hidden)
        } else if horizontalSizeClass != .regular, !hosts.consoleHosts.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                newItemButton(for: tab).hoverEffect(.highlight)
            }
        }
    }

    /// Every tab, for a compact list whose tab bar the keyboard covers.
    func tabMenu(for tab: ConsoleTab) -> some View {
        ConsoleTabsMenu(control: tabsControl(selecting: tab))
    }

    func tabsControl(selecting tab: ConsoleTab) -> ConsoleTabsControl {
        ConsoleTabsControl(tabs: shownTabs, selection: tab) { selectTab($0) }
    }

    func wideSidebarListMenus(for tab: ConsoleTab) -> some View {
        HStack(spacing: 4) {
            if tab == .agents, hasNeedsYouToolbarItems {
                ActionQueueToolbarButton(
                    store: console.actionQueue,
                    hostFilter: hostFilter,
                    onOpenTriage: { isShowingActionQueueTriage = true })
            }
            Spacer(minLength: 0)
            if tab == .agents, showsCoordinatorToolbarButton, let coordinator {
                CoordinatorToolbarButton(
                    controller: coordinator,
                    onOpenChat: { openCoordinator(driveMode: false) },
                    onOpenDriveMode: { openCoordinator(driveMode: true) }
                )
                .roundPointerHighlight()
            }
            if tab == .agents, console.swarmTab.isTabShown {
                swarmsToolbarButton.roundPointerHighlight()
            }
            if offersFilters(for: tab), !foldsListFilters {
                filterButton(for: tab, arrowEdge: .bottom).roundPointerHighlight()
            }
            if !hosts.consoleHosts.isEmpty {
                presentationMenu(for: tab, arrowEdge: .bottom).roundPointerHighlight()
                newItemButton(for: tab)
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(SidebarIconButtonStyle())
        .menuStyle(.button)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Only show the Kev toolbar button when the main navigation Kev tab is
    /// hidden, avoiding duplicate Kev buttons on the sidebar / tab rail.
    private var showsCoordinatorToolbarButton: Bool {
        coordinator?.settings.isEnabled == true && !tabVisibility.isShown(.coordinator)
    }

    private var hasNeedsYouToolbarItems: Bool {
        if hostFilter.isEmpty {
            return console.actionQueue.badgeCount > 0
        }
        return !console.actionQueue.items(filteredByHostIDs: hostFilter).isEmpty
    }

    var swarmsToolbarButton: some View {
        Button {
            isShowingSwarmsSheet = true
        } label: {
            Label(ConsoleTab.swarms.title, systemImage: ConsoleTab.swarms.symbol)
                .overlay(alignment: .topTrailing) {
                    if console.swarmTab.unseenBells > 0 {
                        Circle()
                            .fill(.red)
                            .frame(width: 7, height: 7)
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .accessibilityLabel(
            console.swarmTab.unseenBells > 0
                ? String(localized: "Swarms, \(console.swarmTab.unseenBells) unseen")
                : ConsoleTab.swarms.title)
        .accessibilityIdentifier("console.agents.swarms")
    }

    func newItemButton(for tab: ConsoleTab) -> some View {
        MainActorContent {
            if offersNewItem(on: tab) {
                Button(tab == .terminals ? "New Terminal" : "New Agent", systemImage: "plus") {
                    if tab == .terminals {
                        isStartingTerminal = true
                    } else {
                        startAgentRequest = StartAgentRequest()
                    }
                }
            }
        }
    }

    func offersNewItem(on tab: ConsoleTab) -> Bool {
        hosts.consoleHosts.offersNewItem(
            listsTerminals: tab == .terminals, capabilities: { console.capabilities(for: $0) })
    }

    func sidebarFooter(for tab: ConsoleTab) -> some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            if offersFilters(for: tab), !foldsListFilters {
                filterButton(for: tab, arrowEdge: .bottom).roundPointerHighlight()
            }
            if !hosts.consoleHosts.isEmpty {
                presentationMenu(for: tab, arrowEdge: .bottom).roundPointerHighlight()
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(SidebarIconButtonStyle())
        .menuStyle(.button)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    var terminalPresentationBinding: Binding<TerminalListPresentationMode> {
        Binding(
            get: { terminalPresentation.mode },
            set: { mode in
                withAnimation(reduceMotion ? nil : .snappy) { terminalPresentation.select(mode) }
            })
    }

    @ViewBuilder
    func detail(in tab: ConsoleTab) -> some View {
        if let id = notificationRouter.path.last {
            if let receipt = matchingRemovedWorktreeReceipt(for: id) {
                removedWorktreeSurface(receipt)
            } else if let agent = console.detailAgent(for: id) {
                let consoleHosts = hosts.consoleHosts
                let repeatLandings = notificationRouter.repeatLandings
                let session = detailCores.session(for: agent, console: console)
                if detailCores.isOnAnotherAgent(agent, console: console) {
                    ContentUnavailableView {
                        Label("Agent Ended", systemImage: "stop.circle")
                    } description: {
                        Text(verbatim: TerminalStatusPresentation.coreGoneMessage)
                    }
                } else {
                KeyedContent(
                    key: ConsoleAgentDetailKey(
                        pass: detailBuilderPass, tab: tab, agent: agent, hosts: consoleHosts,
                        repeatLandings: repeatLandings, session: ObjectIdentifier(session),
                        opening: detailOpening)
                ) {
                    AgentDetailView(
                        agent: agent,
                        console: console,
                        terminal: terminal,
                        inputMode: inputMode,
                        detailSurface: detailSurface,
                        hosts: consoleHosts,
                        activity: activity,
                        keyboardHandoff: keyboardHandoff,
                        keyboardInset: keyboardInset,
                        stage: AgentDetailStage(
                            isVisible: { [notificationRouter] in
                                notificationRouter.path.last == id
                                    && console.detailAgent(for: id) != nil
                                    && currentTab == tab
                            },
                            hostID: id.hostID,
                            console: console,
                            sceneRouting: sceneRouting),
                        onSwitch: { selectAgent($0) },
                        onClosed: { clearSelection() },
                        onSelectTerminal: { selectTerminal($0) },
                        onShowsChanges: { shows in
                            if shows {
                                agentShowingChanges = id
                            } else if agentShowingChanges == id {
                                agentShowingChanges = nil
                            }
                        },
                        onShowsChat: { shows in
                            if shows {
                                agentShowingChat = id
                            } else if agentShowingChat == id {
                                agentShowingChat = nil
                            }
                        },
                        repeatLandings: repeatLandings,
                        notificationRouter: notificationRouter,
                        shellRoute: shellRoute(over: id),
                        composerSession: session
                    )
                    .id(ConsoleDetailIdentity(shown: .agent(id), opening: detailOpening))
                }
                .equatable()
                .environment(
                    \.actionQueueNextProvider,
                    ActionQueueNextProvider(
                        console: console,
                        currentAgentID: id,
                        onNavigate: { selectAgent($0) }))
                }
            } else {
                let presentation = MissingAgentPresentation(
                    agentID: id, console: console, hosts: hosts)
                missingAgentSurface(
                    presentation, isRestoring: console.isRestoringSavedChats(on: id.hostID))
            }
        } else if let selectedTerminal {
            WorkspaceTerminalDetailView(
                terminal: console.terminals.first(where: { $0.id == selectedTerminal.id })
                    ?? selectedTerminal,
                console: console,
                corePin: detailCores.pin(for: selectedTerminal, console: console),
                settings: terminal,
                activity: activity,
                onSelectAgent: { selectAgent($0) },
                onSelectTerminal: { openTerminal($0, from: tab) },
                isSelected: {
                    self.selectedTerminal?.id == selectedTerminal.id
                        && notificationRouter.path.isEmpty
                        && currentTab == tab
                },
                keyboardHandoff: keyboardHandoff,
                agentSurface: detailSurface,
                onBack: { clearSelection() })
                .id(ConsoleDetailIdentity(shown: .terminal(selectedTerminal.id), opening: detailOpening))
        } else {
            ConsoleEmptyDetailView(
                presentation: ConsoleEmptyDetailPresentation(
                    hasHosts: !hosts.consoleHosts.isEmpty,
                    showsAgentsAction: splitVisibility(for: tab).showsAgentsAction,
                    listsTerminals: tab == .terminals,
                    offersNewItem: offersNewItem(on: tab))
            ) { action in
                switch action {
                case .showAgents:
                    withAnimation(reduceMotion ? nil : .snappy) {
                        splitVisibilities[tab, default: ConsoleSplitVisibilityState()]
                            .showSidebar()
                    }
                case .newAgent:
                    if tab == .terminals {
                        isStartingTerminal = true
                    } else {
                        startAgentRequest = StartAgentRequest()
                    }
                case .hosts: presentHosts()
                }
            }
        }
    }

    func matchingRemovedWorktreeReceipt(
        for id: ConsoleAgent.ID
    ) -> WorktreeRemovalReceipt? {
        RemovedWorktreeSelection.receipt(
            for: id,
            agents: console.agents,
            receipts: console.removedWorktreesByAgent)
    }

    func removedWorktreeSurface(
        _ receipt: WorktreeRemovalReceipt
    ) -> some View {
        ContentUnavailableView {
            Label("Worktree Removed", systemImage: "checkmark.circle")
        } description: {
            Text(
                "The checkout at \(receipt.request.identity.checkoutPath) was removed and its workspace was closed. No branch was deleted."
            )
        } actions: {
            Button("Back to Console") { notificationRouter.path = [] }
                .buttonStyle(.borderedProminent)
                .hoverEffect(.highlight)
        }
    }

    @ViewBuilder
    func missingAgentSurface(
        _ presentation: MissingAgentPresentation, isRestoring: Bool
    ) -> some View {
        if isRestoring || presentation.renderingMode == .progress {
            MissingAgentProgressView(
                presentation: presentation,
                theme: terminal.themes.selection(for: themeAppearance),
                appearance: themeAppearance,
                showsStatus: !isRestoring)
        } else {
            ContentUnavailableView {
                Label(presentation.title, systemImage: presentation.systemImage)
            } description: {
                Text(presentation.message)
            } actions: {
                if presentation.cause == .paneGone {
                    Button("Back to Agents") { clearSelection() }
                        .buttonStyle(.borderedProminent)
                        .hoverEffect(.highlight)
                        .accessibilityIdentifier("console.agentGone.backToAgents")
                }
            }
            .task(id: presentation.cause) {
                guard presentation.cause == .paneGone else { return }
                clearSelection()
            }
        }
    }
}
