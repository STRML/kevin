import SwiftUI

extension ConsoleView {
    @ViewBuilder
    var content: some View {
        agentsContent(isSidebarShown: true)
    }

    private func resolvedAgentsListSnapshot(isSidebarShown: Bool) -> HiddenAgentsListCache.Snapshot {
        if !isSidebarShown, let cached = hiddenAgentsListCache.snapshot {
            return cached
        }
        let mode = listPresentation.mode
        let groupedSections = mode == .grouped ? hostSections : []
        let filtered = mode == .grouped ? [] : filteredAgents
        let visibleIssues = mode != .grouped && filtered.isEmpty ? visibleHostIssues : []
        let surface = agentsSurface(
            mode: mode,
            filteredCount: filtered.count,
            visibleIssueCount: visibleIssues.count,
            projectedSectionCount: groupedSections.count)
        let showsOfflineIssues = mode != .grouped && filtered.isEmpty && !visibleIssues.isEmpty
        var flatKeys: [ConsoleAgentRowKey] = []
        var groupedEntries: [HiddenAgentsListCache.GroupedSection] = []
        var workspaceEntries: [HiddenAgentsListCache.WorkspaceCardEntry] = []

        if case .rows = surface, !showsOfflineIssues {
            let pass = rowBuilderPass
            let saved = console.savedChatEntries
            switch mode {
            case .flat:
                flatKeys = makeAgentRowKeys(
                    for: filtered, pass: pass,
                    qualifiers: agentTitleQualifiers, saved: saved)
            case .grouped:
                let hasExpandedAgents = groupedSections.contains { !$0.isCollapsed && !$0.agents.isEmpty }
                let qualifiers = hasExpandedAgents ? agentTitleQualifiers : [:]
                groupedEntries = groupedSections.map { section in
                    let opensDetail = section.servers.count == 1 && connectionDetail(for: section.hostID) != nil
                    let keys = (!section.isCollapsed && !opensDetail)
                        ? makeAgentRowKeys(
                            for: section.agents, pass: pass,
                            qualifiers: qualifiers, saved: saved)
                        : []
                    return HiddenAgentsListCache.GroupedSection(
                        section: section, opensDetail: opensDetail, keys: keys)
                }
            case .byWorkspace:
                let qualifiers = agentTitleQualifiers
                let selectedAgentID = notificationRouter.path.last
                workspaceEntries = workspaceCards.map { card in
                    let keys = makeWorkspaceRowKeys(
                        for: card, pass: pass, selectedAgentID: selectedAgentID,
                        qualifiers: qualifiers, saved: saved)
                    return HiddenAgentsListCache.WorkspaceCardEntry(card: card, keys: keys)
                }
            }
        }

        let snapshot = HiddenAgentsListCache.Snapshot(
            mode: mode,
            surface: surface,
            showsOfflineIssues: showsOfflineIssues,
            visibleIssues: visibleIssues,
            flatKeys: flatKeys,
            groupedSections: groupedEntries,
            workspaceCards: workspaceEntries)
        hiddenAgentsListCache.snapshot = snapshot
        return snapshot
    }

    @ViewBuilder
    func agentsContent(isSidebarShown: Bool) -> some View {
        let _ = PerfTrace.count("ConsoleView.content")
        let snapshot = resolvedAgentsListSnapshot(isSidebarShown: isSidebarShown)
        let mode = snapshot.mode
        let visibleIssues = snapshot.visibleIssues
        switch snapshot.surface {
        case .noHosts:
            noHostsView
        case .noAgents:
            ContentUnavailableView {
                Label("No Agents", systemImage: "rectangle.on.rectangle.slash")
            } description: {
                Text("Agents detected on your Hosts appear here.")
            } actions: {
                if let coordinator, coordinator.settings.isEnabled {
                    Button {
                        openCoordinator(driveMode: false)
                    } label: {
                        Label("Coordinator", systemImage: "waveform.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("console.agents.coordinator")
                }
                if offersNewItem(on: .agents) {
                    Button("New Agent") { startAgentRequest = StartAgentRequest() }
                        .buttonStyle(.borderedProminent)
                        .hoverEffect(.highlight)
                }
            }
        case .noAgentsOnHost(let hostName):
            ContentUnavailableView {
                Label(
                    !hostName.isEmpty
                        ? String(localized: "No Agents on \(hostName)")
                        : hostFilter.count == 1
                            ? String(localized: "No Agents on this Host")
                            : String(localized: "No Agents on the Selected Hosts"),
                    systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Show All Hosts") { listPresentation.clearHostFilter() }
                    .hoverEffect(.highlight)
            }
        case .noSearchResults:
            if agentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView {
                    Label("No Matching Agents", systemImage: "line.3.horizontal.decrease.circle")
                } actions: {
                    Button("Show All") { listPresentation.clearAgentFilters() }
                        .hoverEffect(.highlight)
                        .accessibilityIdentifier("agents.status-filter.clear-empty")
                }
            } else {
                ContentUnavailableView.search(text: agentSearchText)
            }
        case .rows:
            if snapshot.showsOfflineIssues {
                ConsoleOfflineHostsEmptyView(
                    issues: visibleIssues,
                    onShowIssues: { isShowingHostIssues = true },
                    onOpenHost: { openHostIssue($0) },
                    onRetry: { retryVisibleHostIssues(visibleIssues) },
                    isRetrying: isRetryingAnyHost(in: visibleIssues))
            } else {
                List(selection: selectedItem) {
                    switch mode {
                    case .flat:
                        ForEach(snapshot.flatKeys, id: \.agent.id) { @Sendable key in
                            // Keep List row traits outside .equatable() so List
                            // honors insets, separators, background, and swipeActions,
                            // while .equatable() skips agentRow + contextMenu + card
                            // rebuilds for all unchanged rows.
                            KeyedContent(key: key) {
                                agentRow(key)
                            }
                            .equatable()
                            .modifier(
                                AgentRowListTraits(
                                    key: key,
                                    onTogglePin: { togglePinAfterSwipe(currentAgent(key.agent)) },
                                    onToggleUnread: { toggleUnread(key.agent.id, wasUnread: key.isUnread) },
                                    onClose: { closeAgentRow(key.agent, isSaved: key.saved != nil) }))
                        }
                    case .grouped:
                        ForEach(snapshot.groupedSections) { @Sendable entry in
                            MainActorContent {
                                Section {
                                    if !entry.keys.isEmpty {
                                        ForEach(entry.keys, id: \.agent.id) { @Sendable key in
                                            KeyedContent(key: key) {
                                                agentRow(key)
                                            }
                                            .equatable()
                                            .modifier(
                                                AgentRowListTraits(
                                                    key: key,
                                                    onTogglePin: { togglePinAfterSwipe(key.agent) },
                                                    onToggleUnread: { toggleUnread(key.agent.id, wasUnread: key.isUnread) },
                                                    onClose: { closeAgentRow(key.agent, isSaved: key.saved != nil) }))
                                        }
                                    }
                                } header: {
                                    ConsoleHostSectionHeaderView(
                                        presentation: ConsoleHostSectionHeaderPresentation(
                                            section: entry.section, opensConnectionDetail: entry.opensDetail)
                                    ) {
                                        if entry.opensDetail {
                                            openHostIssue(entry.section.hostID)
                                        } else {
                                            toggleHostSection(entry.section.hostIDs)
                                        }
                                    }
                                    .textCase(nil)
                                }
                            }
                        }
                    case .byWorkspace:
                        ForEach(snapshot.workspaceCards) { @Sendable entry in
                            MainActorContent {
                                Section {
                                    ForEach(entry.keys, id: \.placed.id) { @Sendable key in
                                        KeyedContent(key: key) {
                                            workspaceCardRow(key)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .modifier(ConsoleAgentListStyle(showsCards: mode == .byWorkspace))
                .modifier(ConsoleSidebarListTint())
                .environment(\.consoleListRowWidth, agentListRowWidth)
                .onGeometryChange(for: CGFloat.self) { max(0, ($0.size.width - 2 * ConsoleRowLift.padding).rounded()) } action: { width in
                    if agentListRowWidth != width { agentListRowWidth = width }
                }
                .modifier(
                    ConsoleAgentListScrollFreeze(
                        presentation: listPresentation,
                        rowChanges: console.rowChanges,
                        mode: mode,
                        onScrollActiveChange: { [console] active in
                            console.setAgentsListScrollActive(active)
                        }))
                .searchDrawerStartsTucked()
            }
        }
    }

    var noHostsView: some View {
        ContentUnavailableView {
            Label("No Hosts", systemImage: "server.rack")
        } description: {
            Text("Add a machine that runs cmux, Herdr, Tmux or Rex to see its Agents and Terminals here.")
        } actions: {
            Button("Add Host") { presentHosts() }
                .buttonStyle(.borderedProminent)
                .hoverEffect(.highlight)
            if let demoSession, !demoSession.isActive {
                Button("Try Demo") { demoSession.enter() }
                    .buttonStyle(.bordered)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("empty.tryDemo")
            }
        }
    }

    @ViewBuilder
    var agentHostIssueCornerOverlay: some View {
        if ConsoleHostIssuePlacement(mode: listPresentation.mode) == .floatingCorner,
            !hosts.consoleHosts.isEmpty
        {
            let issues = visibleHostIssues
            ConsoleHostIssueCornerBadge(
                issues: issues,
                onOpenHost: { openHostIssue($0) },
                onShowAll: { isShowingHostIssues = true },
                onAcknowledge: {
                    console.acknowledgeHostErrors(
                        for: issues.filter(\.condition.isAcknowledgeable).map(\.hostID))
                }
            )
            .padding(.trailing, 13)
            .padding(.bottom, 9)
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: issues.isEmpty)
        }
    }

    @ViewBuilder
    var terminalHostIssueCornerOverlay: some View {
        if ConsoleHostIssuePlacement(mode: terminalPresentation.mode) == .floatingCorner,
            !hosts.consoleHosts.isEmpty
        {
            let issues = visibleTerminalHostIssues
            ConsoleHostIssueCornerBadge(
                issues: issues,
                onOpenHost: { openHostIssue($0) },
                onShowAll: { isShowingHostIssues = true },
                onAcknowledge: {
                    console.acknowledgeHostErrors(
                        for: issues.filter(\.condition.isAcknowledgeable).map(\.hostID))
                },
                accessibilityID: "terminals.hostIssues.badge"
            )
            .padding(.trailing, 13)
            .padding(.bottom, 9)
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: issues.isEmpty)
        }
    }

    func makeAgentRowKeys(
        for agents: [ConsoleAgent], pass: Int,
        qualifiers: [ConsoleAgent.ID: String], saved: [ConsoleAgent.ID: HostReadiness]
    ) -> [ConsoleAgentRowKey] {
        let selection = selectedItem.wrappedValue
        let shownAgentID = notificationRouter.path.last
        var layouts: [Host.ID: AgentRowLayout] = [:]
        var capabilitiesByHost: [Host.ID: HostCapabilities] = [:]
        return agents.map { agent in
            let layout = layouts[agent.hostID] ?? {
                let resolved = console.rowLayout(for: agent.hostID)
                layouts[agent.hostID] = resolved
                return resolved
            }()
            let capabilities = capabilitiesByHost[agent.hostID] ?? {
                let resolved = console.capabilities(for: agent.hostID)
                capabilitiesByHost[agent.hostID] = resolved
                return resolved
            }()
            let offers = ConsoleAgentRowOffers(
                capabilities: capabilities,
                supportsMultipleWindows: supportsMultipleWindows)
            let savedEntry = saved[agent.id]
            let renamesTitle =
                savedEntry == nil
                && capabilities.renamesConversationTitles
                && ChatProgram(rawValue: agent.agent.kind).map(AgentTitleNaming.supportsRename) == true
            let presentation = AgentCardPresentation(
                agent: agent, layout: layout, hiding: [], leadsWithMark: true)
            let display = makeAgentRowDisplay(
                agent, presentation: presentation, isSaved: savedEntry != nil, capabilities: capabilities)
            return ConsoleAgentRowKey(
                pass: pass,
                agent: agent,
                display: display,
                qualifier: qualifiers[agent.id],
                saved: savedEntry,
                layout: layout,
                isPinned: console.pins.isPinned(hostID: agent.hostID, paneID: agent.agent.paneID),
                isSelected: selection == .agent(agent.id),
                isShownInWindow: shownAgentID == agent.id,
                renamesTitle: renamesTitle,
                offers: offers,
                messageMember: listMessage(for: agent),
                isUnread: console.unread.isUnread(agent.id),
                swimlaneBadge: (showsSwimlanes && savedEntry == nil)
                    ? console.swimlane(for: agent.id).map(AgentSwimlaneBadgeSummary.init) : nil)
        }
    }

    private func listMessage(for agent: ConsoleAgent) -> AgentListMessageMember? {
        showsLastMessage ? console.listMessageMember(for: agent) : nil
    }

    func makeAgentRowDisplay(
        _ agent: ConsoleAgent,
        presentation: AgentCardPresentation,
        isSaved: Bool? = nil,
        capabilities: HostCapabilities? = nil
    ) -> ConsoleAgentRowDisplay {
        ConsoleAgentRowDisplay(
            id: agent.id,
            terminalID: agent.agent.terminalID,
            kind: agent.agent.kind,
            displayName: agent.agent.displayName,
            status: agent.agent.status,
            hostName: agent.hostName,
            workspaceID: agent.agent.workspaceID,
            workspaceLabel: agent.workspaceLabel,
            directory: agent.directory,
            cwd: agent.agent.cwd,
            checkout: agent.repositoryCheckout,
            presentation: presentation,
            offersHandOff: console.offersHandOff(for: agent, isSaved: isSaved, capabilities: capabilities),
            closeActionTitle: closeScope(for: agent).actionTitle)
    }

    func makeWorkspaceRowKeys(
        for card: ConsoleWorkspaceCard, pass: Int, selectedAgentID: ConsoleAgent.ID?,
        qualifiers: [ConsoleAgent.ID: String], saved: [ConsoleAgent.ID: HostReadiness]
    ) -> [ConsoleWorkspaceRowKey] {
        var layouts: [Host.ID: AgentRowLayout] = [:]
        var capabilitiesByHost: [Host.ID: HostCapabilities] = [:]
        let summariesForCollapsed: [ConsoleCheckoutSummary]? =
            card.isRepository && card.isCollapsed ? checkoutSummaries(card) : nil
        let summarySlicesForCollapsed: [ConsoleWorkspaceRowKey.CheckoutSummarySlice] =
            (summariesForCollapsed ?? []).map { summary in
                .init(
                    id: summary.id,
                    title: summary.title,
                    checkout: summary.checkout,
                    statuses: summary.agents.map(\.agent.status),
                    accessibilityText: summary.accessibilityText)
            }

        return card.rows.map { placed in
            let geometry = ConsoleWorkspaceRowKey.PlacedGeometry(
                id: placed.id,
                rule: placed.rule,
                isFirst: placed.isFirst,
                isLast: placed.isLast,
                followsHeader: placed.followsHeader)
            let reveal = foldReveal(placed, in: card)
            let foldState = ConsoleWorkspaceRowKey.FoldState(
                isLeaving: reveal.isLeaving,
                isRevealing: reveal.isRevealing,
                delay: reveal.delay)

            switch placed.row {
            case .header:
                let primary = card.primary
                let title = card.isRepository ? primary.checkout?.repoName ?? primary.title : primary.title
                let subtitle = [primary.hostName, primary.pathText].compactMap { $0 }.joined(separator: " · ")
                return ConsoleWorkspaceRowKey(
                    pass: pass,
                    placed: placed,
                    card: card,
                    geometry: geometry,
                    foldState: foldState,
                    slice: .header(
                        title: title,
                        subtitle: subtitle,
                        agentCount: card.agents.count,
                        isCollapsed: card.isCollapsed,
                        accessibilityValue: card.accessibilityValue,
                        checkouts: summarySlicesForCollapsed),
                    collapsedSummaries: summariesForCollapsed ?? [],
                    messageMembers: card.isCollapsed ? card.agents.compactMap { listMessage(for: $0) } : [])
            case .summary:
                let summaries = summariesForCollapsed ?? (card.isRepository ? checkoutSummaries(card) : [])
                let slices = summariesForCollapsed != nil
                    ? summarySlicesForCollapsed
                    : summaries.map { summary in
                        ConsoleWorkspaceRowKey.CheckoutSummarySlice(
                            id: summary.id,
                            title: summary.title,
                            checkout: summary.checkout,
                            statuses: summary.agents.map(\.agent.status),
                            accessibilityText: summary.accessibilityText)
                    }
                return ConsoleWorkspaceRowKey(
                    pass: pass,
                    placed: placed,
                    card: card,
                    geometry: geometry,
                    foldState: foldState,
                    slice: .summary(
                        statusItems: ConsoleHostAgentStatusCounts(agents: card.agents).items,
                        checkouts: slices),
                    collapsedSummaries: summaries)
            case .checkout(let section):
                let title = checkoutTitle(section)
                return ConsoleWorkspaceRowKey(
                    pass: pass,
                    placed: placed,
                    card: card,
                    geometry: geometry,
                    foldState: foldState,
                    slice: .checkout(
                        sectionID: section.id,
                        isNested: section.isNested,
                        isCollapsed: section.isCollapsed,
                        checkout: section.checkout,
                        title: title,
                        agentCount: section.agents.count,
                        collapsedStatuses: section.isCollapsed ? section.agents.map(\.agent.status) : [],
                        accessibilityValue: section.isNested
                            ? section.accessibilityValue
                            : (section.agents.count == 1 ? "1 Agent" : "\(section.agents.count) Agents")),
                    resolvedCheckoutTitle: title)
            case .agent(let agent, let section, let standsAlone):
                let layout = layouts[agent.hostID] ?? {
                    let resolved = console.rowLayout(for: agent.hostID)
                    layouts[agent.hostID] = resolved
                    return resolved
                }()
                let capabilities = capabilitiesByHost[agent.hostID] ?? {
                    let resolved = console.capabilities(for: agent.hostID)
                    capabilitiesByHost[agent.hostID] = resolved
                    return resolved
                }()
                let savedEntry = saved[agent.id]
                let origin = savedEntry == nil && capabilities.startsAgents
                    ? StartAgentStore.LaunchOrigin(beside: agent, in: console) : nil
                let renamesTitle =
                    savedEntry == nil
                    && capabilities.renamesConversationTitles
                    && ChatProgram(rawValue: agent.agent.kind).map(AgentTitleNaming.supportsRename) == true
                let showsHost = standsAlone && !card.isRepository
                let hiddenTokens = ConsoleWorkspaceCard.hiddenTokens(
                    for: agent, checkoutPath: section.checkout?.checkoutPath, showsHost: showsHost)
                let presentation = AgentCardPresentation(
                    agent: agent, layout: layout, hiding: hiddenTokens, leadsWithMark: true)
                let display = makeAgentRowDisplay(
                    agent, presentation: presentation, isSaved: savedEntry != nil, capabilities: capabilities)
                let headingTitle = standsAlone
                    ? (card.isRepository ? checkoutTitle(section) : ConsoleCheckoutTitle(title: section.title))
                    : nil
                let isPinned = console.pins.isPinned(hostID: agent.hostID, paneID: agent.agent.paneID)
                let isSelected = selectedAgentID == agent.id
                let offers = ConsoleAgentRowOffers(
                    capabilities: capabilities, supportsMultipleWindows: supportsMultipleWindows)
                return ConsoleWorkspaceRowKey(
                    pass: pass,
                    placed: placed,
                    card: card,
                    geometry: geometry,
                    foldState: foldState,
                    slice: .agent(
                        display: display,
                        standsAlone: standsAlone,
                        isRepository: card.isRepository,
                        headingTitle: headingTitle,
                        sectionCheckout: section.checkout,
                        qualifier: standsAlone ? nil : qualifiers[agent.id],
                        saved: savedEntry,
                        rowGap: layout.rowGap,
                        isPinned: isPinned,
                        isSelected: isSelected,
                        isShownInWindow: isSelected,
                        renamesTitle: renamesTitle,
                        offers: offers,
                        newAgentOrigin: origin),
                    resolvedCheckoutTitle: headingTitle,
                    agentPresentation: presentation,
                    qualifier: qualifiers[agent.id],
                    saved: savedEntry,
                    layout: layout,
                    isPinned: isPinned,
                    isSelected: isSelected,
                    isShownInWindow: isSelected,
                    renamesTitle: renamesTitle,
                    offers: offers,
                    newAgentOrigin: origin,
                    messageMembers: listMessage(for: agent).map { [$0] } ?? [],
                    isUnread: console.unread.isUnread(agent.id),
                    swimlaneBadge: (showsSwimlanes && savedEntry == nil)
                        ? console.swimlane(for: agent.id).map(AgentSwimlaneBadgeSummary.init) : nil)
            }
        }
    }

    @ViewBuilder
    func workspaceCardRow(_ key: ConsoleWorkspaceRowKey) -> some View {
        let _ = PerfTrace.count("ConsoleView.workspaceRow")
        let _ = PerfHotCounters.recordRowBuilder()
        let placed = key.placed
        let card = key.card
        let reveal = ConsoleFoldReveal(
            isLeaving: key.foldState.isLeaving,
            isRevealing: key.foldState.isRevealing,
            delay: key.foldState.delay)
        switch placed.row {
        case .header:
            let primary = card.primary
            let title = card.isRepository ? primary.checkout?.repoName ?? primary.title : primary.title
            ConsoleWorkspaceCardHeader(
                card: card, title: title,
                subtitle: [primary.hostName, primary.pathText].compactMap { $0 }.joined(separator: " · "),
                checkouts: key.collapsedSummaries,
                messageMembers: key.messageMembers,
                onToggle: { toggleWorkspaceSection(primary.id) }
            )
            .modifier(ConsoleWorkspaceCardRow(placed: placed, indent: .icon, top: 8, bottom: 4))
            .selectionDisabled()
        case .summary:
            ConsoleWorkspaceCardSummary(
                card: card,
                checkouts: key.collapsedSummaries,
                onToggle: { toggleWorkspaceSection(card.primary.id) }
            )
            .modifier(reveal)
            .modifier(
                ConsoleWorkspaceCardRow(
                    placed: placed, indent: .text, top: 0, bottom: 6, fillsShortestRow: false))
            .selectionDisabled()
        case .checkout(let section):
            ConsoleCheckoutHeader(
                section: section, title: key.resolvedCheckoutTitle ?? checkoutTitle(section),
                onToggle: section.isNested ? { toggleWorkspaceSection(section.id) } : nil
            )
            .modifier(reveal)
            .modifier(ConsoleWorkspaceCardRow(placed: placed, indent: .icon, top: 0, bottom: 0))
            .selectionDisabled()
        case .agent(let agent, let section, let standsAlone):
            let layout = key.layout ?? .consoleDefault
            let offers = key.offers ?? ConsoleAgentRowOffers(opensInNewWindow: false, closes: false)
            let offersHandOff: Bool = if case .agent(let display, _, _, _, _, _, _, _, _, _, _, _, _, _) = key.slice {
                display.offersHandOff
            } else {
                false
            }
            agentLink(
                agent,
                isSaved: key.saved != nil,
                isPinned: key.isPinned,
                isUnread: key.isUnread,
                isShownInWindow: key.isShownInWindow,
                renamesTitle: key.renamesTitle,
                offers: offers,
                offersHandOff: offersHandOff,
                newAgentOrigin: key.newAgentOrigin,
                swimlaneBadge: key.swimlaneBadge,
                background: ConsoleWorkspaceCardRow(
                    placed: placed, indent: .icon,
                    top: standsAlone ? (placed.followsHeader ? 0 : 6) : 2, bottom: standsAlone ? 6 : 4,
                    isSelected: key.isSelected)
            ) {
                KeyedContent(key: key) {
                    cardAgentLabel(
                        agent, of: section, standsAlone: standsAlone, in: card,
                        layout: layout, isPinned: key.isPinned,
                        qualifier: key.qualifier, saved: key.saved,
                        headingTitle: key.resolvedCheckoutTitle,
                        precomputedPresentation: key.agentPresentation,
                        messageMember: key.messageMembers.first,
                        isUnread: key.isUnread,
                        swimlaneBadge: key.swimlaneBadge,
                        readsChanges: true)
                    .modifier(reveal)
                }
                .equatable()
            } preview: {
                cardAgentLabel(
                    agent, of: section, standsAlone: standsAlone, in: card,
                    layout: layout, isPinned: key.isPinned,
                    qualifier: key.qualifier, saved: key.saved,
                    headingTitle: key.resolvedCheckoutTitle,
                    precomputedPresentation: key.agentPresentation,
                    messageMember: key.messageMembers.first,
                    isUnread: key.isUnread,
                    swimlaneBadge: key.swimlaneBadge,
                    readsChanges: false)
            }
        }
    }

    func cardAgentLabel(
        _ agent: ConsoleAgent, of section: ConsoleWorkspaceSection, standsAlone: Bool,
        in card: ConsoleWorkspaceCard, layout: AgentRowLayout, isPinned: Bool,
        qualifier: String?, saved: HostReadiness?,
        headingTitle: ConsoleCheckoutTitle? = nil,
        precomputedPresentation: AgentCardPresentation? = nil,
        messageMember: AgentListMessageMember? = nil,
        isUnread: Bool = false,
        swimlaneBadge: AgentSwimlaneBadgeSummary? = nil,
        readsChanges: Bool
    ) -> some View {
        let showsHost = standsAlone && !card.isRepository
        let heading = standsAlone
            ? AgentCardHeading(
                title: headingTitle
                    ?? (card.isRepository ? checkoutTitle(section) : ConsoleCheckoutTitle(title: section.title)),
                isProminent: !card.isRepository,
                systemImage: ConsoleWorkspaceCardIcon.systemName(for: section.checkout),
                statusCounts: card.isRepository ? nil : card.statusCountsLine)
            : nil
        return AgentCardView(
            agent: agent,
            layout: layout,
            isPinned: isPinned,
            changes: readsChanges ? console.rowChanges.store(for: agent) : nil,
            qualifier: standsAlone ? nil : qualifier,
            saved: saved,
            hiddenTokens: ConsoleWorkspaceCard.hiddenTokens(
                for: agent, checkoutPath: section.checkout?.checkoutPath, showsHost: showsHost),
            heading: heading,
            showsHost: showsHost,
            lead: .card,
            precomputedPresentation: precomputedPresentation,
            messageMember: messageMember,
            isUnread: isUnread,
            swimlaneBadge: swimlaneBadge)
    }

    func checkoutTitle(_ section: ConsoleWorkspaceSection) -> ConsoleCheckoutTitle {
        let path = section.checkout?.checkoutPath
        return ConsoleCheckoutTitle(
            label: section.title,
            isMainCheckout: section.checkout?.isLinkedWorktree != true,
            branch: console.rowChanges.branch(at: path, for: section.agents)
                ?? console.savedBranch(on: section.id.hostID, atCheckoutPath: path))
    }

    func checkoutSummaries(_ card: ConsoleWorkspaceCard) -> [ConsoleCheckoutSummary] {
        card.checkouts.map { section in
            ConsoleCheckoutSummary(
                id: section.id, title: checkoutTitle(section), checkout: section.checkout,
                agents: section.agents)
        }
    }

    func toggleWorkspaceSection(_ id: ConsoleWorkspaceSection.ID) {
        guard agentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard !reduceMotion else {
            listPresentation.toggleWorkspace(id)
            return
        }
        guard leavingSection == nil else { return }
        let opensWorktree = workspaceCards.lazy.flatMap(\.nested).first { $0.id == id }?.isCollapsed == true
        guard !opensWorktree else {
            fold(id)
            return
        }
        withAnimation(.easeOut(duration: 0.12)) { leavingSection = id }
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            fold(id)
        }
    }

    func fold(_ id: ConsoleWorkspaceSection.ID) {
        foldGeneration += 1
        let generation = foldGeneration
        withAnimation(.snappy) {
            leavingSection = nil
            foldingSection = id
            listPresentation.toggleWorkspace(id)
        }
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            if foldGeneration == generation { foldingSection = nil }
        }
    }

    func fold(
        _ section: ConsoleWorkspaceSection.ID?, moves placed: ConsoleWorkspaceCard.Placed,
        in card: ConsoleWorkspaceCard
    ) -> Bool {
        guard let section else { return false }
        return switch placed.row {
        case .header: false
        case .summary, .checkout: section == card.id
        case .agent(_, let agentSection, _): section == card.id || section == agentSection.id
        }
    }

    func foldReveal(_ placed: ConsoleWorkspaceCard.Placed, in card: ConsoleWorkspaceCard) -> ConsoleFoldReveal {
        let isLeaving = fold(leavingSection, moves: placed, in: card)
        guard fold(foldingSection, moves: placed, in: card) else {
            return ConsoleFoldReveal(isLeaving: isLeaving, isRevealing: false, delay: 0)
        }
        let order = card.rows.prefix { $0.id != placed.id }
            .filter { fold(foldingSection, moves: $0, in: card) }.count
        return ConsoleFoldReveal(isLeaving: isLeaving, isRevealing: true, delay: Double(order) * 0.04)
    }

    func agentRow(_ key: ConsoleAgentRowKey) -> some View {
        let _ = PerfTrace.count("ConsoleView.agentRow")
        let _ = PerfHotCounters.recordRowBuilder()
        return agentLink(
            key.agent,
            isSaved: key.saved != nil,
            isPinned: key.isPinned,
            isUnread: key.isUnread,
            isShownInWindow: key.isShownInWindow,
            renamesTitle: key.renamesTitle,
            offers: key.offers,
            offersHandOff: key.display.offersHandOff,
            swimlaneBadge: key.swimlaneBadge,
            includesSwipeActions: false,
            background: IdentityViewModifier()
        ) {
            AgentCardView(
                agent: key.agent,
                layout: key.layout,
                isPinned: key.isPinned,
                changes: console.rowChanges.store(for: key.agent),
                qualifier: key.qualifier,
                saved: key.saved,
                precomputedPresentation: key.display.presentation,
                messageMember: key.messageMember,
                isUnread: key.isUnread,
                swimlaneBadge: key.swimlaneBadge)
        } preview: {
            AgentCardView(
                agent: key.agent,
                layout: key.layout,
                isPinned: key.isPinned,
                qualifier: key.qualifier,
                saved: key.saved,
                precomputedPresentation: key.display.presentation,
                messageMember: key.messageMember,
                isUnread: key.isUnread,
                swimlaneBadge: key.swimlaneBadge)
        }
    }

    func closeAgentRow(_ agent: ConsoleAgent, isSaved: Bool) {
        let latest = currentAgent(agent)
        if isSaved {
            pendingSavedChatRemoval = latest
        } else {
            pendingTabClose = latest
        }
    }

    func openSwimlaneSheet(for agent: ConsoleAgent) {
        guard let snapshot = console.swimlane(for: agent.id) else { return }
        swimlaneSheetRequest = AgentSwimlaneSheetRequest(
            agent: currentAgent(agent), fallbackSnapshot: snapshot)
    }

    func currentAgent(_ fallback: ConsoleAgent) -> ConsoleAgent {
        console.chatDisplayAgents.first { $0.id == fallback.id } ?? fallback
    }

    func agentLink<RowContent: View, Background: ViewModifier, Preview: View>(
        _ agent: ConsoleAgent, isSaved: Bool, isPinned: Bool, isUnread: Bool,
        isShownInWindow: Bool, renamesTitle: Bool, offers: ConsoleAgentRowOffers,
        offersHandOff: Bool,
        newAgentOrigin: StartAgentStore.LaunchOrigin? = nil,
        swimlaneBadge: AgentSwimlaneBadgeSummary? = nil,
        includesSwipeActions: Bool = true,
        background: Background,
        @ViewBuilder label: () -> RowContent, @ViewBuilder preview: @escaping () -> Preview
    ) -> some View {
        NavigationLink(value: ConsoleSelection.agent(agent.id)) {
            label()
                .modifier(ConsoleRowSelectionContent())
        }
        #if DEBUG && targetEnvironment(simulator)
        .modifier(DemoLayoutRowOwner(id: "agent.row.\(agent.hostID.uuidString).\(agent.id.paneID)"))
        #endif
        .onAppear { console.rowChanges.rowAppeared(currentAgent(agent)) }
        .onDisappear { console.rowChanges.rowDisappeared(agent.id) }
        .onChange(of: agent.directory == nil) { _, lacksDirectory in
            if !lacksDirectory { console.rowChanges.agentReportedDirectory(currentAgent(agent)) }
        }
        .modifier(background)
        .hoverEffect(.highlight)
        .modifier(
            ConsoleRowContextMenu {
                if !isSaved {
                    Button("Open in Chat", systemImage: "bubble.left.and.text.bubble.right") {
                        openAgentInChat(agent.id)
                    }
                    .accessibilityIdentifier("agents.row.context.open-chat")
                    Button("Open in Terminal", systemImage: "terminal") {
                        openAgentInTerminal(agent.id)
                    }
                    .accessibilityIdentifier("agents.row.context.open-terminal")
                }
                if let swimlaneBadge, !isSaved {
                    Button(
                        swimlaneBadge.isSwarm
                            ? String(localized: "View Swarm Swimlane")
                            : String(localized: "View Subagent Swimlane"),
                        systemImage: swimlaneBadge.symbol
                    ) {
                        openSwimlaneSheet(for: agent)
                    }
                    .accessibilityIdentifier("agents.row.context.swimlane")
                }
                if coordinator?.settings.isEnabled == true, !isSaved {
                    Button("Talk to Kev", systemImage: "waveform") {
                        openCoordinator(scopedAgentID: agent.id)
                    }
                    .accessibilityIdentifier("agents.row.context.talk-to-kev")
                }
                Divider()
                Button(
                    isPinned ? "Unpin" : "Pin",
                    systemImage: isPinned ? "pin.slash" : "pin"
                ) {
                    console.togglePin(
                        hostID: agent.hostID, paneID: agent.agent.paneID)
                }
                Button(
                    isUnread ? "Mark Read" : "Mark Unread",
                    systemImage: isUnread ? "envelope.open" : "envelope.badge"
                ) {
                    toggleUnread(agent.id, wasUnread: isUnread)
                }
                .accessibilityIdentifier("agents.row.context.toggle-unread")
                if renamesTitle {
                    Button("Rename", systemImage: "pencil") {
                        titleRename = console.titleRenameStore(for: currentAgent(agent))
                    }
                    .accessibilityIdentifier("agents.row.context.rename")
                }
                if offers.opensInNewWindow, !isShownInWindow {
                    Button("Open in New Window", systemImage: "plus.rectangle.on.rectangle") {
                        openInNewWindow(currentAgent(agent))
                    }
                }
                if let newAgentOrigin {
                    Button("New Agent", systemImage: "plus") {
                        let latest = currentAgent(agent)
                        let freshOrigin = StartAgentStore.LaunchOrigin(beside: latest, in: console)
                        startAgentRequest = StartAgentRequest(origin: freshOrigin ?? newAgentOrigin)
                    }
                }
                if offersHandOff {
                    Button(HandOffCopy.action, systemImage: HandOffCopy.symbol) {
                        handOffRequest = HandOffRequest(source: currentAgent(agent))
                    }
                }
                if console.capabilities(for: agent.hostID).renamesExistingTabs, !isSaved {
                    Button("Rename Tab", systemImage: "rectangle.and.pencil.and.ellipsis") {
                        tabRename = TabRenameRequest(hostID: agent.hostID, tabID: agent.agent.tabID,
                                                     label: agent.tabLabel ?? "", instance: console.hostCores[agent.hostID])
                    }
                }
                if offers.moves, !isSaved {
                    Button(MovePaneCopy.action, systemImage: MovePaneCopy.symbol) {
                        movePaneRequest = MovePaneRequest(agent: currentAgent(agent), instance: console.hostCores[agent.hostID])
                    }
                }
                if offers.copiesPaneID, !isSaved,
                    let paneID = console.capabilities(for: agent.hostID).copyablePaneID(agent.agent.paneID)
                {
                    CopyPaneIDButton(paneID: paneID)
                }
                if isSaved {
                    Divider()
                    Button(SavedChatRemovalCopy.action, systemImage: "trash", role: .destructive) {
                        pendingSavedChatRemoval = currentAgent(agent)
                    }
                } else if offers.closes {
                    Divider()
                    Button(
                        closeScope(for: agent).actionTitle, systemImage: "trash",
                        role: .destructive
                    ) {
                        pendingTabClose = currentAgent(agent)
                    }
                }
            } preview: {
                preview()
            })
        .modifier(
            AgentWindowDrag(
                route: AgentRoute(agentID: agent.id),
                title: agent.agent.displayName,
                isEnabled: offers.opensInNewWindow))
        .modifier(
            AgentRowSwipeActions(
                isEnabled: includesSwipeActions,
                isSaved: isSaved,
                isPinned: isPinned,
                isUnread: isUnread,
                offersClose: offers.closes,
                onTogglePin: { togglePinAfterSwipe(currentAgent(agent)) },
                onToggleUnread: { toggleUnread(agent.id, wasUnread: isUnread) },
                onClose: { closeAgentRow(agent, isSaved: isSaved) }))
    }

    func togglePinAfterSwipe(_ agent: ConsoleAgent) {
        Task {
            try? await Task.sleep(for: .milliseconds(1000))
            withAnimation(reduceMotion ? nil : .snappy) {
                console.togglePin(hostID: agent.hostID, paneID: agent.agent.paneID)
            }
        }
    }

    func toggleUnread(_ id: ConsoleAgent.ID, wasUnread: Bool) {
        withAnimation(reduceMotion ? nil : .snappy) {
            if wasUnread {
                console.unread.markRead(id)
            } else {
                console.unread.markUnread(id)
            }
        }
    }

    func markAllAgentsRead() {
        withAnimation(reduceMotion ? nil : .snappy) {
            console.unread.markAllRead()
        }
    }

    func agentsSurface(
        mode: ConsoleListPresentationMode,
        filteredCount: Int,
        visibleIssueCount: Int,
        projectedSectionCount: Int
    ) -> ConsoleAgentsSurface {
        ConsoleAgentsSurface(
            hostCount: hosts.consoleHosts.count,
            filteredHostName: hostFilter.isEmpty ? nil : filteredHostName,
            filteredAgentCount: filteredCount,
            visibleIssueCount: visibleIssueCount,
            presentationMode: mode,
            projectedSectionCount: projectedSectionCount,
            searchQuery: agentSearchText,
            isStatusFiltered: listPresentation.hasAgentFilter)
    }

    var hostSections: [ConsoleHostSection] {
        listPresentation.sectionsWithVisibleIDs(
            hosts: hosts.consoleHosts,
            console: console,
            filteredHostIDs: hostFilter,
            searchQuery: agentSearchText
        ).sections
    }

    var workspaceCards: [ConsoleWorkspaceCard] {
        listPresentation.workspaceCardsWithVisibleIDs(
            hosts: hosts.consoleHosts,
            console: console,
            filteredHostIDs: hostFilter,
            searchQuery: agentSearchText
        ).cards
    }

    var visibleAgentIDs: [ConsoleAgent.ID] {
        switch listPresentation.mode {
        case .flat:
            listPresentation.filteredAgentSlice(
                in: console,
                filteredHostIDs: hostFilter,
                searchQuery: agentSearchText
            ).filteredIDs
        case .grouped:
            listPresentation.sectionsWithVisibleIDs(
                hosts: hosts.consoleHosts,
                console: console,
                filteredHostIDs: hostFilter,
                searchQuery: agentSearchText
            ).visibleAgentIDs
        case .byWorkspace:
            listPresentation.workspaceCardsWithVisibleIDs(
                hosts: hosts.consoleHosts,
                console: console,
                filteredHostIDs: hostFilter,
                searchQuery: agentSearchText
            ).visibleAgentIDs
        }
    }

    var presentationModeBinding: Binding<ConsoleListPresentationMode> {
        Binding(
            get: { listPresentation.mode },
            set: { listPresentation.select($0) })
    }

    func toggleHostSection(_ hostIDs: [Host.ID]) {
        guard agentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        if reduceMotion {
            listPresentation.toggleCollapsed(hostIDs)
        } else {
            withAnimation(.snappy) {
                listPresentation.toggleCollapsed(hostIDs)
            }
        }
    }

    var hostFilteredAgents: [ConsoleAgent] {
        listPresentation.filteredAgentSlice(
            in: console,
            filteredHostIDs: hostFilter,
            searchQuery: agentSearchText
        ).hostFiltered
    }

    var searchedAgents: [ConsoleAgent] {
        listPresentation.filteredAgentSlice(
            in: console,
            filteredHostIDs: hostFilter,
            searchQuery: agentSearchText
        ).searched
    }

    var filteredAgents: [ConsoleAgent] {
        listPresentation.filteredAgentSlice(
            in: console,
            filteredHostIDs: hostFilter,
            searchQuery: agentSearchText
        ).filtered
    }

    var statusFilterCounts: [ConsoleAgentStatusFilter: Int] {
        Dictionary(grouping: searchedAgents.map { ConsoleAgentStatusFilter($0.agent.status) }) { $0 }
            .mapValues(\.count)
    }

    var unreadFilterCount: Int {
        searchedAgents.count { console.unread.isUnread($0.id) }
    }

    var hasUnreadAgents: Bool {
        hostFilteredAgents.contains { console.unread.isUnread($0.id) }
    }

    var agentTitleQualifiers: [ConsoleAgent.ID: String] {
        let span = PerfTrace.begin("console.list.title-qualifiers")
        defer { PerfTrace.end(span) }
        let isByWorkspace = listPresentation.mode == .byWorkspace
        let savedStructures = isByWorkspace ? console.savedWorkspaceStructures : [:]
        let qualifierSource = agentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? hostFilteredAgents
            : searchedAgents
        return listPresentation.titleQualifiers(
            for: qualifierSource,
            isByWorkspace: isByWorkspace,
            savedStructures: savedStructures,
            rowLayout: { console.rowLayout(for: $0) })
    }

    var visibleHostIssues: [ConsoleHostStatusPresentation] {
        guard agentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return filteredHostIssues
    }

    var visibleTerminalHostIssues: [ConsoleHostStatusPresentation] {
        guard terminalSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return terminalPresentation.projection(hosts: hosts.consoleHosts, console: console)
            .issues(filteredHostIDs: hostFilter)
    }

    var filteredHostIssues: [ConsoleHostStatusPresentation] {
        Self.filteredHostIssues(hosts: hosts, console: console, hostFilter: hostFilter)
    }

    static func filteredHostIssues(
        hosts: HostStore, console: ConsoleStore, hostFilter: Set<Host.ID>
    ) -> [ConsoleHostStatusPresentation] {
        let listed = hosts.consoleHosts
        return console.visibleMachineIssues(
            for: hostFilter.isEmpty ? listed : listed.filter { hostFilter.contains($0.id) })
    }

    static func hostFilterChoices(in hosts: HostStore) -> [HostMachine] {
        let listed = Set(hosts.consoleHosts.map(\.id))
        return hosts.machines.filter { $0.isSelected(by: listed) }
    }

    var filteredHosts: [HostMachine] {
        let filter = hostFilter
        guard !filter.isEmpty else { return [] }
        return hosts.machines.filter { $0.isSelected(by: filter) }
    }

    var filteredHostName: String {
        let filtered = filteredHosts
        guard filtered.count == 1 else { return "" }
        return filtered.first?.name ?? ""
    }

    var newTerminalHostID: Host.ID? {
        Self.newTerminalHostID(
            offered: hosts.consoleHosts.offeringNewItem(
                listsTerminals: true, capabilities: { console.capabilities(for: $0) }),
            filteredTo: filteredHosts)
    }

    static func newTerminalHostID(offered: [Host], filteredTo filtered: [HostMachine]) -> Host.ID? {
        guard filtered.count == 1, let host = filtered.first else { return nil }
        return offered.first { host.contains($0.id) }?.id
    }
}

private struct IdentityViewModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
    }
}

/// Applies List-level row traits outside `KeyedContent(...).equatable()` so
/// `List` receives insets, separators, sidebar selection background, and swipe
/// actions while `EquatableView` skips rebuilding unchanged row bodies.
private struct AgentRowListTraits: ViewModifier {
    let key: ConsoleAgentRowKey
    let onTogglePin: @MainActor () -> Void
    let onToggleUnread: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    nonisolated init(
        key: ConsoleAgentRowKey,
        onTogglePin: @escaping @MainActor () -> Void,
        onToggleUnread: @escaping @MainActor () -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.key = key
        self.onTogglePin = onTogglePin
        self.onToggleUnread = onToggleUnread
        self.onClose = onClose
    }

    func body(content: Content) -> some View {
        content
            .modifier(ConsoleRowSelectionBackground(isSelected: key.isSelected))
            .modifier(
                AgentRowSwipeActions(
                    isEnabled: true,
                    isSaved: key.saved != nil,
                    isPinned: key.isPinned,
                    isUnread: key.isUnread,
                    offersClose: key.offers.closes,
                    onTogglePin: onTogglePin,
                    onToggleUnread: onToggleUnread,
                    onClose: onClose))
            .listRowSeparator(.hidden)
            .modifier(ListRowVerticalInsets(key.layout == .consoleDefault ? 2 : 4))
    }
}

private struct AgentRowSwipeActions: ViewModifier {
    let isEnabled: Bool
    let isSaved: Bool
    let isPinned: Bool
    let isUnread: Bool
    let offersClose: Bool
    let onTogglePin: @MainActor () -> Void
    let onToggleUnread: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button(action: onTogglePin) {
                        Label(
                            isPinned ? "Unpin" : "Pin",
                            systemImage: isPinned ? "pin.slash.fill" : "pin.fill")
                    }
                    .tint(.orange)
                    Button(action: onToggleUnread) {
                        Label(
                            isUnread ? "Mark Read" : "Mark Unread",
                            systemImage: isUnread ? "envelope.open.fill" : "envelope.badge.fill")
                    }
                    .tint(.blue)
                    .accessibilityIdentifier("agents.row.swipe.toggle-unread")
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if isSaved || offersClose {
                        Button(action: onClose) {
                            Label(
                                isSaved ? SavedChatRemovalCopy.confirm : String(localized: "Close"),
                                systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }
        } else {
            content
        }
    }
}
