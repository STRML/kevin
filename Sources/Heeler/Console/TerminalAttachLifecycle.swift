import Foundation
import Observation

/// Shared PTY pipeline, lifecycle queue, transport-generation tracking, and
/// input/paste/resize forwarding used by `AgentAttachStore` and
/// `ShellTerminalStore`. Each owner keeps its own recovery ownership token and
/// screen-specific `didBecomeActive` / `rejoin` / `leave` rules.
@MainActor
@Observable
final class TerminalAttachLifecycle {
    enum LifecycleState {
        case active
        case rejoinRequired
        case left
    }

    let input = TerminalInputController()
    var terminal: AttachTerminalStore

    @ObservationIgnored let target: TerminalAttachTarget
    @ObservationIgnored var takeover: Bool
    @ObservationIgnored let isOnStage: () -> Bool
    @ObservationIgnored let runTerminal: TerminalSessionRunner
    @ObservationIgnored private let observeOutput: (@MainActor (Data) -> Void)?
    @ObservationIgnored private let finishOutput: (@MainActor () -> Void)?

    @ObservationIgnored var transportGeneration: UInt64?
    @ObservationIgnored var lifecycleState = LifecycleState.active
    @ObservationIgnored var lifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var lifecycleID: UInt64 = 0
    @ObservationIgnored var activationRecovery = TerminalRecoveryGenerationLatch()

    init(
        target: TerminalAttachTarget,
        takeover: Bool,
        transportGeneration: UInt64?,
        isOnStage: @escaping () -> Bool,
        observeOutput: (@MainActor (Data) -> Void)? = nil,
        finishOutput: (@MainActor () -> Void)? = nil,
        runTerminal: @escaping TerminalSessionRunner
    ) {
        self.target = target
        self.takeover = takeover
        self.transportGeneration = transportGeneration
        self.isOnStage = isOnStage
        self.observeOutput = observeOutput
        self.finishOutput = finishOutput
        self.runTerminal = runTerminal
        self.terminal = Self.buildTerminal(
            target: target,
            takeover: takeover,
            viewer: .interactive,
            isViewed: true,
            sizeShowing: AttachTerminalStore.SizeShowing(),
            input: input,
            transportGeneration: transportGeneration,
            observeOutput: observeOutput,
            finishOutput: finishOutput,
            transportReady: { _, _ in },
            runDidFinish: { _ in },
            runTerminal: runTerminal)
    }

    var terminalID: TerminalSurfaceID { terminal.surfaceID }
    var terminalFeed: TerminalByteFeed { terminal.feed }

    func terminalStatus(isRecovering: Bool) -> AttachTerminalStore.Status {
        guard lifecycleState == .active, isOnStage() else { return terminal.status }
        if isRecovering || terminal.status == .stopped { return .connecting }
        return terminal.status
    }

    var pendingPaste: TerminalInputController.PasteReview? { input.pendingPaste }
    var canConfirmPaste: Bool { terminal.status == .live && input.canConfirmPaste }
    var pasteErrorMessage: String? { input.pasteErrorMessage }
    var canAcceptResize: Bool { lifecycleState == .active && isOnStage() }
    var sizeNotice: TerminalSizeNotice? { terminal.sizeNotice }
    var hostColumnCap: Int? { terminal.hostColumnCap }
    var sizeReport: TerminalSizeReport? { terminal.sizeReport }

    func viewDidResize(cols: Int, rows: Int) {
        guard canAcceptResize else { return }
        terminal.viewDidResize(cols: cols, rows: rows)
    }

    func send(_ data: Data) { terminal.send(data) }
    func beginScrollDrag() { input.beginScrollDrag() }
    func scroll(_ sequence: Data, rows: Int) { input.scroll(sequence, rows: rows) }

    func requestPaste(_ text: String, bracketedPaste: Bool) {
        _ = input.requestPaste(text, bracketedPaste: bracketedPaste)
    }

    func cancelPaste() { input.cancelPaste() }
    func clearPasteError() { input.clearPasteError() }

    func confirmPaste() {
        guard canConfirmPaste else { return }
        _ = input.confirmPaste()
    }

    func retryTerminal() { terminal.retry() }
    func setTerminalViewed(_ viewed: Bool) { terminal.setViewed(viewed) }
    func takeTerminalSize() { terminal.takeSize() }
    func dismissSizeNotice() { terminal.dismissSizeNotice() }
    func sceneDidEnterBackground() { terminal.sceneDidEnterBackground() }
    func sceneDidBecomeActive() { terminal.sceneDidBecomeActive() }

    func transportGenerationDidChange(
        _ generation: UInt64?,
        replace: @MainActor (UInt64) -> Void
    ) {
        guard let generation, lifecycleState == .active else { return }
        if let decision = activationRecovery.recordProjection(generation) {
            advanceTransportGeneration(to: generation)
            applyActivationRecovery(decision, replace: replace)
            return
        }
        if terminal.transportGeneration == generation {
            transportGeneration = generation
            return
        }
        if terminal.isAwaitingReattachTransport {
            // Keep the Attach loop's feed and scroll position while it waits
            // for the replacement Transport itself.
            transportGeneration = generation
            return
        }
        guard generation != transportGeneration else { return }
        transportGeneration = generation
        replace(generation)
    }

    private func applyActivationRecovery(
        _ decision: TerminalRecoveryGenerationLatch.Decision,
        replace: @MainActor (UInt64) -> Void
    ) {
        switch decision {
        case .pending:
            return
        case .acknowledge(let generation), .retain(let generation):
            advanceTransportGeneration(to: generation)
        case .replace(let generation):
            advanceTransportGeneration(to: generation)
            replace(generation)
        }
    }

    private func advanceTransportGeneration(to generation: UInt64) {
        guard transportGeneration.map({ generation > $0 }) ?? true else { return }
        transportGeneration = generation
    }

    func makeReplacementTerminal(
        viewer: TerminalViewerRole = .interactive,
        previous: AttachTerminalStore,
        replaceForGeneration: @escaping @MainActor (UInt64) -> Void
    ) -> AttachTerminalStore {
        Self.buildTerminal(
            target: target,
            takeover: takeover,
            viewer: viewer,
            isViewed: previous.isViewed,
            sizeShowing: previous.sizeShowing,
            input: input,
            transportGeneration: transportGeneration,
            observeOutput: observeOutput,
            finishOutput: finishOutput,
            transportReady: { [weak self] pipelineID, generation in
                guard let self,
                    let decision = self.activationRecovery.recordAcquisition(generation, by: pipelineID)
                else { return }
                self.applyActivationRecovery(decision, replace: replaceForGeneration)
            },
            runDidFinish: { [weak self] pipelineID in
                self?.activationRecovery.clear(boundTo: pipelineID)
            },
            runTerminal: runTerminal)
    }

    @discardableResult
    func enqueueLifecycleTransition(
        _ operation: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let previous = lifecycleTask
        lifecycleID &+= 1
        let id = lifecycleID
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        lifecycleTask = task
        Task { @MainActor [weak self] in
            await task.value
            guard self?.lifecycleID == id else { return }
            self?.lifecycleTask = nil
        }
        return task
    }

    private static func buildTerminal(
        target: TerminalAttachTarget,
        takeover: Bool,
        viewer: TerminalViewerRole,
        isViewed: Bool,
        sizeShowing: AttachTerminalStore.SizeShowing,
        input: TerminalInputController,
        transportGeneration: UInt64?,
        observeOutput: (@MainActor (Data) -> Void)?,
        finishOutput: (@MainActor () -> Void)?,
        transportReady: @escaping @MainActor @Sendable (TerminalSurfaceID, UInt64) -> Void,
        runDidFinish: @escaping @MainActor @Sendable (TerminalSurfaceID) -> Void,
        runTerminal: @escaping TerminalSessionRunner
    ) -> AttachTerminalStore {
        AttachTerminalStore(
            target: target,
            takeover: takeover,
            viewer: viewer,
            isViewed: isViewed,
            sizeShowing: sizeShowing,
            input: input,
            transportGeneration: transportGeneration,
            observeOutput: observeOutput ?? { _ in },
            finishOutput: finishOutput ?? {},
            transportReady: transportReady,
            runDidFinish: runDidFinish,
            runTerminal: runTerminal)
    }
}
