import Foundation

extension CmuxConsoleProjection {
    func availableAgentKinds() async throws -> [SupportedAgentKind] {
        try await availableAgentDiscovery().kinds
    }

    func availableAgentDiscovery() async throws -> HerdrCoreLaunch.InstalledAgents {
        guard let transport else { throw CmuxFailure.notConnected }
        guard let services = try await transport.resolveHostServices() as? any RexHostProjects else {
            throw CmuxFailure.notConnected
        }
        return try await services.discoverRexAgents()
    }

    func startAgent(_ request: AgentLaunchRequest) async throws -> Agent {
        guard let kind = SupportedAgentKind(rawValue: request.kind) else { throw unavailable }
        let program = HerdrCoreLaunch.agentStart(
            kind: kind, arguments: request.arguments,
            environment: request.environment, openCodeVersion: nil,
            executableOverride: request.executableOverride)
        let workspace = workspaces.first(where: { $0.id == request.workspaceID })
        let cwd = request.cwd
        let reply = try await create(workspace: request.workspaceID, cwd: cwd,
                                     argv: program.program, environment: program.environment)
        let agent = Agent(terminalID: reply.pane, kind: kind.rawValue, title: request.name, status: .unknown,
                          workspaceID: reply.workspace, tabID: reply.pane, paneID: reply.pane,
                          cwd: cwd ?? "", revision: 0, name: request.name)
        registerPendingLaunchedAgent(agent, workspaceLabel: workspace?.label ?? RemoteHostPath.lastComponent(of: cwd ?? ""))
        return agent
    }

    func startAgentInNewWorkspace(_ request: AgentLaunchRequest, workspace: NewWorkspaceSpec) async throws -> Agent {
        guard let kind = SupportedAgentKind(rawValue: request.kind) else { throw unavailable }
        let program = HerdrCoreLaunch.agentStart(
            kind: kind, arguments: request.arguments,
            environment: request.environment, openCodeVersion: nil,
            executableOverride: request.executableOverride)
        let title = workspace.label ?? RemoteHostPath.lastComponent(of: workspace.directory)
        let reply = try await createWorkspace(title: title, cwd: workspace.directory,
                                              argv: program.program, environment: program.environment)
        let agent = Agent(terminalID: reply.pane, kind: kind.rawValue, title: request.name, status: .unknown,
                          workspaceID: reply.workspace, tabID: reply.pane, paneID: reply.pane,
                          cwd: workspace.directory, revision: 0, name: request.name)
        registerPendingLaunchedAgent(agent, workspaceLabel: title)
        return agent
    }

    func createShellTerminal(_ request: ShellTerminalCreationRequest) async throws -> ShellTerminalIdentity {
        let workspace = workspaces.first(where: { $0.id == request.workspaceID })
        let cwd = request.cwd ?? workspace?.launchDirectory
        let reply = try await create(workspace: request.workspaceID, cwd: cwd, argv: [], environment: [:])
        return ShellTerminalIdentity(paneID: reply.pane, tabID: reply.pane, terminalID: reply.pane)
    }

    func createShellWorkspace(_ workspace: NewWorkspaceSpec, tabLabel: String?) async throws -> ShellTerminalIdentity {
        let title = workspace.label ?? RemoteHostPath.lastComponent(of: workspace.directory)
        let reply = try await createWorkspace(title: title, cwd: workspace.directory, argv: [], environment: [:])
        return ShellTerminalIdentity(paneID: reply.pane, tabID: reply.pane, terminalID: reply.pane)
    }

    private func create(workspace: String?, cwd: String?, argv: [String], environment: [String: String]) async throws -> (pane: String, workspace: String) {
        guard status == .connected, let generation, let transport else { throw CmuxFailure.notConnected }
        guard let workspace, workspaces.contains(where: { $0.id == workspace }) else { throw unavailable }
        let reply = try await transport.send(.createTerminal(workspaceID: workspace, cwd: cwd, argv: argv,
                                                              environment: environment), generation: generation)
        guard let pane = reply.surfaceID, UUID(uuidString: pane) != nil else { throw CmuxFailure.deliveryUnknown }
        return (pane, reply.workspaceID ?? workspace)
    }

    private func createWorkspace(title: String?, cwd: String, argv: [String], environment: [String: String]) async throws -> (pane: String, workspace: String) {
        guard status == .connected, let generation, let transport else { throw CmuxFailure.notConnected }
        let reply = try await transport.send(.createWorkspace(title: title, cwd: cwd, argv: argv,
                                                               environment: environment), generation: generation)
        guard let pane = reply.surfaceID, UUID(uuidString: pane) != nil,
              let workspace = reply.workspaceID, UUID(uuidString: workspace) != nil else {
            throw CmuxFailure.deliveryUnknown
        }
        return (pane, workspace)
    }

    /// cmux closes a terminal only for an attachment of it.
    func closePane(_ paneID: String) async throws {
        let user = UUID()
        let surface = try await openSurface(paneID, user: user)
        do {
            try await surface.transport.send(.closeSurface(attachment(of: surface), force: true),
                                             generation: surface.generation)
        } catch {
            await release(surface, user: user)
            throw error
        }
        await release(surface, user: user)
    }

    func closeTab(_ tabID: String) async throws { try await closePane(tabID) }
    func agentInfo(paneID: String) async throws -> Agent {
        guard let agent = agentsByPane[paneID] else { throw TerminalProgramEnd.finished }
        return agent.agent
    }

    func startAgentInNewWorktree(_ request: AgentLaunchRequest, worktree: WorktreeSpec) async throws -> Agent { throw unavailable }
    func listWorktrees(forWorkspaceID workspaceID: String) async throws -> WorktreeListResponse { throw unavailable }
    func removeWorktree(_ request: WorktreeRemovalRequest) async throws -> WorktreeRemovalReceipt { throw unavailable }
    func worktreeRemovalRisk(_ request: WorktreeRemovalRequest) async throws -> WorktreeRemovalRisk? { throw unavailable }
    func renameAgent(_ paneID: String, name: String?) async throws { throw unavailable }
    func renameWorkspace(_ workspaceID: String, label: String) async throws { throw unavailable }
    func processInfo(paneID: String) async throws -> PaneProcessInfo { throw unavailable }
    func promptAgent(_ params: AgentPromptParams) async throws -> Agent { throw unavailable }

    func withHostServices<Value: Sendable>(
        _ operation: @escaping @Sendable (any HostServices) async throws -> Value
    ) async throws -> Value {
        guard let transport else { throw CmuxFailure.notConnected }
        let services = try await transport.resolveHostServices()
        return try await operation(services)
    }

    func withNotificationTransport<Value: Sendable>(
        _ operation: @escaping @Sendable (any Transport) async throws -> Value
    ) async throws -> Value { throw unavailable }

    func imageStager(beside paneID: String, keepingTo corePin: TerminalCorePin) -> ImageStager {
        { image, reporter in
            try await self.withHostServices { services in try await services.stageImage(image) { await reporter.report($0) } }
        }
    }

    func fileStager(beside paneID: String, keepingTo corePin: TerminalCorePin) -> FileStager {
        { file, reporter in
            try await self.withHostServices { services in try await services.stageFile(file) { await reporter.report($0) } }
        }
    }

    func sessionFileReader() -> SessionFileReader {
        { range in try await self.withHostServices { try await $0.readFileSlice(range) } }
    }

    func modelContextWindowResolver() -> ModelContextWindowResolver {
        { selector in try await self.withHostServices { try await $0.modelContextWindow(selector: selector) } }
    }

    func chatHostFiles() -> ChatHostFiles {
        ChatHostFiles(
            status: { path in try await self.withHostServices { try await $0.fileStatus(atPath: path) } },
            list: { request in try await self.withHostServices { try await $0.listFiles(request) } },
            read: { range in try await self.withHostServices { try await $0.readHostFileRange(range) } },
            home: { try await self.remoteHomeDirectory() })
    }

    func remoteHomeDirectory() async throws -> String {
        try await withHostServices { try await $0.hostHomeDirectory() }
    }
    func listRemoteDirectories(at path: String) async throws -> RemoteDirectoryListing {
        try await withHostServices { try await $0.listDirectories(at: path) }
    }
}
