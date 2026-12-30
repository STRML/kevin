import SwiftUI

struct ConsoleConnectionDetailRequest: Identifiable, Equatable {
    let id: Host.ID
    var lastFailure: TransportError?
}

struct ConsoleHostsTabRequest {
    let id = UUID()
    var hostID: Host.ID?
    var opensHostHelper = false
}

struct ConsoleNoticesAndResets: ViewModifier {
    let hosts: HostStore
    let console: ConsoleStore
    let hostFilter: Set<Host.ID>
    @Binding var pendingSavedChatRemoval: ConsoleAgent?
    @Binding var hostIssuesLastFailures: [Host.ID: TransportError]
    @Binding var isShowingHostIssues: Bool
    @Binding var connectionDetailRequest: ConsoleConnectionDetailRequest?
    let savedChatRemovalMessage: (ConsoleAgent) -> String
    let removeSavedChat: (ConsoleAgent) -> Void
    let leaveUsage: () -> Void
    let leaveGitHub: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(ConsoleOutcomeNoticeAlert(console: console))
            .modifier(ConsoleHostIssuePresentationReset(
                hosts: hosts,
                console: console,
                hostFilter: hostFilter,
                hostIssuesLastFailures: $hostIssuesLastFailures,
                isShowingHostIssues: $isShowingHostIssues,
                connectionDetailRequest: $connectionDetailRequest))
            .modifier(SavedChatRemovalAlert(
                pending: $pendingSavedChatRemoval,
                message: savedChatRemovalMessage,
                remove: removeSavedChat))
            .modifier(ConsoleTabSwitchResets(
                isUsageEnabled: console.isUsageEnabled, isGitHubEnabled: console.isGitHubEnabled,
                leaveUsage: leaveUsage, leaveGitHub: leaveGitHub))
    }
}

struct ConsoleHostIssuePresentationReset: ViewModifier {
    let hosts: HostStore
    let console: ConsoleStore
    let hostFilter: Set<Host.ID>
    @Binding var hostIssuesLastFailures: [Host.ID: TransportError]
    @Binding var isShowingHostIssues: Bool
    @Binding var connectionDetailRequest: ConsoleConnectionDetailRequest?

    func body(content: Content) -> some View {
        let needsFilteredIssues = !hostIssuesLastFailures.isEmpty || isShowingHostIssues
        let filteredIssues: [ConsoleHostStatusPresentation] =
            if needsFilteredIssues {
                ConsoleView.filteredHostIssues(hosts: hosts, console: console, hostFilter: hostFilter)
            } else {
                []
            }
        let staleFailureIDs: Set<Host.ID> =
            if hostIssuesLastFailures.isEmpty {
                []
            } else {
                Set(
                    hostIssuesLastFailures.keys.filter { id in
                        !filteredIssues.contains(where: { $0.hostID == id })
                            || ConsoleView.connectionDetail(
                                for: .init(id: id, lastFailure: hostIssuesLastFailures[id]),
                                hosts: hosts, console: console) == nil
                    })
            }
        let shouldDismissHostIssues = isShowingHostIssues && filteredIssues.isEmpty
        let shouldDismissConnectionDetail =
            if let request = connectionDetailRequest {
                ConsoleView.connectionDetail(for: request, hosts: hosts, console: console) == nil
            } else {
                false
            }
        content
            .onChange(of: staleFailureIDs) { _, staleIDs in
                guard !staleIDs.isEmpty else { return }
                var next = hostIssuesLastFailures
                for id in staleIDs {
                    next.removeValue(forKey: id)
                }
                if next != hostIssuesLastFailures {
                    hostIssuesLastFailures = next
                }
            }
            .onChange(of: shouldDismissHostIssues) { _, dismiss in
                if dismiss, isShowingHostIssues {
                    isShowingHostIssues = false
                }
            }
            .onChange(of: shouldDismissConnectionDetail) { _, dismiss in
                if dismiss, connectionDetailRequest != nil {
                    connectionDetailRequest = nil
                }
            }
    }
}

struct ConsoleTabSwitchResets: ViewModifier {
    let isUsageEnabled: Bool
    let isGitHubEnabled: Bool
    let leaveUsage: () -> Void
    let leaveGitHub: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: isUsageEnabled) { _, enabled in
                if !enabled { leaveUsage() }
            }
            .onChange(of: isGitHubEnabled) { _, enabled in
                if !enabled { leaveGitHub() }
            }
    }
}

struct SavedChatRemovalAlert: ViewModifier {
    @Binding var pending: ConsoleAgent?
    let message: (ConsoleAgent) -> String
    let remove: (ConsoleAgent) -> Void

    func body(content: Content) -> some View {
        content.alert(
            SavedChatRemovalCopy.question,
            isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { pending = nil } })
        ) {
            Button(SavedChatRemovalCopy.confirm, role: .destructive) {
                if let pending { remove(pending) }
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(pending.map(message) ?? "")
        }
    }
}

extension ConsoleView {
    func applyingConsoleSheets<Content: View>(to content: Content) -> some View {
        let newAgentHosts = hosts.consoleHosts.offeringNewItem(
            listsTerminals: false, capabilities: { console.capabilities(for: $0) })
        return content
            .sheet(item: $titleRename) { store in
                AgentTitleRenameSheet(store: store)
                    .modifier(ConsoleSheetPresentationModifier(
                        presentation: ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)))
            }
            .sheet(item: $swimlaneSheetRequest) { request in
                AgentSwimlaneSheetView(
                    request: request,
                    console: console,
                    onOpenAgent: { id in
                        swimlaneSheetRequest = nil
                        selectAgent(id)
                    })
            }
            .modifier(TabRenameSheetPresenter(request: $tabRename, console: console))
            .modifier(
                MovePaneSheetPresenter(request: $movePaneRequest, console: console) { request, paneID in
                    followMovedAgent(request, to: paneID)
                })
            .modifier(
                HandOffSheetPresenter(
                    request: $handOffRequest, console: console, hosts: newAgentHosts
                ) { id in
                    selectAgent(id)
                })
            .modifier(
                GitHubSendSheetPresenter(
                    request: $gitHubSendRequest, console: console, hosts: newAgentHosts
                ) { id in
                    selectAgent(id)
                })
            .modifier(
                GitHubWriteSheetPresenter(
                    request: $gitHubWriteRequest, store: console.gitHub,
                    mayShowResult: { currentTab == .github && !isConsoleSheetUp }))
            .sheet(item: $startAgentRequest) { request in
                ConsoleSheetContent(sheetPresentation) { presentation in
                    StartAgentView(
                        hosts: hosts.consoleHosts.newAgentDestinations { console.capabilities(for: $0) },
                        console: console, origin: request.origin
                    ) { id in
                        if currentTab != .agents { selectedTab.wrappedValue = .agents }
                        openAnew(.agent(id))
                        notificationRouter.path = [id]
                        detailDidOpenFromSidebar()
                    }
                    .modifier(ConsoleSheetPresentationModifier(
                        presentation: presentation, fitsContent: true))
                }
            }
            .alert(tabCloseDialogTitle, isPresented: tabCloseDialogPresented) {
                Button(tabCloseConfirmLabel, role: .destructive) { confirmTabClose() }
                Button("Cancel", role: .cancel) { pendingTabClose = nil }
            } message: {
                Text(pendingTabClose.map(tabCloseMessage(for:)) ?? "")
            }
            .modifier(ConsoleNoticesAndResets(
                hosts: hosts,
                console: console,
                hostFilter: hostFilter,
                pendingSavedChatRemoval: $pendingSavedChatRemoval,
                hostIssuesLastFailures: $hostIssuesLastFailures,
                isShowingHostIssues: $isShowingHostIssues,
                connectionDetailRequest: $connectionDetailRequest,
                savedChatRemovalMessage: savedChatRemovalMessage(for:),
                removeSavedChat: removeSavedChat,
                leaveUsage: leaveUsage,
                leaveGitHub: leaveGitHub))
            .modifier(AgyProjectWrapperPromptPresenter(
                console: console,
                isDeferred: isShowingActionQueueTriage
                    || isShowingSwarmsSheet
                    || isShowingCoordinatorSheet
                    || isShowingDirectDriveMode
                    || isConsoleSheetUp
                    || tabRename != nil
                    || gitHubWriteRequest != nil))
            .alert("Could Not Close", isPresented: tabCloseErrorPresented) {
                Button("OK", role: .cancel) { tabCloseError = nil }
            } message: {
                Text(tabCloseError ?? "")
            }
            .sheet(isPresented: $isStartingTerminal, onDismiss: { gitHubTerminalHostID = nil }) {
                ConsoleSheetContent(sheetPresentation) { presentation in
                    NewTerminalView(
                        hosts: hosts.consoleHosts.offeringNewItem(
                            listsTerminals: true, capabilities: { console.capabilities(for: $0) }),
                        console: console,
                        initialHostID: gitHubTerminalHostID ?? newTerminalHostID
                    ) {
                        selectTerminal($0)
                        detailDidOpenFromSidebar()
                    }
                    .modifier(ConsoleSheetPresentationModifier(
                        presentation: presentation, fitsContent: true))
                }
            }
            .sheet(item: $connectionDetailRequest) { request in
                ConsoleSheetContent(sheetPresentation) { presentation in
                    if let detail = connectionDetail(for: request),
                        let host = hosts.consoleHosts.first(where: { $0.id == detail.hostID })
                    {
                        HostConnectionDetailView(
                            presentation: detail,
                            host: host,
                            catalog: hosts,
                            sheetPresentation: presentation,
                            isRetryInFlight: isRetryingConnection(ofHostContaining: request.id),
                            onStop: { Task { await stopConnecting(hostContaining: request.id) } },
                            onAcknowledge: console.isHostErrorAcknowledged(request.id) ? nil : {
                                console.acknowledgeHostError(for: request.id)
                                connectionDetailRequest = nil
                            }
                        ) {
                            connectionDetailRequest?.lastFailure = detail.failure
                            Task { await retryConnection(ofHostContaining: request.id) }
                        }
                    }
                }
            }
            .sheet(isPresented: $isShowingHostIssues) {
                ConsoleSheetContent(sheetPresentation) { hostIssuesSheet(presentation: $0) }
            }
            .sheet(isPresented: $isShowingHostsSheet, onDismiss: {
                hostsTabRequest = nil
                if returnsToSettingsFromHosts {
                    returnsToSettingsFromHosts = false
                    isShowingSettingsSheet = true
                }
            }) {
                ConsoleSheetContent(sheetPresentation) { presentation in
                    hostList(onDone: { isShowingHostsSheet = false })
                        .modifier(ConsoleSheetPresentationModifier(presentation: presentation))
                }
            }
            .sheet(isPresented: $isShowingUsageSheet, onDismiss: {
                if returnsToSettingsFromUsage {
                    returnsToSettingsFromUsage = false
                    isShowingSettingsSheet = true
                }
            }) {
                ConsoleSheetContent(sheetPresentation) { presentation in
                    MainActorContent { usageTab(onDone: { isShowingUsageSheet = false }) }
                        .modifier(ConsoleSheetPresentationModifier(presentation: presentation))
                }
            }
            .sheet(isPresented: $isShowingGitHubSheet, onDismiss: {
                if returnsToSettingsFromGitHub {
                    returnsToSettingsFromGitHub = false
                    isShowingSettingsSheet = true
                }
            }) {
                ConsoleSheetContent(sheetPresentation) { presentation in
                    MainActorContent { gitHubTab(onDone: { isShowingGitHubSheet = false }) }
                        .modifier(ConsoleSheetPresentationModifier(presentation: presentation))
                }
            }
            .sheet(isPresented: $isShowingSettingsSheet, onDismiss: {
                if opensHostsAfterSettings {
                    opensHostsAfterSettings = false
                    showHosts()
                } else if opensUsageAfterSettings {
                    opensUsageAfterSettings = false
                    showUsage()
                } else if opensGitHubAfterSettings {
                    opensGitHubAfterSettings = false
                    showGitHub()
                }
                guard let pending = pendingSettingsHost else { return }
                pendingSettingsHost = nil
                presentHosts(pending.id, opensHostHelper: pending.opensHostHelper)
            }) {
                ConsoleSheetContent(sheetPresentation) { presentation in
                    MainActorContent { settingsView(onDone: { isShowingSettingsSheet = false }) }
                        .modifier(ConsoleSheetPresentationModifier(presentation: presentation))
                }
            }
    }

    var isConsoleSheetUp: Bool {
        titleRename != nil || swimlaneSheetRequest != nil || movePaneRequest != nil || handOffRequest != nil || gitHubSendRequest != nil
            || startAgentRequest != nil || isStartingTerminal || connectionDetailRequest != nil
            || isShowingHostIssues || isShowingHostsSheet || isShowingUsageSheet
            || isShowingGitHubSheet || isShowingSettingsSheet
    }

    var sheetPresentation: ConsoleSheetPresentation {
        ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)
    }

    func hostIssuesSheet(presentation sheetPresentation: ConsoleSheetPresentation) -> some View {
        let sheetIssues =
            shownListTab == .terminals && currentTab == .terminals
            ? terminalPresentation.projection(hosts: hosts.consoleHosts, console: console)
                .issues(filteredHostIDs: hostFilter)
            : filteredHostIssues
        return ConsoleHostIssuesSheet(
            issues: sheetIssues,
            explained: hostIssuesSheetExplained,
            sheetPresentation: sheetPresentation,
            onOpenHost: { id in
                isShowingHostIssues = false
                presentHosts(id)
            },
            onAcknowledge: { id in
                console.acknowledgeHostError(for: id)
            },
            onAcknowledgeAll: {
                console.acknowledgeHostErrors(
                    for: sheetIssues.filter(\.condition.isAcknowledgeable).map(\.hostID))
            }
        ) { id in
            if let detail = hostIssuesSheetDetail(for: id),
                let host = hosts.consoleHosts.first(where: { $0.id == detail.hostID })
            {
                HostConnectionDetailContent(
                    presentation: detail,
                    host: host,
                    catalog: hosts,
                    sheetPresentation: sheetPresentation,
                    isRetryInFlight: isRetryingConnection(ofHostContaining: id),
                    onStop: { Task { await stopConnecting(hostContaining: id) } },
                    onAcknowledge: console.isHostErrorAcknowledged(id) ? nil : {
                        console.acknowledgeHostError(for: id)
                    }
                ) {
                    hostIssuesLastFailures[id] = detail.failure
                    Task { await retryConnection(ofHostContaining: id) }
                }
            }
        }
    }

    var hostIssuesSheetExplained: Set<Host.ID> {
        Set(filteredHostIssues.map(\.hostID).filter { hostIssuesSheetDetail(for: $0) != nil })
    }

    func hostIssuesSheetDetail(for id: Host.ID) -> HostConnectionDetailPresentation? {
        connectionDetail(
            for: ConsoleConnectionDetailRequest(id: id, lastFailure: hostIssuesLastFailures[id]))
    }

    func connectionDetail(for id: Host.ID) -> HostConnectionDetailPresentation? {
        connectionDetail(for: ConsoleConnectionDetailRequest(id: id))
    }

    func connectionDetail(
        for request: ConsoleConnectionDetailRequest
    ) -> HostConnectionDetailPresentation? {
        Self.connectionDetail(for: request, hosts: hosts, console: console)
    }

    static func connectionDetail(
        for request: ConsoleConnectionDetailRequest, hosts: HostStore, console: ConsoleStore
    ) -> HostConnectionDetailPresentation? {
        guard let group = hostGroup(containing: request.id, in: hosts) else { return nil }
        return HostConnectionDetailPresentation(
            group: group,
            statuses: console.hostStatuses,
            standingFailures: console.hostStandingFailures,
            lastFailure: request.lastFailure)
    }

    static func hostGroup(
        containing id: Host.ID, in hosts: HostStore
    ) -> ConsoleHostSectionGroup? {
        ConsoleHostSectionGroup.grouping(hosts.consoleHosts).first { group in
            group.servers.contains { $0.id == id }
        }
    }

    func serverIDs(ofHostContaining id: Host.ID) -> [Host.ID] {
        Self.hostGroup(containing: id, in: hosts)?.servers.map(\.id) ?? [id]
    }

    func isRetryingConnection(ofHostContaining id: Host.ID) -> Bool {
        !manualReconnectInFlightHostIDs.isDisjoint(with: serverIDs(ofHostContaining: id))
    }

    func isRetryingAnyHost(in issues: [ConsoleHostStatusPresentation]) -> Bool {
        issues.contains { isRetryingConnection(ofHostContaining: $0.hostID) }
    }

    func retryVisibleHostIssues(_ issues: [ConsoleHostStatusPresentation]) {
        let hostIDs = Set(issues.map(\.hostID))
        for id in hostIDs {
            Task { await retryConnection(ofHostContaining: id) }
        }
    }

    func openHostIssue(_ id: Host.ID) {
        if connectionDetail(for: id) != nil {
            connectionDetailRequest = ConsoleConnectionDetailRequest(id: id)
        } else {
            presentHosts(id)
        }
    }

    func presentHosts(_ id: Host.ID? = nil, opensHostHelper: Bool = false) {
        if let id {
            hostsTabRequest = ConsoleHostsTabRequest(hostID: id, opensHostHelper: opensHostHelper)
        }
        showHosts()
    }

    /// The Hosts row of Settings. Where Settings is a sheet it closes first, and
    /// Hosts opens as that sheet goes, as for a Host added from Settings.
    func openHostsFromSettings() {
        if isShowingSettingsSheet {
            opensHostsAfterSettings = true
            returnsToSettingsFromHosts = true
            isShowingSettingsSheet = false
        } else {
            showHosts()
        }
    }

    func openUsageFromSettings() {
        if isShowingSettingsSheet {
            opensUsageAfterSettings = true
            returnsToSettingsFromUsage = true
            isShowingSettingsSheet = false
        } else {
            showUsage()
        }
    }

    func openGitHubFromSettings() {
        if isShowingSettingsSheet {
            opensGitHubAfterSettings = true
            returnsToSettingsFromGitHub = true
            isShowingSettingsSheet = false
        } else {
            showGitHub()
        }
    }

    func reconnectHost(_ id: Host.ID) async {
        guard manualReconnectInFlightHostIDs.insert(id).inserted else { return }
        await console.retryHost(id)
        try? await Task.sleep(for: .milliseconds(1_200))
        manualReconnectInFlightHostIDs.remove(id)
    }

    func retryConnection(ofHostContaining id: Host.ID) async {
        let servers = serverIDs(ofHostContaining: id).filter { console.hostStatuses[$0] != .connected }
        guard !servers.isEmpty, manualReconnectInFlightHostIDs.isDisjoint(with: servers) else { return }
        manualReconnectInFlightHostIDs.formUnion(servers)
        for server in servers {
            await console.retryHost(server)
        }
        try? await Task.sleep(for: .milliseconds(1_200))
        manualReconnectInFlightHostIDs.subtract(servers)
    }

    func stopConnecting(hostContaining id: Host.ID) async {
        for server in serverIDs(ofHostContaining: id) {
            await console.cancelHostConnection(server)
        }
    }

    func reconnectMachine(_ machine: HostMachine) async {
        let servers = Set(machine.servers.map(\.id))
        guard manualReconnectInFlightHostIDs.isDisjoint(with: servers) else { return }
        manualReconnectInFlightHostIDs.formUnion(servers)
        await console.reconnect(machine)
        try? await Task.sleep(for: .milliseconds(1_200))
        manualReconnectInFlightHostIDs.subtract(servers)
    }

    func closeTabNow(_ agent: ConsoleAgent) {
        Task {
            do {
                try await console.closeAgent(agent)
            } catch {
                tabCloseError = ConsoleStore.tabCloseFailureMessage(for: error)
            }
        }
    }

    var tabCloseDialogPresented: Binding<Bool> {
        Binding(
            get: { pendingTabClose != nil },
            set: { shown in if !shown { pendingTabClose = nil } })
    }

    var tabCloseErrorPresented: Binding<Bool> {
        Binding(
            get: { tabCloseError != nil },
            set: { shown in if !shown { tabCloseError = nil } })
    }

    func confirmTabClose() {
        guard let agent = pendingTabClose else { return }
        pendingTabClose = nil
        closeTabNow(agent)
    }

    func savedChatRemovalMessage(for agent: ConsoleAgent) -> String {
        SavedChatRemovalCopy.message(
            naming: AgentCardPresentation(
                agent: agent, layout: console.rowLayout(for: agent.hostID)
            ).switcherTitle)
    }

    func removeSavedChat(_ agent: ConsoleAgent) {
        let isSelected = notificationRouter.path.last == agent.id
        if console.removeSavedChat(agent), isSelected { clearSelection() }
    }

    func closeScope(for agent: ConsoleAgent) -> TerminalCloseScope {
        if console.closesWorkspaceWithTab(of: agent) { return .workspace }
        return console.closesTab(of: agent) ? .tab : .pane
    }

    var pendingCloseScope: TerminalCloseScope {
        pendingTabClose.map(closeScope(for:)) ?? .tab
    }

    var tabCloseDialogTitle: String { pendingCloseScope.confirmationTitle }

    var tabCloseConfirmLabel: String { pendingCloseScope.actionTitle }

    func tabCloseMessage(for agent: ConsoleAgent) -> String {
        let name = AgentCardPresentation(
            agent: agent, layout: console.rowLayout(for: agent.hostID)
        ).switcherTitle
        if console.closesWorkspaceWithTab(of: agent) {
            guard let workspace = agent.workspaceLabel else {
                return String(localized: "Are you sure you want to also close this workspace? It is the workspace's last tab.")
            }
            return String(localized: "Are you sure you want to also close workspace \(workspace)? It is the workspace's last tab.")
        }
        if console.closesTab(of: agent) {
            return String(localized: "Closes the tab running \u{201C}\(name)\u{201D}.")
        }
        return String(localized: "Closes the pane running \u{201C}\(name)\u{201D}. The tab's other panes stay open.")
    }
}

private struct AgyProjectWrapperPromptPresenter: ViewModifier {
    let console: ConsoleStore
    let isDeferred: Bool

    private var presentedPrompt: Binding<AgyProjectWrapperPrompt?> {
        Binding(
            get: { isDeferred ? nil : console.pendingAgyWrapperPrompt },
            set: { next in
                if !isDeferred, next == nil, let pending = console.pendingAgyWrapperPrompt {
                    console.dismissAgyWrapperPrompt(hostID: pending.hostID)
                }
            })
    }

    func body(content: Content) -> some View {
        content.sheet(item: presentedPrompt) { prompt in
            AgyProjectWrapperInstallSheet(
                prompt: prompt,
                onInstall: {
                    try await console.installAgyProjectWrapper(on: prompt.hostID)
                },
                onNotNow: {
                    console.dismissAgyWrapperPrompt(hostID: prompt.hostID)
                })
        }
    }
}

struct AgyProjectWrapperInstallSheet: View {
    let prompt: AgyProjectWrapperPrompt
    let onInstall: @MainActor () async throws -> AgyProjectWrapperInstaller.InstallResult
    let onNotNow: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isInstalling = false
    @State private var result: AgyProjectWrapperInstaller.InstallResult?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(prompt.hostName)
                    Text(verbatim: "~/.gemini/config/projects/\(prompt.projectID).json")
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                } footer: {
                    Text("Your permission rules were saved to ~/.gemini/config/projects/\(prompt.projectID).json. Antigravity CLI only loads per-project rules when launched with --project=\(prompt.projectID); installing this wrapper passes it automatically in future sessions and creates ~/.gemini/config/projects/<slug>.json when launching agy in a git repository without one.")
                }

                Section("Files on \(prompt.hostName)") {
                    if !prompt.status.scriptExists {
                        LabeledContent {
                            Text("Executable script")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } label: {
                            Text(verbatim: prompt.status.scriptDisplayPath)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                        }
                    } else {
                        LabeledContent {
                            Text("Already present")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } label: {
                            Text(verbatim: prompt.status.scriptDisplayPath)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    ForEach(prompt.status.actions, id: \.displayPath) { action in
                        switch action {
                        case .install(_, let displayPath, _):
                            LabeledContent {
                                Text("Add wrapper")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } label: {
                                Text(verbatim: displayPath)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                        case .updateManaged(_, let displayPath, _):
                            LabeledContent {
                                Text("Update wrapper")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } label: {
                                Text(verbatim: displayPath)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                        case .alreadyConfigured(_, let displayPath, _):
                            LabeledContent {
                                Text("Configured")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } label: {
                                Text(verbatim: displayPath)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                        case .skippedCustom(_, let displayPath, _):
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: displayPath)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                                Text("Already defines a custom agy command. Kevin will leave it untouched.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    if let result {
                        if result.didConfigureShell {
                            Text("Wrapper installed. Open a new terminal or tab before running agy so your shell picks it up.")
                        } else if result.installedScript {
                            Text("Installed \(prompt.status.scriptDisplayPath), but skipped shell configs that already define a custom agy command. Add \"$HOME/.local/bin/agy-project-flag\" \"$@\" to your wrapper to enable per-project rules.")
                        } else {
                            Text("Skipped shell configs that already define a custom agy command. Add \"$HOME/.local/bin/agy-project-flag\" \"$@\" to your wrapper to enable per-project rules.")
                        }
                    } else {
                        if prompt.status.canInstallAnything {
                            Button("Install Wrapper") { install() }
                                .disabled(isInstalling)
                        }
                        Button("Not Now", role: .cancel) {
                            onNotNow()
                            dismiss()
                        }
                        .disabled(isInstalling)
                    }
                    if isInstalling { ProgressView() }
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Antigravity Project Wrapper")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { dismiss() }
                    .disabled(isInstalling)
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isInstalling)
    }

    private func install() {
        isInstalling = true
        errorMessage = nil
        Task {
            defer { isInstalling = false }
            do {
                result = try await onInstall()
            } catch {
                errorMessage = (error as? TransportError)?.presentation.message ?? error.localizedDescription
            }
        }
    }
}
