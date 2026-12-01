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
        guard let services = transport?.hostServices else { throw CmuxFailure.notConnected }
        return HerdrCoreSessionBinder(program: program, processes: { try await services.readProcesses($0) },
                                      files: chatHostFiles(), clearLabels: { _ in }, hostSystem: .macOS,
                                      processScope: .cmux(surfaceID: id))
    }

    func checkChatSession(paneID: String, program: ChatProgram) async throws -> ChatSessionEvidence {
        let epoch = connectionID
        guard let record = try? chatRecord(paneID, program: program) else { return .unavailable(chatCannotTell(program)) }
        let result = try await binder(paneID, program: program).check(record)
        guard epoch == connectionID, record == (try? chatRecord(paneID, program: program)) else { throw CmuxFailure.notConnected }
        return result
    }

    func chatInputTarget(paneID: String, program: ChatProgram) async throws -> DroidDialogTarget? {
        guard program.pinsComposerToSession, let scope = chatCacheScope, let record = try? chatRecord(paneID, program: program) else { return nil }
        let epoch = connectionID
        let answer = try await binder(paneID, program: program).droidDialogTarget(record, scope: scope + "/" + paneID)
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
        let epoch = connectionID
        let typing = CmuxChatTyping { [weak self] in
            guard let self, self.connectionID == epoch else { throw CmuxFailure.notConnected }
            return try await self.openChat(paneID)
        }
        chatTypings[paneID] = typing
        return typing
    }

    func checkedChatTyping(at paneID: String) -> (any CheckedChatTyping)? { typing(paneID) }

    func checkedComposerSend(for paneID: String, keepingTo corePin: TerminalCorePin,
                             live: @escaping @MainActor () -> (any ConsoleHostProjection)?) -> (any CheckedComposerSend)? {
        guard let inventoryCore, corePin.admits(inventoryCore) else {
            return CmuxChatTyping { throw CmuxFailure.notConnected }
        }
        return typing(paneID)
    }

    func readAgentScreen(_ paneID: String) async throws -> ANSIScreen { try await typing(paneID).readScreen() }
    func sendAgentKeys(_ keys: [String], to paneID: String) async throws { try await typing(paneID).press(keys) }
    func pasteIntoAgent(_ text: String, paneID: String) async throws { try await typing(paneID).paste(text) }

    private func openChat(_ paneID: String) async throws -> CmuxChatAttach {
        let user = UUID()
        let surface = try await openSurface(paneID, user: user)
        return CmuxChatAttach(read: { [weak self] in
            guard let self else { throw CmuxFailure.notConnected }
            try self.require(surface, user: user)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while surface.grid == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
                try self.require(surface, user: user)
            }
            guard let agent = self.agentsByPane[paneID]?.agent, let program = ChatProgram(rawValue: agent.kind) else { throw self.unavailable }
            let record = try self.chatRecord(paneID, program: program)
            guard let holder = try await self.binder(paneID, program: program).cmuxChatHolder(of: record, connectionID: surface.connectionID),
                  record == (try? self.chatRecord(paneID, program: program)),
                  let grid = surface.grid else { throw self.unavailable }
            try self.require(surface, user: user)
            return CmuxChatSnapshot(holder: holder, screen: grid.chatScreen, bracketedPaste: grid.modes.contains { !$0.ansi && $0.code == 2004 && $0.on },
                                    blocked: agent.status == .blocked)
        }, write: { [weak self] typing in
            guard let self else { throw CmuxFailure.notConnected }
            let inputs: [CmuxPaneAttach.Input]
            switch typing {
            case .paste(let text): inputs = [.paste(text)]
            case .keys(let keys): inputs = keys.map { .key($0.lowercased()) }
            }
            let commands = try inputs.map { try $0.command(paneID) }
            for command in commands {
                try self.require(surface, user: user)
                try await surface.transport.send(command, generation: surface.generation)
            }
        }, close: { [weak self] in await self?.release(surface, user: user) })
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
