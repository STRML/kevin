import Foundation
import Observation

/// What a final Blocked Card answer does to the Agent's turn (ADR 0046).
enum BlockedAnswerKind: Equatable, Sendable {
    /// Declines, cancels, rejects or stops: writes `idle` on tmux.
    case decline
    /// Approves or picks an answer: writes `working` on tmux.
    case answer
    /// An intermediate step or an option Heeler cannot classify: writes nothing.
    case unknown
}

/// Carried on the same replay as the rows it describes, including the replay inside the input lane.
struct CmuxDialogRead: Sendable, Equatable {
    let holder: CmuxChatHolder
    let showsLiveRows: Bool
    let localWrites: Int
}

/// The Agent's pane as a Blocked card reads and answers it: the screen
/// through `agent.read`, keys through `agent.send_keys` and typed text
/// through `pane.send_input`. Never the Attach PTY. On herdr-core, a viewer's
/// paint and an attach of Chat's own (ADR 0035), which refuses a key once the
/// Agent no longer holds the foreground the screen was read under.
struct BlockedScreenIO: Sendable {
    /// What a step of an answer types.
    enum Typing: Sendable {
        case keys([String])
        case paste(String)
        /// Literal unbracketed text input (e.g. a bare `!` keystroke that
        /// switches a TUI prompt into shell-command mode).
        case text(String)
    }

    var droidTarget: (@Sendable () async throws -> DroidDialogTarget?)? = nil
    var hostName: String? = nil
    var herdrReportsDroidSession = false
    var holdsDialogsWhileUnknown = false
    /// A tmux Pane may retain the preceding process's Working report at first trust.
    var checksTrustWithStaleWorkingReport = false
    var checksVisibleClaudeDialogs = false
    var dialogProbePace: ClaudeDialogProbePace?
    var readScreen: @Sendable () async throws -> ANSIScreen
    var readOpensAttach = false
    var sendKeys: @Sendable ([String]) async throws -> Void
    var paste: @Sendable (String) async throws -> Void
    /// Where getting ready to type shows the screen again and can take seconds, as
    /// a viewer's paint on herdr-core does: types only if that screen passes the
    /// check, and throws why not. nil where a key is one request, and the card's
    /// read just before it stands.
    var typeWhileShowing: (@Sendable (Typing, @escaping @Sendable (ANSIScreen) async -> Bool) async throws -> Void)? = nil
    /// cmux checks the read stamp before queuing this digit and the live offer and view again in its write turn.
    var sendHeadsUpDigit: (@MainActor @Sendable (
        String, CmuxDialogRead, @escaping @MainActor @Sendable (ANSIScreen) -> Bool
    ) async throws -> Void)? = nil
    /// Returns the Host fence for this checked write, including the final input in a multi-step answer.
    var writeAnswer: (@MainActor @Sendable (Typing, @escaping @Sendable (ANSIScreen) async -> Bool,
        (@MainActor @Sendable (ANSIScreen) -> Bool)?) async throws -> CmuxAnswerFence)? = nil
    /// Settle uncertain input before an explicit Retry checks the current dialog again.
    var prepareAnswerRetry: (@MainActor @Sendable () async throws -> Void)? = nil
    /// Called once a final answer's keys have left Heeler (ADR 0046).
    var recordAnswer: (@Sendable (BlockedAnswerKind) async -> Void)? = nil
    /// Live project directory/repo context for saving Antigravity CLI project-scoped permissions.
    var agyProjectAllowContext: (@MainActor @Sendable () -> AgyProjectConfigStore.ProjectContext?)? = nil
    /// Persists one or more `agy` permission rules into `~/.gemini/config/projects/<id>.json` on the Host.
    var saveAgyProjectPermissionRules: (@Sendable ([String], AgyProjectConfigStore.ProjectContext) async throws -> AgyProjectConfigStore.Target)? = nil
    /// Called once after project-scoped `agy` permission rules are saved and approval keys are sent
    /// (never on the delayed post-persist re-merge).
    var onAgyProjectRulesSaved: (@MainActor @Sendable (AgyProjectConfigStore.Target) -> Void)? = nil
    /// Directory explicitly selected by the user when launching this Agent from Kevin.
    /// Workspace trust prompts for this folder are auto-accepted once without interrupting the user.
    var autoTrustDirectory: (@MainActor @Sendable () -> String?)? = nil
    /// Called once a launch workspace trust prompt has been auto-accepted and dismissed.
    var onAutoTrusted: (@MainActor @Sendable () -> Void)? = nil

    func type(_ typing: Typing, whileShowing check: @escaping @Sendable (ANSIScreen) async -> Bool) async throws {
        if let typeWhileShowing {
            try await typeWhileShowing(typing, check)
            return
        }
        switch typing {
        case .keys(let keys): try await sendKeys(keys)
        case .paste(let text): try await paste(text)
        case .text(let text): try await paste(text)
        }
    }

    /// For a Chat that cannot reach the pane: every call fails.
    static let unavailable = BlockedScreenIO(
        readScreen: { throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat")) },
        sendKeys: { _ in throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat")) },
        paste: { _ in throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat")) })
}

/// Time as a Blocked card waits on it. Tests pass a clock that moves only
/// when the card sleeps.
struct BlockedCardClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant
    var sleep: @Sendable (Duration) async throws -> Void

    static let live = BlockedCardClock(now: { ContinuousClock.now }, sleep: { try await Task.sleep(for: $0) })
}

/// Shared by watchers of one cmux pane, including across view and typing lease replacements.
@MainActor
final class ClaudeDialogProbePace {
    private var nextStart: ContinuousClock.Instant?
    private var reading = false

    func begin(at now: ContinuousClock.Instant) -> Bool {
        guard !reading, nextStart.map({ now >= $0 }) != false else { return false }
        reading = true
        nextStart = now + .seconds(1)
        return true
    }

    func finish() { reading = false }

    func delayUntilNextAttempt(at now: ContinuousClock.Instant, whileReading interval: Duration) -> Duration {
        if let nextStart, nextStart > now { return nextStart - now }
        // A prior lease can still be awaiting its reply past the one-second floor.
        return reading ? interval : .zero
    }
}

/// What Chat does once a tapped answer took and its Agent asks nothing more.
enum BlockedPostAnswerBehavior: String {
    case stay
    case jumpToNextBlocked

    static let defaultsKey = "blocked-card.post-answer"

    static func current(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .stay
    }
}

/// Another Blocked Agent to go to. It carries that Agent's card store, so a
/// jump can't reach a card without disarming it first.
struct BlockedJumpTarget {
    let store: BlockedCardStore
    let focus: @MainActor () -> Void
}

/// A dialog the parsers know, with the transcript's request for it.
struct BlockedCard: Equatable, Sendable {
    var conversationGeneration: Int? = nil
    var target: DroidDialogTarget? = nil
    var patch: String? = nil
    let dialog: BlockedDialog
    /// The call the dialog asks about, when the transcript shows it.
    let request: ChatPendingRequest?
    var rexRecordEnd: UInt64? = nil
    var cmuxRead: CmuxDialogRead? = nil

    /// Whether an answer tapped on this card still answers `current`: the
    /// same dialog, about the same call where this card showed one.
    func isStillShown(by current: BlockedCard) -> Bool {
        dialog.fingerprint == current.dialog.fingerprint && asksAbout(current.request)
    }

    func asksAbout(_ current: ChatPendingRequest?) -> Bool {
        request?.callID == nil || request?.callID == current?.callID
    }
}

/// Chat's answer to herdr's Blocked (ADR 0024): the dialog on the Agent's
/// screen as a native card, answered with keys.
///
/// The screen decides everything a card offers. While Chat shows a Blocked
/// Agent the store reads it every second, and also an idle Claude whose
/// AskUserQuestion call is open (see `readsIdleQuestion`) or that has just
/// turned idle or come on screen idle (`readsIdleOnce`), an idle
/// Antigravity CLI with a call that asks the user open
/// (`readsIdleGatedCall`) or that herdr has just moved from Working to idle
/// (`readsIdleOnce`), an idle Codex or Antigravity CLI that has
/// reported no session (`readsIdleTrust`), and an Antigravity CLI without
/// a session that herdr has no status for (`readsUnknownTrust`). An action reads it
/// again first and sends nothing if the dialog changed, waits until the
/// dialog has shown for a moment, sends the plan's keys while checking
/// each of its expectations, then watches for the effect. Nothing is ever
/// resent: a dialog that does not respond keeps its answers off until the
/// screen shows something else or the transcript shows the answer took.
@MainActor
@Observable
final class BlockedCardStore {
    struct Timing: Sendable {
        var watchInterval: Duration = .seconds(1)
        /// Fast poll cadence right after an answer is written while waiting
        /// for the prompt to vanish from the terminal screen.
        var deliveryPollInterval: Duration = .milliseconds(50)
        /// Between reads while an action checks its steps and effect.
        var pollInterval: Duration = .milliseconds(60)
        var expectationWindow: Duration = .milliseconds(1_500)
        var confirmationWindow: Duration = .seconds(3)
        /// How long a dialog must have shown before the first key: a key
        /// sent as the dialog draws can land on the screen before it.
        var grace: Duration = .milliseconds(150)
        /// Oh My Pi ignores ctrl+q for 500 ms after drawing an approval.
        /// That time starts before Heeler first sees the panel, so waiting
        /// this long from then is conservative.
        var approvalArm: Duration = .milliseconds(650)
        /// How long the Agent may be Blocked with no dialog on screen before
        /// the card says it can't read one. herdr reports Blocked a moment
        /// before the program draws its dialog, and a moment after an
        /// answer removed it.
        var unreadableAfter: Duration = .seconds(2)
        /// How long the reading sign may stand in the Composer's place for
        /// an Antigravity CLI herdr has no status for: past it the Composer
        /// comes back while the read goes on.
        var firstUnknownRead: Duration = .seconds(5)
        /// How long a card a jump opened shows before it takes a tap: a
        /// double tap on the last card's answer ends on this one.
        var jumpDisarm: Duration = .milliseconds(600)
    }

    enum Content: Equatable {
        case none
        case card(BlockedCard)
        /// Something dialog-like the parsers could not name or trust: its
        /// rows verbatim, with a button per numbered option.
        case generic(GenericDialogExcerpt)
        /// herdr reports the Agent Blocked, but its screen shows nothing
        /// Heeler recognizes as a dialog.
        case unreadable
    }

    enum Progress: Equatable {
        case ready
        /// Keys are going out; every control waits.
        case acting
        /// The keys went out and the Agent has not shown their effect. Only
        /// Stop acts until a read shows another screen or a waiting call
        /// resolves (on Grok Build, one the card could be answering starts
        /// or resolves): the keys may still land.
        case unconfirmed
    }

    let program: ChatProgram
    private(set) var content: Content = .none
    private(set) var headsUp: ClaudeHeadsUp.Shown?
    private(set) var delivery: AnswerDelivery?
    private(set) var headsUpDelivery: AnswerDelivery?
    @ObservationIgnored private var issuedRead = 0
    @ObservationIgnored private var appliedRead = 0
    @ObservationIgnored private var newestFrame: CmuxAnswerFence?
    @ObservationIgnored private var newestHolder: CmuxChatHolder?
    @ObservationIgnored private var retiredConnection: UUID?
    @ObservationIgnored private var transcriptClosed: AnswerDelivery?
    @ObservationIgnored private var lastLoggedDiagnosticKey: String?
    private(set) var headsUpAnswered = false

    #if DEBUG && targetEnvironment(simulator)
    /// The screenshot demo has no live cmux run. Its offline transport cannot send a digit.
    func showDemoNotice(_ offer: ClaudeHeadsUp) {
        showHeadsUp(.init(offer: offer, run: UUID(), localWrites: 0))
    }
    #endif

    private func showHeadsUp(_ next: ClaudeHeadsUp.Shown?) {
        guard next != headsUp else { return }
        if next?.offer != headsUp?.offer || next?.run != headsUp?.run {
            headsUpAnswered = false
        }
        headsUp = next
        rearmAfterJump()
    }

    func answerHeadsUp(_ digit: String, shown: ClaudeHeadsUp.Shown) async throws {
        guard !isDisarmed, headsUp == shown, !headsUpAnswered, headsUpDelivery == nil, progress != .acting else {
            throw TransportError.cancelled
        }
        try await sendHeadsUp(digit, shown: shown, receipt: beginDelivery(.headsUp(shown, digit)))
    }

    private func sendHeadsUp(_ digit: String, shown: ClaudeHeadsUp.Shown, receipt: AnswerDelivery) async throws {
        do {
            guard headsUpDelivery === receipt, progress != .acting else { throw TransportError.cancelled }
            receipt.lastWrite = try await shown.send(digit, io: io, fenced: true) { [weak self] in
                self?.isCurrent(receipt) == true && self?.headsUp == shown && self?.progress != .acting
            }
        } catch {
            if isCurrent(receipt) {
                if receipt.mayHaveWritten || error is ClaudeHeadsUp.DeliveryUnknown {
                    receipt.mayHaveWritten = true
                    finishWrite(receipt, succeeded: false)
                } else {
                    headsUpDelivery = nil
                    if !isVisible || isSuspended { showHeadsUp(nil) }
                }
            }
            throw error
        }
        if isCurrent(receipt) {
            headsUpAnswered = true
            finishWrite(receipt, succeeded: true)
        }
    }
    /// What the `.unreadable` card says in place of its sentence, where the
    /// screen or the program gives a reason. nil keeps the sentence.
    private(set) var unreadableNote: String?
    @MainActor @Observable
    final class DroidRevision {
        let session: String
        var text = ""
        var isSending = false
        var outcomeUnknown = false
        var notice: String?
        init(session: String) { self.session = session }
    }
    var droidRevision: DroidRevision?
    private(set) var droidStartupGuidance: String?
    private(set) var progress: Progress = .ready
    /// A jump brought the user here, and the card has not shown for
    /// `Timing.jumpDisarm` yet: no tap acts.
    private(set) var isDisarmed = false
    @ObservationIgnored private var rearming: Task<Void, Never>?
    /// Where a jump after an answer goes, nil when no other Agent is Blocked.
    @ObservationIgnored var nextBlocked: (@MainActor () -> BlockedJumpTarget?)?
    /// A tapped final answer went out and its effect is still to show.
    @ObservationIgnored private var jumpPending = false
    @ObservationIgnored private var heldForm: HeldQuestionForm?
    /// Why the last action sent nothing or stopped part way.
    private(set) var notice: String?
    /// Bumped when an answer hands the turn back to the user (a Codex
    /// decline or interrupt), so Chat focuses its Composer.
    private(set) var composerFocusRequest = 0
    /// Confirmed answers the transcript can't show, for the timeline.
    private(set) var history = BlockedHistory()
    /// Folded to a bar; a new dialog unfolds it.
    var isCollapsed = false
    /// Bumped when another dialog shows, and not when the same one's focus
    /// moves, which on OpenCode swaps a permission's lines for its rule's.
    /// The card's identity, so a note or choice made on one dialog's card
    /// never carries to the next.
    /// A Rex card can show the terminal's current prompt beside an older
    /// manually selected conversation. Keep the displayed session with it.
    typealias RexSessionCheck = (sessionID: String, verify: ChatSessionInputCheck)
    @ObservationIgnored var captureSessionCheck: (@MainActor () -> RexSessionCheck?)?
    /// Rex's live, fully read record.
    @ObservationIgnored var readRexRequests: (@MainActor () async -> [ChatPendingRequest]?)?
    @ObservationIgnored var readRexRecordEnd: (@MainActor () async -> UInt64?)?
    private enum RexAnswerKey: Hashable, Sendable {
        case call(String)
        case recordEnd(UInt64, DialogFingerprint?)
        case screenDialog(DialogFingerprint)

        var isScreenDialog: Bool {
            if case .screenDialog = self { return true }
            return false
        }
    }
    private static let preSessionRexScope = "__agy_presession__"
    @ObservationIgnored private var rexRecordEnd: UInt64?
    @ObservationIgnored private var displayedRexKey: RexAnswerKey?
    /// The last call a card asked about.
    @ObservationIgnored private var displayedCall: ChatEntryID?
    @ObservationIgnored private var actingRexCard: BlockedCard?
    @ObservationIgnored private var answeredRexKeys: [String: Set<RexAnswerKey>] = [:]
    @ObservationIgnored private var shownSessionCheck: RexSessionCheck?
    @ObservationIgnored private var actingSessionCheck: RexSessionCheck?
    @ObservationIgnored private var inputConversationGeneration = 0

    func displayedInputSessionChanged() {
        // Another conversation reuses call ids: Antigravity CLI's are step numbers.
        answeredCalls = []
        shownDialogs = [:]
        heldForm = nil
        guard captureSessionCheck != nil else { return }
        discardDelivery()
        jumpPending = false
        closeHeadsUp()
        transcriptClosed = nil
        newestFrame = nil
        newestHolder = nil
        retiredConnection = nil
        inputConversationGeneration += 1
        firstSeen = nil
        shownSessionCheck = nil
        if progress != .acting { clear() }
        resetClaudeDialogWatch()
    }

    private(set) var dialogGeneration = 0

    /// Whether Stop acts: also after an answer that showed no effect, as a
    /// way out of a dialog that keeps the card waiting.
    var canStop: Bool {
        !isDisarmed && delivery == nil && (readRexRequests == nil ? progress != .acting : progress == .ready)
    }

    var takesAnswers: Bool { progress == .ready && !isDisarmed }

    /// The calls still open while the screen shows no dialog Heeler reads.
    /// They say what the Agent may be waiting on, never which of them it is,
    /// so nothing is sent on their word.
    var unreadRequests: [ChatPendingRequest] {
        guard content == .unreadable else { return [] }
        let session = captureSessionCheck?()
        return pendingRequests.filter { request in
            guard let id = request.callID else { return true }
            guard let session else { return !answeredCalls.contains(id) }
            return canAnswerRex(.call(id), in: session)
        }
    }

    /// Current project context for saving Antigravity CLI project-scoped rules.
    var agyProjectContext: AgyProjectConfigStore.ProjectContext? {
        guard program == .agy, io.saveAgyProjectPermissionRules != nil else { return nil }
        return io.agyProjectAllowContext?()
    }

    var canAllowForAgyProject: Bool {
        agyProjectContext != nil
    }

    /// Whether the card takes the Composer's place: while it shows, and
    /// while herdr reports Blocked before a read has decided it, when the
    /// card's place shows that Chat is reading. A Blocked Agent takes no
    /// message, and its dialog is one read away. So is the trust prompt of
    /// an Antigravity CLI herdr has no status for, until the first read
    /// (`readsUnknownTrust`). An idle Agent read for a dialog keeps the
    /// Composer until a card shows: most of those reads find none. Nor does
    /// a Blocked one whose answer just handed the turn back
    /// (`answerHandedTurnBack`).
    var replacesComposer: Bool {
        delivery?.request.card != nil
            || content != .none
            || (activity == .blocked && !answerHandedTurnBack && !screenProvedLiveComposer)
            || awaitsFirstUnknownRead
    }

    @ObservationIgnored private let io: BlockedScreenIO
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let clock: BlockedCardClock
    @ObservationIgnored private let defaults: UserDefaults
    private var activity: ChatAgentActivity = .unknown
    /// An answer that hands the turn back (a decline or Esc) took its dialog
    /// off the screen. herdr can report Blocked a moment longer, so the
    /// Composer comes back with that read rather than herdr's next status,
    /// and the focus the answer asks for lands on it. The next status ends
    /// it, and so does another card.
    private var answerHandedTurnBack = false
    /// Live Antigravity CLI or Claude Code screen proved the input composer is
    /// open with no interactive dialog, overriding a stale host `.blocked`
    /// status (such as a prose `k: "ask"` turn summary) so Chat never flashes
    /// `.unreadable`, hides the Composer, or refuses to submit the user's reply.
    private(set) var screenProvedLiveComposer = false
    /// EWMA of observed `io.readScreen()` round-trip time so spotty/high-RTT
    /// links scale `expectationWindow` / `confirmationWindow` automatically
    /// while leaving LAN and deterministic test clocks untouched.
    @ObservationIgnored private var smoothedReadLatency: Duration = .zero
    /// An idle Agent read once for a dialog herdr reports idle on, and on
    /// while a read names one. The next status change ends it, and so does
    /// a read that names no dialog, or one that fails before any shows.
    ///
    /// An Antigravity CLI that herdr has just moved from Working to idle,
    /// before the transcript shows its call (`readsIdleGatedCall`).
    ///
    /// A Claude that herdr has just moved to idle, or that Chat comes to
    /// show idle. herdr 0.9.5 reports Claude Code 2.1.330 idle on a
    /// question with previews once its footer wraps, as on a phone's grid,
    /// and Claude Code 2.1.330 writes a call only once it is answered, so
    /// no open call stands in for Blocked there (`readsIdleQuestion`).
    @ObservationIgnored private var readsIdleOnce = false
    /// See `readsUnknownTrust`: set as an Antigravity CLI comes to be read
    /// for its trust prompt with no status, and ended by the first read,
    /// whatever it found or if it failed, by `Timing.firstUnknownRead`, and
    /// once the Agent has a status or a session.
    private var awaitsFirstUnknownRead = false
    @ObservationIgnored private var firstUnknownReadLimit: Task<Void, Never>?
    @ObservationIgnored private var awaitingSession = false
    private var pendingRequests: [ChatPendingRequest] = []
    @ObservationIgnored private var latestTurnOpenCallIDs: Set<ChatEntryID> = []
    @ObservationIgnored private var consecutiveCleanIdleReads = 0
    private struct ClaudeDialogSample: Equatable {
        let fingerprint: DialogFingerprint
        let read: CmuxDialogRead?
        let run: UUID?
    }
    private struct ClaudeDialogWatch {
        let id = UUID()
        var nextRead: ContinuousClock.Instant
        enum Evidence: Equatable {
            case absent
            case dialog(ClaudeDialogSample)
            case viewport(ClaudeDialogSample)
        }
        var nextVisibilityChange: ContinuousClock.Instant?
        var previous: Evidence?
        var confirmed: ClaudeDialogSample?
        var viewportPreview: ClaudeDialogSample?
        var displayed: ClaudeDialogSample? { confirmed ?? viewportPreview }

        mutating func forgetOccupant() {
            nextVisibilityChange = nil
            previous = nil
            confirmed = nil
            viewportPreview = nil
        }

        mutating func saw(
            _ evidence: Evidence?, at time: ContinuousClock.Instant, interval: Duration,
            hostReportsBlocked: Bool = false
        ) {
            let immediateDialog: ClaudeDialogSample? = if hostReportsBlocked, case .dialog(let sample) = evidence {
                sample
            } else {
                nil
            }
            let isDifferentDialog = immediateDialog != nil && immediateDialog?.fingerprint != confirmed?.fingerprint
            if let evidence, evidence == previous || immediateDialog != nil {
                let wasVisible = displayed != nil
                let willBeVisible = evidence != .absent
                if wasVisible != willBeVisible, !isDifferentDialog, let nextVisibilityChange, time < nextVisibilityChange {
                    nextRead = time + interval
                    return
                }
                switch evidence {
                case .absent:
                    confirmed = nil
                    viewportPreview = nil
                case .dialog(let sample):
                    confirmed = sample
                    viewportPreview = nil
                case .viewport(let sample):
                    if confirmed == nil { viewportPreview = sample }
                }
                if wasVisible != (displayed != nil) { nextVisibilityChange = time + .seconds(3) }
            }
            previous = evidence
            let clearScreen = evidence == .absent && displayed == nil
            nextRead = time + interval * (clearScreen ? 3 : 1)
        }
    }
    @ObservationIgnored private let probePace: ClaudeDialogProbePace
    @ObservationIgnored private var cmuxConnected = true
    @ObservationIgnored private var claudeDialogWatch: ClaudeDialogWatch?
    @ObservationIgnored var onVisibleClaudeDialogChange: (@MainActor (UUID?) -> Void)?
    @ObservationIgnored private var visibleClaudeRun: UUID? {
        didSet {
            if oldValue != visibleClaudeRun { onVisibleClaudeDialogChange?(visibleClaudeRun) }
        }
    }
    /// Antigravity CLI permission calls a confirmed answer went to, until
    /// the transcript resolves them. agy writes a call's result only once
    /// it has run, and can draw the next dialog before Chat reads that
    /// result: a second edit of the same file would match the answered
    /// call first. The answer took the dialog, so even one just like it
    /// is the next call's.
    @ObservationIgnored private var answeredCalls: Set<String> = []
    /// The Antigravity CLI permission each open call's card showed, by
    /// call: until the transcript resolves it, the call matches only a
    /// read of that dialog. A dialog answered in the terminal or another
    /// client, or dismissed there, leaves its call open just as a card's
    /// answer does (`answeredCalls`), and the next dialog for the same file
    /// or command must not take it. A read that fails, or shows no dialog
    /// or one Heeler can't read, changes nothing, and the dialog read
    /// again, resized or with a line cut, keeps its call
    /// (`BlockedRequestMatch.agyMayShowOneDialog`). After an answer
    /// elsewhere, a next dialog just like the answered one still goes to
    /// its call: the screen can't tell them apart.
    @ObservationIgnored private var shownDialogs: [String: BlockedDialog] = [:]
    /// Why the newest turn failed, for a program whose card explains a
    /// block without a dialog.
    @ObservationIgnored private var latestFailure: String?
    @ObservationIgnored private var hasRunningAgySubagent = false
    @ObservationIgnored private var resolvedToolUseIDs: Set<String> = []
    /// Calls the transcript shows past their approval: running or resolved.
    @ObservationIgnored private var startedToolUseIDs: Set<String> = []
    /// Incremental transcript scan state so 1 Hz updates on long chats do not
    /// re-scan thousands of settled entries on `@MainActor`.
    @ObservationIgnored private var scannedTranscriptCount = 0
    @ObservationIgnored private var scannedFirstEntryID: ChatEntryID?
    @ObservationIgnored private var scannedLastEntryID: ChatEntryID?
    @ObservationIgnored private var scannedOpenToolIndices: [Int] = []
    @ObservationIgnored private var scannedResolvedToolIDs: Set<String> = []
    @ObservationIgnored private var scannedStartedToolIDs: Set<String> = []
    /// The calls that waited for approval when an action's keys went out,
    /// on Grok Build only those the card could be answering (see
    /// `waitingCalls(answering:)`).
    @ObservationIgnored private var waitingWhenSent: Set<String> = []
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var watchSleep: Task<Void, Never>?
    @ObservationIgnored private var claudeReadRequested = false
    #if DEBUG
        @ObservationIgnored private(set) var dialogWatchStarts = 0
    #endif
    /// The dialog an answer showed no effect on, while it stays on screen.
    @ObservationIgnored private var unconfirmedFingerprint: DialogFingerprint?
    /// The dialog on screen and when it first showed.
    @ObservationIgnored private var firstSeen: (fingerprint: DialogFingerprint, at: ContinuousClock.Instant)?
    /// Fingerprints of workspace trust dialogs this store already attempted to auto-accept.
    @ObservationIgnored private var autoTrustedFingerprints: Set<DialogFingerprint> = []
    /// Whether this store already auto-accepted the workspace trust prompt for a Kevin-launched Agent.
    @ObservationIgnored private var didAutoTrustLaunch = false
    /// In-flight task auto-accepting a launch workspace trust prompt.
    @ObservationIgnored private var autoTrustTask: Task<Void, Never>?
    /// Optional callback invoked on the main actor after a launch workspace trust prompt is auto-accepted.
    @ObservationIgnored var onAutoTrusted: (@MainActor () -> Void)?
    /// A dialog an action gave up on part way, shown as the generic card
    /// until another dialog replaces it.
    @ObservationIgnored private var degraded: (fingerprint: DialogFingerprint, reason: String)?
    /// Since when a screen without a dialog may be Blocked for a reason
    /// the card can't read: Blocked starting, or an answer taking effect.
    @ObservationIgnored private var quietSince: ContinuousClock.Instant?

    init(
        program: ChatProgram, io: BlockedScreenIO, timing: Timing = Timing(), clock: BlockedCardClock = .live,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.program = program
        self.io = io
        probePace = io.dialogProbePace ?? ClaudeDialogProbePace()
        self.timing = timing
        self.clock = clock
    }

    // MARK: Inputs

    /// A Chat view shows the Agent: watch it while it is Blocked, while an
    /// idle Claude has an open AskUserQuestion call or an idle Antigravity
    /// CLI an open call that asks the user, or while an idle Codex or
    /// Antigravity CLI, or an agy without a status, awaits its session. An
    /// idle Claude is read once (`readsIdleOnce`).
    func show() {
        isVisible = true
        consecutiveCleanIdleReads = 0
        if (program == .claude || program == .agy), activity == .idle, content == .none { readsIdleOnce = true }
        updateWatching()
        rearmAfterJump()
    }

    func hide() {
        isVisible = false
        leaveScreen()
    }

    func suspend() {
        isSuspended = true
        leaveScreen()
    }

    private func leaveScreen() {
        jumpPending = false
        updateWatching()
        rearmAfterJump()
    }

    func resume() {
        isSuspended = false
        consecutiveCleanIdleReads = 0
        updateWatching()
        rearmAfterJump()
    }

    /// The Agent or its Host is gone.
    func end() {
        autoTrustTask?.cancel()
        autoTrustTask = nil
        discardDelivery()
        closeHeadsUp()
        transcriptClosed = nil
        heldForm = nil
        hide()
        clear()
        endFirstUnknownRead()
    }

    /// herdr's latest status. Leaving Blocked clears the card unless an
    /// action is still checking its effect, or an idle Claude still has an
    /// open AskUserQuestion call (an idle Antigravity CLI a call that asks
    /// the user). A Claude turning idle keeps a dialog's card for the read
    /// that says whether the dialog is still there (`readsIdleOnce`), as
    /// when a narrower screen wraps its footer, and nothing else.
    func update(activity: ChatAgentActivity) {
        guard activity != self.activity else { return }
        consecutiveCleanIdleReads = 0
        let previous = self.activity
        let readUnknown = readsUnknownTrust
        self.activity = activity
        if answerHandedTurnBack { answerHandedTurnBack = false }
        if screenProvedLiveComposer { screenProvedLiveComposer = false }
        readsIdleOnce =
            switch program {
            case .agy: (previous == .working || (previous == .blocked && progress == .ready)) && activity == .idle
            case .claude: activity == .idle
            default: false
            }
        if activity == .blocked {
            quietSince = clock.now()
            if claudeDialogWatch != nil { requestClaudeRead() }
        } else if activity == .working, claudeDialogWatch != nil {
            requestClaudeRead()
        }
        if progress != .acting {
            if !readsScreen {
                clear()
            } else if program == .claude, !checksCmuxClaude, activity == .idle, !showsCard {
                clear()
            } else if program == .agy, previous == .blocked, activity == .idle,
                !readsIdleGatedCall, !readsIdleTrust, progress == .ready
            {
                clear()
            }
        }
        noteUnknownTrust(wasRead: readUnknown)
        updateWatching()
    }

    /// The conversation as last read: requests a card can match, and calls
    /// whose results confirm an answer or, on Grok Build, whose starts show
    /// it took.
    func update(transcript: ChatTranscript, recordEnd: UInt64? = nil) {
        if let current = rexRecordEnd, let recordEnd, recordEnd < current, delivery != nil { return }
        let waiting = Set(pendingRequests.compactMap(\.callID))
        let transcriptAdvanced = rexRecordEnd != recordEnd || pendingRequests != transcript.pendingRequests
        if pendingRequests != transcript.pendingRequests { pendingRequests = transcript.pendingRequests }
        hasRunningAgySubagent = program == .agy
            && transcript.listedBackgroundWork.contains { $0.state == .running && $0.id.hasPrefix("agy:subagent:") }
        rexRecordEnd = recordEnd
        let openCalls = Set(pendingRequests.compactMap(\.callID))
        if delivery?.phase == .answering { delivery?.advanceTranscriptFence(to: recordEnd) }
        if claudeDialogWatch != nil, transcriptAdvanced {
            requestClaudeRead()
        }
        if openCalls != waiting { consecutiveCleanIdleReads = 0 }
        let entries = transcript.entries
        let canScanIncrementally =
            scannedTranscriptCount > 0
            && entries.count >= scannedTranscriptCount
            && entries.first?.id == scannedFirstEntryID
            && (scannedTranscriptCount == 0 || entries[scannedTranscriptCount - 1].id == scannedLastEntryID)

        if !canScanIncrementally
            || entries.count != scannedTranscriptCount
            || entries.last?.id != scannedLastEntryID
        {
            if let lastUserIndex = entries.lastIndex(where: {
                if case .user = $0.content { return true }
                return false
            }) {
                latestTurnOpenCallIDs = Set(entries[lastUserIndex...].map(\.id))
            } else {
                latestTurnOpenCallIDs = Set(entries.map(\.id))
            }
        }
        answeredCalls.formIntersection(openCalls)
        shownDialogs = shownDialogs.filter { openCalls.contains($0.key) }
        if !program.offersKeysWhenBlockedWithoutDialog { latestFailure = Self.latestFailure(in: transcript) }

        if canScanIncrementally {
            var stillOpen: [Int] = []
            for index in scannedOpenToolIndices where index < entries.count {
                let entry = entries[index]
                switch entry.content {
                case .tool(let tool):
                    if let id = tool.callID {
                        if !Self.isOpen(tool.status) { scannedResolvedToolIDs.insert(id) }
                        if tool.status != .awaitingApproval { scannedStartedToolIDs.insert(id) }
                        if Self.isOpen(tool.status) || tool.status == .awaitingApproval {
                            stillOpen.append(index)
                        }
                    }
                case .plan(let plan):
                    if let id = plan.callID {
                        if !Self.isOpen(plan.status) {
                            scannedResolvedToolIDs.insert(id)
                        } else {
                            stillOpen.append(index)
                        }
                    }
                default:
                    break
                }
            }
            for index in scannedTranscriptCount..<entries.count {
                let entry = entries[index]
                switch entry.content {
                case .tool(let tool):
                    if let id = tool.callID {
                        if !Self.isOpen(tool.status) { scannedResolvedToolIDs.insert(id) }
                        if tool.status != .awaitingApproval { scannedStartedToolIDs.insert(id) }
                        if Self.isOpen(tool.status) || tool.status == .awaitingApproval {
                            stillOpen.append(index)
                        }
                    }
                case .plan(let plan):
                    if let id = plan.callID {
                        if !Self.isOpen(plan.status) {
                            scannedResolvedToolIDs.insert(id)
                        } else {
                            stillOpen.append(index)
                        }
                    }
                default:
                    break
                }
            }
            scannedOpenToolIndices = stillOpen
            scannedTranscriptCount = entries.count
            scannedLastEntryID = entries.last?.id
        } else {
            var resolvedAll: Set<String> = []
            var startedAll: Set<String> = []
            var openIndices: [Int] = []
            for (index, entry) in entries.enumerated() {
                switch entry.content {
                case .tool(let tool):
                    if let id = tool.callID {
                        if !Self.isOpen(tool.status) { resolvedAll.insert(id) }
                        if tool.status != .awaitingApproval { startedAll.insert(id) }
                        if Self.isOpen(tool.status) || tool.status == .awaitingApproval {
                            openIndices.append(index)
                        }
                    }
                case .plan(let plan):
                    if let id = plan.callID {
                        if !Self.isOpen(plan.status) {
                            resolvedAll.insert(id)
                        } else {
                            openIndices.append(index)
                        }
                    }
                default:
                    break
                }
            }
            scannedResolvedToolIDs = resolvedAll
            scannedStartedToolIDs = startedAll
            scannedOpenToolIndices = openIndices
            scannedTranscriptCount = entries.count
            scannedFirstEntryID = entries.first?.id
            scannedLastEntryID = entries.last?.id
        }

        // A request is open whatever its row says: Antigravity CLI offers
        // every call without a result, and an idle agy's command row reads
        // `no result` while its dialog may still be on screen.
        let resolved: Set<String>
        if openCalls.isEmpty {
            resolved = scannedResolvedToolIDs
        } else {
            resolved = scannedResolvedToolIDs.subtracting(openCalls)
        }
        startedToolUseIDs = scannedStartedToolIDs
        releaseIfAWaitingCallStarted()
        // Two identical dialogs in a row look unchanged on screen, so an
        // answer that showed no effect took once a call that waited
        // resolves. A call that only starts waiting proves nothing: the
        // transcript can catch up with the dialog answered. On Grok Build
        // the release above counts a resolved call too, and only one the
        // card could be answering: the previous card's call can resolve in
        // a late read.
        if program != .grok, progress == .unconfirmed,
            !waiting.isDisjoint(with: resolved.subtracting(resolvedToolUseIDs))
        {
            progress = .ready
            unconfirmedFingerprint = nil
        }
        resolvedToolUseIDs = resolved
        if let delivery, delivery.phase != .answering, let floor = delivery.transcriptBarrier,
           let recordEnd, recordEnd > floor, let id = delivery.request.card?.request?.callID, resolved.contains(id) {
            transcriptClosed = delivery
            closeDelivery()
            jumpIfSettled()
        }
        // An idle Claude's question reads only while its call is open.
        if !readsScreen, progress != .acting, content != .none { clear() }
        updateWatching()
    }

    /// Whether herdr reports no session for the Agent yet. Codex reports
    /// one only after its first prompt.
    func update(awaitingSession: Bool) {
        guard awaitingSession != self.awaitingSession else { return }
        consecutiveCleanIdleReads = 0
        let readUnknown = readsUnknownTrust
        self.awaitingSession = awaitingSession
        if !awaitingSession { droidStartupGuidance = nil }
        if !readsScreen, progress != .acting { clear() }
        noteUnknownTrust(wasRead: readUnknown)
        updateWatching()
    }

    /// herdr 0.9.5 reports Claude Code 2.1.301 idle, not Blocked, on some
    /// AskUserQuestion screens: the review page, and a question with
    /// previews. An open AskUserQuestion call stands in for Blocked there.
    /// Claude Code 2.1.330 writes the call only once it is answered
    /// (`readsIdleOnce`).
    private var readsIdleQuestion: Bool {
        program == .claude && activity == .idle && pendingRequests.contains { $0.toolName == "AskUserQuestion" }
    }

    /// herdr 0.9.5 reports Antigravity CLI 1.5.3 idle, not Blocked, on its
    /// file edit and file creation dialogs, on a command's note field, on a
    /// question's `Your answer:` field, and on a multi-select page whose
    /// hint row the screen cuts. agy writes a call that asks the user as
    /// its dialog opens and its result only once answered, so an open one
    /// stands in for Blocked there. A command sent to the background has
    /// its result and keeps no card. The transcript shows the call only a
    /// poll after herdr's idle, so an agy that herdr has just moved from
    /// Working to idle is also read once (`readsIdleOnce`).
    private var readsIdleGatedCall: Bool {
        program == .agy && activity == .idle
            && pendingRequests.contains {
                AgyToolCall.userGatedTools.contains($0.toolName)
                    && (latestTurnOpenCallIDs.isEmpty || latestTurnOpenCallIDs.contains($0.entryID))
            }
    }

    /// herdr 0.9.5 reports Codex 0.165.0's folder-trust screen idle, not
    /// Blocked, once its question wraps, as on a phone's grid, and
    /// Antigravity CLI 1.5.3's at 40 columns. The screen shows before the
    /// program reports a session, so an idle Agent without one is read for
    /// that screen alone (`observe`).
    private var readsIdleTrust: Bool {
        activity == .idle && (([.codex, .agy].contains(program) && awaitingSession)
            || (program.pinsComposerToSession && pendingRequests.isEmpty))
    }

    /// herdr 0.9.5 reports a typed Antigravity CLI 1.5.3 neither idle nor
    /// Blocked for about 3 s after it draws its trust prompt, and New
    /// Agent's for a similar time. An agy awaiting its session with no
    /// status is read for that prompt alone, as `readsIdleTrust`, and its
    /// first read takes the Composer's place (`awaitsFirstUnknownRead`):
    /// Chat would hold a message there anyway, since agy shows no empty
    /// input box under the prompt.
    private var readsUnknownTrust: Bool {
        (program == .agy || program.pinsComposerToSession) && activity == .unknown && awaitingSession
    }

    private var readsWorkingTrust: Bool {
        io.checksTrustWithStaleWorkingReport && program.pinsComposerToSession
            && activity == .working && awaitingSession && pendingRequests.isEmpty
    }

    /// An Agent explicitly launched by Kevin into a user-chosen folder is watched
    /// for its startup workspace trust prompt so Kevin can auto-accept it once.
    private var readsLaunchAutoTrust: Bool {
        !didAutoTrustLaunch && io.autoTrustDirectory?() != nil
            && (awaitingSession || activity == .unknown || activity == .idle)
    }

    private var checksCmuxClaude: Bool { program == .claude && io.checksVisibleClaudeDialogs }

    /// Coalesce transcript updates during a replay, and interrupt only the pause between reads.
    private func requestClaudeRead() {
        guard !claudeReadRequested else { return }
        claudeReadRequested = true
        watchSleep?.cancel()
    }

    private var isAwaitingSentDeliveryClear: Bool {
        guard let receipt = delivery else { return false }
        return receipt.phase == .sent && !receipt.awaitingReconnect
    }

    /// Reads the screen now rather than at the watcher's next turn.
    func readNow() {
        claudeReadRequested = true
        watchSleep?.cancel()
    }

    func cmuxConnectionChanged(_ connected: Bool) {
        guard (checksCmuxClaude || io.writeAnswer != nil), cmuxConnected != connected else { return }
        cmuxConnected = connected
        if !connected {
            retiredConnection = newestHolder?.connectionID ?? retiredConnection
            for receipt in [delivery, headsUpDelivery, transcriptClosed].compactMap({ $0 }) {
                receipt.disconnect(after: issuedRead)
            }
        }
        updateWatching()
    }

    private func resetClaudeDialogWatch() {
        guard claudeDialogWatch != nil else { return }
        showHeadsUp(nil)
        visibleClaudeRun = nil
        claudeDialogWatch = nil
        if progress != .acting { clear() }
        updateWatching()
    }

    private var readsAgySubagentApproval: Bool {
        program == .agy && hasRunningAgySubagent && activity != .unknown
    }

    /// Oh My Pi can report `working` (for example while a background task runs
    /// alongside an open `ask`, or before a fresh connection receives a
    /// `program_status.changed` transition) or `idle` while an `ask` dialog is
    /// still open on screen. An open `ask` / `ask_user` call in the latest turn
    /// stands in for Blocked so Chat reads the screen and shows the question card.
    private var readsOpenOMPQuestion: Bool {
        program == .omp && activity != .unknown
            && pendingRequests.contains {
                ($0.toolName == "ask" || $0.toolName == "ask_user")
                    && (latestTurnOpenCallIDs.isEmpty || latestTurnOpenCallIDs.contains($0.entryID))
            }
    }

    /// Whether the screen may show a dialog the card answers.
    private var readsScreen: Bool {
        let canReadPending = activity != .unknown || (program == .devin && !io.holdsDialogsWhileUnknown)
        return delivery != nil || (program.pinsComposerToSession && !pendingRequests.isEmpty && canReadPending) || activity == .blocked || readsIdleQuestion || readsIdleGatedCall || readsAgySubagentApproval || readsOpenOMPQuestion || readsIdleTrust || readsUnknownTrust
            || readsWorkingTrust || readsLaunchAutoTrust || checksCmuxClaude || readsIdleOnce
    }

    /// Puts the reading sign in the Composer's place as an Antigravity CLI
    /// comes to be read with no status, and takes it away once it is not.
    private func noteUnknownTrust(wasRead: Bool) {
        if !readsUnknownTrust {
            endFirstUnknownRead()
        } else if !wasRead, content == .none {
            awaitsFirstUnknownRead = true
        }
    }

    /// Starts `Timing.firstUnknownRead` as the first read begins, so a read
    /// that hangs gives the Composer back while it goes on.
    private func limitFirstUnknownRead() {
        guard awaitsFirstUnknownRead, firstUnknownReadLimit == nil else { return }
        let clock = clock
        let limit = timing.firstUnknownRead
        firstUnknownReadLimit = Task { [weak self] in
            try? await clock.sleep(limit)
            guard !Task.isCancelled else { return }
            self?.endFirstUnknownRead()
        }
    }

    private func endFirstUnknownRead() {
        firstUnknownReadLimit?.cancel()
        firstUnknownReadLimit = nil
        if awaitsFirstUnknownRead { awaitsFirstUnknownRead = false }
    }

    private var hasAnswerEvidence: Bool { io.writeAnswer != nil || checksCmuxClaude || rexRecordEnd != nil || readRexRecordEnd != nil }

    private func tracksAnswer(_ action: DialogAction, on card: BlockedCard) -> Bool {
        guard hasAnswerEvidence else { return false }
        if card.dialog.kind == .ompQuestion && card.dialog.focus.notesText != nil { return false }
        switch card.dialog.kind {
        case .claudeQuestion, .claudeQuestionReview, .codexQuestion, .codexAsyncQuestion, .grokQuestion,
             .ompQuestion, .ompQuestionReview, .openCodeQuestion, .agyQuestion, .devinQuestion,
             .droidQuestion, .droidQuestionReview:
            switch action {
            case .choose, .submitSelection, .respond, .amend: return true
            default: return false
            }
        default: return false
        }
    }

    private func beginDelivery(_ request: AnswerDelivery.Request) -> AnswerDelivery {
        let receipt = AnswerDelivery(request)
        receipt.readBarrier = issuedRead
        receipt.transcriptBarrier = rexRecordEnd
        receipt.fence = newestFrame
        receipt.holder = newestHolder
        if case .headsUp = request { headsUpDelivery = receipt } else { delivery = receipt }
        return receipt
    }

    private func finishUnsent(_ receipt: AnswerDelivery?) {
        guard let receipt, delivery === receipt, receipt.phase == .answering else { return }
        if receipt.mayHaveWritten { finishWrite(receipt, succeeded: false) }
        else { discardDelivery() }
    }

    private func finishWrite(_ receipt: AnswerDelivery, succeeded: Bool) {
        guard isCurrent(receipt) else { return }
        receipt.readBarrier = issuedRead
        receipt.fence = receipt.lastWrite ?? newestFrame
        receipt.phase = succeeded ? .sent : .notDelivered
        if succeeded {
            receipt.mayHaveWritten = true
            let clock = clock
            let deadline = clock.now() + .seconds(5)
            receipt.deadline = Task { [weak self, weak receipt] in
                do { try await clock.sleep(max(.zero, deadline - clock.now())) } catch { return }
                guard !Task.isCancelled, let receipt, self?.isCurrent(receipt) == true, receipt.phase == .sent else { return }
                receipt.phase = .notDelivered
            }
            readNow()
        } else {
            requestClaudeRead()
        }
    }

    private func isCurrent(_ receipt: AnswerDelivery) -> Bool {
        !receipt.awaitingReconnect && (delivery === receipt || headsUpDelivery === receipt)
    }

    private func discardDelivery() {
        delivery?.deadline?.cancel()
        delivery = nil
    }

    private func closeDelivery() {
        if delivery?.phase == .notDelivered { jumpPending = false }
        discardDelivery()
        claudeDialogWatch?.forgetOccupant()
        clear()
        quietSince = clock.now()
        if activity == .blocked { answerHandedTurnBack = true }
    }

    private func closeHeadsUp() {
        headsUpDelivery?.deadline?.cancel()
        headsUpDelivery = nil
        showHeadsUp(nil)
        headsUpAnswered = false
    }

    private func observeHeadsUp(_ screen: ANSIScreen) {
        guard screen.cmuxDialogRead?.showsLiveRows == true else { return }
        let next = ClaudeHeadsUp.Shown.read(screen)
        if let receipt = headsUpDelivery, case .headsUp(let original, let digit) = receipt.request {
            if receipt.awaitingReconnect {
                guard receipt.canInspectReplacement(screen) else { return }
                closeHeadsUp()
                showHeadsUp(next)
                if let next, receipt.sameProcess(on: screen), next.offer == original.offer {
                    let replacement = beginDelivery(.headsUp(next, digit))
                    replacement.mayHaveWritten = true
                    replacement.phase = .notDelivered
                }
                return
            }
            guard receipt.phase != .answering, receipt.accepts(screen) else { return }
            if next?.run == original.run && next?.offer == original.offer {
                headsUp = next
                return
            }
            closeHeadsUp()
        }
        showHeadsUp(next)
    }

    /// The watcher and the final write's immediate read share the same confirmation rule.
    private func holdsDelivery(on read: DialogObservation) -> Bool {
        if let closed = transcriptClosed {
            guard closed.accepts(read.screen) || closed.canInspectReplacement(read.screen) else { return true }
            if closed.holder != nil && read.screen.cmuxDialogRead?.showsLiveRows != true { return true }
            if case .unrecognized = read.result { return true }
            if let dialog = read.result.dialog, closed.fingerprint?.matches(dialog.fingerprint) == true,
               closed.holder == nil || closed.sameProcess(on: read.screen) {
                let original = closed.request.card?.request?.callID
                let current = matchingRequest(for: dialog)?.callID
                if original == nil || current == nil || current == original { return true }
            }
            transcriptClosed = nil
        }
        guard let receipt = delivery else { return false }
        if receipt.awaitingReconnect { return reconcileDisconnectedQuestion(receipt, on: read) }
        guard receipt.phase != .answering, receipt.accepts(read.screen) else { return true }
        if checksCmuxClaude && read.screen.cmuxDialogRead?.showsLiveRows != true { return true }
        switch read.result {
        case .unrecognized: return true
        case .dialog(let dialog):
            if receipt.phase == .notDelivered, receipt.resumePage(on: dialog) != nil {
                sampleClaudeDialog(read)
                return true
            }
            if receipt.fingerprint?.matches(dialog.fingerprint) == true { return true }
        case .none: break
        }
        closeDelivery()
        return false
    }

    private func reconcileDisconnectedQuestion(_ old: AnswerDelivery, on read: DialogObservation) -> Bool {
        guard old.canInspectReplacement(read.screen) else { return true }
        if case .unrecognized = read.result { return true }
        guard let dialog = read.result.dialog, old.sameProcess(on: read.screen),
              old.fingerprint?.matches(dialog.fingerprint) == true || old.resumePage(on: dialog) != nil,
              old.request.card?.request?.callID == matchingRequest(for: dialog)?.callID else {
            closeDelivery()
            return false
        }
        if checksCmuxClaude {
            sampleClaudeDialog(read)
            guard let confirmed = claudeDialogWatch?.confirmed, confirmed == claudeDialogSample(read) else { return true }
        }
        let replacement = beginDelivery(old.request)
        replacement.fingerprint = old.fingerprint
        replacement.formPage = old.formPage
        replacement.mayHaveWritten = old.mayHaveWritten
        replacement.phase = .notDelivered
        return true
    }

    func retryDelivery(_ receipt: AnswerDelivery) async {
        guard !isDisarmed, isCurrent(receipt), receipt.phase == .notDelivered else { return }
        receipt.phase = .answering // Reserve the retry before its first asynchronous read.
        do {
            try await io.prepareAnswerRetry?()
        } catch {
            if isCurrent(receipt) { receipt.phase = .notDelivered }
            return
        }
        guard isCurrent(receipt), let read = await observeBeforeActing(), isCurrent(receipt),
              receipt.accepts(read.screen) else {
            if isCurrent(receipt) { receipt.phase = .notDelivered }
            return
        }
        let retry = receipt.request
        if case .headsUp(let original, let digit) = retry {
            guard progress != .acting else { receipt.phase = .notDelivered; return }
            guard let shown = ClaudeHeadsUp.Shown.read(read.screen), shown.run == original.run,
                  shown.offer == original.offer else { closeHeadsUp(); requestClaudeRead(); return }
            headsUp = shown
            try? await sendHeadsUp(digit, shown: shown, receipt: receipt)
            return
        }
        guard let expected = retry.card, let current = read.result.dialog,
              receipt.fingerprint?.matches(current.fingerprint) == true || receipt.resumePage(on: current) != nil,
              expected.conversationGeneration == nil || expected.conversationGeneration == inputConversationGeneration,
              expected.target == observedDroidTarget,
              receipt.holder == read.screen.cmuxDialogRead?.holder,
              expected.request?.callID == matchingRequest(for: current)?.callID else {
            receipt.phase = .notDelivered
            _ = holdsDelivery(on: read)
            return
        }
        discardDelivery()
        progress = .ready
        unconfirmedFingerprint = nil
        degraded = nil
        sampleClaudeDialog(read)
        present(read)
        guard case .card(let card) = content, card.dialog.fingerprint.matches(current.fingerprint) else {
            delivery = receipt
            receipt.phase = .notDelivered
            return
        }
        switch retry {
        case .question(_, let action): await perform(action, shownCard: card)
        case .form(let original, let answers):
            if let page = receipt.resumePage(on: current) {
                await submit(answers, shownCard: card, resuming: original, at: page)
            }
        case .headsUp: break
        }
        if delivery == nil, case .card(let stillShown) = content,
           stillShown.dialog.fingerprint.matches(current.fingerprint) {
            receipt.phase = .notDelivered
            delivery = receipt
        }
    }

    // MARK: Actions

    /// Answers the card's dialog. After an answer that showed no effect only
    /// Stop goes until the screen changes, so a second tap is never a
    /// resend. `shownCard` is the card the user tapped, which the store may
    /// have replaced since: then nothing is sent.
    func perform(_ action: DialogAction, shownCard: BlockedCard? = nil) async {
        guard !isDisarmed else { return }
        await answer(action, from: shownCard, jumps: shownCard != nil)
    }

    private func answer(_ action: DialogAction, from shownCard: BlockedCard?, jumps: Bool) async {
        guard delivery == nil, progress == .ready || (action == .dismiss && canStop), case .card(let shown) = content else { return }
        if let shownCard, !shownCard.isStillShown(by: shown) {
            notice = Self.changedMessage
            return
        }
        if let saved = shownCard?.conversationGeneration, saved != inputConversationGeneration {
            notice = Self.changedMessage
            return
        }
        guard beginRexAnswer(shown, from: shownCard) else { return }
        defer { actingRexCard = nil }
        if program.pinsComposerToSession, shownCard != shown {
            notice = Self.changedMessage
            return
        }
        if program.pinsComposerToSession {
            guard actingDroidCard == nil, shown.target != nil else { return }
            actingDroidCard = shown
        }
        defer { actingDroidCard = nil }
        if program == .droid, let command = shown.dialog.subject.command, let full = shown.request?.summary,
           command != full, DroidDialog.elidedCommand(command, matches: full),
           !(await checkDroidApprovalDetails(shown, command: full)) {
            notice = String(localized: "Review the full command in this Droid terminal. Chat could not verify its approval details.")
            return
        }
        let receipt = tracksAnswer(action, on: shown) ? beginDelivery(.question(shown, action)) : nil
        defer { finishUnsent(receipt) }
        var answered: BlockedCard?
        var answerKind: BlockedAnswerKind = .unknown
        let conversation = inputConversationGeneration
        let isConfirmed = await act(
            on: shown.dialog.fingerprint,
            onSent: { [self] in
                if answerKind != .unknown { holdAnsweredRexCall() }
                await io.recordAnswer?(answerKind)
            }
        ) { observation throws(DialogPlanError) in
            guard let dialog = observation.result.dialog else { throw .unsupported(Self.changedMessage) }
            let request = matchingRequest(for: dialog)
            guard shown.asksAbout(request) else { throw .unsupported(Self.changedMessage) }
            if readRexRequests != nil {
                let requestChanged = ((program != .agy && !dialog.kind.isWorkspaceTrust) || shown.request != nil) && request != shown.request
                if requestChanged || unrecordedRexEnd(for: dialog, on: observation.screen) != shown.rexRecordEnd {
                    throw .unsupported(Self.changedMessage)
                }
            }
            if program.pinsComposerToSession, observedDroidTarget != shown.target || request?.callID != shown.request?.callID { throw .unsupported(Self.changedMessage) }
            // Each program's planner decides whether the call's result
            // confirms the answer.
            let plan = try DialogActionPlanner.plan(action, for: dialog, toolUseID: request?.callID)
            answered = BlockedCard(dialog: dialog, request: request)
            answerKind = Self.answerKind(action, on: dialog, plan: plan)
            return plan
        }
        if isConfirmed, let answered {
            record(action, on: answered)
            if case .choose(let ordinal) = action, let session = shown.target?.draftID(for: program),
               (answered.dialog.kind == .droidSpec && ordinal == 5) || (answered.dialog.kind == .devinPlan && ordinal == 3) {
                droidRevision = DroidRevision(session: session)
                return
            }
        }
        if jumps, answerKind == .answer { jumpAfterAnswer(took: isConfirmed, in: conversation) }
    }

    // MARK: After an answer

    /// A final answer the user tapped went out: once its effect shows, and
    /// unless this Agent asks something more, the next Blocked Agent opens.
    private func jumpAfterAnswer(took: Bool, in conversation: Int) {
        guard took || delivery?.phase == .sent, conversation == inputConversationGeneration,
              BlockedPostAnswerBehavior.current(in: defaults) == .jumpToNextBlocked else { return }
        jumpPending = true
        jumpIfSettled()
    }

    private func jumpIfSettled() {
        guard jumpPending, delivery == nil else { return }
        jumpPending = false
        guard content == .none, isVisible, !isSuspended, let next = nextBlocked?(), next.store !== self else { return }
        next.store.disarmForJump()
        next.focus()
    }

    private func disarmForJump() {
        isDisarmed = true
        rearmAfterJump()
    }

    /// Starts the disarmed time over whenever what the user could tap
    /// changes, and holds it while no dialog shows, so a slow or failing read
    /// never spends it before the card is there.
    private func rearmAfterJump() {
        guard isDisarmed else { return }
        rearming?.cancel()
        rearming = nil
        guard isVisible, !isSuspended, shownFingerprint != nil || headsUp != nil else { return }
        let clock = clock
        let pause = timing.jumpDisarm
        rearming = Task { [weak self] in
            do { try await clock.sleep(pause) } catch { return }
            guard !Task.isCancelled else { return }
            self?.isDisarmed = false
        }
    }

    // MARK: Question forms

    /// The answers a question form on `card` starts from: those already
    /// filled in for its call, wherever the card went meanwhile.
    func formDraft(for card: BlockedCard) -> QuestionFormDraft? {
        heldForm?.draft(on: card) ?? QuestionForm(card: card).map { QuestionFormDraft(card: card, form: $0) }
    }

    func keep(_ draft: QuestionFormDraft, for card: BlockedCard) {
        if heldForm?.draft(on: card) == nil {
            heldForm = HeldQuestionForm(card: card, draft: draft)
        } else {
            heldForm?.draft = draft
        }
    }

    func submit(_ draft: QuestionFormDraft, shownCard: BlockedCard) async {
        guard takesAnswers, let answers = draft.answers else { return }
        let original = draft.firstPage > 0 ? heldForm?.card : nil
        await submit(answers, shownCard: shownCard, resuming: original, at: draft.firstPage, keeping: draft)
    }

    /// Saves `rules` into `~/.gemini/config/projects/<id>.json` on the Host, then approves the
    /// live Antigravity CLI permission dialog (using in-conversation approval when its prefix is
    /// no broader than `rules`, otherwise single-use approval). Never writes to disk if the live
    /// screen changed, and never sends approval keys if saving failed.
    func allowForAgyProject(rules: [String], shownCard: BlockedCard? = nil) async {
        guard program == .agy, delivery == nil, takesAnswers, case .card(let shown) = content else { return }
        if let shownCard, shownCard != shown {
            notice = Self.changedMessage
            return
        }
        guard let save = io.saveAgyProjectPermissionRules, let context = io.agyProjectAllowContext?() else {
            notice = String(localized: "Project permission config is unavailable on this Host.")
            return
        }
        let cleanRules = rules
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains("…") && !$0.contains("⋯") }
        guard !cleanRules.isEmpty else {
            notice = AgyProjectConfigError.noValidRules.localizedDescription
            return
        }

        progress = .acting
        notice = nil

        // Step 1: Verify the live screen still shows the exact same permission dialog before mutating Host config.
        guard let fresh = await observeBeforeActing() else {
            finish(notice: Self.unreadMessage)
            return
        }
        present(fresh)
        guard fresh.result.fingerprint == shown.dialog.fingerprint,
            let freshDialog = fresh.result.dialog,
            shown.asksAbout(matchingRequest(for: freshDialog)),
            let approveOrdinal = Self.agyProjectApprovalOrdinal(in: freshDialog, for: cleanRules)
        else {
            finish(notice: Self.changedMessage)
            return
        }

        // Step 2: Persist the project rule(s) to `~/.gemini/config/projects/<id>.json`.
        let savedTarget: AgyProjectConfigStore.Target
        do {
            savedTarget = try await save(cleanRules, context)
        } catch {
            finish(notice: error.localizedDescription)
            return
        }

        // Step 3: Approve the currently waiting dialog in the terminal.
        let needsPostMerge = AgyProjectPermissionRule.needsPostPersistMerge(
            ordinal: approveOrdinal, in: freshDialog, for: cleanRules)
        progress = .ready
        let currentCard: BlockedCard? = if case .card(let current) = content { current } else { nil }
        await answer(.choose(ordinal: approveOrdinal), from: currentCard, jumps: shownCard != nil)
        if let existingNotice = notice, !existingNotice.isEmpty {
            notice = String(localized: "Saved to \(savedTarget.projectID).json. \(existingNotice)")
        } else {
            io.onAgyProjectRulesSaved?(savedTarget)
            if needsPostMerge {
                // Re-merge idempotently after agy finishes its own project-file write so
                // agy's narrower in-memory save cannot overwrite Kevin's broader/multi rule.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    _ = try? await save(cleanRules, context)
                }
            }
        }
    }

    nonisolated static func agyProjectApprovalOrdinal(in dialog: BlockedDialog, for rules: [String]) -> Int? {
        if let safeProject = AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(in: dialog, for: rules) {
            return safeProject
        }
        if let safeInConv = AgyProjectPermissionRule.safeInConversationOptionOrdinal(in: dialog, for: rules) {
            return safeInConv
        }
        return dialog.options.first(where: { $0.role == .approve })?.ordinal
    }

    private func checkDroidApprovalDetails(_ card: BlockedCard, command: String) async -> Bool {
        guard let target = card.target, let session = target.sessionID, let request = card.request else { return false }
        let popup: @Sendable (ANSIScreen) -> Bool = { screen in
            guard let dialog = DroidDialog.parse(screen).dialog else { return false }
            return dialog.fingerprint == card.dialog.fingerprint && dialog.focus == card.dialog.focus
        }
        let details: @Sendable (ANSIScreen) -> Bool = { DroidDialog.details($0, show: command) }
        func key(_ key: String, on matches: @escaping @Sendable (ANSIScreen) -> Bool) async throws {
            guard try await io.droidTarget?() == target, await droidCallStillOpen?(request, session) == true,
                  matches(try await io.readScreen()) else { throw TransportError.cancelled }
            try await typeDroid(.keys([key]), on: card, whileShowing: matches)
        }
        func appears(_ matches: (ANSIScreen) -> Bool) async throws {
            for _ in 0..<12 {
                if matches(try await io.readScreen()) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw TransportError.cancelled
        }
        do {
            try await key("alt+e", on: popup)
            try await appears(details)
            try await key("esc", on: details)
            try await appears(popup)
            return true
        } catch { return false }
    }

    /// Keeps what the transcript won't show of an answer that took effect.
    private func record(_ action: DialogAction, on card: BlockedCard) {
        let dialog = card.dialog
        switch action {
        case .choose(let ordinal) where dialog.kind == .codexAsyncQuestion:
            let title = DialogRowScanner.comparable(dialog.title)
            guard let option = dialog.option(ordinal),
                let question = card.request?.questions.first(where: { DialogRowScanner.comparable($0.text) == title }),
                let id = question.id
            else { return }
            history.queue(option.label, forQuestion: id)
        case .choose(let ordinal), .amend(let ordinal, _):
            // Claude records a plan's approval itself ("User has approved
            // your plan"), whichever button gave it.
            let allows: Set<DialogOptionRole> = [.approve, .approvePersistent, .approveModeSwitch]
            guard dialog.kind != .claudePlan, let id = card.request?.callID, let role = dialog.option(ordinal)?.role,
                allows.contains(role)
            else { return }
            history.record(.allowed, forCall: id)
        case .dismiss:
            // Oh My Pi's Esc denies the call and goes on, Grok Build's
            // reject row ends the turn, OpenCode's rejects a permission or
            // dismisses a question, and Antigravity CLI's skips a question,
            // as their transcripts record. Esc on Antigravity CLI's
            // permission records nothing, so the card keeps the stop.
            guard let id = card.request?.callID,
                ![.ompApproval, .grokPermission, .openCodePermission, .openCodeQuestion, .agyQuestion].contains(
                    dialog.kind)
            else {
                return
            }
            history.record(.stopped, forCall: id)
        case .respond, .approvePlan, .submitSelection, .expandQuestions, .skipQuestion, .previousQuestion, .focus, .openNote:
            break
        }
    }

    /// Answers a question form: each page in turn, checked against its
    /// question before its keys and turned by them, then Claude's review
    /// page once it lists the same answers. A page that shows anything else
    /// stops the answers there, on the generic card.
    func submit(_ answers: [QuestionFormAnswer], shownCard: BlockedCard? = nil,
                resuming original: BlockedCard? = nil, at firstPage: Int = 0,
                keeping draft: QuestionFormDraft? = nil) async {
        guard delivery == nil, takesAnswers, case .card(let shown) = content,
            let form = QuestionForm(card: original ?? shown), answers.count == form.questions.count
        else {
            AppLog.event(
                .warn, .dialog, "Question form submit ignored by guard",
                fields: [
                    "program": program.rawValue,
                    "host": io.hostName ?? "",
                    "hasDelivery": "\(delivery != nil)",
                    "progress": "\(progress)",
                    "firstPage": "\(firstPage)",
                    "answerCount": "\(answers.count)",
                ])
            return
        }
        if let shownCard, !shownCard.isStillShown(by: shown) {
            notice = Self.changedMessage
            return
        }
        guard beginRexAnswer(shown, from: shownCard) else { return }
        if let draft { keep(draft, for: shown) }
        let conversation = inputConversationGeneration
        AppLog.event(
            .info, .dialog, "Submitting question form",
            fields: [
                "program": program.rawValue,
                "host": io.hostName ?? "",
                "questionCount": "\(form.questions.count)",
                "firstPage": "\(firstPage)",
                "fingerprint": shown.dialog.fingerprint.description,
            ])
        actingSessionCheck = shownSessionCheck
        defer {
            actingRexCard = nil
            actingSessionCheck = nil
        }
        progress = .acting
        notice = nil
        let receipt = hasAnswerEvidence ? beginDelivery(.form(original ?? shown, answers)) : nil
        receipt?.formPage = firstPage
        defer { finishUnsent(receipt) }
        // A text the dialog won't take would stop the answers part way.
        for text in answers.compactMap(\.typedText) {
            do {
                _ = try DialogActionPlanner.fieldText(text)
            } catch {
                finish(notice: error.message)
                return
            }
        }
        guard var current = await observeBeforeActing() else {
            AppLog.event(
                .warn, .dialog, "Question form submit aborted: unreadable screen",
                fields: ["program": program.rawValue, "host": io.hostName ?? "", "firstPage": "\(firstPage)"])
            finish(notice: Self.unreadMessage)
            return
        }
        present(current)
        guard current.result.fingerprint == shown.dialog.fingerprint, matchesDisplayedCmuxCard(current),
              var page = current.result.dialog, shown.asksAbout(matchingRequest(for: page)) else {
            AppLog.event(
                .warn, .dialog, "Question form submit aborted: prompt changed",
                fields: [
                    "program": program.rawValue,
                    "host": io.hostName ?? "",
                    "expected": shown.dialog.fingerprint.description,
                    "observed": current.result.fingerprint?.description ?? "none",
                ])
            finish(notice: Self.changedMessage)
            return
        }
        let toolUseID = shown.request?.callID
        if readRexRequests != nil {
            expectedStepFocus = page.focus
        }
        await waitOutGrace(for: page)
        waitingWhenSent = waitingCalls(answering: page)
        for index in firstPage..<form.questions.count {
            receipt?.formPage = index
            receipt?.fingerprint = page.fingerprint
            let stopped = String(
                localized: "Kevin stopped at question \(index + 1): the dialog didn't respond the way it expected. Finish here or in the terminal.")
            let answered =
                index == form.questions.count - 1
                ? String(
                    localized: "Kevin answered question \(index + 1) and can't read Claude's review. Finish here or in the terminal.")
                : String(
                    localized: "Kevin answered question \(index + 1) and can't read question \(index + 2). Finish here or in the terminal.")
            let plan: DialogActionPlan
            do {
                plan = try DialogActionPlanner.plan(
                    form.action(answers[index], forQuestion: index, on: page), for: page, toolUseID: toolUseID)
            } catch {
                AppLog.event(
                    .warn, .dialog, "Question form page plan failed",
                    fields: [
                        "program": program.rawValue,
                        "host": io.hostName ?? "",
                        "page": "\(index + 1)/\(form.questions.count)",
                        "error": error.message,
                    ])
                if index == 0 {
                    finish(notice: error.message)
                } else {
                    stopPartWay(on: page.fingerprint, last: current, reason: Self.finishThere(after: error.message))
                }
                return
            }
            guard
                case .sent(let turned) = await send(
                    plan.steps, to: page.fingerprint, stopReason: stopped, turnedReason: answered,
                    onWrite: { [self] in if draft != nil { heldForm?.wasSubmitted = true } })
            else {
                AppLog.event(
                    .warn, .dialog, "Question form stopped on page send",
                    fields: [
                        "program": program.rawValue,
                        "host": io.hostName ?? "",
                        "page": "\(index + 1)/\(form.questions.count)",
                    ])
                return
            }
            // Codex and Antigravity CLI submit every answer with the last
            // one.
            if index == form.questions.count - 1, program == .codex || program == .agy {
                holdAnsweredRexCall()
                await io.recordAnswer?(.answer)
                let took = await confirm(plan, on: page.fingerprint)
                if shownCard != nil { jumpAfterAnswer(took: took, in: conversation) }
                return
            }
            guard let turned, let next = turned.result.dialog else {
                AppLog.event(
                    .warn, .dialog, "Question form stopped after page turn",
                    fields: [
                        "program": program.rawValue,
                        "host": io.hostName ?? "",
                        "page": "\(index + 1)/\(form.questions.count)",
                        "hasTurned": "\(turned != nil)",
                    ])
                stopPartWay(on: page.fingerprint, last: turned ?? current, reason: stopped)
                return
            }
            current = turned
            page = next
            // The page just drew: a key now could land before it.
            try? await clock.sleep(timing.grace)
        }
        let reviewProblem =
            String(localized: "Claude's review lists other answers than the card's, so Kevin didn't submit them. Check them here or in the terminal.")
        guard form.review(page, shows: answers), let submitOption = page.options.first(where: { $0.role == .submit }),
            let plan = try? DialogActionPlanner.plan(
                .choose(ordinal: submitOption.ordinal), for: page, toolUseID: toolUseID)
        else {
            stopPartWay(on: page.fingerprint, last: current, reason: reviewProblem)
            return
        }
        receipt?.formPage = form.questions.count
        receipt?.fingerprint = page.fingerprint
        guard case .sent = await send(plan.steps, to: page.fingerprint) else { return }
        holdAnsweredRexCall()
        await io.recordAnswer?(.answer)
        let took = await confirm(plan, on: page.fingerprint)
        if shownCard != nil { jumpAfterAnswer(took: took, in: conversation) }
    }

    /// The generic card's option button, on the card that shows `tapped`.
    func press(number: Int, on tapped: DialogFingerprint? = nil) async {
        guard takesAnswers else { return }
        guard case .generic(let shown) = content, tapped == nil || tapped == shown.fingerprint else {
            notice = Self.changedMessage
            return
        }
        let program = program
        let requests = pendingRequests
        var answerKind: BlockedAnswerKind = .unknown
        await act(
            on: shown.fingerprint,
            onSent: { [io] in
                await io.recordAnswer?(answerKind)
            }
        ) { [degraded] observation throws(DialogPlanError) in
            let excerpt: GenericDialogExcerpt
            switch observation.result {
            case .unrecognized(let fresh):
                excerpt = fresh
                answerKind = Self.genericOptionKind(
                    fresh.numbered[number], in: fresh, pendingRequests: requests)
            case .dialog(let dialog):
                excerpt = Self.excerpt(of: dialog, on: observation.screen, reason: degraded?.reason ?? "")
                answerKind = Self.dialogOptionKind(number: number, on: dialog)
            case .none:
                throw .unsupported(Self.changedMessage)
            }
            return try DialogActionPlanner.plan(number: number, for: excerpt, program: program)
        }
    }

    /// The key pad: keys the user picks, sent as they are, then a fresh read.
    /// Without options to press they answer the dialog, so they go only while
    /// the screen still shows the card's, `tapped`.
    func sendKeys(_ keys: [String], on tapped: DialogFingerprint? = nil) async {
        guard progress != .acting, !isDisarmed else { return }
        guard let shownFingerprint else {
            notice = Self.unreadMessage
            return
        }
        guard tapped == nil || tapped == shownFingerprint else {
            notice = Self.changedMessage
            return
        }
        if checksCmuxClaude, !isVisible || isSuspended || activity == .working { return }
        progress = .acting
        notice = nil
        var refusal: String?
        var didSend = false
        do {
            try await type(.keys(keys), over: shownFingerprint, isFirst: true, readsFirst: true)
            didSend = true
        } catch let error as HerdrCoreChatTyping.Refusal {
            refusal = error.message
        } catch {
            notice = Self.sendFailure(error)
        }
        if didSend,
            keys == ["esc"],
            TmuxConsoleProjection.toolsEscapeDeclines(
                kind: program.rawValue, status: activity == .blocked ? .blocked : .unknown)
        {
            await io.recordAnswer?(.decline)
        }
        try? await clock.sleep(timing.pollInterval)
        progress = unconfirmedFingerprint == nil ? .ready : .unconfirmed
        if let observation = await observe() {
            releaseIfChanged(observation)
            present(observation)
        }
        // A read that shows another dialog clears the notice, and a refusal is
        // about that dialog. A failed send's key may have gone, so it gives way.
        if let refusal { notice = refusal }
    }

    private var showsCard: Bool {
        if case .card = content { return true }
        return false
    }

    /// The dialog the card shows, nil when it shows none.
    private var shownFingerprint: DialogFingerprint? {
        switch content {
        case .card(let card): card.dialog.fingerprint
        case .generic(let excerpt): excerpt.fingerprint
        case .unreadable, .none: nil
        }
    }

    // MARK: Watching

    private var isCalmCmuxIdle: Bool {
        checksCmuxClaude && activity == .idle && content == .none
            && claudeDialogWatch?.displayed == nil && claudeDialogWatch?.previous == .absent
            && headsUp == nil && delivery == nil && headsUpDelivery == nil && pendingRequests.isEmpty
    }

    private var currentWatchInterval: Duration {
        if isAwaitingSentDeliveryClear {
            return timing.deliveryPollInterval
        }
        if let watch = claudeDialogWatch {
            if claudeReadRequested, progress != .acting {
                return probePace.delayUntilNextAttempt(at: clock.now(), whileReading: timing.watchInterval)
            }
            if isCalmCmuxIdle, consecutiveCleanIdleReads >= 1 {
                return max(timing.watchInterval, watch.nextRead - clock.now())
            }
            return timing.watchInterval
        }
        guard activity != .blocked, content == .none else { return timing.watchInterval }
        switch consecutiveCleanIdleReads {
        case ..<2: return timing.watchInterval
        case 2: return timing.watchInterval * 2
        default: return timing.watchInterval * 5
        }
    }

    private func updateWatching() {
        let shouldWatch = isVisible && !isSuspended && cmuxConnected && readsScreen
        if shouldWatch && checksCmuxClaude {
            if claudeDialogWatch == nil {
                #if DEBUG
                    dialogWatchStarts += 1
                #endif
                PerfTrace.count("chat.dialog.watch.start")
                claudeDialogWatch = ClaudeDialogWatch(nextRead: clock.now())
                requestClaudeRead()
                if progress != .acting { clear() }
            }
        } else if claudeDialogWatch != nil {
            if headsUpDelivery == nil { showHeadsUp(nil) }
            visibleClaudeRun = nil
            claudeDialogWatch = nil
            if progress != .acting { clear() }
        }
        if shouldWatch, watcher == nil {
            watcher = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.refresh()
                    guard !Task.isCancelled else { return }
                    let interval = self.currentWatchInterval
                    if interval == .zero { continue }
                    let sleep = Task<Void, Never> { [clock = self.clock] in try? await clock.sleep(interval) }
                    self.watchSleep = sleep
                    await sleep.value
                    guard !Task.isCancelled else { return }
                    self.watchSleep = nil
                }
            }
        } else if !shouldWatch, let watcher {
            watcher.cancel()
            watchSleep?.cancel()
            watchSleep = nil
            claudeReadRequested = false
            self.watcher = nil
        }
    }

    /// One watch read; an action in flight reads for itself. Internal for
    /// tests, which drive reads directly.
    func refresh() async {
        guard progress != .acting, readsScreen else { return }
        let watchID = claudeDialogWatch?.id
        let awaitingDelivery = isAwaitingSentDeliveryClear
        if checksCmuxClaude, !awaitingDelivery {
            let now = clock.now()
            guard let watch = claudeDialogWatch, (claudeReadRequested || now >= watch.nextRead),
                  probePace.begin(at: now) else { return }
            // Consume the wake at admission so another request received during I/O survives.
            claudeReadRequested = false
        } else if checksCmuxClaude {
            claudeReadRequested = false
        }
        defer { if checksCmuxClaude, !awaitingDelivery { probePace.finish() } }
        limitFirstUnknownRead()
        let observation = await observe()
        // Whatever it found, or if it failed, the read decided: a card it
        // shows holds the Composer's place itself, and no card gives the
        // Composer back.
        defer { endFirstUnknownRead() }
        guard !Task.isCancelled, progress != .acting, readsScreen, claudeDialogWatch?.id == watchID else { return }
        if claudeDialogWatch != nil, let screen = observation?.screen { observeHeadsUp(screen) }
        if let observation, holdsDelivery(on: observation) { return }
        if claudeDialogWatch != nil {
            sampleClaudeDialog(observation)
            if headsUp != nil { claudeDialogWatch?.nextRead = clock.now() + timing.watchInterval }
            guard let observation, claudeDialogWatch?.displayed == claudeDialogSample(observation) else { return }
        }
        guard let observation else {
            if activity == .blocked, content == .none, !isQuiet, !answerHandedTurnBack, !screenProvedLiveComposer {
                let note = whyBlocked(on: nil)
                if note != unreadableNote { unreadableNote = note }
                display(.unreadable)
                logDialogAnomalyOnce(
                    key: "unreadable-no-screen:\(note ?? "")",
                    level: .warn,
                    message: "Blocked dialog unreadable: terminal screen unavailable",
                    fields: [
                        "program": program.rawValue,
                        "activity": "\(activity)",
                        "host": io.hostName ?? "",
                        "note": note ?? "",
                        "pendingTools": pendingRequests.map(\.toolName).joined(separator: ","),
                    ])
                if answerHandedTurnBack { answerHandedTurnBack = false }
            }
            if content == .none {
                if activity != .blocked { consecutiveCleanIdleReads += 1 }
                endIdleRead()
            } else {
                consecutiveCleanIdleReads = 0
            }
            return
        }
        releaseIfChanged(observation)
        present(observation)
        jumpIfSettled()
        if observation.result.dialog == nil {
            if activity != .blocked, content == .none {
                consecutiveCleanIdleReads += 1
            } else {
                consecutiveCleanIdleReads = 0
            }
            if isCalmCmuxIdle {
                let multiplier = consecutiveCleanIdleReads >= 2 ? 15 : 5
                claudeDialogWatch?.nextRead = clock.now() + timing.watchInterval * multiplier
            }
            endIdleRead()
        } else {
            consecutiveCleanIdleReads = 0
        }
    }

    /// The idle read found no dialog it names, or failed: it was the one
    /// read (`readsIdleOnce`). Unless another reason reads the screen, the
    /// card clears, so a screen Heeler can't name never stays a generic
    /// card there.
    private func endIdleRead() {
        guard readsIdleOnce else { return }
        readsIdleOnce = false
        if !readsScreen, progress != .acting { clear() }
        updateWatching()
    }

    /// Brings the controls back once the dialog an answer showed no effect
    /// on has gone.
    private func releaseIfChanged(_ observation: DialogObservation) {
        guard progress == .unconfirmed, let unconfirmed = unconfirmedFingerprint else { return }
        if let fresh = observation.result.fingerprint, unconfirmed.matches(fresh) {
            unconfirmedFingerprint = unconfirmed.merging(fresh)
            return
        }
        progress = .ready
        unconfirmedFingerprint = nil
    }

    /// Grok Build can follow an answered card with one just like it, as for
    /// parallel subagents with one description, and herdr stays Blocked
    /// between them, so the answer shows no effect on screen. Grok writes a
    /// call's start only once it runs, after any approval, so a call the
    /// card could be answering that waited when the keys went out and has
    /// started or resolved since shows they took. Another call starting or
    /// resolving shows nothing: the previous card's call read late, or a
    /// call that needs no approval, which reads as waiting until it starts
    /// while herdr reports Blocked. The other programs' open calls read
    /// waiting or running from herdr's status alone, so their answers wait
    /// for a call to resolve or the screen to change.
    private func releaseIfAWaitingCallStarted() {
        guard program == .grok, progress == .unconfirmed, !waitingWhenSent.isDisjoint(with: startedToolUseIDs)
        else { return }
        progress = .ready
        unconfirmedFingerprint = nil
        notice = nil
    }

    /// The waiting calls whose start would show an answer to `dialog`
    /// took: on Grok Build those the card could be answering
    /// (`BlockedRequestMatch.requests(answering:in:)`), or every waiting
    /// call where it matches none, as on the other programs.
    private func waitingCalls(answering dialog: BlockedDialog?) -> Set<String> {
        let waiting = Set(pendingRequests.compactMap(\.callID))
        guard program == .grok, let dialog else { return waiting }
        let answering = Set(BlockedRequestMatch.requests(answering: dialog, in: pendingRequests).compactMap(\.callID))
        return answering.isEmpty ? waiting : answering
    }

    // MARK: Acting

    /// Whether the plan's effect showed.
    @discardableResult
    private func act(
        on shown: DialogFingerprint,
        onSent: (@MainActor () async -> Void)? = nil,
        plan makePlan: (DialogObservation) throws(DialogPlanError) -> DialogActionPlan
    ) async -> Bool {
        actingSessionCheck = shownSessionCheck
        defer { actingSessionCheck = nil }
        progress = .acting
        notice = nil
        guard let fresh = await observeBeforeActing() else {
            finish(notice: Self.unreadMessage)
            return false
        }
        present(fresh)
        guard fresh.result.fingerprint == shown, matchesDisplayedCmuxCard(fresh) else {
            finish(notice: Self.changedMessage)
            return false
        }
        let plan: DialogActionPlan
        do {
            plan = try makePlan(fresh)
        } catch {
            let dialog = fresh.result.dialog
            AppLog.event(
                .error, .dialog, "Dialog action planning failed",
                fields: [
                    "program": program.rawValue,
                    "host": io.hostName ?? "",
                    "dialogKind": dialog.map { "\($0.kind)" } ?? "none",
                    "planError": "\(error)",
                    "planMessage": error.message,
                    "focusedOrdinal": dialog?.focus.focusedOrdinal.map(String.init) ?? "nil",
                    "hasTypedText": dialog.map { "\($0.hasTypedText)" } ?? "false",
                    "optionCount": dialog.map { "\($0.options.count)" } ?? "0",
                    "screenExcerpt": AppLog.screenExcerpt(fresh.screen),
                ])
            finish(notice: error.message)
            return false
        }
        await waitOutGrace(for: shown, kind: fresh.result.dialog?.kind)
        if program.pinsComposerToSession || readRexRequests != nil {
            expectedStepFocus = fresh.result.dialog?.focus
        }
        waitingWhenSent = waitingCalls(answering: fresh.result.dialog)
        var steps = plan.steps
        if delivery?.request.card != nil, case .expect(let effect) = steps.last {
            // The final page transition confirms this answer. There are no subsequent keys to guard.
            switch effect {
            case .page, .queuedNotice: steps.removeLast()
            default: break
            }
        }
        guard case .sent = await send(steps, to: shown) else { return false }
        await onSent?()
        return await confirm(plan, on: shown)
    }

    static func answerKind(
        _ action: DialogAction, on dialog: BlockedDialog, plan: DialogActionPlan
    ) -> BlockedAnswerKind {
        if action == .expandQuestions { return .unknown }
        // An Oh My Pi option note saves or closes inside the form, which
        // still waits on its answers. Stop still cancels the whole form.
        if dialog.kind == .ompQuestion, dialog.focus.notesText != nil, action != .dismiss { return .unknown }
        if plan.steps.contains(where: {
            if case .expect(.page) = $0 { return true }
            return false
        }) {
            return .unknown
        }
        switch action {
        case .dismiss:
            return dialog.kind == .agyQuestion ? .answer : .decline
        case .choose(let ordinal):
            guard let option = dialog.option(ordinal) else { return .unknown }
            if dialog.kind == .grokCancelTurn { return .decline }
            return roleKind(option.role)
        case .amend(let ordinal, _):
            guard let option = dialog.option(ordinal), [.approve, .decline, .answer].contains(option.role)
            else { return .unknown }
            return .answer
        case .respond(let ordinal, _):
            guard let option = dialog.option(ordinal), option.role == .otherText else { return .unknown }
            return .answer
        case .approvePlan:
            return .answer
        case .submitSelection(let ordinals, let text):
            let hasText = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            return (ordinals.isEmpty && !hasText) ? .unknown : .answer
        case .skipQuestion:
            return .answer
        case .expandQuestions, .previousQuestion, .focus, .openNote:
            return .unknown
        }
    }

    private static func dialogOptionKind(number: Int, on dialog: BlockedDialog) -> BlockedAnswerKind {
        guard let option = dialog.options.first(where: { $0.number == number }) else { return .unknown }
        if dialog.kind == .grokCancelTurn { return .decline }
        if option.role == .answer {
            if dialog.kind == .claudeQuestion, dialog.options.contains(where: { $0.role == .next }) {
                return .unknown
            }
            if isIntermediateQuestionPage(dialog) {
                return .unknown
            }
        }
        return roleKind(option.role)
    }

    private static func isIntermediateQuestionPage(_ dialog: BlockedDialog) -> Bool {
        switch dialog.kind {
        case .claudeQuestion, .ompQuestion:
            return dialog.subject.questionHeaders.count > 1
        case .codexQuestion, .agyQuestion:
            guard let progress = dialog.progress, progress.hasPrefix("Question ") else { return false }
            let numbers = progress.dropFirst("Question ".count).split(separator: "/").compactMap { Int($0) }
            return numbers.count == 2 && numbers[0] < numbers[1]
        default:
            return false
        }
    }

    private static func roleKind(_ role: DialogOptionRole) -> BlockedAnswerKind {
        switch role {
        case .decline, .cancel, .chat, .exitProgram:
            .decline
        case .approve, .approvePersistent, .approveModeSwitch, .answer, .submit, .trust, .next:
            .answer
        case .otherText:
            .unknown
        }
    }

    private static func genericOptionKind(
        _ label: String?, in excerpt: GenericDialogExcerpt, pendingRequests: [ChatPendingRequest]
    ) -> BlockedAnswerKind {
        guard let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .unknown
        }
        let (stripped, shortcut) = DialogRowScanner.splitShortcut(raw)
        if let role = DialogRowScanner.permissionRole(for: stripped, shortcut: shortcut) {
            return roleKind(role)
        }
        if shortcut == "esc" {
            return .decline
        }
        if matchesSingleQuestionOption(stripped, in: excerpt, pendingRequests: pendingRequests) {
            return .answer
        }
        let folded = stripped.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        if matchesPrefixOrExact(
            folded,
            phrases: [
                "deny", "don't allow", "do not allow", "reject", "decline", "cancel",
                "never allow",
            ])
            || folded == "quit"
            || folded == "exit"
            || folded == "back to agent command center"
            || folded == "chat about this"
        {
            return .decline
        }
        if matchesPrefixOrExact(
            folded,
            phrases: [
                "allow", "always allow", "approve", "accept",
            ])
            || folded == "submit"
            || folded == "submit answers"
            || folded == "trust and continue"
            || folded == "trust this folder"
        {
            return .answer
        }
        return .unknown
    }

    private static func matchesPrefixOrExact(_ folded: String, phrases: [String]) -> Bool {
        for phrase in phrases {
            if folded == phrase
                || folded.hasPrefix(phrase + ",")
                || folded.hasPrefix(phrase + " ")
                || folded.hasPrefix(phrase + ":")
            {
                return true
            }
        }
        return false
    }

    private static func matchesSingleQuestionOption(
        _ label: String, in excerpt: GenericDialogExcerpt, pendingRequests: [ChatPendingRequest]
    ) -> Bool {
        guard !label.hasPrefix("["), !label.hasPrefix("☐"), !label.hasPrefix("☒") else { return false }
        let rawComparable = DialogRowScanner.comparable(label)
        let baseComparable = DialogRowScanner.comparable(droppingRecommendedSuffix(label))
        guard !rawComparable.isEmpty else { return false }
        let screenComparable = DialogRowScanner.comparable(excerpt.rows.map(\.trimmedText).joined())
        for request in pendingRequests where request.questions.count == 1 {
            let question = request.questions[0]
            guard !question.isMultiSelect, !question.options.isEmpty else { continue }
            let asked = DialogRowScanner.comparable(question.text)
            guard !asked.isEmpty, screenComparable.contains(String(asked.prefix(min(24, asked.count)))) else {
                continue
            }
            if question.options.contains(where: { option in
                let candidate = DialogRowScanner.comparable(option.label)
                return !candidate.isEmpty && (candidate == rawComparable || candidate == baseComparable)
            }) {
                return true
            }
        }
        return false
    }

    private static func droppingRecommendedSuffix(_ label: String) -> String {
        for suffix in [" (Recommended)", " (recommended)"] where label.hasSuffix(suffix) {
            return String(label.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        return label
    }

    private enum StepsOutcome {
        /// Every step went out. Carries the read that met the last step
        /// when that step was a check.
        case sent(DialogObservation?)
        /// A check failed or a send did; the card says so.
        case stopped
    }

    /// Sends `steps` to the dialog with `fingerprint`, checking each
    /// expectation before the next step.
    ///
    /// - Parameter turnedReason: Why it stopped when a page turn's check
    ///   failed on a screen with no dialog Heeler reads: the keys took, and
    ///   the next page is one it can't read. Another dialog it reads keeps
    ///   `stopReason`.
    /// - Parameter onWrite: Called once a step may have reached the program.
    private func send(
        _ steps: [DialogStep], to fingerprint: DialogFingerprint,
        stopReason: String = BlockedCardStore.stoppedMessage, turnedReason: String? = nil,
        onWrite: () -> Void = {}
    ) async -> StepsOutcome {
        let receipt = delivery
        var checked: DialogObservation?
        var mayHaveWritten = false
        func noteWrite() {
            mayHaveWritten = true
            receipt?.mayHaveWritten = true
            onWrite()
        }
        for step in steps {
            do {
                switch step {
                case .keys(let keys):
                    try await type(.keys(keys), over: fingerprint, isFirst: !mayHaveWritten)
                    noteWrite()
                    checked = nil
                case .paste(let text):
                    try await type(.paste(text), over: fingerprint, isFirst: !mayHaveWritten)
                    noteWrite()
                    checked = nil
                case .expect(let expectation):
                    let fence = delivery?.lastWrite
                    let check = await poll(within: effectiveExpectationWindow) { observation in
                        if let fence, observation.screen.cmuxFrame?.follows(fence) != true { return false }
                        return expectation.isMet(by: observation, fingerprint: fingerprint)
                    }
                    guard check.isMet else {
                        var reason = stopReason
                        if case .page = expectation, let turnedReason, let last = check.last,
                            last.result.dialog == nil
                        {
                            reason = turnedReason
                        }
                        stopPartWay(on: fingerprint, last: check.last, reason: reason)
                        return .stopped
                    }
                    checked = check.last
                    if program.pinsComposerToSession || readRexRequests != nil {
                        expectedStepFocus = checked?.result.dialog?.focus
                    }
                }
            } catch {
                AppLog.event(
                    .error, .dialog, "Dialog answer step failed to send",
                    fields: [
                        "program": program.rawValue,
                        "host": io.hostName ?? "",
                        "error": AppLog.describeError(error),
                        "notice": Self.sendFailure(error),
                    ])
                // A rejected screen check and a local queue refusal sent none of this step.
                // An earlier successful step or an ambiguous transport error still needs a receipt.
                if !(error is HerdrCoreChatTyping.Refusal || error is TerminalAttachInputError) {
                    noteWrite()
                }
                if program.pinsComposerToSession { unconfirmedFingerprint = fingerprint }
                if actingRexCard != nil, !(error is HerdrCoreChatTyping.Refusal) {
                    holdAnsweredRexCall()
                    unconfirmedFingerprint = fingerprint
                }
                finish(notice: Self.sendFailure(error))
                return .stopped
            }
        }
        return .sent(checked)
    }

    /// Types over the dialog with `fingerprint`. The first input since the tap
    /// (`isFirst`) needs an equal one; its own keys can then change the lines
    /// a read shows. `readsFirst` checks a fresh screen also where the Host's
    /// write doesn't, for a caller that has read none since the tap.
    private func type(
        _ typing: BlockedScreenIO.Typing, over fingerprint: DialogFingerprint, isFirst: Bool, readsFirst: Bool = false
    ) async throws {
        let receipt = delivery
        // Evidence received while a checked write still owns its lane can predate dispatch.
        // Only a transcript beyond everything seen by the time the write returns can close it.
        defer { receipt?.advanceTranscriptFence(to: rexRecordEnd) }
        let program = program
        let checksFocus = program.pinsComposerToSession || actingRexCard != nil
        let leavesDialogsToCards = readRexRequests != nil && actingRexCard == nil
        let expectedFocus = expectedStepFocus
        let checksCmux = checksCmuxClaude
        let displayedRead = actingRexCard?.cmuxRead
        let check: @Sendable (ANSIScreen) -> Bool = { screen in
            if checksCmux {
                guard let read = screen.cmuxDialogRead, read.showsLiveRows, read.holder.program == program,
                      displayedRead == nil || displayedRead == read else { return false }
            }
            let parsed = DialogObservation(screen: screen, program: program).result
            if leavesDialogsToCards, parsed.dialog != nil { return false }
            if checksFocus {
                guard let dialog = parsed.dialog, let expectedFocus,
                      dialog.focus.focusedOrdinal == expectedFocus.focusedOrdinal,
                      dialog.focus.inputText == expectedFocus.inputText,
                      !checksCmux || dialog.focus == expectedFocus else { return false }
            }
            return isFirst ? parsed.fingerprint == fingerprint : parsed.fingerprint?.matches(fingerprint) == true
        }
        if program.pinsComposerToSession {
            guard let card = actingDroidCard else { throw HerdrCoreChatTyping.Refusal(message: Self.changedMessage) }
            try await typeDroid(typing, on: card, whileShowing: check)
        } else if let readRexRequests, let card = actingRexCard {
            let session = actingSessionCheck
            guard let key = Self.rexKey(of: card),
                  session != nil || ((program == .agy || card.dialog.kind.isWorkspaceTrust) && key.isScreenDialog) else {
                throw HerdrCoreChatTyping.Refusal(message: Self.changedMessage)
            }
            let io = io
            let readRexRecordEnd = readRexRecordEnd
            let verify: @Sendable (ANSIScreen) async -> Bool = { [weak self] screen in
                guard check(screen) else { return false }
                let verifyScreen: ANSIScreen
                if let session {
                    // Run session verification and transcript request check concurrently when possible;
                    // reuse `screen` on cmux since `CmuxChatTyping` already enforces `atWrite` on live `surface.grid`.
                    switch key {
                    case .call:
                        async let sessionOK = session.verify()
                        async let calls = readRexRequests()
                        guard await sessionOK else { return false }
                        guard let self, await self.stillAnswersRex(card) else { return false }
                        if screen.cmuxDialogRead != nil {
                            verifyScreen = screen
                        } else {
                            guard let latest = try? await io.readScreen(), check(latest) else { return false }
                            verifyScreen = latest
                        }
                        guard let current = DialogObservation(screen: verifyScreen, program: program).result.dialog,
                              let resolvedCalls = await calls,
                              Self.uniqueRequest(for: current, in: resolvedCalls) == card.request
                        else { return false }
                        return await self.stillAnswersRex(card)
                    case .recordEnd(let end, _):
                        async let sessionOK = session.verify()
                        async let recordEnd: UInt64? = if let readRexRecordEnd { await readRexRecordEnd() } else { nil }
                        guard await sessionOK else { return false }
                        guard let self, await self.stillAnswersRex(card) else { return false }
                        if screen.cmuxDialogRead != nil {
                            verifyScreen = screen
                        } else {
                            guard let latest = try? await io.readScreen(), check(latest) else { return false }
                            verifyScreen = latest
                        }
                        guard DialogObservation(screen: verifyScreen, program: program).result.dialog != nil,
                              await recordEnd == end
                        else { return false }
                        return await self.stillAnswersRex(card)
                    case .screenDialog(let shownFingerprint):
                        guard await session.verify() else { return false }
                        guard let self, await self.stillAnswersRex(card) else { return false }
                        if screen.cmuxDialogRead != nil {
                            verifyScreen = screen
                        } else {
                            guard let latest = try? await io.readScreen(), check(latest) else { return false }
                            verifyScreen = latest
                        }
                        guard let current = DialogObservation(screen: verifyScreen, program: program).result.dialog else {
                            return false
                        }
                        if let read = verifyScreen.cmuxDialogRead {
                            guard read.showsLiveRows, read.holder.program == program,
                                  displayedRead == nil || displayedRead == read else { return false }
                        }
                        guard current.fingerprint.matches(shownFingerprint) else { return false }
                        return await self.stillAnswersRex(card)
                    }
                }
                guard let self, await self.stillAnswersRex(card) else { return false }
                if screen.cmuxDialogRead != nil {
                    verifyScreen = screen
                } else {
                    guard let latest = try? await io.readScreen(), check(latest) else { return false }
                    verifyScreen = latest
                }
                guard let current = DialogObservation(screen: verifyScreen, program: program).result.dialog else { return false }
                switch key {
                case .call:
                    guard let calls = await readRexRequests(), Self.uniqueRequest(for: current, in: calls) == card.request
                    else { return false }
                case .recordEnd(let end, _):
                    guard let readRexRecordEnd, await readRexRecordEnd() == end else { return false }
                case .screenDialog(let shownFingerprint):
                    if let read = verifyScreen.cmuxDialogRead {
                        guard read.showsLiveRows, read.holder.program == program,
                              displayedRead == nil || displayedRead == read else { return false }
                    }
                    guard current.fingerprint.matches(shownFingerprint) else { return false }
                }
                return await self.stillAnswersRex(card)
            }
            if io.typeWhileShowing == nil {
                guard try await verify(io.readScreen()) else { throw HerdrCoreChatTyping.Refusal(message: Self.changedMessage) }
            }
            if let receipt = delivery, receipt.request.card != nil, let write = io.writeAnswer {
                receipt.lastWrite = try await write(typing, verify, nil)
            } else {
                try await io.type(typing, whileShowing: verify)
            }
        } else {
            if io.typeWhileShowing == nil, leavesDialogsToCards || readsFirst {
                guard try await check(io.readScreen()) else { throw HerdrCoreChatTyping.Refusal(message: Self.changedMessage) }
            }
            if let receipt = delivery, receipt.request.card != nil, let write = io.writeAnswer {
                receipt.lastWrite = try await write(typing, { check($0) }, nil)
            } else {
                try await io.type(typing, whileShowing: { check($0) })
            }
        }
    }

    private func beginRexAnswer(_ current: BlockedCard, from displayed: BlockedCard?) -> Bool {
        if checksCmuxClaude, !isVisible || isSuspended || !cmuxConnected || readRexRequests == nil || current.cmuxRead?.showsLiveRows != true {
            notice = Self.changedMessage
            return false
        }
        guard readRexRequests != nil else { return true }
        guard displayed == current,
              canAnswerRex(Self.rexKey(of: current), in: shownSessionCheck, isWorkspaceTrust: current.dialog.kind.isWorkspaceTrust) else {
            notice = Self.changedMessage
            return false
        }
        actingRexCard = current
        return true
    }

    private func matchesDisplayedCmuxCard(_ observation: DialogObservation) -> Bool {
        guard checksCmuxClaude, let card = actingRexCard else { return true }
        return observation.screen.cmuxDialogRead == card.cmuxRead && observation.result.dialog?.focus == card.dialog.focus
    }

    private static func rexKey(
        program: ChatProgram, request: ChatPendingRequest?, recordEnd: UInt64?,
        screenDialog: DialogFingerprint?, allowsScreenDialogFallback: Bool
    ) -> RexAnswerKey? {
        if let id = request?.callID { return .call(id) }
        if let recordEnd { return .recordEnd(recordEnd, screenDialog) }
        if allowsScreenDialogFallback, let screenDialog {
            return .screenDialog(screenDialog)
        }
        return nil
    }

    private static func rexKey(of card: BlockedCard) -> RexAnswerKey? {
        let allowsFallback = (card.dialog.program == .agy || card.dialog.kind.isWorkspaceTrust)
            && card.cmuxRead?.showsLiveRows != false
        return rexKey(
            program: card.dialog.program,
            request: card.request,
            recordEnd: card.rexRecordEnd,
            screenDialog: (card.cmuxRead != nil || card.dialog.program == .agy || card.dialog.kind.isWorkspaceTrust)
                ? card.dialog.fingerprint : nil,
            allowsScreenDialogFallback: allowsFallback)
    }

    private static let recordedOnceAnswered: Set<BlockedDialogKind> = [.claudeQuestion, .claudeQuestionReview]

    private func unrecordedRexEnd(for dialog: BlockedDialog, on screen: ANSIScreen) -> UInt64? {
        let unrecordedScriptDialog = checksCmuxClaude && !pendingRequests.isEmpty && screen.cmuxDialogRead?.showsLiveRows == true
            && dialog.kind != .claudeWorkspaceTrust
        guard readRexRecordEnd != nil, Self.recordedOnceAnswered.contains(dialog.kind) || unrecordedScriptDialog,
              BlockedRequestMatch.requests(answering: dialog, in: pendingRequests).isEmpty else { return nil }
        return rexRecordEnd
    }

    private func canAnswerRex(_ key: RexAnswerKey?, in session: RexSessionCheck?, isWorkspaceTrust: Bool = false) -> Bool {
        guard let key else { return false }
        if let session {
            return answeredRexKeys[session.sessionID]?.contains(key) != true
        }
        guard (program == .agy || isWorkspaceTrust), case .screenDialog = key else { return false }
        return answeredRexKeys[Self.preSessionRexScope]?.contains(key) != true
    }

    private func stillAnswersRex(_ card: BlockedCard) -> Bool {
        let allowsUnknown = checksCmuxClaude
            || card.dialog.kind.isWorkspaceTrust
            || (program == .agy && (card.dialog.kind == .agySubagentApproval || awaitingSession))
        return !Task.isCancelled && (allowsUnknown || activity != .unknown) && actingRexCard == card
            && (!checksCmuxClaude || (isVisible && !isSuspended && cmuxConnected && readsScreen))
            && (card.conversationGeneration == nil || card.conversationGeneration == inputConversationGeneration)
            && canAnswerRex(Self.rexKey(of: card), in: actingSessionCheck, isWorkspaceTrust: card.dialog.kind.isWorkspaceTrust)
    }

    private func holdAnsweredRexCall() {
        guard delivery?.request.card == nil, let card = actingRexCard, let key = Self.rexKey(of: card) else { return }
        let scope: String
        if let session = actingSessionCheck {
            scope = session.sessionID
        } else if (program == .agy || card.dialog.kind.isWorkspaceTrust), case .screenDialog = key {
            scope = Self.preSessionRexScope
        } else {
            return
        }
        answeredRexKeys[scope, default: []].insert(key)
        visibleClaudeRun = nil
    }

    private func typeDroid(_ typing: BlockedScreenIO.Typing, on card: BlockedCard,
                           whileShowing check: @escaping @Sendable (ANSIScreen) -> Bool) async throws {
        let io = io
        let verify: @Sendable (ANSIScreen) async -> Bool = { [weak self] screen in
            guard check(screen), let self, await self.canStillAnswer(card),
                  let latest = try? await io.readScreen() else { return false }
            return check(latest)
        }
        if io.typeWhileShowing == nil {
            guard await canStillAnswer(card), try await check(io.readScreen()) else { throw HerdrCoreChatTyping.Refusal(message: Self.changedMessage) }
        }
        try await io.type(typing, whileShowing: verify)
    }

    private func canStillAnswer(_ card: BlockedCard) async -> Bool {
        guard let target = card.target, (try? await io.droidTarget?()) == target else { return false }
        if [.devinWorkspaceTrust, .droidWorkspaceTrust].contains(card.dialog.kind) { return target.shows(card.dialog) }
        if program == .devin, let path = card.dialog.subject.filePath {
            let absolute = path.hasPrefix("./") ? target.directory + "/" + path.dropFirst(2) : path
            guard absolute == card.request?.summary else { return false }
        }
        guard let request = card.request, let session = target.sessionID,
              await droidCallStillOpen?(request, session) == true else { return false }
        if card.dialog.subject.command != nil {
            switch DroidDialog.patchReview(command: request.summary, directory: target.directory) {
            case .ordinaryCommand: break
            case .terminal: return false
            case .file(let path):
                guard let shown = card.patch, await readDroidPatch?(path) == shown else { return false }
            }
        }
        return true
    }

    /// Watches for the plan's effect on the dialog with `fingerprint`, and
    /// says whether it showed.
    @discardableResult
    private func confirm(_ plan: DialogActionPlan, on fingerprint: DialogFingerprint) async -> Bool {
        if let receipt = delivery, receipt.request.card != nil {
            guard !receipt.awaitingReconnect else { return false }
            if let floor = receipt.transcriptBarrier, let end = rexRecordEnd, end > floor,
               let id = receipt.request.card?.request?.callID, resolvedToolUseIDs.contains(id) {
                receipt.readBarrier = issuedRead
                receipt.fence = receipt.lastWrite ?? newestFrame
                transcriptClosed = receipt
                closeDelivery()
                return true
            }
            receipt.fingerprint = fingerprint
            finishWrite(receipt, succeeded: true)
            progress = .unconfirmed
            // One read can already carry the closing frame. Otherwise wake the
            // watcher so its fast delivery poll clears the card as soon as the
            // prompt leaves the screen.
            if let observation = await observe(), delivery === receipt, !holdsDelivery(on: observation) {
                sampleClaudeDialog(observation)
                present(observation)
            }
            if delivery === receipt {
                readNow()
            }
            return delivery !== receipt
        }
        let confirmation = await poll(within: effectiveConfirmationWindow) {
            plan.confirmation.isMet(by: $0, fingerprint: fingerprint)
        }
        guard confirmation.isMet, let confirmed = confirmation.last else {
            holdAnsweredRexCall()
            progress = .unconfirmed
            // The last read can show lines the first didn't, as OpenCode's
            // rule in place of the request once Always allow has focus.
            unconfirmedFingerprint = fingerprint
            if let last = confirmation.last?.result.fingerprint, last.matches(fingerprint) {
                unconfirmedFingerprint = fingerprint.merging(last)
            }
            notice = String(localized: "The Agent hasn't responded yet. Answer in the terminal if it stays.")
            AppLog.event(
                .warn, .dialog, "Dialog answer unconfirmed after confirmation window",
                fields: [
                    "program": program.rawValue,
                    "host": io.hostName ?? "",
                    "screenExcerpt": confirmation.last.map { AppLog.screenExcerpt($0.screen) } ?? "<no read>",
                ])
            // A start the transcript showed while the effect was checked.
            releaseIfAWaitingCallStarted()
            return false
        }
        progress = .ready
        unconfirmedFingerprint = nil
        quietSince = clock.now()
        if let card = actingRexCard, let key = Self.rexKey(of: card), key.isScreenDialog,
            confirmed.result.fingerprint?.matches(fingerprint) != true
        {
            let scope = actingSessionCheck?.sessionID ?? Self.preSessionRexScope
            answeredRexKeys[scope]?.remove(key)
        }
        if case .card(let card) = content, card.dialog.fingerprint.matches(fingerprint),
            Self.answersOneCall.contains(card.dialog.kind), let id = card.request?.callID
        {
            answeredCalls.insert(id)
        }
        present(confirmed)
        if content == .none { answerHandedTurnBack = true }
        if plan.focusesComposer {
            composerFocusRequest += 1
        }
        return true
    }

    /// Antigravity CLI's permissions, each the only dialog its call shows.
    /// A question's call shows a page per question.
    private static let answersOneCall: Set<BlockedDialogKind> = [.agyCommand, .agyFileEdit, .agyFileCreate, .agyFileAccess]

    /// The open call `dialog` on screen asks about.
    private func matchingRequest(for dialog: BlockedDialog) -> ChatPendingRequest? {
        if readRexRequests != nil { return Self.uniqueRequest(for: dialog, in: pendingRequests) }
        return BlockedRequestMatch.request(for: dialog, in: matchableRequests(for: dialog))
    }

    nonisolated private static func uniqueRequest(for dialog: BlockedDialog, in calls: [ChatPendingRequest]) -> ChatPendingRequest? {
        let matches = BlockedRequestMatch.requests(answering: dialog, in: calls)
        guard matches.count == 1, let request = matches.first, let id = request.callID, !id.isEmpty else { return nil }
        if dialog.kind == .codexExec, request.toolName == "exec_command", dialog.subject.command != request.summary {
            return nil
        }
        return request
    }

    /// The open calls `dialog` can be asking about, any whose card showed
    /// it first: not one a confirmed answer went to, nor one whose card
    /// showed another dialog (`shownDialogs`).
    private func matchableRequests(for dialog: BlockedDialog) -> [ChatPendingRequest] {
        guard !answeredCalls.isEmpty || !shownDialogs.isEmpty else { return pendingRequests }
        var own: [ChatPendingRequest] = []
        var others: [ChatPendingRequest] = []
        for request in pendingRequests {
            guard let id = request.callID else {
                others.append(request)
                continue
            }
            if answeredCalls.contains(id) { continue }
            if let shown = shownDialogs[id] {
                if BlockedRequestMatch.agyMayShowOneDialog(shown, dialog) { own.append(request) }
            } else {
                others.append(request)
            }
        }
        return own + others
    }

    /// Keeps the Antigravity CLI permission a call's card shows, as the
    /// read that cut the least of it: a read cut at a narrower width shows
    /// too little to tell the next dialog from this one. A read that
    /// shows every row as far as the kept one takes its place.
    private func noteShown(_ dialog: BlockedDialog, forCall id: String) {
        guard Self.answersOneCall.contains(dialog.kind) else { return }
        if let kept = shownDialogs[id], !BlockedRequestMatch.agyRead(dialog, showsAsMuchAs: kept) { return }
        shownDialogs[id] = dialog
    }

    private func finish(notice: String) {
        progress = unconfirmedFingerprint == nil ? .ready : .unconfirmed
        self.notice = notice
    }

    /// A step the dialog did not answer as expected: nothing more is sent,
    /// and the dialog falls back to the generic card with the reason.
    private func stopPartWay(
        on fingerprint: DialogFingerprint, last: DialogObservation?, reason: String = BlockedCardStore.stoppedMessage
    ) {
        AppLog.event(
            .error, .dialog, "Dialog answer stopped part-way on unmet step expectation",
            fields: [
                "program": program.rawValue,
                "host": io.hostName ?? "",
                "reason": reason,
                "screenExcerpt": last.map { AppLog.screenExcerpt($0.screen) } ?? "<no read>",
            ])
        degraded = (fingerprint, reason)
        progress = .ready
        unconfirmedFingerprint = nil
        if let last { present(last) }
        notice = reason
    }

    private func waitOutGrace(for dialog: BlockedDialog) async {
        await waitOutGrace(for: dialog.fingerprint, kind: dialog.kind)
    }

    /// Waits until the dialog has shown long enough to take a key: the
    /// grace, or an Oh My Pi approval's arm.
    private func waitOutGrace(for fingerprint: DialogFingerprint, kind: BlockedDialogKind?) async {
        guard let firstSeen, firstSeen.fingerprint.matches(fingerprint) else { return }
        let settle = kind == .ompApproval ? max(timing.grace, timing.approvalArm) : timing.grace
        let wait = firstSeen.at + settle - clock.now()
        if wait > .zero { try? await clock.sleep(wait) }
    }

    /// Reads until `isMet` holds or the window closes, with the last read.
    /// Keeps `pollInterval` (60 ms) on successful reads so brief gaps between
    /// back-to-back identical prompts are never skipped, while applying
    /// adaptive exponential backoff (`base -> 2x -> 4x -> 8x`, defaulting to
    /// `60ms -> 120ms -> 240ms -> 480ms`) on consecutive failed reads.
    private func poll(
        within window: Duration, until isMet: (DialogObservation) -> Bool
    ) async -> (isMet: Bool, last: DialogObservation?) {
        let deadline = clock.now() + window
        let baseInterval = timing.pollInterval
        let maxInterval = baseInterval * 8
        var currentInterval = baseInterval
        var hasReadOnce = false
        var last: DialogObservation?
        while true {
            if let observation = await observe() {
                last = observation
                if isMet(observation) { return (true, observation) }
                currentInterval = baseInterval
            } else if hasReadOnce {
                currentInterval = min(maxInterval, max(baseInterval, currentInterval * 2))
            }
            hasReadOnce = true
            if clock.now() >= deadline || Task.isCancelled { return (false, last) }
            try? await clock.sleep(currentInterval)
        }
    }

    /// The read an answer starts from, tried once more when it fails: on a core it is
    /// an observe attach whose first paint has a send step's 5 s, which a slow link
    /// can miss. It reads only, and no key has gone yet, so nothing is sent twice.
    private func observeBeforeActing() async -> DialogObservation? {
        if let observation = await observe() { return observation }
        guard !Task.isCancelled else { return nil }
        return await observe()
    }

    /// A fresh read. While an idle Codex or Antigravity CLI, or an agy
    /// herdr has no status for, awaits its session, anything but the trust
    /// screen reads as no dialog: its start screen and lists are no prompt
    /// to answer.
    @ObservationIgnored private var expectedStepFocus: DialogFocusState?
    @ObservationIgnored private var observedDroidTarget: DroidDialogTarget?
    @ObservationIgnored private var actingDroidCard: BlockedCard?
    var hostName: String? { io.hostName }
    @ObservationIgnored private var observedDroidPatch: String?
    var readDroidPatch: (@MainActor (String) async -> String?)?
    var droidCallStillOpen: (@MainActor (ChatPendingRequest, String) async -> Bool)?

    private var effectiveExpectationWindow: Duration {
        guard smoothedReadLatency > .zero else { return timing.expectationWindow }
        let scaled = smoothedReadLatency * 4 + .milliseconds(500)
        return min(.seconds(10), max(timing.expectationWindow, scaled))
    }

    private var effectiveConfirmationWindow: Duration {
        guard smoothedReadLatency > .zero else { return timing.confirmationWindow }
        let scaled = smoothedReadLatency * 6 + .seconds(1)
        return min(.seconds(15), max(timing.confirmationWindow, scaled))
    }

    private func noteReadLatency(_ sample: Duration) {
        guard sample > .zero else { return }
        if smoothedReadLatency == .zero || sample > smoothedReadLatency {
            smoothedReadLatency = sample
        } else {
            smoothedReadLatency = (smoothedReadLatency * 3 + sample) / 4
        }
    }

    private func observe() async -> DialogObservation? {
        if checksCmuxClaude, !isVisible || isSuspended || !cmuxConnected { return nil }
        let watchID = claudeDialogWatch?.id
        let session = inputConversationGeneration
        issuedRead += 1
        let number = issuedRead
        let readStart = clock.now()
        var screen: ANSIScreen
        do {
            screen = try await io.readScreen()
        } catch {
            if !(error is CancellationError) {
                logDialogAnomalyOnce(
                    key: "read-error:\(AppLog.describeError(error))",
                    level: .error,
                    message: "Failed to read terminal screen for dialog inspection",
                    fields: [
                        "program": program.rawValue,
                        "activity": "\(activity)",
                        "host": io.hostName ?? "",
                        "error": AppLog.describeError(error),
                    ])
            }
            if progress == .acting, let watchID, claudeDialogWatch?.id == watchID {
                sampleClaudeDialog(nil)
            }
            if program == .devin, awaitingSession {
                droidStartupGuidance = String(localized: "Chat could not read this terminal. Open it to check whether Devin has started.")
            }
            if program == .droid, awaitingSession {
                droidStartupGuidance = String(localized: "Chat could not read this terminal. Reopen it to check whether Droid has started.")
            }
            return nil
        }
        noteReadLatency(clock.now() - readStart)
        guard number >= appliedRead, session == inputConversationGeneration, watchID == claudeDialogWatch?.id else { return nil }
        if let frame = screen.cmuxFrame {
            if frame.connection == retiredConnection || newestFrame?.follows(frame) == true { return nil }
        }
        appliedRead = number
        if let frame = screen.cmuxFrame { newestFrame = frame }
        newestHolder = screen.cmuxDialogRead?.holder
        screen.blockedReadNumber = number
        if program == .devin, awaitingSession {
            droidStartupGuidance = DevinInputBox.guidance(screen) ?? String(localized: "Open this terminal to finish Devin startup. Chat needs the foreground client’s local session lock.")
        }
        if program == .droid, awaitingSession {
            let hint = DroidInputBox.terminalGuidance(screen.rows.map(\.trimmedText))
            droidStartupGuidance = hint ?? (DroidInputBox.read(screen).isSendable
                ? (io.herdrReportsDroidSession
                    ? String(localized: "Open this Agent’s terminal and check that Herdr’s Droid integration reports the running session.")
                    : String(localized: "Droid is ready, but its session has not been reported. Check the Droid hook on this Host and resume the session."))
                : String(localized: "Finish Droid startup in this terminal. Chat is waiting for its session."))
        }
        if program == .droid, awaitingSession, DroidInputBox.read(screen).isSendable,
           let target = try? await io.droidTarget?(), target.userHooksDisabled {
            droidStartupGuidance = String(localized: "Factory hooks are disabled in this account’s settings. Enable hooks and resume Droid in this terminal.")
        }
        let observation = DialogObservation(
            screen: screen, program: program, activity: activity, resolvedToolUseIDs: resolvedToolUseIDs)
        if progress == .acting, let watchID, claudeDialogWatch?.id == watchID {
            sampleClaudeDialog(observation)
        }
        if program.pinsComposerToSession, let dialog = observation.result.dialog {
            guard let target = try? await io.droidTarget?(), target.shows(dialog) else {
                observedDroidTarget = nil
                if delivery != nil || transcriptClosed != nil { return nil }
                return observation.withoutDialog
            }
            observedDroidTarget = target
            observedDroidPatch = nil
            if let displayed = dialog.subject.command {
                let command = matchingRequest(for: dialog)?.summary ?? displayed
                switch DroidDialog.patchReview(command: command, directory: target.directory) {
                case .ordinaryCommand: break
                case .file(let path):
                    observedDroidPatch = await readDroidPatch?(path)
                    if observedDroidPatch != nil { break }
                    fallthrough
                case .terminal:
                    return observation.requiringTerminal(Self.excerpt(of: dialog, on: observation.screen,
                        reason: String(localized: "Open this Agent’s terminal to review the complete patch and answer.")))
                }
            }
            if [.devinWorkspaceTrust, .droidWorkspaceTrust].contains(dialog.kind) { droidStartupGuidance = nil }
        }
        if delivery != nil || transcriptClosed != nil { return observation }
        guard activity != .blocked, !readsOpenOMPQuestion,
            readsIdleTrust || readsUnknownTrust || readsWorkingTrust || readsLaunchAutoTrust
        else { return observation }
        switch observation.result.dialog?.kind {
        case .claudeWorkspaceTrust, .codexWorkspaceTrust, .agyWorkspaceTrust, .devinWorkspaceTrust, .droidWorkspaceTrust,
             .agyCommand, .agyFileEdit, .agyFileCreate, .agyFileAccess, .agyQuestion, .agySubagentApproval:
            return observation
        default:
            return observation.withoutDialog
        }
    }

    // MARK: Presenting

    /// A rich push can open Chat at a read-only card when the Host still reports Blocked.
    /// Otherwise a single navigation probe can corroborate a card Chat already confirmed.
    /// It never starts a watcher or changes the evidence an answer is checked against.
    func offersNotificationCard(on screen: ANSIScreen, reported: ChatAgentActivity) -> Bool {
        guard activity == reported, !isSuspended, progress == .ready else { return false }
        let read = DialogObservation(screen: screen, program: program, activity: activity)
        guard let dialog = read.result.dialog else { return false }
        if reported == .blocked { return true }
        guard reported == .working || reported == .idle, readsScreen, case .card(let shown) = content,
              shown.dialog.fingerprint.matches(dialog.fingerprint),
              !checksCmuxClaude || shown.cmuxRead == screen.cmuxDialogRead else { return false }
        if checksCmuxClaude {
            guard let sample = claudeDialogSample(read), claudeDialogWatch?.confirmed == sample else { return false }
        }
        if readRexRequests != nil {
            guard canAnswerRex(Self.rexKey(of: shown), in: captureSessionCheck?()) else { return false }
        }
        return true
    }

    private func claudeDialogSample(_ observation: DialogObservation) -> ClaudeDialogSample? {
        guard let dialog = observation.result.dialog,
              observation.screen.cmuxDialogRead?.holder.program == .claude else { return nil }
        return ClaudeDialogSample(fingerprint: dialog.fingerprint, read: observation.screen.cmuxDialogRead,
                                 run: observation.screen.claudeRun)
    }

    /// A failed replay or an unanchored view of history cannot confirm a dialog's disappearance.
    private func sampleClaudeDialog(_ read: DialogObservation?) {
        if let prior = claudeDialogWatch?.displayed, let read, let stamp = read.screen.cmuxDialogRead,
           stamp.holder != prior.read?.holder || read.screen.claudeRun != prior.run {
            // A replacement process must qualify independently, even if it draws the same dialog.
            claudeDialogWatch?.forgetOccupant()
            visibleClaudeRun = nil
            if progress != .acting { clear() }
        }
        let evidence: ClaudeDialogWatch.Evidence?
        if let read, let sample = claudeDialogSample(read) {
            evidence = sample.read?.showsLiveRows == true ? .dialog(sample) : .viewport(sample)
        } else if let read, case .none = read.result, let stamp = read.screen.cmuxDialogRead,
                  stamp.showsLiveRows, stamp.holder.program == .claude {
            evidence = .absent
        } else {
            evidence = nil
        }
        claudeDialogWatch?.saw(
            evidence, at: clock.now(), interval: timing.watchInterval, hostReportsBlocked: activity == .blocked)
    }

    private func present(_ read: DialogObservation) {
        let observation: DialogObservation
        if checksCmuxClaude {
            // A tap always checks the actual screen. An inconclusive read leaves the last
            // confirmed card in place, but cannot authorize input to a different dialog.
            guard let watch = claudeDialogWatch, watch.displayed == claudeDialogSample(read) else { return }
            if read.result.dialog != nil, watch.displayed == nil { return }
            // Keep the host's existing generic Blocked fallback. An unsolicited
            // excerpt alone does not open a card for an idle or working agent.
            observation = read.result.excerpt != nil && activity != .blocked ? read.withoutDialog : read
        } else {
            observation = read
        }
        let fingerprint = observation.result.fingerprint
        let request = observation.result.dialog.flatMap(matchingRequest)
        let recordEnd = observation.result.dialog.flatMap { unrecordedRexEnd(for: $0, on: observation.screen) }
        let isWorkspaceTrust = observation.result.dialog?.kind.isWorkspaceTrust == true
        let cmuxRead = (checksCmuxClaude || program == .agy || isWorkspaceTrust) ? observation.screen.cmuxDialogRead : nil
        let allowsScreenDialogFallback = (program == .agy || isWorkspaceTrust)
            && observation.screen.cmuxDialogRead?.showsLiveRows != false
        let rexKey = Self.rexKey(
            program: program, request: request, recordEnd: recordEnd,
            screenDialog: (cmuxRead != nil || allowsScreenDialogFallback) ? fingerprint : nil,
            allowsScreenDialogFallback: allowsScreenDialogFallback)
        let call = request?.entryID ?? displayedCall
        let changedCall = (readRexRequests != nil && displayedRexKey != rexKey)
            || (displayedCall != nil && displayedCall != call)
        displayedCall = call
        if changedCall {
            displayedRexKey = rexKey
            degraded = nil
            if progress == .unconfirmed, canAnswerRex(displayedRexKey, in: shownSessionCheck, isWorkspaceTrust: isWorkspaceTrust) {
                progress = .ready
                unconfirmedFingerprint = nil
            }
        }
        if !changedCall, let seen = firstSeen, let fingerprint, seen.fingerprint.matches(fingerprint) {
            // The same dialog, its focus perhaps moved: keep when it showed,
            // and the lines each read showed of it.
            firstSeen = (seen.fingerprint.merging(fingerprint), seen.at)
        } else if fingerprint != nil || firstSeen != nil {
            firstSeen = fingerprint.map { ($0, clock.now()) }
            shownSessionCheck = fingerprint == nil ? nil : captureSessionCheck?()
            dialogGeneration += 1
            if let degraded, fingerprint.map(degraded.fingerprint.matches) != true { self.degraded = nil }
            if fingerprint != nil { isCollapsed = false }
            notice = nil
        }
        let agyLiveComposerOpen: Bool = if program == .agy, case .none = observation.result,
            observation.screen.cmuxDialogRead?.showsLiveRows != false
        {
            {
                let agy = AgyScreen(observation.screen)
                return agy.composer != nil && !agy.showsDialog
            }()
        } else {
            false
        }
        let claudeLiveComposerOpen: Bool = if program == .claude, case .none = observation.result,
            observation.screen.cmuxDialogRead?.showsLiveRows != false
        {
            ClaudeInputBox.locate(in: observation.screen) != nil
        } else {
            false
        }
        let liveComposerOpen = agyLiveComposerOpen || claudeLiveComposerOpen
        if liveComposerOpen != screenProvedLiveComposer {
            screenProvedLiveComposer = liveComposerOpen
        }
        let next: Content
        var terminalNote: String?
        switch observation.result {
        case .dialog(let dialog):
            if checksCmuxClaude, cmuxRead?.showsLiveRows != true || cmuxRead?.holder.program != program {
                let subject = dialog.subject.command ?? dialog.subject.filePath ?? dialog.subject.question ?? dialog.title
                terminalNote = String(subject.prefix(240)) + "\n\n" + String(localized: "Answer in the terminal.")
                next = .unreadable
            } else if readRexRequests != nil,
               !canAnswerRex(rexKey, in: shownSessionCheck, isWorkspaceTrust: isWorkspaceTrust)
                   || degraded?.fingerprint.matches(dialog.fingerprint) == true {
                next = .unreadable
            } else if let degraded, degraded.fingerprint.matches(dialog.fingerprint) {
                next = .generic(Self.excerpt(of: dialog, on: observation.screen, reason: degraded.reason))
            } else {
                if let id = request?.callID { noteShown(dialog, forCall: id) }
                next = .card(BlockedCard(conversationGeneration: captureSessionCheck == nil ? nil : inputConversationGeneration,
                    target: observedDroidTarget, patch: observedDroidPatch, dialog: dialog, request: request,
                    rexRecordEnd: recordEnd, cmuxRead: cmuxRead))
            }
        case .unrecognized(let excerpt):
            next = .generic(excerpt)
        case .none:
            next = observation.activity == .blocked && !isQuiet && !answerHandedTurnBack && !agyLiveComposerOpen
                && !claudeLiveComposerOpen ? .unreadable : .none
        }
        let note = next == .unreadable ? terminalNote ?? whyBlocked(on: observation.screen, showsDialog: observation.result.dialog != nil) : nil
        if note != unreadableNote { unreadableNote = note }
        if next != .none, answerHandedTurnBack { answerHandedTurnBack = false }
        if next != content {
            display(next)
            switch next {
            case .none:
                lastLoggedDiagnosticKey = nil
            case .card:
                lastLoggedDiagnosticKey = nil
            case .unreadable:
                logDialogAnomalyOnce(
                    key: "unreadable:\(note ?? ""):\(observation.screen.columns)x\(observation.screen.rows.count)",
                    level: .warn,
                    message: "Blocked dialog unreadable on screen",
                    fields: [
                        "program": program.rawValue,
                        "activity": "\(observation.activity)",
                        "host": io.hostName ?? "",
                        "note": note ?? "",
                        "pendingTools": pendingRequests.map(\.toolName).joined(separator: ","),
                        "screenExcerpt": AppLog.screenExcerpt(observation.screen),
                    ])
            case .generic(let excerpt):
                logDialogAnomalyOnce(
                    key: "generic:\(excerpt.numbered.keys.sorted()):\(degraded?.reason ?? "")",
                    level: .warn,
                    message: "Dialog fell back to generic card (unrecognized or degraded)",
                    fields: [
                        "program": program.rawValue,
                        "activity": "\(observation.activity)",
                        "host": io.hostName ?? "",
                        "degradedReason": degraded?.reason ?? "",
                        "numberedOptions": excerpt.numbered.keys.sorted().map(String.init).joined(separator: ","),
                        "pendingTools": pendingRequests.map(\.toolName).joined(separator: ","),
                        "screenExcerpt": AppLog.screenExcerpt(observation.screen),
                    ])
            }
        }
        if case .card(let card) = content {
            maybeAutoTrust(card)
        }
        if let key = rexKey, let session = shownSessionCheck, answeredRexKeys[session.sessionID]?.contains(key) == true {
            visibleClaudeRun = nil
        } else if let confirmed = claudeDialogWatch?.confirmed, confirmed.read?.showsLiveRows == true,
                  let count = confirmed.read?.localWrites, count >= 0 {
            visibleClaudeRun = confirmed.run
        } else {
            visibleClaudeRun = nil
        }
    }

    private func display(_ next: Content) {
        content = next
        rearmAfterJump()
    }

    private func logDialogAnomalyOnce(
        key: String, level: AppLog.Level, message: String, fields: [String: String]
    ) {
        guard lastLoggedDiagnosticKey != key else { return }
        lastLoggedDiagnosticKey = key
        AppLog.event(level, .dialog, message, fields: fields)
    }

    // MARK: Launch auto-trust

    /// Auto-accepts a startup workspace trust prompt once when Kevin launched this
    /// Agent into the folder the user explicitly selected.
    private func maybeAutoTrust(_ card: BlockedCard) {
        guard !didAutoTrustLaunch,
              card.dialog.kind.isWorkspaceTrust,
              progress == .ready,
              delivery == nil,
              autoTrustTask == nil,
              !autoTrustedFingerprints.contains(card.dialog.fingerprint),
              let expectedDirectory = io.autoTrustDirectory?(),
              Self.workspaceTrustMatches(dialogPath: card.dialog.subject.workspacePath, expectedDirectory: expectedDirectory),
              let trustOption = card.dialog.options.first(where: { $0.role == .trust })
        else { return }
        autoTrustedFingerprints.insert(card.dialog.fingerprint)
        let ordinal = trustOption.ordinal
        autoTrustTask = Task { [weak self] in
            guard let self else { return }
            defer { self.autoTrustTask = nil }
            await self.answer(.choose(ordinal: ordinal), from: card, jumps: false)
            if self.content == .none {
                self.didAutoTrustLaunch = true
                self.io.onAutoTrusted?()
                self.onAutoTrusted?()
                self.updateWatching()
            }
        }
    }

    func waitForAutoTrustForTesting() async {
        await autoTrustTask?.value
    }

    nonisolated static func workspaceTrustMatches(dialogPath: String?, expectedDirectory: String) -> Bool {
        let expected = normalizeTrustPath(expectedDirectory)
        guard !expected.isEmpty else { return false }
        guard let rawDialog = dialogPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDialog.isEmpty else {
            return true
        }
        let dialog = normalizeTrustPath(rawDialog)
        if dialog == expected { return true }
        if expected.hasPrefix("~") || dialog.hasPrefix("~"),
           let expectedHome = stripHomePrefix(expected),
           let dialogHome = stripHomePrefix(dialog)
        {
            return expectedHome == dialogHome
        }
        return false
    }

    private nonisolated static func normalizeTrustPath(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.hasPrefix("/private/var/") || trimmed.hasPrefix("/private/tmp/") {
            trimmed.removeFirst("/private".count)
        }
        return trimmed
    }

    private nonisolated static func stripHomePrefix(_ path: String) -> String? {
        if path == "~" { return "" }
        if path.hasPrefix("~/") { return String(path.dropFirst(2)) }
        for prefix in ["/Users/", "/home/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            guard let slash = rest.firstIndex(of: "/") else { return "" }
            return String(rest[rest.index(after: slash)...])
        }
        return nil
    }

    /// Why the Agent is Blocked, said in place of the key pad, for a
    /// program whose prompt would act on its keys: only OpenCode. The
    /// first that applies: a subagent panel on `screen` covering the
    /// request, the newest turn's failure, or a likely failed model
    /// request.
    private func whyBlocked(on screen: ANSIScreen?, showsDialog: Bool = false) -> String? {
        if readRexRequests != nil, showsDialog || screen == nil {
            return String(localized: "Open this Agent’s terminal to review the current prompt. Chat needs one verified, unanswered request.")
        }
        if program == .devin {
            if let screen, let hint = DevinInputBox.guidance(screen) { return hint }
            return latestFailure ?? String(localized: "Open this terminal to review Devin’s current prompt.")
        }
        if program == .droid {
            if let screen, let specific = DroidInputBox.terminalGuidance(screen.rows.map(\.trimmedText)) { return specific }
            if let latestFailure { return latestFailure }
            return String(localized: "Open this Agent’s terminal to check the prompt. Chat could not verify a Droid action on this screen.")
        }
        guard !program.offersKeysWhenBlockedWithoutDialog else { return nil }
        if let screen, OpenCodeScreenReader.read(screen).route == .subagentPanel {
            return String(localized: "OpenCode's subagent panel covers its request. Close the panel in the terminal to answer it.")
        }
        if let latestFailure {
            // A question, an exclamation, an ellipsis or a full-width
            // period ends the sentence by itself; otherwise the note's own
            // period, in the note's language, ends it.
            return Self.endsSentence(latestFailure)
                ? String(
                    localized: "OpenCode stopped with an error: \(latestFailure) Chat sends no messages while OpenCode reports Blocked, so continue in the terminal.")
                : String(
                    localized: "OpenCode stopped with an error: \(latestFailure). Chat sends no messages while OpenCode reports Blocked, so continue in the terminal.")
        }
        return String(localized: "OpenCode reports Blocked, but its screen shows no question. This usually means the model request failed. Check the terminal.")
    }

    /// Within the moment around a dialog appearing or going, when Blocked
    /// with nothing on screen is expected.
    private var isQuiet: Bool {
        guard let quietSince else { return false }
        return clock.now() - quietSince < timing.unreadableAfter
    }

    private func clear() {
        visibleClaudeRun = nil
        if screenProvedLiveComposer { screenProvedLiveComposer = false }
        if content != .none { display(.none) }
        if unreadableNote != nil { unreadableNote = nil }
        if progress != .ready { progress = .ready }
        unconfirmedFingerprint = nil
        waitingWhenSent = []
        if notice != nil { notice = nil }
        isCollapsed = false
        firstSeen = nil
        shownSessionCheck = nil
        displayedRexKey = nil
        degraded = nil
    }

    /// A recognized dialog as the generic card shows it.
    private static func excerpt(of dialog: BlockedDialog, on screen: ANSIScreen, reason: String) -> GenericDialogExcerpt {
        let rows = dialog.rows.clamped(to: screen.rows.indices)
        var numbered: [Int: String] = [:]
        for option in dialog.options {
            if let number = option.number { numbered[number] = option.label }
        }
        return GenericDialogExcerpt(
            rows: Array(screen.rows[rows]), numbered: numbered, reason: reason, fingerprint: dialog.fingerprint)
    }

    private static func isOpen(_ status: ChatToolActivity.Status) -> Bool {
        status == .running || status == .awaitingApproval
    }

    /// The newest turn's error, when that turn ended failed or its newest
    /// entry is the error: on one line, and cut after 200 characters.
    private static func latestFailure(in transcript: ChatTranscript) -> String? {
        // Without a turn of their own, the loaded entries are the turn
        // opened above them.
        let start =
            transcript.turns.last.flatMap { turn in transcript.entries.lastIndex { $0.id == turn.firstEntryID } } ?? 0
        let ending = transcript.turns.isEmpty ? transcript.precedingTurnEnd?.ending : transcript.turns.last?.ending
        let newestIsError = transcript.entries.last.flatMap(errorMessage) != nil
        guard ending == .failed || newestIsError,
            let message = transcript.entries[start...].reversed().lazy.compactMap(errorMessage).first
        else { return nil }
        var line = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if line.count > 200 {
            line = String(line.prefix(200)) + "…"
        } else if line.hasSuffix(".") {
            // The note's own period ends it.
            line.removeLast()
        }
        return line.isEmpty ? nil : line
    }

    private static func errorMessage(_ entry: ChatEntry) -> String? {
        guard case .notice(let notice) = entry.content, notice.kind == .error else { return nil }
        return notice.title
    }

    /// Whether `text` already ends its sentence, in English or Japanese
    /// punctuation, so the note adds no period of its own.
    private static func endsSentence(_ text: String) -> Bool {
        ["?", "!", "…", "。", "？", "！"].contains { text.hasSuffix($0) }
    }

    static let changedMessage = String(localized: "This prompt changed. Check it before answering.")
    private static let unreadMessage = String(localized: "Kevin couldn't read the Agent's screen, so nothing was sent.")
    private static let stoppedMessage = String(
        localized: "The dialog didn't respond the way Kevin expected, so it stopped. Finish here or in the terminal.")

    /// Why the answers stopped part way, then where to finish them.
    private static func finishThere(after reason: String) -> String {
        String(localized: "\(reason) Finish here or in the terminal.")
    }

    private static func sendFailure(_ error: any Error) -> String {
        if let refusal = error as? HerdrCoreChatTyping.Refusal { return refusal.message }
        guard let error = error as? TransportError else {
            return String(localized: "Kevin couldn't reach the Agent, so the answer may not have gone.")
        }
        return String(
            localized: "Kevin couldn't reach the Agent, so the answer may not have gone. \(error.presentation.explanation)")
    }
}

extension DialogPlanError {
    /// Why a card sent nothing, for the card.
    var message: String {
        switch self {
        case .unsupported(let reason): reason
        case .noSuchOption: String(localized: "That option isn't on the screen any more.")
        case .noFocus: String(localized: "Kevin can't tell which option is selected. Answer in the terminal.")
        case .textFieldNotEmpty:
            String(localized: "The dialog holds text typed in the terminal. Finish it there; Kevin never clears it.")
        case .needsText: String(localized: "Type an answer for this option first.")
        case .emptyText: String(localized: "Type something first.")
        case .multilineText: String(localized: "Use one line. A line break would answer early.")
        case .unsafeText: String(localized: "Remove tabs and control characters. The program would read them as keys.")
        case .emptySelection: String(localized: "Pick at least one answer.")
        case .composerDraft:
            String(localized: "Oh My Pi's input box holds a draft, so keys would go into it. Press Enter in the terminal to queue it, or clear it, then answer.")
        }
    }
}
