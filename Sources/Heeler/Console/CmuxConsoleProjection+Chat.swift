import Foundation

extension CmuxConsoleProjection {
    var chatCacheScope: String? { status == .connected ? "cmux/\(host.id.uuidString)" : nil }
    func sessionEventRevision(of paneID: String) -> UInt64 {
        paneSessionRevisions[paneID] ?? paneSessionEpoch
    }

    private func chatRecord(_ id: String, program: ChatProgram) throws -> HerdrCoreTerminalRecord {
        guard let agent = agentsByPane[id]?.agent, agent.kind == program.rawValue,
              let terminal = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id }),
              let pid = terminal.foregroundPID, pid > 0
        else {
            let agentKind = agentsByPane[id]?.agent.kind ?? "nil"
            let terminal = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id })
            let pidDesc = terminal?.foregroundPID.map(String.init) ?? "nil"
            AppLog.event(
                .warn, .cmux, "cmux chatRecord unavailable",
                fields: [
                    "surface": id,
                    "expectedProgram": program.rawValue,
                    "agentKind": agentKind,
                    "terminalFound": "\(terminal != nil)",
                    "foregroundPID": pidDesc,
                    "status": "\(status)",
                ])
            throw unavailable
        }
        return HerdrCoreTerminalRecord(cmuxSurfaceID: id, foregroundPID: pid, kind: agent.kind, cwd: agent.cwd)
    }

    private static func takesBracketedPaste(_ grid: CmuxGrid) -> Bool {
        grid.modes.contains { !$0.ansi && $0.code == 2004 && $0.on }
    }

    func chatForeground(_ id: String) -> CmuxChatForeground? {
        guard let kind = agentsByPane[id]?.agent.kind,
              let pid = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id })?.foregroundPID
        else { return nil }
        return CmuxChatForeground(pid: pid, kind: kind)
    }

    private func binder(_ id: String, program: ChatProgram) async throws -> HerdrCoreSessionBinder {
        guard let transport,
              let tty = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id })?.tty,
              !tty.isEmpty else { throw CmuxFailure.notConnected }
        let services = try await transport.resolveHostServices()
        return HerdrCoreSessionBinder(program: program, processes: { try await services.readProcesses($0) },
                                      files: chatHostFiles(), clearLabels: { _ in }, hostSystem: .macOS,
                                      processScope: .cmux(surfaceID: id, tty: tty))
    }

    func acpmuxTerminal(for paneID: String) -> CmuxInventory.Terminal? {
        guard let terminal = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == paneID }),
              terminal.isAcpmux
        else { return nil }
        return terminal
    }

    func pendingFeedDialog(for paneID: String) -> CmuxFeedDialog? {
        inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == paneID })?.pendingDialog
    }

    func acpmuxChatConnection(for paneID: String) -> AcpmuxChatConnection? {
        guard let terminal = acpmuxTerminal(for: paneID),
              let sessionID = terminal.acpmuxSessionID
        else { return nil }
        return AcpmuxChatConnection(
            sessionID: sessionID,
            read: { [weak self] afterSeq in
                guard let self else { throw CmuxFailure.notConnected }
                return try await self.readAcpmux(sessionID: sessionID, afterSeq: afterSeq)
            },
            prompt: { [weak self] text, steer in
                guard let self else { throw CmuxFailure.notConnected }
                try await self.promptAcpmux(sessionID: sessionID, text: text, steer: steer)
            },
            cancel: { [weak self] in
                guard let self else { throw CmuxFailure.notConnected }
                try await self.cancelAcpmux(sessionID: sessionID)
            },
            feedReply: { [weak self] requestID, kind, selections, mode in
                guard let self else { throw CmuxFailure.notConnected }
                try await self.sendFeedReply(requestID: requestID, kind: kind, selections: selections, mode: mode)
            })
    }

    private func readAcpmux(sessionID: String, afterSeq: Int?) async throws -> AcpmuxReadPage {
        guard let transport, let generation else { throw CmuxFailure.notConnected }
        let reply = try await transport.send(.acpmuxRead(sessionID: sessionID, afterSeq: afterSeq), generation: generation)
        guard let data = reply.acpmuxData else { return AcpmuxReadPage(events: [], lastSeq: afterSeq ?? 0) }
        return AcpmuxReadPage.decode(from: data)
    }

    private func promptAcpmux(sessionID: String, text: String, steer: Bool) async throws {
        guard let transport, let generation else { throw CmuxFailure.notConnected }
        _ = try await transport.send(.acpmuxPrompt(sessionID: sessionID, text: text, steer: steer), generation: generation)
    }

    private func cancelAcpmux(sessionID: String) async throws {
        guard let transport, let generation else { throw CmuxFailure.notConnected }
        _ = try await transport.send(.acpmuxCancel(sessionID: sessionID), generation: generation)
    }

    func sendFeedReply(requestID: String, kind: String, selections: [String]?, mode: String?) async throws {
        guard let transport, let generation else { throw CmuxFailure.notConnected }
        _ = try await transport.send(
            .feedReply(requestID: requestID, kind: kind, selections: selections, mode: mode),
            generation: generation)
    }

    private func isAwaitingForegroundProcess(_ id: String, program: ChatProgram) -> Bool {
        guard let agent = agentsByPane[id]?.agent, agent.kind == program.rawValue,
              let terminal = inventory?.workspaces.lazy.flatMap(\.terminals).first(where: { $0.id == id })
        else { return false }
        let hasPID = (terminal.foregroundPID ?? 0) > 0
        let hasTTY = terminal.tty.map { !$0.isEmpty } ?? false
        return !hasPID || !hasTTY
    }

    func checkChatSession(paneID: String, program: ChatProgram) async throws -> ChatSessionEvidence {
        guard status == .connected, transport != nil, inventory != nil else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is not ready."))
        }
        if let terminal = acpmuxTerminal(for: paneID), let sessionID = terminal.acpmuxSessionID {
            return .bound(sessionID: sessionID, transcriptRoot: nil, directory: terminal.currentDirectory)
        }
        let epoch = connectionID
        if isAwaitingForegroundProcess(paneID, program: program) {
            return .launching
        }
        guard let record = try? chatRecord(paneID, program: program) else { return .unavailable(chatCannotTell(program)) }
        let reader = try await binder(paneID, program: program)
        let result = try await AsyncDeadline.run(for: chatDeadline) { try await reader.check(record) }
        guard epoch == connectionID else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection restarted."))
        }
        if record == (try? chatRecord(paneID, program: program)) {
            return result
        }
        // A pane's foreground PID or cwd can tick while the SSH process read is in flight.
        // Retry once against the updated record on the same live connection before reporting a drop.
        guard status == .connected, let freshRecord = try? chatRecord(paneID, program: program) else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux pane changed while reading its session."))
        }
        let retryReader = try await binder(paneID, program: program)
        let retryResult = try await AsyncDeadline.run(for: chatDeadline) { try await retryReader.check(freshRecord) }
        guard epoch == connectionID, freshRecord == (try? chatRecord(paneID, program: program)) else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection changed while reading its session."))
        }
        return retryResult
    }

    func chatInputTarget(paneID: String, program: ChatProgram) async throws -> DroidDialogTarget? {
        guard program.pinsComposerToSession, let scope = chatCacheScope, let record = try? chatRecord(paneID, program: program) else { return nil }
        let epoch = connectionID
        let reader = try await binder(paneID, program: program)
        let answer = try await AsyncDeadline.run(for: chatDeadline) {
            try await reader.droidDialogTarget(record, scope: scope + "/" + paneID)
        }
        return epoch == connectionID && record == (try? chatRecord(paneID, program: program)) ? answer : nil
    }

    func claudePermissionLaunch(paneID: String) async throws -> ClaudePermissionMode.Launch? {
        guard let record = try? chatRecord(paneID, program: .claude) else { return nil }
        let epoch = connectionID
        let terminalStart = inventory?.workspaces.lazy.flatMap(\.terminals)
            .first(where: { $0.id == paneID })?.foregroundStart
        let cacheKey: ChatHolderKey? = if let pid = record.foreground?.pid, let start = terminalStart, !start.isEmpty {
            ChatHolderKey(connectionID: epoch, paneID: paneID, pid: pid, program: .claude, start: start)
        } else {
            nil
        }
        if let cacheKey, let cached = verifiedClaudePermissionLaunches[cacheKey] {
            return cached
        }
        let binder = try await binder(paneID, program: .claude)
        let ask = HerdrCoreSessionBinder.ProcessAsk(namesOf: [ChatTranscriptOffVariable.childSession.rawValue],
                                                   arguments: ClaudePermissionMode.argumentWords, preservesArgumentOrder: true)
        guard let tree = try await binder.readTerminalProcesses(of: record, ask: ask),
              let pid = binder.agentProcess(in: tree), let facts = tree.facts[pid],
              epoch == connectionID, record == (try? chatRecord(paneID, program: .claude)) else { return nil }
        let launch = ClaudePermissionMode.Launch(pid: pid, facts: facts)
        if let cacheKey {
            verifiedClaudePermissionLaunches[cacheKey] = launch
        }
        return launch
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

    func terminalDialogIO(_ paneID: String) -> BlockedScreenIO { typing(paneID).blockedScreen }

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
        io.writeAnswer = { [weak self] input, check, atWrite in
            guard let self, let write = self.typing(paneID).blockedScreen.writeAnswer else { throw CmuxFailure.notConnected }
            return try await write(input, check, atWrite)
        }
        io.prepareAnswerRetry = { [weak self] in
            guard let self else { throw CmuxFailure.notConnected }
            try await self.typing(paneID).prepareAnswerRetry()
        }
        io.sendHeadsUpDigit = { [weak self] digit, stamp, authorized in
            guard let self else { throw CmuxFailure.notConnected }
            try await self.typing(paneID).sendHeadsUpDigit(digit, from: stamp, whileShowing: authorized)
        }
        return io
    }

    func checkedComposerSend(for paneID: String, keepingTo corePin: TerminalCorePin,
                             live: @escaping @MainActor () -> (any ConsoleHostProjection)?) -> (any CheckedComposerSend)? {
        if let acpmux = acpmuxChatConnection(for: paneID) {
            return AcpmuxComposerSend(connection: acpmux)
        }
        _ = corePin.admits(agent: agentsByPane[paneID]?.agent.kind, at: paneID)
        return CmuxComposerSend(typing: { self.typing(paneID) }) { [weak self] in
            guard let self, live() === self, let current = self.inventoryCore else { return false }
            return corePin.admits(current) && corePin.admits(agent: self.agentsByPane[paneID]?.agent.kind, at: paneID)
        }
    }

    func readAgentScreen(_ paneID: String) async throws -> ANSIScreen { try await typing(paneID).readScreen() }
    /// Any key that fails takes the keys queued behind it with it.
    func sendAgentKeys(_ keys: [String], to paneID: String) async throws {
        do {
            try await typing(paneID).press(keys)
        } catch let refusal as HerdrCoreChatTyping.Refusal {
            throw ChatKeysDropped(message: refusal.message, nothingSent: true)
        } catch {
            throw ChatKeysDropped(message: String(
                localized: "The key may not have reached the Agent, so nothing after it was sent."))
        }
    }
    func pasteIntoAgent(_ text: String, paneID: String) async throws { try await typing(paneID).paste(text) }

    func pasteImagePathIntoInput(
        _ path: String, paneID: String, holds: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        try await typing(paneID).pasteIntoInput(path, holds: holds)
    }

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
        }, writeUnlessTyped: { typing, mark, check in
            try await AsyncDeadline.run(for: self.chatDeadline) {
                try await self.writeChat(typing, to: surface, user: user, unlessTypedSince: mark, passing: check)
            }
        }, settle: {
            try await AsyncDeadline.run(for: self.chatDeadline) {
                try await self.settleChat(surface, user: user)
            }
        }, close: {
            if !self.lingerChat(surface, user: user) {
                _ = try? await AsyncDeadline.run(for: self.chatDeadline) {
                    await self.release(surface, user: user)
                }
            }
        })
    }

    private func readChat(_ surface: Surface, user: UUID) async throws -> CmuxChatSnapshot {
        // Counted before the read, so typing during it counts as after it. Input
        // still on its way is counted already and can yet change the screen.
        // The count first, so input accepted between the two changes one or the other.
        let counted = surface.localWrites
        let localWrites = surface.hasPendingInput ? CmuxPaneInput.unsettled : counted
        try require(surface, user: user)
        try await awaitCurrentGrid(surface, user: user)
        let pane = surface.id
        guard let agent = agentsByPane[pane]?.agent, let program = ChatProgram(rawValue: agent.kind) else {
            AppLog.event(
                .warn, .cmux, "cmux readChat unavailable: missing agent or unsupported program",
                fields: [
                    "surface": pane,
                    "agentKind": agentsByPane[pane]?.agent.kind ?? "nil",
                    "status": "\(status)",
                ])
            throw unavailable
        }
        let record = try chatRecord(pane, program: program)
        let run = claudeRuns[pane]?.id
        let terminalStart = inventory?.workspaces.lazy.flatMap(\.terminals)
            .first(where: { $0.id == pane })?.foregroundStart
        let holderKey: ChatHolderKey? = if let pid = record.foreground?.pid, let start = terminalStart, !start.isEmpty {
            ChatHolderKey(connectionID: surface.connectionID, paneID: pane, pid: pid, program: program, start: start)
        } else {
            nil
        }
        let resolvedHolder: CmuxChatHolder?
        if let holderKey, let cached = verifiedChatHolders[holderKey] {
            resolvedHolder = cached
        } else {
            let fresh = try await binder(pane, program: program).cmuxChatHolder(of: record, connectionID: surface.connectionID)
            if let holderKey, let fresh {
                verifiedChatHolders[holderKey] = fresh
            }
            resolvedHolder = fresh
        }
        let freshRecord = try? chatRecord(pane, program: program)
        let foreground = chatForeground(pane)
        let grid = surface.grid
        guard let holder = resolvedHolder,
              record == freshRecord,
              let foreground,
              let grid
        else {
            AppLog.event(
                .warn, .cmux, "cmux readChat unavailable after holder lookup",
                fields: [
                    "surface": pane,
                    "program": program.rawValue,
                    "holderNil": "\(resolvedHolder == nil)",
                    "recordChanged": "\(record != freshRecord)",
                    "recordPID": "\(record.foreground?.pid ?? -1)",
                    "freshPID": "\(freshRecord?.foreground?.pid ?? -1)",
                    "foregroundNil": "\(foreground == nil)",
                    "gridNil": "\(grid == nil)",
                    "usedCache": "\(holderKey.flatMap { verifiedChatHolders[$0] } != nil)",
                    "status": "\(status)",
                ])
            throw unavailable
        }
        try Task.checkCancellation()
        try require(surface, user: user)
        var screen = grid.chatScreen
        screen.cmuxFrame = surface.position(surface.gridSequence)
        screen.cmuxDialogRead = CmuxDialogRead(holder: holder, showsLiveRows: grid.showsLiveRows, localWrites: localWrites)
        if run == claudeRuns[pane]?.id { screen.claudeRun = run }
        let blocked = BlockedDialogParser.parse(screen, program: program).fingerprint != nil
        return CmuxChatSnapshot(holder: holder, screen: screen,
                                bracketedPaste: Self.takesBracketedPaste(grid), blocked: blocked,
                                localWrites: localWrites, showsLiveRows: grid.showsLiveRows, foreground: foreground)
    }

    /// The loop sends a screen only when it changes. A settle has it send the
    /// next one regardless and names its number, so an older one still on its
    /// way cannot answer a check. A terminal's first screen is already current.
    private func awaitCurrentGrid(_ surface: Surface, user: UUID) async throws {
        var oldest = 0
        if surface.grid != nil {
            guard let named = try await receipt(surface, user: user).gridSequence else {
                throw CmuxFailure.malformedResponse
            }
            oldest = named
        }
        while surface.grid == nil || surface.gridSequence < oldest {
            await surface.waitForGrid(minSequence: oldest)
            try Task.checkCancellation()
            try require(surface, user: user)
        }
    }

    private func settleChat(_ surface: Surface, user: UUID) async throws {
        _ = try await receipt(surface, user: user)
    }

    private func receipt(_ surface: Surface, user: UUID) async throws -> CmuxReply {
        try require(surface, user: user)
        try Task.checkCancellation()
        let reply = try await surface.transport.send(.settle(attachment(of: surface)), generation: surface.generation)
        try require(surface, user: user)
        return reply
    }

    private func writeChat(
        _ typing: BlockedScreenIO.Typing, to surface: Surface, user: UUID, unlessTypedSince mark: Int? = nil,
        passing check: CmuxChatCheck? = nil
    ) async throws -> CmuxChatDelivery {
        let commands = try Self.chatCommands(typing, to: attachment(of: surface))
        var typed = mark
        var delivery = CmuxChatDelivery.sent
        for (index, command) in commands.enumerated() {
            do {
                let (reply, counted) = try await surface.writes.inTurn { [typed] in
                    // In turn, so a Terminal view's write is either counted
                    // here or leaves after this command is answered.
                    let expected = typed ?? surface.localWrites
                    guard surface.localWrites == expected, mark == nil || !surface.hasPendingInput else {
                        if index == 0 { throw CmuxChatTyping.TypedElsewhere() }
                        throw CmuxFailure.deliveryUnknown
                    }
                    try Task.checkCancellation()
                    try self.require(surface, user: user)
                    // The newest the Host has sent, which may have moved since the
                    // read. Later keys of one write move it themselves.
                    if let check {
                        guard let grid = surface.grid, grid.showsLiveRows else {
                            if index == 0 { throw HerdrCoreChatTyping.Refusal(message: CmuxChatTyping.notLive) }
                            throw CmuxFailure.deliveryUnknown
                        }
                        if index == 0 {
                            var screen = grid.chatScreen
                            screen.claudeRun = self.claudeRuns[surface.id]?.id
                            try check(CmuxChatSight(
                                screen: screen, bracketedPaste: Self.takesBracketedPaste(grid),
                                foreground: self.chatForeground(surface.id)))
                        }
                    }
                    surface.willType(from: user)
                    return (try await surface.transport.send(command, generation: surface.generation), expected)
                }
                typed = counted
                if reply.queued { delivery = .queued }
                else if delivery != .queued { delivery = reply.afterSeq.map { .acknowledged(surface.position($0)) } ?? .sent }
            } catch where index == 0 {
                throw Self.firstWriteError(error)
            }
        }
        return delivery
    }

    /// Every command is built before the first is sent, so a key cmux cannot
    /// press stops the whole write.
    private static func chatCommands(_ typing: BlockedScreenIO.Typing,
                                     to attachment: CmuxAttachment) throws -> [CmuxCommand] {
        switch typing {
        case .paste(let text):
            return [.input(attachment, text: text, paste: true)]
        case .text(let text):
            return [.input(attachment, text: text, paste: false)]
        case .keys(let names):
            return try names.map { name -> CmuxCommand in
                guard let input = CmuxPaneAttach.Input.keystroke(name) else {
                    throw HerdrCoreChatTyping.Refusal(message: String(
                        localized: "cmux can't press \(name), so Kevin pressed nothing. Use the Mac for this key."))
                }
                return try input.command(attachment)
            }
        }
    }

    /// The first command's failure, as `TerminalAttachInputError` or a Refusal
    /// where nothing was sent. Anything else may have reached the terminal.
    private static func firstWriteError(_ error: any Error) -> any Error {
        if error is CancellationError { return TerminalAttachInputError.sessionEnded }
        switch error as? CmuxFailure {
        case .notConnected?:
            return TerminalAttachInputError.sessionEnded
        case .command(let refusal)? where
            [CmuxCommandError.Code.stale, .notAttached, .disconnected, .expired, .superseded].contains(refusal.code):
            return TerminalAttachInputError.sessionEnded
        case .command(let refusal)? where
            [CmuxCommandError.Code.notFound, .invalid, .revoked, .busy].contains(refusal.code):
            return HerdrCoreChatTyping.Refusal(message: CmuxFailure.command(refusal).localizedDescription)
        default:
            return error
        }
    }
}

@MainActor
final class CmuxComposerSend: CheckedComposerSend {
    /// Read when it sends: a Composer outlives a reconnect, and its typing does not.
    private let resolve: @MainActor () -> CmuxChatTyping
    var typing: CmuxChatTyping { resolve() }
    private let isCurrent: @MainActor @Sendable () -> Bool

    init(typing: @escaping @MainActor () -> CmuxChatTyping, isCurrent: @escaping @MainActor @Sendable () -> Bool) {
        resolve = typing
        self.isCurrent = isCurrent
    }

    func send(_ text: String, route: ComposerRoute, attach: AgentAttachStore?,
              verifying: ComposerWriteVerification?) async -> CheckedSendOutcome {
        await send(text, route: route, attach: attach, verifying: verifying, asShellCommand: false)
    }

    func send(_ text: String, route: ComposerRoute, attach: AgentAttachStore?,
              verifying: ComposerWriteVerification?, asShellCommand: Bool) async -> CheckedSendOutcome {
        guard isCurrent() else { return .failed(CmuxFailure.notConnected.localizedDescription) }
        return await typing.send(
            text, route: route, verifying: verifying, current: isCurrent, asShellCommand: asShellCommand)
    }

    var withheldTicket: UUID? { typing.withheldTicket }

    func submitWithheld(ticket: UUID, verifying: ComposerWriteVerification?) async -> CheckedSendOutcome {
        guard isCurrent() else { return .failed(CmuxFailure.notConnected.localizedDescription) }
        return await typing.submitWithheld(ticket: ticket, verifying: verifying, current: isCurrent)
    }
}

extension CmuxGrid {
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
        let screenCursor = cursor.flatMap { cursor -> ScreenCursor? in
            guard (0..<rows).contains(cursor.row), cursor.column >= 0 else { return nil }
            return ScreenCursor(row: cursor.row, column: cursor.column, visible: cursor.visible)
        }
        return ANSIScreen(rows: lines, reportedColumns: columns, cursor: screenCursor)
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
