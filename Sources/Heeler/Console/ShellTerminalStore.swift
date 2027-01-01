import Foundation
import Observation

typealias ShellTerminalCreator =
    @Sendable (ShellTerminalCreationRequest) async throws -> ShellTerminalIdentity

extension ConsoleAgent {
    /// A shell must open in a directory tied to the selected Agent. A missing
    /// directory disables Open Terminal instead of letting herdr inherit some
    /// other focused Pane's cwd.
    var shellTerminalCreationRequest: ShellTerminalCreationRequest? {
        if isAbsoluteNonEmptyPath(agent.cwd) {
            return ShellTerminalCreationRequest(
                workspaceID: agent.workspaceID,
                cwd: agent.cwd)
        }
        if isLinkedWorktree,
            let checkoutPath,
            isAbsoluteNonEmptyPath(checkoutPath)
        {
            return ShellTerminalCreationRequest(
                workspaceID: agent.workspaceID,
                cwd: checkoutPath)
        }
        return nil
    }

    private func isAbsoluteNonEmptyPath(_ value: String) -> Bool {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return RemoteHostPath.isStartDirectory(value, allowingWindows: startsTerminalsInWindowsDirectories)
    }
}

/// Agent Detail owns this destination identity locally. It deliberately does
/// not widen notification routing, whose path continues to identify Agents.
enum AgentDetailDestination: Hashable, Sendable {
    case agent(ConsoleAgent.ID)
    case shell(ShellTerminalIdentity)
}

struct OpenTerminalFailure: Identifiable, Equatable {
    enum Kind: Equatable {
        case rejected
        case ambiguous
    }

    let kind: Kind
    let message: String

    var id: String { "\(kind)-\(message)" }
}

/// Owns creation and the local Agent-to-shell stage transition. Creation is
/// single-flight. Once it succeeds, the remote identity is retained before
/// Agent Attach is torn down, so every later attach/reconnect targets the same
/// terminal and can never create another tab implicitly.
///
/// The Workspace's shell tab is remembered in the Console (surviving Back and
/// the detail screen itself), so a later Open Terminal reattaches to it
/// instead of accumulating a new tab per visit. The remembered tab is
/// verified before reuse — one closed on the desktop, or lost to a server
/// restart, is forgotten and recreated under the same explicit tap.
@MainActor
@Observable
final class AgentOpenTerminalStore {
    let agentID: ConsoleAgent.ID
    let creationRequest: ShellTerminalCreationRequest?

    private(set) var shell: ShellTerminalStore?
    private(set) var isOpening = false
    private(set) var isReturning = false
    private(set) var isClosingTerminal = false
    private(set) var failure: OpenTerminalFailure?
    private(set) var closeFailureMessage: String?

    @ObservationIgnored private let createTerminal: ShellTerminalCreator
    @ObservationIgnored private let runTerminal: TerminalSessionRunner
    @ObservationIgnored private let leaveAgent: @MainActor () -> Task<Void, Never>
    @ObservationIgnored private let rejoinAgent: @MainActor () -> Void
    @ObservationIgnored private let isDetailOnStage: () -> Bool
    @ObservationIgnored private let recallTerminal: @MainActor () -> ShellTerminalIdentity?
    @ObservationIgnored private let rememberTerminal: @MainActor (ShellTerminalIdentity) -> Void
    @ObservationIgnored private let forgetTerminal: @MainActor () -> Void
    @ObservationIgnored private let verifyTerminal:
        @Sendable (ShellTerminalIdentity) async throws -> Bool
    @ObservationIgnored private let closeRemoteTerminal:
        @Sendable (ShellTerminalIdentity) async throws -> Void
    @ObservationIgnored private var transportGeneration: UInt64?

    init(
        agent: ConsoleAgent,
        transportGeneration: UInt64?,
        isDetailOnStage: @escaping () -> Bool,
        createTerminal: @escaping ShellTerminalCreator,
        runTerminal: @escaping TerminalSessionRunner,
        leaveAgent: @escaping @MainActor () -> Task<Void, Never>,
        rejoinAgent: @escaping @MainActor () -> Void,
        recallTerminal: @escaping @MainActor () -> ShellTerminalIdentity? = { nil },
        rememberTerminal: @escaping @MainActor (ShellTerminalIdentity) -> Void = { _ in },
        forgetTerminal: @escaping @MainActor () -> Void = {},
        verifyTerminal: @escaping @Sendable (ShellTerminalIdentity) async throws -> Bool = {
            _ in true
        },
        closeRemoteTerminal: @escaping @Sendable (ShellTerminalIdentity) async throws -> Void = {
            _ in
        }
    ) {
        agentID = agent.id
        creationRequest = agent.shellTerminalCreationRequest
        self.transportGeneration = transportGeneration
        self.isDetailOnStage = isDetailOnStage
        self.createTerminal = createTerminal
        self.runTerminal = runTerminal
        self.leaveAgent = leaveAgent
        self.rejoinAgent = rejoinAgent
        self.recallTerminal = recallTerminal
        self.rememberTerminal = rememberTerminal
        self.forgetTerminal = forgetTerminal
        self.verifyTerminal = verifyTerminal
        self.closeRemoteTerminal = closeRemoteTerminal
    }

    var destination: AgentDetailDestination {
        if let shell { return .shell(shell.identity) }
        return .agent(agentID)
    }

    var canOpen: Bool {
        creationRequest != nil && shell == nil && !isOpening
    }

    func open() {
        guard canOpen, let creationRequest else { return }
        failure = nil
        isOpening = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isOpening = false
            }
            do {
                let identity = try await self.resolveTerminal(creationRequest)
                // A tab now exists. From here on cancellation must not turn a
                // partial success into another create attempt: remember it and
                // complete the terminal handoff using this exact identity.
                await self.leaveAgent().value
                self.shell = self.makeShell(identity: identity)
            } catch {
                self.failure = Self.presentation(for: error)
            }
        }
    }

    /// The Workspace's remembered tab, when it is still alive; a fresh one
    /// otherwise. Recreation happens only here, under the user's explicit
    /// Open Terminal — never implicitly from a reconnect.
    private func resolveTerminal(
        _ creationRequest: ShellTerminalCreationRequest
    ) async throws -> ShellTerminalIdentity {
        if let remembered = recallTerminal() {
            if try await verifyTerminal(remembered) {
                return remembered
            }
            forgetTerminal()
        }
        let identity = try await createTerminal(creationRequest)
        rememberTerminal(identity)
        return identity
    }

    func dismissFailure() {
        failure = nil
    }

    /// Closes the remote tab and returns to the Agent: the reclaim path for a
    /// terminal not worth keeping for desktop handoff. Remote first — if the
    /// Host cannot be reached, the attach is still alive and the user stays
    /// in the shell with an explanation instead of losing it locally while
    /// the tab lives on.
    func closeTerminal() {
        guard let shell, !isReturning, !isClosingTerminal else { return }
        closeFailureMessage = nil
        isClosingTerminal = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isClosingTerminal = false
            }
            do {
                try await self.closeRemoteTerminal(shell.identity)
            } catch let refusal as HerdrCoreCloseRefusal {
                self.closeFailureMessage = ConsoleStore.tabCloseFailureMessage(for: refusal)
                return
            } catch is HerdrAPIError {
                // The server no longer knows the pane: closed on the desktop,
                // or lost to a restart. Either way it is gone, which is the
                // outcome the user asked for.
            } catch TransportError.apiRejected {
                // Same definitive answer, surfaced through the other layer.
            } catch TransportError.coreMutationOutcomeUnknown {
                self.closeFailureMessage = ConsoleStore.closeUnconfirmedMessage
                return
            } catch TransportError.herdrCoreTerminalGone {
                self.closeFailureMessage = TransportError.herdrCoreTerminalGone.presentation.message
                return
            } catch {
                self.closeFailureMessage =
                    String(localized: "The Host couldn't be reached. The tab is still open there.")
                return
            }
            self.forgetTerminal()
            await self.returnToAgent()
        }
    }

    func dismissCloseFailure() {
        closeFailureMessage = nil
    }

    /// Back is a local stage transition. It first waits for the shell's PTY
    /// channel and Host terminal lease to finish, then restores Agent Attach.
    func returnToAgent() async {
        guard let shell, !isReturning else { return }
        isReturning = true
        await shell.leave().value
        guard self.shell === shell else {
            isReturning = false
            return
        }
        self.shell = nil
        isReturning = false
        rejoinAgent()
    }

    func transportGenerationDidChange(_ generation: UInt64?) {
        transportGeneration = generation
        shell?.transportGenerationDidChange(generation)
    }

    private func makeShell(identity: ShellTerminalIdentity) -> ShellTerminalStore {
        ShellTerminalStore(
            identity: identity,
            transportGeneration: transportGeneration,
            isOnStage: { [weak self] in
                guard let self else { return false }
                return self.isDetailOnStage() && self.shell?.identity == identity
            },
            runTerminal: runTerminal)
    }

    static func presentation(for error: any Error) -> OpenTerminalFailure {
        switch error {
        case let api as HerdrAPIError:
            OpenTerminalFailure(
                kind: .rejected,
                message: String(localized: "Herdr couldn't create the terminal: \(api.message)"))
        case TransportError.apiRejected(_, let message):
            OpenTerminalFailure(
                kind: .rejected,
                message: String(localized: "Herdr couldn't create the terminal: \(message)"))
        case TransportError.hostFeatureUnavailable(let feature):
            OpenTerminalFailure(kind: .rejected, message: feature)
        default:
            OpenTerminalFailure(
                kind: .ambiguous,
                message:
                    String(localized: "The request did not finish clearly. A new tab may already exist on the Host. Check the Host before trying again.")
            )
        }
    }
}

/// Thin ordinary-shell owner around the shared PTY pipeline. It adds only the
/// lifecycle needed to replace that pipeline across Host generations and to
/// wait for teardown before the local destination changes.
@MainActor
@Observable
final class ShellTerminalStore {
    let identity: ShellTerminalIdentity
    private let lifecycle: TerminalAttachLifecycle

    @ObservationIgnored private var isReplacing = false
    @ObservationIgnored private var replacementID: UInt64 = 0

    init(
        identity: ShellTerminalIdentity,
        transportGeneration: UInt64?,
        takeover: Bool = true,
        isOnStage: @escaping @MainActor () -> Bool,
        runTerminal: @escaping TerminalSessionRunner
    ) {
        self.identity = identity
        self.lifecycle = TerminalAttachLifecycle(
            target: .terminal(identity.terminalID),
            takeover: takeover,
            transportGeneration: transportGeneration,
            isOnStage: isOnStage,
            runTerminal: runTerminal)
    }

    var input: TerminalInputController { lifecycle.input }
    var terminal: AttachTerminalStore { lifecycle.terminal }
    var terminalID: TerminalSurfaceID { lifecycle.terminalID }
    var terminalFeed: TerminalByteFeed { lifecycle.terminalFeed }
    var terminalStatus: AttachTerminalStore.Status {
        lifecycle.terminalStatus(isRecovering: isReplacing)
    }

    var pendingPaste: TerminalInputController.PasteReview? { lifecycle.pendingPaste }
    var canConfirmPaste: Bool { lifecycle.canConfirmPaste }
    var pasteErrorMessage: String? { lifecycle.pasteErrorMessage }

    func viewDidResize(cols: Int, rows: Int) { lifecycle.viewDidResize(cols: cols, rows: rows) }
    func send(_ data: Data) { lifecycle.send(data) }
    func beginScrollDrag() { lifecycle.beginScrollDrag() }
    func scroll(_ sequence: Data, rows: Int) { lifecycle.scroll(sequence, rows: rows) }
    func requestPaste(_ text: String, bracketedPaste: Bool) {
        lifecycle.requestPaste(text, bracketedPaste: bracketedPaste)
    }
    func cancelPaste() { lifecycle.cancelPaste() }
    func clearPasteError() { lifecycle.clearPasteError() }
    func confirmPaste() { lifecycle.confirmPaste() }

    var takesInput: Bool { terminal.status == .live && input.isEnabled && input.liveGeneration != nil }
    var sizeReport: TerminalSizeReport? { lifecycle.sizeReport }
    var hostColumnCap: Int? { lifecycle.hostColumnCap }
    var sizeNotice: TerminalSizeNotice? { lifecycle.sizeNotice }
    func takeTerminalSize() { lifecycle.takeTerminalSize() }
    func dismissSizeNotice() { lifecycle.dismissSizeNotice() }
    func sceneDidEnterBackground() { lifecycle.sceneDidEnterBackground() }
    func sceneDidBecomeActive() { lifecycle.sceneDidBecomeActive() }

    var canInsertPassword: Bool { takesInput }
    func insertPassword(_ password: String) -> Bool {
        guard canInsertPassword else { return false }
        return input.insertSecret(password)
    }

    func retryTerminal() { lifecycle.retryTerminal() }
    func setTerminalViewed(_ viewed: Bool) { lifecycle.setTerminalViewed(viewed) }

    func takeOverTerminal() {
        lifecycle.takeover = true
        replaceTerminal()
    }

    func didBecomeActive(afterPossibleSuspension: Bool) {
        guard lifecycle.isOnStage() else { return }
        if lifecycle.lifecycleState == .rejoinRequired {
            rejoin()
            return
        }
        guard lifecycle.lifecycleState == .active else { return }
        if afterPossibleSuspension {
            if lifecycle.activationRecovery.isActive { return }
            if isReplacing {
                lifecycle.activationRecovery.begin(
                    projectedGeneration: lifecycle.transportGeneration)
                return
            }
            if terminal.transportGeneration == lifecycle.transportGeneration,
                terminal.status == .waitingForSize || terminal.status == .connecting
            {
                return
            }
            input.detachSessionForReplacement()
            lifecycle.activationRecovery.begin(
                projectedGeneration: lifecycle.transportGeneration)
            replaceTerminal()
        } else {
            terminal.didBecomeActive()
        }
    }

    func transportGenerationDidChange(_ generation: UInt64?) {
        lifecycle.transportGenerationDidChange(generation) { [weak self] _ in
            self?.replaceTerminal()
        }
    }

    private func replaceTerminal() {
        guard lifecycle.lifecycleState == .active, lifecycle.isOnStage() else { return }
        replacementID &+= 1
        let replacementID = replacementID
        isReplacing = true
        terminal.willBeReplaced()
        lifecycle.enqueueLifecycleTransition { [weak self] in
            guard let self else { return }
            guard self.replacementID == replacementID else { return }
            let previous = self.terminal
            await previous.stop(preservingPendingPaste: true)
            guard self.replacementID == replacementID,
                self.lifecycle.lifecycleState == .active,
                self.lifecycle.isOnStage()
            else {
                self.abortReplacementOffStage(replacementID: replacementID)
                return
            }
            let replacement = self.lifecycle.makeReplacementTerminal(
                viewer: .resumed,
                previous: previous,
                replaceForGeneration: { [weak self] _ in
                    self?.replaceTerminal()
                })
            self.lifecycle.terminal = replacement
            self.lifecycle.activationRecovery.bind(to: replacement.surfaceID)
            self.isReplacing = false
        }
    }

    func rejoin() {
        guard lifecycle.lifecycleState != .active, lifecycle.isOnStage() else { return }
        lifecycle.activationRecovery.clear()
        lifecycle.lifecycleState = .active
        replacementID &+= 1
        let replacementID = replacementID
        isReplacing = true
        lifecycle.enqueueLifecycleTransition { [weak self] in
            guard let self else { return }
            guard self.replacementID == replacementID,
                self.lifecycle.lifecycleState == .active,
                self.lifecycle.isOnStage()
            else {
                self.abortReplacementOffStage(replacementID: replacementID)
                return
            }
            if self.terminal.status != .stopped {
                await self.terminal.stop(preservingPendingPaste: true)
            }
            guard self.replacementID == replacementID,
                self.lifecycle.lifecycleState == .active,
                self.lifecycle.isOnStage()
            else {
                self.abortReplacementOffStage(replacementID: replacementID)
                return
            }
            let replacement = self.lifecycle.makeReplacementTerminal(
                previous: self.terminal,
                replaceForGeneration: { [weak self] _ in
                    self?.replaceTerminal()
                })
            self.lifecycle.terminal = replacement
            self.lifecycle.activationRecovery.bind(to: replacement.surfaceID)
            self.isReplacing = false
        }
    }

    private func abortReplacementOffStage(replacementID: UInt64) {
        guard self.replacementID == replacementID else { return }
        isReplacing = false
        lifecycle.activationRecovery.clear()
        guard lifecycle.lifecycleState == .active, !lifecycle.isOnStage() else { return }
        lifecycle.lifecycleState = .rejoinRequired
    }

    @discardableResult
    func leave() -> Task<Void, Never> {
        guard lifecycle.lifecycleState != .left else {
            return lifecycle.lifecycleTask ?? Task {}
        }
        lifecycle.lifecycleState = .left
        replacementID &+= 1
        isReplacing = false
        lifecycle.activationRecovery.clear()
        input.cancelPaste()
        // Strong capture ensures teardown finishes if SwiftUI drops the owner
        // right after `onDisappear`.
        return lifecycle.enqueueLifecycleTransition { [self] in
            await terminal.stop()
        }
    }
}
