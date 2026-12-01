import Foundation

extension CmuxConsoleProjection {
    func availableAgentKinds() async throws -> [SupportedAgentKind] {
        guard let services = transport?.hostServices as? any RexHostProjects else { throw CmuxFailure.notConnected }
        return try await services.discoverRexAgents().kinds
    }

    func startAgent(_ request: AgentLaunchRequest) async throws -> Agent {
        guard let kind = SupportedAgentKind(rawValue: request.kind) else { throw unavailable }
        let program = HerdrCoreLaunch.agentStart(kind: kind, arguments: request.arguments,
                                                environment: request.environment, openCodeVersion: nil)
        let reply = try await create(workspace: request.workspaceID, cwd: request.cwd,
                                     argv: program.program, environment: program.environment)
        return Agent(terminalID: reply.pane, kind: kind.rawValue, title: request.name, status: .unknown,
                     workspaceID: reply.workspace, tabID: reply.pane, paneID: reply.pane,
                     cwd: request.cwd ?? "", revision: 0, name: request.name)
    }

    func createShellTerminal(_ request: ShellTerminalCreationRequest) async throws -> ShellTerminalIdentity {
        let reply = try await create(workspace: request.workspaceID, cwd: request.cwd, argv: [], environment: [:])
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
    func startAgentInNewWorkspace(_ request: AgentLaunchRequest, workspace: NewWorkspaceSpec) async throws -> Agent { throw unavailable }
    func createShellWorkspace(_ workspace: NewWorkspaceSpec, tabLabel: String?) async throws -> ShellTerminalIdentity { throw unavailable }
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
        return try await operation(transport.hostServices)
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

    func modelContextWindowResolver() -> ModelContextWindowResolver { { _ in nil } }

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
