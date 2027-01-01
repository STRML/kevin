import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

typealias AttachmentStageProgressHandler = @Sendable (AttachmentStageProgress) async -> Void
typealias ImageStager =
    @Sendable (PreparedImage, AttachmentStageProgressReporter) async throws -> StagedImage
typealias FileStager =
    @Sendable (PreparedFile, AttachmentStageProgressReporter) async throws -> StagedFile

struct AttachmentStageProgressReporter: Sendable {
    private let handler: AttachmentStageProgressHandler

    init(_ handler: @escaping AttachmentStageProgressHandler) {
        self.handler = handler
    }

    func report(_ progress: AttachmentStageProgress) async {
        await handler(progress)
    }
}

@MainActor
protocol AttachmentClipboard {
    func copy(_ path: String) throws
}

@MainActor
struct SystemAttachmentClipboard: AttachmentClipboard {
    static let lifetime: TimeInterval = 24 * 60 * 60

    func copy(_ path: String) throws {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: path]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(Self.lifetime),
            ])
    }
}

typealias AttachLinkOpener = @MainActor @Sendable (URL) async -> Bool

struct AttachLinkOpenFailure: Identifiable, Equatable {
    let link: AttachLink

    var id: String { link.id }
    var message: String {
        String(localized: "The link to \(link.host) couldn't be opened. You can copy it instead.")
    }
}

/// Owns the complete Agent Attach interaction: terminal lifetime, reconnect
/// replacement, close, and deterministic leave ordering. The view only
/// forwards UI events. The Composer and its staging belong to the Agent's
/// `AgentComposerSession`, which outlives any one Attach.
@MainActor
@Observable
final class AgentAttachStore {
    @ObservationIgnored private let linkIndex: AttachLinkIndex
    private let lifecycle: TerminalAttachLifecycle
    let close: ClosePaneStore
    private(set) var attachLinkOpenFailure: AttachLinkOpenFailure?

    @ObservationIgnored private var attachLinkOpenTask: Task<Void, Never>?
    @ObservationIgnored private var attachLinkOpenID: UInt64 = 0
    /// Owns recovery presentation for the latest scheduled replacement. Its
    /// predecessor may still be stopping, but an older queued transition cannot
    /// clear the token a newer transition installed. This is presentation
    /// state, not a transport claim: while it exists the screen must show
    /// recovery instead of the predecessor's stale `.live` state and its empty
    /// overlay.
    private var terminalRecoveryOwner: UUID?
    /// A possible-suspension activation observed by the selected screen is also
    /// a claim that this lifecycle is current. SwiftUI can still deliver a
    /// delayed disappear from the foreground mount after that claim, without a
    /// balancing appear. Only that recovery may survive such an on-stage leave;
    /// ordinary replacement and rejoin transitions keep their existing teardown
    /// semantics.
    @ObservationIgnored private var activationRecoveryOwnsOnStageLifecycle = false
    /// The app activation this store last answered. A screen rebuilt over
    /// the same store, as on the way back from Changes, reports the latest
    /// activation again; answering it twice would replace a live terminal.
    @ObservationIgnored private var answeredActivation: UInt64?
    #if DEBUG
    /// Created at the possible-suspension activation edge and retained until
    /// the replacement that actually publishes adopts it, or recovery is
    /// definitively abandoned off stage.
    private(set) var pendingForegroundRecoveryTrace: AttachRestorationTrace?
    /// Replacement pipelines published so far: a transition that lost
    /// ownership must publish none.
    private(set) var publishedReplacementCount = 0
    #endif

    init(
        target: String,
        paneTitle: String,
        transportGeneration: UInt64?,
        isOnStage: @escaping () -> Bool,
        runTerminal: @escaping TerminalSessionRunner,
        closePane: @escaping () async throws -> Void
    ) {
        let linkIndex = AttachLinkIndex()
        self.linkIndex = linkIndex
        self.lifecycle = TerminalAttachLifecycle(
            target: .agentPane(target),
            takeover: true,
            transportGeneration: transportGeneration,
            isOnStage: isOnStage,
            observeOutput: { data in linkIndex.receive(data) },
            finishOutput: { linkIndex.finishOutput() },
            runTerminal: runTerminal)
        close = ClosePaneStore(paneTitle: paneTitle, close: closePane)
    }

    var terminal: AttachTerminalStore { lifecycle.terminal }
    var input: TerminalInputController { lifecycle.input }
    var terminalID: TerminalSurfaceID { lifecycle.terminalID }
    var terminalFeed: TerminalByteFeed { lifecycle.terminalFeed }
    var terminalStatus: AttachTerminalStore.Status {
        lifecycle.terminalStatus(isRecovering: terminalRecoveryOwner != nil)
    }

    #if DEBUG
    func terminalDidBecomeVisible() {
        terminal.restorationTrace.emit(.agentDetailVisible, generation: terminal.transportGeneration)
    }

    func agentSnapshotSwitcherDidBecomeAvailable() {
        terminal.restorationTrace.emit(
            .agentSnapshotSwitcherAvailable,
            generation: terminal.transportGeneration)
    }

    func terminalSurfaceDidAttach() {
        terminal.restorationTrace.emit(.terminalSurfaceAttached, generation: terminal.transportGeneration)
    }
    #endif

    var attachLinks: [AttachLink] {
        linkIndex.links
    }

    var pendingPaste: TerminalInputController.PasteReview? { lifecycle.pendingPaste }
    var canConfirmPaste: Bool { lifecycle.canConfirmPaste }
    var pasteErrorMessage: String? { lifecycle.pasteErrorMessage }

    var closeFailureMessage: String? {
        guard case .failed(let message) = close.state else { return nil }
        return message
    }

    var canAcceptResize: Bool { lifecycle.canAcceptResize }

    func viewDidResize(cols: Int, rows: Int) {
        lifecycle.viewDidResize(cols: cols, rows: rows)
    }

    func viewportTextDidChange(_ text: String) {
        guard lifecycle.lifecycleState == .active else { return }
        linkIndex.receiveViewportText(text)
    }

    func openAttachLink(_ link: AttachLink, using open: @escaping AttachLinkOpener) {
        guard lifecycle.lifecycleState == .active else { return }
        attachLinkOpenFailure = nil
        invalidateAttachLinkOpen()
        let openID = attachLinkOpenID
        attachLinkOpenTask = Task { @MainActor [weak self] in
            let accepted = await open(link.url)
            guard
                let self,
                !Task.isCancelled,
                self.lifecycle.lifecycleState == .active,
                self.attachLinkOpenID == openID
            else {
                return
            }
            self.attachLinkOpenTask = nil
            guard !accepted else { return }
            self.attachLinkOpenFailure = AttachLinkOpenFailure(link: link)
        }
    }

    func copyFailedAttachLink(using copy: (String) -> Void) {
        guard let failure = attachLinkOpenFailure else { return }
        copy(failure.link.target)
        attachLinkOpenFailure = nil
    }

    func dismissAttachLinkOpenFailure() {
        attachLinkOpenFailure = nil
    }

    func send(_ keystrokes: Data) { lifecycle.send(keystrokes) }

    /// False when no live writer took the byte.
    @discardableResult
    func sendEscapeKey() -> Bool { input.sendEscapeKey() }

    /// The Esc quick key, once the byte has left.
    @discardableResult
    func sendEscapeKeyAcknowledged() async -> Bool { await input.sendEscapeKeyAcknowledged() }

    func beginScrollDrag() { lifecycle.beginScrollDrag() }
    func scroll(_ sequence: Data, rows: Int) { lifecycle.scroll(sequence, rows: rows) }

    func requestPaste(_ text: String, bracketedPaste: Bool) {
        lifecycle.requestPaste(text, bracketedPaste: bracketedPaste)
    }

    func insertSnippet(_ text: String, bracketedPaste: Bool) {
        _ = input.insertSnippet(text, bracketedPaste: bracketedPaste)
    }

    func insertReference(_ text: String) { input.insertReferenceWhenLive(text) }
    func cancelPaste() { lifecycle.cancelPaste() }
    func confirmPaste() { lifecycle.confirmPaste() }
    func clearPasteError() { lifecycle.clearPasteError() }

    /// `activation` identifies the app activation, answered once per store.
    func didBecomeActive(activation: UInt64? = nil, afterPossibleSuspension: Bool = false) {
        guard lifecycle.lifecycleState == .active, lifecycle.isOnStage() else { return }
        if let activation {
            guard activation != answeredActivation else { return }
            answeredActivation = activation
        }
        guard !afterPossibleSuspension else {
            #if DEBUG
            if !lifecycle.activationRecovery.isActive {
                beginPendingForegroundRecoveryTrace()
            }
            #endif
            if lifecycle.activationRecovery.isActive {
                activationRecoveryOwnsOnStageLifecycle = true
                return
            }
            if terminalRecoveryOwner != nil {
                activationRecoveryOwnsOnStageLifecycle = true
                lifecycle.activationRecovery.begin(
                    projectedGeneration: lifecycle.transportGeneration)
                return
            }
            input.detachSessionForReplacement()
            lifecycle.activationRecovery.begin(
                projectedGeneration: lifecycle.transportGeneration)
            replaceTerminal(ownsOnStageLifecycle: true) { [weak self] in
                guard let self else { return false }
                return self.lifecycle.lifecycleState == .active && self.lifecycle.isOnStage()
            }
            return
        }
        terminal.didBecomeActive()
    }

    func transportGenerationDidChange(_ generation: UInt64?) {
        lifecycle.transportGenerationDidChange(generation) { [weak self] next in
            self?.replaceForGeneration(next)
        }
    }

    private func replaceForGeneration(_ generation: UInt64) {
        replaceTerminal { [weak self] in
            guard let self else { return false }
            return self.lifecycle.lifecycleState == .active
                && self.lifecycle.transportGeneration == generation
        }
    }

    private func replaceTerminal(
        ownsOnStageLifecycle: Bool = false,
        while isStillWanted: @escaping @MainActor () -> Bool
    ) {
        guard isStillWanted() else { return }
        let recoveryOwner = UUID()
        terminalRecoveryOwner = recoveryOwner
        activationRecoveryOwnsOnStageLifecycle =
            activationRecoveryOwnsOnStageLifecycle || ownsOnStageLifecycle
        terminal.willBeReplaced()
        lifecycle.enqueueLifecycleTransition { [weak self] in
            guard let self else { return }
            guard isStillWanted() else {
                if !self.lifecycle.isOnStage() {
                    self.abortTerminalRecoveryOffStage(ownedBy: recoveryOwner)
                } else {
                    self.finishTerminalRecovery(ownedBy: recoveryOwner)
                }
                return
            }
            let previous = self.terminal
            await previous.stop(preservingPendingPaste: true)
            guard isStillWanted() else {
                if !self.lifecycle.isOnStage() {
                    self.abortTerminalRecoveryOffStage(ownedBy: recoveryOwner)
                } else {
                    self.finishTerminalRecovery(ownedBy: recoveryOwner)
                }
                return
            }
            #if DEBUG
            if !self.lifecycle.isOnStage(), self.pendingForegroundRecoveryTrace != nil {
                self.abortTerminalRecoveryOffStage(ownedBy: recoveryOwner)
                return
            }
            #endif
            guard self.terminalRecoveryOwner == recoveryOwner else { return }
            let replacement = self.lifecycle.makeReplacementTerminal(
                viewer: .resumed,
                previous: previous,
                replaceForGeneration: { [weak self] next in
                    self?.replaceForGeneration(next)
                })
            #if DEBUG
            self.publishReplacement(replacement)
            #else
            self.lifecycle.terminal = replacement
            #endif
            self.lifecycle.activationRecovery.bind(to: replacement.surfaceID)
            self.finishTerminalRecovery(ownedBy: recoveryOwner)
        }
    }

    private func finishTerminalRecovery(ownedBy owner: UUID) {
        guard terminalRecoveryOwner == owner else { return }
        terminalRecoveryOwner = nil
        activationRecoveryOwnsOnStageLifecycle = false
    }

    #if DEBUG
    private func beginPendingForegroundRecoveryTrace() {
        guard pendingForegroundRecoveryTrace == nil else { return }
        let trace = AttachRestorationTrace()
        trace.emit(.foregroundRecoveryStarted, generation: lifecycle.transportGeneration)
        pendingForegroundRecoveryTrace = trace
    }

    private func publishReplacement(_ replacement: AttachTerminalStore) {
        if let trace = pendingForegroundRecoveryTrace {
            replacement.adoptRestorationTrace(trace)
            pendingForegroundRecoveryTrace = nil
        }
        lifecycle.terminal = replacement
        publishedReplacementCount += 1
    }

    private func abortPendingForegroundRecoveryTrace() {
        guard let trace = pendingForegroundRecoveryTrace else { return }
        trace.emit(.foregroundRecoveryAborted, generation: lifecycle.transportGeneration)
        pendingForegroundRecoveryTrace = nil
    }
    #endif

    func retryTerminal() { lifecycle.retryTerminal() }

    func openForSend() {
        if lifecycle.lifecycleState != .active {
            rejoin()
        } else {
            retryTerminal()
        }
    }

    func confirmClose() async -> Bool {
        await close.confirmClose()
        guard close.state == .closed else { return false }
        await leave().value
        return true
    }

    func rejoin() {
        guard lifecycle.lifecycleState != .active, lifecycle.isOnStage() else { return }
        lifecycle.activationRecovery.clear()
        let requiresFullReplacement = lifecycle.lifecycleState == .rejoinRequired
        lifecycle.lifecycleState = .active
        let recoveryOwner = UUID()
        terminalRecoveryOwner = recoveryOwner
        lifecycle.enqueueLifecycleTransition { [weak self] in
            guard let self else { return }
            guard self.lifecycle.lifecycleState == .active else {
                self.finishTerminalRecovery(ownedBy: recoveryOwner)
                return
            }
            guard self.lifecycle.isOnStage() else {
                self.abortTerminalRecoveryOffStage(ownedBy: recoveryOwner)
                return
            }
            if requiresFullReplacement, self.terminal.status != .stopped {
                await self.terminal.stop(preservingPendingPaste: true)
                guard self.terminalRecoveryOwner == recoveryOwner else { return }
                guard self.lifecycle.lifecycleState == .active else {
                    self.finishTerminalRecovery(ownedBy: recoveryOwner)
                    return
                }
                guard self.lifecycle.isOnStage() else {
                    self.abortTerminalRecoveryOffStage(ownedBy: recoveryOwner)
                    return
                }
            }
            guard self.terminal.status == .stopped else {
                #if DEBUG
                self.abortPendingForegroundRecoveryTrace()
                #endif
                self.finishTerminalRecovery(ownedBy: recoveryOwner)
                return
            }
            guard self.terminalRecoveryOwner == recoveryOwner else { return }
            let replacement = self.lifecycle.makeReplacementTerminal(
                previous: self.terminal,
                replaceForGeneration: { [weak self] next in
                    self?.replaceForGeneration(next)
                })
            #if DEBUG
            self.publishReplacement(replacement)
            #else
            self.lifecycle.terminal = replacement
            #endif
            self.lifecycle.activationRecovery.bind(to: replacement.surfaceID)
            self.finishTerminalRecovery(ownedBy: recoveryOwner)
        }
    }

    private func abortTerminalRecoveryOffStage(ownedBy owner: UUID) {
        guard terminalRecoveryOwner == owner, lifecycle.lifecycleState == .active,
            !lifecycle.isOnStage()
        else { return }
        lifecycle.lifecycleState = .rejoinRequired
        #if DEBUG
        abortPendingForegroundRecoveryTrace()
        #endif
        lifecycle.activationRecovery.clear()
        finishTerminalRecovery(ownedBy: owner)
    }

    func setTerminalViewed(_ viewed: Bool) { lifecycle.setTerminalViewed(viewed) }
    var sizeNotice: TerminalSizeNotice? { lifecycle.sizeNotice }
    var hostColumnCap: Int? { lifecycle.hostColumnCap }
    func takeTerminalSize() { lifecycle.takeTerminalSize() }
    func dismissSizeNotice() { lifecycle.dismissSizeNotice() }
    func sceneDidEnterBackground() { lifecycle.sceneDidEnterBackground() }
    func sceneDidBecomeActive() { lifecycle.sceneDidBecomeActive() }

    func leaveInteractionsForRetention() {
        invalidateAttachLinkOpen()
        attachLinkOpenFailure = nil
        input.cancelPaste()
        input.discardHeldInsertion()
    }

    @discardableResult
    func leave() -> Task<Void, Never> {
        leave(preservingOnStageActivationRecovery: true)
    }

    var hasLeft: Bool { lifecycle.lifecycleState == .left }

    @discardableResult
    func leaveForTerminalHandoff() -> Task<Void, Never> {
        leave(preservingOnStageActivationRecovery: false)
    }

    private func leave(
        preservingOnStageActivationRecovery: Bool
    ) -> Task<Void, Never> {
        guard lifecycle.lifecycleState != .left else {
            input.discardHeldInsertion()
            return lifecycle.lifecycleTask ?? Task {}
        }
        if preservingOnStageActivationRecovery,
            lifecycle.lifecycleState == .active,
            activationRecoveryOwnsOnStageLifecycle,
            terminalRecoveryOwner != nil,
            lifecycle.isOnStage()
        {
            return lifecycle.lifecycleTask ?? Task {}
        }
        #if DEBUG
        abortPendingForegroundRecoveryTrace()
        #endif
        lifecycle.lifecycleState = .left
        terminalRecoveryOwner = nil
        activationRecoveryOwnsOnStageLifecycle = false
        lifecycle.activationRecovery.clear()
        invalidateAttachLinkOpen()
        attachLinkOpenFailure = nil
        linkIndex.clear()
        input.cancelPaste()
        input.discardHeldInsertion()
        // Strongly captured so teardown still ends the Host lease if SwiftUI
        // discards the owner immediately after `onDisappear`.
        return lifecycle.enqueueLifecycleTransition { [self] in
            await terminal.stop()
            linkIndex.clear()
        }
    }

    private func invalidateAttachLinkOpen() {
        attachLinkOpenID &+= 1
        attachLinkOpenTask?.cancel()
        attachLinkOpenTask = nil
    }
}
