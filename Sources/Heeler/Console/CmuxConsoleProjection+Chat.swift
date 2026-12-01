import Foundation

extension CmuxConsoleProjection {
    var chatCacheScope: String? { status == .connected ? "cmux/\(host.id.uuidString)" : nil }
    func sessionEventRevision(of paneID: String) -> UInt64 { sidebarRevision }

    private func chatRecord(_ id: String, program: ChatProgram) throws -> HerdrCoreTerminalRecord {
        guard let agent = agentsByPane[id]?.agent, agent.kind == program.rawValue,
              let terminal = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id }),
              let pid = terminal.foregroundPID, pid > 0 else { throw unavailable }
        return HerdrCoreTerminalRecord(cmuxSurfaceID: id, foregroundPID: pid, kind: agent.kind, cwd: agent.cwd)
    }

    private func binder(_ id: String, program: ChatProgram) throws -> HerdrCoreSessionBinder {
        guard let services = transport?.hostServices,
              let tty = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id })?.tty,
              !tty.isEmpty else { throw CmuxFailure.notConnected }
        return HerdrCoreSessionBinder(program: program, processes: { try await services.readProcesses($0) },
                                      files: chatHostFiles(), clearLabels: { _ in }, hostSystem: .macOS,
                                      processScope: .cmux(surfaceID: id, tty: tty))
    }

    func checkChatSession(paneID: String, program: ChatProgram) async throws -> ChatSessionEvidence {
        let epoch = connectionID
        guard let record = try? chatRecord(paneID, program: program) else { return .unavailable(chatCannotTell(program)) }
        let reader = try binder(paneID, program: program)
        let result = try await AsyncDeadline.run(for: chatDeadline) { try await reader.check(record) }
        guard epoch == connectionID, record == (try? chatRecord(paneID, program: program)) else { throw CmuxFailure.notConnected }
        return result
    }

    func chatInputTarget(paneID: String, program: ChatProgram) async throws -> DroidDialogTarget? {
        guard program.pinsComposerToSession, let scope = chatCacheScope, let record = try? chatRecord(paneID, program: program) else { return nil }
        let epoch = connectionID
        let reader = try binder(paneID, program: program)
        let answer = try await AsyncDeadline.run(for: chatDeadline) {
            try await reader.droidDialogTarget(record, scope: scope + "/" + paneID)
        }
        return epoch == connectionID && record == (try? chatRecord(paneID, program: program)) ? answer : nil
    }

    func claudePermissionLaunch(paneID: String) async throws -> ClaudePermissionMode.Launch? {
        guard let record = try? chatRecord(paneID, program: .claude) else { return nil }
        let epoch = connectionID
        let binder = try binder(paneID, program: .claude)
        let ask = HerdrCoreSessionBinder.ProcessAsk(namesOf: [ChatTranscriptOffVariable.childSession.rawValue],
                                                   arguments: ClaudePermissionMode.argumentWords, preservesArgumentOrder: true)
        guard let tree = try await binder.readTerminalProcesses(of: record, ask: ask),
              let pid = binder.agentProcess(in: tree), let facts = tree.facts[pid],
              epoch == connectionID, record == (try? chatRecord(paneID, program: .claude)) else { return nil }
        return ClaudePermissionMode.Launch(pid: pid, facts: facts)
    }

    private func typing(_ paneID: String) -> CmuxChatTyping {
        if let cached = chatTypings[paneID] { return cached }
        let state = chatInputStates[paneID] ?? CmuxChatTyping.InputState()
        chatInputStates[paneID] = state
        let epoch = connectionID
        let typing = CmuxChatTyping(state: state) { [weak self] in
            guard let self, self.connectionID == epoch else { throw CmuxFailure.notConnected }
            return try await self.openChat(paneID)
        }
        chatTypings[paneID] = typing
        return typing
    }

    func checkedChatTyping(at paneID: String) -> (any CheckedChatTyping)? { typing(paneID) }

    func chatScreenIO(_ paneID: String) -> BlockedScreenIO {
        var io = typing(paneID).blockedScreen
        io.readScreen = { [weak self] in
            guard let self else { throw CmuxFailure.notConnected }
            return try await self.readAgentScreen(paneID)
        }
        io.typeWhileShowing = { [weak self] input, check in
            guard let self else { throw CmuxFailure.notConnected }
            let io = await self.typing(paneID).blockedScreen
            try await io.type(input, whileShowing: check)
        }
        return io
    }

    func checkedComposerSend(for paneID: String, keepingTo corePin: TerminalCorePin,
                             live: @escaping @MainActor () -> (any ConsoleHostProjection)?) -> (any CheckedComposerSend)? {
        CmuxComposerSend(typing: typing(paneID)) { [weak self] in
            guard let self, live() === self, let current = self.inventoryCore else { return false }
            return corePin.admits(current)
        }
    }

    func readAgentScreen(_ paneID: String) async throws -> ANSIScreen { try await typing(paneID).readScreen() }
    func sendAgentKeys(_ keys: [String], to paneID: String) async throws { try await typing(paneID).press(keys) }
    func pasteIntoAgent(_ text: String, paneID: String) async throws { try await typing(paneID).paste(text) }

    func openChat(_ paneID: String) async throws -> CmuxChatAttach {
        let user = UUID()
        let surface = try await AsyncDeadline.run(for: chatDeadline) {
            try await self.openSurface(paneID, user: user)
        }
        return CmuxChatAttach(read: {
            try await AsyncDeadline.run(for: self.chatDeadline) {
                try await self.readChat(surface, user: user)
            }
        }, write: { typing in
            try await AsyncDeadline.run(for: self.chatDeadline) {
                try await self.writeChat(typing, to: surface, user: user)
            }
        }, settle: {
            try await AsyncDeadline.run(for: self.chatDeadline) {
                try await self.settleChat(surface, user: user)
            }
        }, close: {
            _ = try? await AsyncDeadline.run(for: self.chatDeadline) {
                await self.release(surface, user: user)
            }
        })
    }

    private func readChat(_ surface: Surface, user: UUID) async throws -> CmuxChatSnapshot {
        try require(surface, user: user)
        while surface.grid == nil {
            try await Task.sleep(for: .milliseconds(25))
            try require(surface, user: user)
        }
        let pane = surface.id
        guard let agent = agentsByPane[pane]?.agent, let program = ChatProgram(rawValue: agent.kind) else { throw unavailable }
        let record = try chatRecord(pane, program: program)
        guard let holder = try await binder(pane, program: program).cmuxChatHolder(of: record, connectionID: surface.connectionID),
              record == (try? chatRecord(pane, program: program)), let grid = surface.grid else { throw unavailable }
        try Task.checkCancellation()
        try require(surface, user: user)
        let screen = grid.chatScreen
        let blocked = BlockedDialogParser.parse(screen, program: program).fingerprint != nil
        return CmuxChatSnapshot(holder: holder, screen: screen,
                                bracketedPaste: grid.modes.contains { !$0.ansi && $0.code == 2004 && $0.on },
                                blocked: blocked)
    }

    private func settleChat(_ surface: Surface, user: UUID) async throws {
        try require(surface, user: user)
        try Task.checkCancellation()
        let answer = try await surface.transport.send(.attach(surfaceID: surface.id), generation: surface.generation)
        guard !answer.queued else { throw CmuxFailure.deliveryUnknown }
        try require(surface, user: user)
    }

    private func writeChat(_ typing: BlockedScreenIO.Typing, to surface: Surface, user: UUID) async throws {
        let commands: [CmuxCommand]
        switch typing {
        case .paste(let text):
            commands = [.input(surfaceID: surface.id, text: text, paste: true)]
        case .keys(let keys):
            commands = try keys.map { try CmuxPaneAttach.Input.key($0.lowercased()).command(surface.id) }
        }
        for (index, command) in commands.enumerated() {
            try Task.checkCancellation()
            do {
                try require(surface, user: user)
                let reply = try await surface.transport.send(command, generation: surface.generation)
                guard !reply.queued else { throw CmuxFailure.deliveryUnknown }
            } catch let error as CmuxFailure {
                if index == 0, error == .notConnected || error.code == .stale || error.code == .notAttached || error.code == .disconnected {
                    throw TerminalAttachInputError.sessionEnded
                }
                throw error
            }
        }
    }
}

@MainActor
final class CmuxComposerSend: CheckedComposerSend {
    let typing: CmuxChatTyping
    private let isCurrent: @MainActor @Sendable () -> Bool

    init(typing: CmuxChatTyping, isCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.typing = typing
        self.isCurrent = isCurrent
    }

    func send(_ text: String, route: ComposerRoute, attach: AgentAttachStore?,
              verifying: ComposerWriteVerification?) async -> CheckedSendOutcome {
        guard isCurrent() else { return .failed(CmuxFailure.notConnected.localizedDescription) }
        var combined = verifying ?? ComposerWriteVerification()
        let checkSession = combined.session
        combined.session = { [isCurrent] target in
            guard isCurrent() else { return false }
            return await checkSession?(target) ?? true
        }
        return await typing.send(text, route: route, attach: attach, verifying: combined)
    }
}

private extension CmuxGrid {
    var chatScreen: ANSIScreen {
        let spans = Dictionary(grouping: rowSpans, by: \.row)
        let lines = (0..<rows).map { row in
            var runs: [ScreenRun] = []
            var column = 0
            for span in (spans[row] ?? []).sorted(by: { $0.column < $1.column }) {
                guard span.column >= column, span.column < columns else { continue }
                let gap = span.column - column
                if gap > 0 {
                    runs.append(ScreenRun(text: String(repeating: " ", count: gap), style: .plain, column: column, width: gap))
                }
                let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
                runs.append(ScreenRun(text: span.text, style: span.style.screenStyle, column: span.column, width: width))
                column = span.column + width
            }
            return ScreenRow(index: row, runs: runs)
        }
        return ANSIScreen(rows: lines, reportedColumns: columns)
    }
}

private extension CmuxGrid.Style {
    var screenStyle: ScreenStyle {
        ScreenStyle(foreground: foreground.chatColor, background: background.chatColor, isBold: flags.contains(.bold),
                    isDim: flags.contains(.faint), isItalic: flags.contains(.italic), isReverse: flags.contains(.inverse))
    }
}

private extension CmuxGrid.Style.Color {
    var chatColor: ScreenColor? {
        switch self {
        case .default: nil
        case .palette(let index): .indexed(UInt8(clamping: index))
        case .rgb(let color): .rgb(color.red, color.green, color.blue)
        }
    }
}
