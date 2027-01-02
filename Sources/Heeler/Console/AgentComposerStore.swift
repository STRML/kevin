import Foundation
import Observation
import os

/// Local draft operations shared by the plain-text Composer, Snippet and Skill
/// insertion, file path insertion, and staged image attachments.
@MainActor
protocol ComposerDraftOperations: AnyObject {
    func replaceDraft(with text: String)
    func insertIntoDraft(_ text: String)
    /// Inserts a staged Host path as a word of its own (ADR 0006).
    func insertPathIntoDraft(_ path: String)
    /// True when staged images are held as visual Composer attachments
    /// instead of raw path insertions into `draft`.
    var retainsImageAttachments: Bool { get }
    func imageStagingDidBegin(operationID: UInt64)
    func imageStagingDidBegin(operationID: UInt64, kind: ComposerImageAttachment.MediaKind)
    func imageStagingDidPrepare(
        operationID: UInt64,
        preview: ComposerImageAttachment.Preview,
        progress: AttachmentStageProgress)
    func imageStagingDidProgress(operationID: UInt64, progress: AttachmentStageProgress)
    func imageStagingDidComplete(
        operationID: UInt64,
        path: String,
        preview: ComposerImageAttachment.Preview?)
    func imageStagingDidFail(
        operationID: UInt64,
        failure: ComposerStagingStore.Failure,
        preview: ComposerImageAttachment.Preview?)
    func imageStagingDidCancel(operationID: UInt64)
    func imageStagingDidDismiss(operationID: UInt64)
    func stagingDidSettle()
}

extension ComposerDraftOperations {
    var retainsImageAttachments: Bool { false }
    func imageStagingDidBegin(operationID: UInt64) {}
    func imageStagingDidBegin(operationID: UInt64, kind: ComposerImageAttachment.MediaKind) {
        imageStagingDidBegin(operationID: operationID)
    }
    func imageStagingDidPrepare(
        operationID: UInt64,
        preview: ComposerImageAttachment.Preview,
        progress: AttachmentStageProgress
    ) {}
    func imageStagingDidProgress(operationID: UInt64, progress: AttachmentStageProgress) {}
    func imageStagingDidComplete(
        operationID: UInt64,
        path: String,
        preview: ComposerImageAttachment.Preview?
    ) {}
    func imageStagingDidFail(
        operationID: UInt64,
        failure: ComposerStagingStore.Failure,
        preview: ComposerImageAttachment.Preview?
    ) {}
    func imageStagingDidCancel(operationID: UInt64) {}
    func imageStagingDidDismiss(operationID: UInt64) {}
    func stagingDidSettle() {}
}

/// Owns Agent detail's local draft and delivery state. Draft edits do not
/// touch Transport. Send delivers through one `agent.prompt` RPC, except
/// when Agent Status is Blocked: then the terminal's policy inserts into the
/// live Attach PTY without Enter, and Chat's refuses.
///
/// Both surfaces share the one draft; each message remembers which surface
/// sent it.
@MainActor
@Observable
final class AgentComposerStore: ComposerDraftOperations {
    struct Message: Identifiable, Equatable {
        let id: UUID
        let text: String
        let route: ComposerRoute
        let stagedImagePaths: [String]
        fileprivate var droidSessionID: String? = nil
        fileprivate var shownOwnerAtSend: String? = nil
        fileprivate let draftText: String
        fileprivate var stagedImages: [ComposerImageAttachment]
        fileprivate var agentWasWorkingAtSend: Bool
        fileprivate var statusRevisionAtSend: UInt64
        fileprivate var observedWorkingAfterSend: Bool
        /// Attach-inserted Blocked drafts are acked by the PTY write. They
        /// do not claim Working/Done from later status pushes.
        fileprivate var tracksAgentProgress: Bool
        fileprivate(set) var state: DeliveryState
    }

    enum DeliveryState: Equatable {
        case sending
        case delivered(AgentProgress)
        case failed(String)
        /// `agent.prompt` succeeded but the text stayed in the Agent's input
        /// box. Never resent: the user decides in the terminal.
        case undelivered
        /// A herdr-core step got no answer, so the paste or its submit may
        /// still reach the program. Retry refuses it: the user decides what the
        /// terminal shows.
        case outcomeUnknown
    }

    enum AgentProgress: Equatable {
        case acknowledged
        case agentBusy
        case working
        case done
    }

    /// How Send finished. `.deliveredViaAttach` is the view's cue to present
    /// the tools keyboard so the user can Enter or Esc themselves.
    enum SendResult: Equatable {
        case ignored
        case deliveredViaPrompt
        case deliveredViaAttach
        /// A checked Send pasted and pressed the submit key after its checks.
        case submittedViaAttach
        case failed
        /// The policy declined the draft, which is back in the Composer.
        case refused(ComposerRefusal)
        /// A checked step got no answer. The message stays as it is.
        case outcomeUnknown
    }

    private static let log = Logger(subsystem: AppIdentity.bundleID, category: "Composer")

    private(set) var messages: [Message] = []
    private(set) var draft = "" {
        didSet {
            if draft != oldValue {
                if notice != nil {
                    notice = nil
                }
                onDraftChanged?(draft)
            }
        }
    }
    /// Invoked whenever `draft` changes, allowing the Console to persist
    /// unsent drafts across background eviction.
    @ObservationIgnored var onDraftChanged: (@MainActor (String) -> Void)?
    /// Staged and uploading images attached above the text input.
    private(set) var imageAttachments: [ComposerImageAttachment] = []
    private struct StoredDraft {
        var text: String
        var selection: NSRange
        var attachments: [ComposerImageAttachment]
    }

    @ObservationIgnored private var parkedDrafts: [String: StoredDraft] = [:]
    private var draftOwner: String?
    private var draftForeground: String?
    private var tracksDraftSession = false

    func droidDraftMatches(_ foreground: String?) -> Bool { draftMatches(foreground) }

    func draftMatches(_ foreground: String?) -> Bool {
        foreground != nil && foreground == draftOwner && foreground == draftForeground
    }

    /// Keep terminal input and staged files with the conversation that
    /// owned the Composer when they were picked. Let active upload callbacks
    /// settle on that draft before parking it.
    private var draftProgram: ChatProgram = .droid

    func bindDroidDraft(to session: String?, program: ChatProgram? = nil) {
        bindChatDraft(to: session, program: program)
    }

    func bindChatDraft(to session: String?, program: ChatProgram? = nil) {
        if let program { draftProgram = program }
        tracksDraftSession = true
        draftForeground = session
        guard let session, session != draftOwner else { return }
        if let old = draftOwner {
            guard !imageAttachments.contains(where: { $0.phase.isPending }), queuedFileSelections.isEmpty,
                  staging?.canBegin != false else { return }
            if !draft.isEmpty || !imageAttachments.isEmpty {
                parkedDrafts[old] = .init(text: draft, selection: draftSelection, attachments: imageAttachments)
            }
            let kept = parkedDrafts.removeValue(forKey: session)
            replaceDraft(with: kept?.text ?? "")
            if let kept { draftSelection = kept.selection }
            imageAttachments = kept?.attachments ?? []
        }
        draftOwner = session
    }

    /// A rejected proposal opens Droid's Spec composer. Its reply uses the
    /// same checked delivery path without taking text or files from Chat.
    func sendDroidRevision(_ revision: BlockedCardStore.DroidRevision, policy: ComposerDeliveryPolicy,
                           readScreen: @escaping @MainActor () async throws -> ANSIScreen) async -> Bool {
        guard !revision.isSending, !revision.outcomeUnknown, droidDraftMatches(revision.session),
              !revision.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        revision.isSending = true
        defer { revision.isSending = false }
        let sender = AgentComposerStore(target: target, initialStatus: agentStatus, checkedSend: checkedSend, prompt: prompt)
        sender.bindDroidDraft(to: revision.session, program: draftProgram)
        sender.replaceDraft(with: revision.text)
        var delivery = policy
        delivery.requiresSpec = true
        delivery.prependingPreflight { _ in
            guard let screen = try? await readScreen(),
                  self.draftProgram == .devin ? DevinInputBox.isPlan(screen) && DevinInputBox.read(screen).isSendable : DroidInputBox.isEmptySpec(screen),
                  self.droidDraftMatches(revision.session) else {
                return .inputNotReady(String(localized: "Open this proposal’s empty message field in the terminal."))
            }
            return nil
        }
        switch await sender.send(policy: delivery) {
        case .deliveredViaPrompt, .deliveredViaAttach, .submittedViaAttach: return true
        case .outcomeUnknown, .failed:
            revision.outcomeUnknown = true
            revision.notice = String(localized: "Check the terminal to see whether your feedback arrived.")
        default:
            revision.notice = String(localized: "Check the proposal’s message field in the terminal before sending feedback.")
        }
        return false
    }

    private func draftRefusal(owner: String?, route: ComposerRoute) -> SendResult? {
        guard tracksDraftSession, route == .chat, owner == nil || owner != draftForeground else { return nil }
        return .refused(.inputNotReady(draftProgram.draftOwnerGuidance))
    }

    /// Recovery keeps the draft editable, but never queues it for delivery.
    var isConnectionAvailable = true
    /// tmux offers Stop while the Agent is Blocked as well as Working.
    var offersStopWhileBlocked = false
    /// Why the last Send or Retry was refused. Changing the draft ends it,
    /// as does the next Send that goes; a transient refusal also ends when
    /// Agent Status changes, since the Agent it described has moved on.
    private(set) var notice: ComposerNotice?
    /// UTF-16 caret/selection, matching the Composer text view.
    private(set) var draftSelection = NSRange(location: 0, length: 0)
    /// Stop's wait, per Agent like the draft: the other surface, a rebuilt
    /// one or a reconnect finds an Esc still waiting on the Agent.
    let stop: AgentComposerStopStore
    /// Voice Input for this draft (ADR 0036). Send waits while it records
    /// or transcribes, so the text always has a draft to land in.
    let voice: ComposerVoiceInput
    /// How the recorder's Send delivers the draft once the text lands: the
    /// policy of the surface and window whose Send was tapped, since the
    /// same Composer can be open on another surface or in another window.
    @ObservationIgnored private var voiceSendPolicy: ComposerDeliveryPolicy?
    /// Bumped when On Device's Stop has landed its text; the view puts the
    /// caret in the input.
    private(set) var voiceFocusRequests = 0
    /// Bumped when tapping a terminal write-in option asks to focus the Composer.
    private(set) var writeInFocusRequests = 0
    /// Live write-in option state observed on the bound terminal screen.
    private(set) var screenWriteInState: TerminalWriteInState = .empty
    /// Write-in option explicitly chosen on the terminal (or injected by tests).
    private(set) var tappedWriteInTarget: TerminalWriteInTarget?

    private let target: String
    private var agentStatus: AgentStatus
    private(set) var isWorkingInBackgroundOnly = false
    private var statusRevision: UInt64 = 0
    private let statusUpdates: AsyncStream<ConsoleStore.AgentStatusUpdate>?
    /// Pace and budget for waiting out a fresh Agent's launch on
    /// `agent_not_ready`; the defaults mirror the transport's
    /// shell-readiness wait (`startAgentAwaitingShell`). Tests inject
    /// smaller values so the wait itself stays under test.
    private let agentNotReadyRetryDelay: Duration
    private let agentNotReadyRetryBudget: Duration
    private let prompt: @Sendable (AgentPromptParams) async throws -> Agent
    /// How this Host's projection delivers instead of `prompt`, when it checks
    /// Send itself (ADR 0035).
    @ObservationIgnored private let checkedSend: (any CheckedComposerSend)?
    @ObservationIgnored private var hasOpened = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    /// The detail screen's live Attach writer. Weak: Composer outlives any
    /// one Attach pipeline (reconnect replacement), and a dead writer must
    /// fail the Blocked path rather than retain a stale session.
    @ObservationIgnored private weak var attachInput: TerminalInputController?
    /// ADR 0006 picker path. Weak through the bind so staging can keep the
    /// Composer as its draft owner without a retain cycle.
    @ObservationIgnored private weak var staging: ComposerStagingStore?
    /// Queued image selections waiting for `ComposerStagingStore.begin(_:)`.
    @ObservationIgnored private var queuedImageSelections: [UUID: any ImageSelection] = [:]
    /// Queued video file selections represented as pills in `imageAttachments`.
    @ObservationIgnored private var queuedVideoSelections: [UUID: any FileSelection] = [:]
    /// Queued non-video file selections waiting for `ComposerStagingStore.begin(_:)`.
    @ObservationIgnored private var queuedFileSelections: [any FileSelection] = []
    /// Maps active `ComposerStagingStore` operation ids to attachment ids.
    @ObservationIgnored private var activeImageOperations: [UInt64: UUID] = [:]
    @ObservationIgnored private var removedImageOperations: Set<UInt64> = []
    /// Identifies the queued attachment currently entering `staging.begin(_:)`.
    @ObservationIgnored private var startingQueuedAttachmentID: UUID?
    /// Set by ``abandonDroppedImagesForTeardown()`` so leave/cancel events
    /// cannot start the next queued upload.
    @ObservationIgnored private var isTearingDownImages = false
    /// Tracks local `PreparedImage` files owned by this store so `deinit`
    /// removes any uncollected temporary copies safely across isolation.
    @ObservationIgnored private let retainedPreviewURLs = OSAllocatedUnfairLock(initialState: Set<URL>())
    /// Tracks temporary inbox directories for queued file selections so `deinit`
    /// removes unstarted drop copies safely across isolation.
    @ObservationIgnored private let retainedInboxURLs = OSAllocatedUnfairLock(initialState: Set<URL>())
    /// The editor holds marked text. Writing the draft then would destroy
    /// it, so Voice Input's text waits until the composition ends.
    @ObservationIgnored private var isEditorComposing = false

    init(
        target: String,
        initialStatus: AgentStatus = .idle,
        statusUpdates: AsyncStream<ConsoleStore.AgentStatusUpdate>? = nil,
        agentNotReadyRetryDelay: Duration = AgentComposerStore.defaultAgentNotReadyRetryDelay,
        agentNotReadyRetryBudget: Duration = AgentComposerStore.defaultAgentNotReadyRetryBudget,
        stop: AgentComposerStopStore = AgentComposerStopStore(),
        checkedSend: (any CheckedComposerSend)? = nil,
        voice: ComposerVoiceInput = ComposerVoiceInput(),
        prompt: @escaping @Sendable (AgentPromptParams) async throws -> Agent
    ) {
        self.target = target
        agentStatus = initialStatus
        self.statusUpdates = statusUpdates
        self.stop = stop
        self.checkedSend = checkedSend
        self.voice = voice
        self.agentNotReadyRetryDelay = agentNotReadyRetryDelay
        self.agentNotReadyRetryBudget = agentNotReadyRetryBudget
        self.prompt = prompt
        voice.onTranscript = { [weak self] in self?.insertVoiceTextIfReady() }
    }

    /// The shell-readiness wait in `HeelerSSHTransport.startAgentAwaitingShell`
    /// ends once herdr accepts `agent.start`, and since 0.8.0 herdr accepts it
    /// while the agent is still booting (`launch_pending`), so the first
    /// `agent.prompt` can race the launch; the composer waits that out with
    /// the same pace and budget.
    private static let defaultAgentNotReadyRetryDelay: Duration = .milliseconds(500)
    private static let defaultAgentNotReadyRetryBudget: Duration = .seconds(10)

    deinit {
        statusTask?.cancel()
        let urls = retainedPreviewURLs.withLock { urls -> Set<URL> in
            let copy = urls
            urls.removeAll()
            return copy
        }
        let inboxURLs = retainedInboxURLs.withLock { urls -> Set<URL> in
            let copy = urls
            urls.removeAll()
            return copy
        }
        for url in urls.union(inboxURLs) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    var retainsImageAttachments: Bool { true }

    var readyImagePaths: [String] {
        imageAttachments.compactMap(\.phase.readyPath)
    }

    var hasPendingImages: Bool {
        imageAttachments.contains(where: \.phase.isPending)
    }

    var hasPendingDroppedImages: Bool {
        hasPendingImages
    }

    var hasUnsentDraft: Bool {
        !draft.isEmpty
            || !imageAttachments.isEmpty
            || !parkedDrafts.isEmpty
            || !queuedImageSelections.isEmpty
            || !queuedVideoSelections.isEmpty
            || !queuedFileSelections.isEmpty
            || !activeImageOperations.isEmpty
            || voice.blocksSend
            || messages.contains(where: { $0.state == .sending })
    }

    /// The text Send delivers: typed prose plus any ready staged image paths.
    var composedDraft: String {
        Self.composePrompt(draft: draft, imagePaths: readyImagePaths)
    }

    static func composePrompt(draft: String, imagePaths: [String]) -> String {
        guard !imagePaths.isEmpty else { return draft }
        let joinedPaths = imagePaths.joined(separator: " ") + " "
        guard draft.contains(where: { !$0.isWhitespace }) else { return joinedPaths }
        if let last = draft.last, last.isWhitespace {
            return draft + joinedPaths
        }
        return "\(draft) \(joinedPaths)"
    }

    var canSend: Bool {
        isConnectionAvailable && !hasPendingImages && !voice.blocksSend
            && (!readyImagePaths.isEmpty || draft.contains(where: { !$0.isWhitespace }))
    }

    /// VoiceOver hint for the Send button. Pending images/videos and Voice Input
    /// disable Send.
    var sendAccessibilityHint: String {
        if !isConnectionAvailable {
            return String(localized: "Waiting for the Host connection")
        }
        if hasPendingImages {
            let hasPendingImage = imageAttachments.contains { $0.kind == .image && $0.phase.isPending }
            if !hasPendingImage, imageAttachments.contains(where: { $0.kind == .video && $0.phase.isPending }) {
                return String(localized: "Waiting for video…")
            }
            return String(localized: "Waiting for image…")
        }
        return voice.blocksSend
            ? String(localized: "Waiting for Voice Input…")
            : String(localized: "Delivers the complete draft to the Agent")
    }

    func replaceDraft(with text: String) {
        draft = text
        draftSelection = NSRange(location: (text as NSString).length, length: 0)
    }

    func clearDraft() {
        guard !draft.isEmpty || draftSelection != NSRange(location: 0, length: 0) else { return }
        draft = ""
        draftSelection = NSRange(location: 0, length: 0)
    }

    /// Detaches draft persistence and clears the live/parked draft when a
    /// pane closes, departs, or its Host is removed so a late refused send
    /// cannot repopulate disk state or reuse a stale draft.
    func retireDraft() {
        onDraftChanged = nil
        parkedDrafts.removeAll()
        if !draft.isEmpty || draftSelection != NSRange(location: 0, length: 0) {
            draft = ""
            draftSelection = NSRange(location: 0, length: 0)
        }
    }

    /// Inserts at the current caret, or replaces the current selection. This
    /// is the Snippet / Skill / staged-path insertion path: the draft changes
    /// and nothing is submitted.
    func insertIntoDraft(_ text: String) {
        let range = Self.clamped(draftSelection, to: draft)
        draft = (draft as NSString).replacingCharacters(in: range, with: text)
        draftSelection = NSRange(
            location: range.location + (text as NSString).length,
            length: 0)
    }

    /// At the caret, with a space before it unless the text there already ends
    /// in whitespace, and one after it, so the path never runs into a word.
    func insertPathIntoDraft(_ path: String) {
        let range = Self.clamped(draftSelection, to: draft)
        insertIntoDraft(Self.pathInsertion(path, after: (draft as NSString).substring(to: range.location)))
    }

    private static func pathInsertion(_ path: String, after text: String) -> String {
        guard let last = text.last, !last.isWhitespace else { return "\(path) " }
        return " \(path) "
    }

    func setDraftSelection(_ range: NSRange) {
        let clamped = Self.clamped(range, to: draft)
        guard draftSelection != clamped else { return }
        draftSelection = clamped
    }

    /// Typing and selection changes from the Composer text view. Unlike
    /// ``replaceDraft(with:)``, this keeps the view's caret.
    func applyEditorDraft(_ text: String, selection: NSRange) {
        let clamped = Self.clamped(selection, to: text)
        if draft != text {
            draft = text
        }
        if draftSelection != clamped {
            draftSelection = clamped
        }
    }

    /// Whether the editor holds marked text, from the input method.
    func setEditorComposing(_ composing: Bool) {
        guard isEditorComposing != composing else { return }
        isEditorComposing = composing
        if !composing { insertVoiceTextIfReady() }
    }

    /// The recorder's Send: stops recording, and once the text lands sends
    /// the draft through `policy`, the Send of the surface it was tapped on.
    func sendVoice(using session: VoiceInputSession, policy: ComposerDeliveryPolicy) {
        voiceSendPolicy = policy
        session.stop(voice, sending: true)
    }

    /// Voice Input's one insertion, at the caret like a Snippet. Send waited
    /// all along, so the draft it lands in is the one the user is editing.
    /// The streaming recorder shows its text after the whole draft, so it
    /// lands there, with the caret after it (ADR 0043). A recording stopped
    /// with Send then sends the draft through the policy its Send was tapped
    /// with; one stopped with Stop while streaming asks for the input's focus,
    /// so typing carries on.
    private func insertVoiceTextIfReady() {
        guard !isEditorComposing, let landed = voice.takeDraftText() else { return }
        let sendPolicy = voiceSendPolicy
        voiceSendPolicy = nil
        if !landed.text.isEmpty {
            if voice.streams {
                draftSelection = NSRange(location: (draft as NSString).length, length: 0)
            }
            insertVoiceText(landed.text)
        }
        if landed.sends, let sendPolicy {
            Task { await send(policy: sendPolicy) }
        } else if voice.streams, !landed.text.isEmpty {
            voiceFocusRequests += 1
        }
    }

    private func insertVoiceText(_ text: String) {
        let range = Self.clamped(draftSelection, to: draft)
        let characters = draft as NSString
        let before = range.location > 0
            ? characters.substring(
                with: characters.rangeOfComposedCharacterSequence(at: range.location - 1)).last
            : nil
        let end = NSMaxRange(range)
        let after = end < characters.length
            ? characters.substring(with: characters.rangeOfComposedCharacterSequence(at: end)).first
            : nil
        insertIntoDraft(VoiceInputSpacing.fitted(text, after: before, before: after))
    }

    /// Binds ``ComposerStagingStore`` so queued picks, pastes, and drops stage
    /// one operation at a time and feed visual attachments above the input.
    /// `AgentComposerSession` binds its staging once.
    func bindStaging(_ staging: ComposerStagingStore) {
        self.staging = staging
        isTearingDownImages = false
        startNextQueuedImageIfNeeded()
    }

    /// Queues one or more image selections (Photos picker, Paste Image, or drop)
    /// as visual attachments above the input, staging them sequentially.
    func enqueueImages(_ selections: [any ImageSelection]) {
        guard !selections.isEmpty else { return }
        for selection in selections {
            enqueueQueuedSelection(selection)
        }
        startNextQueuedImageIfNeeded()
    }

    /// Queues one file selection (e.g., a pasted or dropped video) for staging
    /// through `FilePreparer` / `stageFile`.
    func enqueueFile(_ selection: any FileSelection) {
        enqueueQueuedFile(selection)
        startNextQueuedImageIfNeeded()
    }

    /// Maps a drop onto draft text insertion, queued image attachments, and/or
    /// queued video/file uploads. Empty and unsupported items are skipped
    /// without touching the draft or submitting it.
    func acceptDrop(_ items: [ComposerDropItem]) {
        for item in items {
            switch item {
            case .text(let text):
                guard !text.isEmpty else { continue }
                insertIntoDraft(text)
            case .image(let data, _):
                guard !data.isEmpty else { continue }
                enqueueQueuedSelection(DataImageSelection(data: data))
            case let .file(url, cleanupURL):
                enqueueQueuedFile(URLFileSelection(url: url, cleanupURL: cleanupURL))
            case .oversizedFile:
                enqueueQueuedFile(FailingFileSelection(error: .sourceTooLarge, isVideo: true))
            case .unsupported:
                continue
            }
        }
        startNextQueuedImageIfNeeded()
    }

    func removeImageAttachment(id: UUID) {
        guard let index = imageAttachments.firstIndex(where: { $0.id == id }) else { return }
        switch imageAttachments[index].phase {
        case .queued:
            queuedImageSelections[id] = nil
            if let video = queuedVideoSelections.removeValue(forKey: id) {
                if let cleanupURL = video.cleanupURL {
                    _ = retainedInboxURLs.withLock { $0.remove(cleanupURL) }
                }
                video.discard()
            }
            let removed = imageAttachments.remove(at: index)
            releaseLocalPreviewIfUnreferenced(removed.preview)
        case .preparing, .uploading:
            let ops = activeImageOperations.filter { $0.value == id }.map(\.key)
            for op in ops {
                activeImageOperations[op] = nil
                removedImageOperations.insert(op)
            }
            terminalPastes[id] = nil
            let removed = imageAttachments.remove(at: index)
            releaseLocalPreviewIfUnreferenced(removed.preview)
            if let staging, !ops.isEmpty {
                staging.perform(.cancel)
            }
        case .failed:
            let ops = activeImageOperations.filter { $0.value == id }.map(\.key)
            for op in ops {
                activeImageOperations[op] = nil
                removedImageOperations.insert(op)
            }
            terminalPastes[id] = nil
            let removed = imageAttachments.remove(at: index)
            releaseLocalPreviewIfUnreferenced(removed.preview)
            if let staging, !ops.isEmpty {
                staging.perform(.dismiss)
            }
        case .ready(let path):
            let removed = imageAttachments.remove(at: index)
            notice = nil
            releaseLocalPreviewIfUnreferenced(removed.preview)
            if let staging,
                case .completed(let outcome) = staging.state,
                outcome.path == path
            {
                staging.perform(.dismiss)
            }
        }
    }

    func retryImageAttachment(id: UUID) {
        guard activeImageOperations.values.contains(id),
            let attachment = imageAttachments.first(where: { $0.id == id }),
            case .failed(_, let isRetryable) = attachment.phase,
            isRetryable
        else { return }
        staging?.perform(.retry)
    }

    /// Clears pending/queued image and file uploads before staging teardown
    /// while preserving any image attachments that have already finished staging.
    func abandonDroppedImagesForTeardown() {
        isTearingDownImages = true
        queuedImageSelections.removeAll()
        let abandonedVideos = Array(queuedVideoSelections.values)
        queuedVideoSelections.removeAll()
        let abandonedFiles = queuedFileSelections
        queuedFileSelections.removeAll()
        for file in abandonedVideos + abandonedFiles {
            if let cleanupURL = file.cleanupURL {
                _ = retainedInboxURLs.withLock { $0.remove(cleanupURL) }
            }
            file.discard()
        }
        activeImageOperations.removeAll()
        startingQueuedAttachmentID = nil
        imageAttachments.removeAll { $0.phase.isPending }
    }

    /// Called once the staging's leave has finished: later uploads may start.
    func resumeDroppedImages() {
        isTearingDownImages = false
        startNextQueuedImageIfNeeded()
    }

    /// Completes an inline Skill suggestion: swaps the typed trigger token at
    /// the end of the draft for the full invocation. A draft that no longer
    /// ends with the token — edited under a stale suggestion — is left alone
    /// rather than mangled.
    func replaceTrailingToken(_ token: String, with text: String) {
        guard !token.isEmpty, draft.hasSuffix(token) else { return }
        draft.removeLast(token.count)
        draft.append(text)
        draftSelection = NSRange(location: (draft as NSString).length, length: 0)
    }

    func open() {
        guard !hasOpened else { return }
        hasOpened = true
        guard let statusUpdates else { return }
        statusTask = Task { [weak self] in
            for await update in statusUpdates {
                guard !Task.isCancelled, let self else { return }
                if let status = update.status {
                    self.agentStatusDidChange(status)
                }
                self.workingInBackgroundOnlyDidChange(update.isWorkingInBackgroundOnly)
            }
        }
    }

    func end() {
        onDraftChanged = nil
        statusTask?.cancel()
        statusTask = nil
        voice.cancel()
        TerminalWriteInBridge.unbindComposer(for: attachInput)
        abandonDroppedImagesForTeardown()
    }

    /// The already-open Attach PTY writer owned by Agent detail. Blocked
    /// Send uses the same pipe as the tools keyboard.
    func bindAttachInput(_ input: TerminalInputController?) {
        if attachInput !== input {
            TerminalWriteInBridge.unbindComposer(for: attachInput)
        }
        attachInput = input
        if let input {
            screenWriteInState = TerminalWriteInBridge.bindComposer(
                for: input,
                stateChanged: { [weak self] state in
                    self?.applyScreenWriteInState(state)
                },
                activateWriteIn: { [weak self] target, requestFocus in
                    guard let self else { return false }
                    self.activateWriteIn(target, requestFocus: requestFocus)
                    return true
                })
        } else {
            screenWriteInState = .empty
            tappedWriteInTarget = nil
        }
    }

    /// The active terminal write-in prompt, either explicitly tapped or currently
    /// focused on the terminal screen.
    var activeWriteInPrompt: TerminalWriteInTarget? {
        if let tapped = tappedWriteInTarget { return tapped }
        guard agentStatus == .blocked || screenWriteInState.hasBlockedDialog else { return nil }
        return screenWriteInState.activeTarget
    }

    /// True when the user tapped a write-in option directly (so the banner can be
    /// dismissed manually), as opposed to the cursor currently sitting inside it on screen.
    var canDismissWriteInPrompt: Bool {
        tappedWriteInTarget != nil && screenWriteInState.activeTarget == nil
    }

    var writeInPlaceholder: String? {
        guard let target = activeWriteInPrompt else { return nil }
        if let number = target.optionNumber {
            return String(localized: "Answer option \(number)…")
        }
        return String(localized: "Answer prompt…")
    }

    func activateWriteIn(_ target: TerminalWriteInTarget, requestFocus: Bool = true) {
        var selected = target
        selected.isExplicitlySelected = true
        tappedWriteInTarget = selected
        if notice?.refusal == .agentBlocked { notice = nil }
        if requestFocus { writeInFocusRequests &+= 1 }
    }

    func dismissWriteInTarget() {
        tappedWriteInTarget = nil
    }

    func updateWriteInState(_ state: TerminalWriteInState) {
        applyScreenWriteInState(state)
    }

    private func applyScreenWriteInState(_ state: TerminalWriteInState) {
        screenWriteInState = state
        if !state.hasBlockedDialog && state.availableTargets.isEmpty && agentStatus != .blocked {
            tappedWriteInTarget = nil
        } else if let tapped = tappedWriteInTarget,
                  let matching = state.availableTargets.first(where: {
                    $0.ordinal == tapped.ordinal && $0.optionNumber == tapped.optionNumber
                  })
        {
            var updated = matching
            updated.isExplicitlySelected = true
            tappedWriteInTarget = updated
        }
        if state.activeTarget != nil, notice?.refusal == .agentBlocked {
            notice = nil
        }
    }

    private func activeWriteInTarget(for policy: ComposerDeliveryPolicy) -> TerminalWriteInTarget? {
        let fallback = tappedWriteInTarget
            ?? screenWriteInState.activeTarget
            ?? TerminalWriteInBridge.activeTarget(for: attachInput)
        return policy.activeBlockedWriteInTarget(fallback: fallback)
    }

    @discardableResult
    func send(policy: ComposerDeliveryPolicy = .terminal) async -> SendResult {
        noting(await sendDraft(policy: policy), policy: policy)
    }

    private enum SendAnywayAction {
        case unknownCommand(String)
        case unconfirmedInputBox(admittedCommand: String?, admittedShellCommand: Bool)
        case shellCommand
    }

    /// The refusal Send Anyway / Run Command can override now: a command
    /// outside Chat's menu, an explicit `! <command>` shell command, or an
    /// unconfirmed input-box screen check (overlay / unrecognized box). Any
    /// edit ends the notice, so a refused draft is still the text refused; a
    /// refused Retry must still be failed. Either waits for what Send or Retry
    /// would.
    private var sendAnywayAction: SendAnywayAction? {
        guard let notice else { return nil }
        let action: SendAnywayAction
        switch notice.refusal {
        case .unknownCommand(let name):
            action = .unknownCommand(name)
        case .unsafeText where notice.allowsShellCommandRun:
            action = .shellCommand
        case .unconfirmedInputBox:
            action = .unconfirmedInputBox(
                admittedCommand: notice.admittedCommand,
                admittedShellCommand: notice.allowsShellCommandRun)
        default:
            return nil
        }
        if let id = notice.retried {
            guard isConnectionAvailable,
                let message = messages.first(where: { $0.id == id }),
                case .failed = message.state
            else { return nil }
        } else if !canSend {
            return nil
        }
        return action
    }

    var canSendAnyway: Bool { sendAnywayAction != nil }

    var isShellCommandConfirmation: Bool {
        if case .shellCommand = sendAnywayAction { return true }
        return false
    }

    /// Sends a draft, or retries a failed message, refused for a command
    /// outside the menu, an explicit `!` shell command, or an unconfirmed
    /// input-box reading, after the user chose to. Every other check on
    /// `policy` still applies.
    @discardableResult
    func sendAnyway(policy: ComposerDeliveryPolicy) async -> SendResult {
        guard let action = sendAnywayAction, let notice, notice.route == policy.route else { return .ignored }
        let admitting: ComposerDeliveryPolicy
        let admittedCommand: String?
        let admittedShellCommand: Bool
        switch action {
        case .unknownCommand(let name):
            admitting = policy.admitting(unknownCommand: name)
            admittedCommand = name
            admittedShellCommand = false
        case .shellCommand:
            admitting = policy.admittingShellCommand()
            admittedCommand = nil
            admittedShellCommand = true
        case .unconfirmedInputBox(let priorCommand, let priorShell):
            var base = priorCommand.map { policy.admitting(unknownCommand: $0) } ?? policy
            if priorShell { base = base.admittingShellCommand() }
            admitting = base.admittingUnconfirmedInputBox()
            admittedCommand = priorCommand
            admittedShellCommand = priorShell
        }
        let result: SendResult
        if let id = notice.retried {
            result = await retry(id, policy: admitting)
        } else {
            result = await send(policy: admitting)
        }
        if case .refused(.unconfirmedInputBox) = result {
            if let admittedCommand { self.notice?.admittedCommand = admittedCommand }
            if admittedShellCommand { self.notice?.allowsShellCommandRun = true }
        }
        return result
    }

    private func sendDraft(policy: ComposerDeliveryPolicy) async -> SendResult {
        guard canSend else { return .ignored }
        if let refused = draftRefusal(owner: draftOwner, route: policy.route) { return refused }
        let promptText = composedDraft
        if let refusal = policy.validate(promptText) { return .refused(refusal) }
        let message = Message(
            id: UUID(),
            text: promptText,
            route: policy.route,
            stagedImagePaths: readyImagePaths,
            droidSessionID: draftOwner,
            shownOwnerAtSend: policy.shownDraftOwner?(),
            draftText: draft,
            stagedImages: imageAttachments,
            agentWasWorkingAtSend: agentStatus == .working,
            statusRevisionAtSend: statusRevision,
            observedWorkingAfterSend: false,
            tracksAgentProgress: true,
            state: .sending)
        draft = ""
        draftSelection = NSRange(location: 0, length: 0)
        imageAttachments = []
        stop.holdAfterSend()
        messages.append(message)
        var policy = policy
        if let refusal = await policy.prepare(message.text, for: message.droidSessionID) {
            if !(refusal == .agentBlocked && activeWriteInTarget(for: policy) != nil) {
                returnRefused(message.id, policy: policy)
                return .refused(refusal)
            }
        }
        return await deliver(message.id, policy: policy)
    }

    /// Sends a failed message again. The policy should be the one for the
    /// message's own route. A refusal leaves the message's failure as it
    /// was and becomes the notice.
    @discardableResult
    func retry(_ id: Message.ID, policy: ComposerDeliveryPolicy = .terminal) async -> SendResult {
        noting(await retryMessage(id, policy: policy), policy: policy, retried: id)
    }

    private func retryMessage(_ id: Message.ID, policy: ComposerDeliveryPolicy) async -> SendResult {
        guard isConnectionAvailable else { return .ignored }
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return .ignored }
        if let refused = draftRefusal(owner: messages[index].droidSessionID, route: policy.route) { return refused }
        guard case .failed(let reason) = messages[index].state, messages[index].route == policy.route else {
            return .ignored
        }
        if let refusal = policy.validate(messages[index].text) { return .refused(refusal) }
        messages[index].agentWasWorkingAtSend = agentStatus == .working
        messages[index].statusRevisionAtSend = statusRevision
        messages[index].observedWorkingAfterSend = false
        messages[index].tracksAgentProgress = true
        messages[index].shownOwnerAtSend = policy.shownDraftOwner?()
        messages[index].state = .sending
        var policy = policy
        if let refusal = await policy.prepare(messages[index].text, for: messages[index].droidSessionID) {
            if !(refusal == .agentBlocked && activeWriteInTarget(for: policy) != nil) {
                // The message keeps the failure it was retried for; the refusal
                // is the notice, which ends as any notice does. As the message's
                // failure it would outlast a passing hold.
                fail(id, message: reason)
                return .refused(refusal)
            }
        }
        return await deliver(id, policy: policy)
    }

    /// Why a send was held, for the log: Kevin's own wording, and never any of
    /// the draft, which the command names would carry.
    private static func reason(of refusal: ComposerRefusal) -> String {
        switch refusal {
        case .unknownCommand, .commandAwaitsIdle, .commandUnavailable: "a command the menu does not offer"
        default: refusal.message
        }
    }

    /// Keeps a refusal as the notice; any other outcome ends the last one.
    /// A refusal shows even when Agent Status changed under the Send: the
    /// draft came back, and the notice is the only word of why. The next
    /// change that ends it still does.
    private func noting(
        _ result: SendResult, policy: ComposerDeliveryPolicy, retried: Message.ID? = nil
    ) -> SendResult {
        if case .refused(let refusal) = result {
            let reason = Self.reason(of: refusal)
            Self.log.notice("Composer held a send: \(reason, privacy: .public)")
            AppLog.event(
                .warn, .composer, "Composer refused text submission",
                fields: [
                    "route": "\(policy.route)",
                    "refusal": "\(refusal)",
                    "reason": reason,
                    "agentStatus": "\(agentStatus)",
                ])
            let refusedText: String = if let retried, let message = messages.first(where: { $0.id == retried }) {
                message.text
            } else {
                composedDraft
            }
            let allowsShellCommandRun: Bool = if case .unsafeText = refusal, policy.supportsShellCommand {
                ChatSendRules.shellCommandBody(in: refusedText) != nil
            } else {
                false
            }
            notice = ComposerNotice(
                refusal: refusal, route: policy.route, conversation: policy.conversation?(),
                retried: retried, allowsShellCommandRun: allowsShellCommandRun)
        } else {
            notice = nil
        }
        return result
    }

    /// Chat follows another conversation, or none: a refusal about the
    /// input box described the one it followed, so it ends. Noted after the
    /// change, as when the Send's own check moved Chat, it stays.
    func conversationDidChange(to conversation: Int) {
        guard let notice, let noted = notice.conversation, noted != conversation,
            notice.refusal.clearsOnConversationChange
        else { return }
        self.notice = nil
    }

    /// What `refusal` held the Send for is over, with no Agent Status
    /// change or edit to say so: its notice gives way to `replacement`, for
    /// the same surface and conversation, which ends as any notice does.
    /// Any other notice stays.
    func replaceNotice(_ refusal: ComposerRefusal, with replacement: ComposerRefusal) {
        guard let notice, notice.refusal == refusal else { return }
        self.notice = ComposerNotice(
            refusal: replacement, route: notice.route, conversation: notice.conversation, retried: notice.retried)
    }

    /// Removes a failed or unanswered echo and restores all of its text to the
    /// draft. If the user has already started another draft, both are kept in
    /// order. An unanswered one is the user's call, having seen the terminal.
    func withdrawToDraft(_ id: Message.ID) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        switch messages[index].state {
        case .failed, .outcomeUnknown: returnToDraft(id)
        case .sending, .delivered, .undelivered: break
        }
    }

    func returnWithdrawnToDraft(_ id: Message.ID) {
        guard let index = messages.firstIndex(where: { $0.id == id }), case .delivered = messages[index].state
        else { return }
        if messages[index].stagedImages.isEmpty {
            messages[index].stagedImages = messages[index].stagedImagePaths.map { path in
                let isVideo = HostFileKind(name: (path as NSString).lastPathComponent) == .video
                return ComposerImageAttachment(kind: isVideo ? .video : .image, phase: .ready(path: path))
            }
        }
        returnToDraft(id)
    }

    private func returnRefused(_ id: Message.ID, policy: ComposerDeliveryPolicy) {
        if let index = messages.firstIndex(where: { $0.id == id }), let owner = messages[index].droidSessionID,
           messages[index].shownOwnerAtSend == owner, let shown = policy.shownDraftOwner?(), shown != owner {
            bindChatDraft(to: shown)
            if draftOwner == shown { messages[index].droidSessionID = shown }
        }
        returnToDraft(id)
    }

    /// Removes an echo and puts its text and staged images back in front of
    /// whatever has been added since.
    private func returnToDraft(_ id: Message.ID) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        let removed = messages.remove(at: index)
        if let owner = removed.droidSessionID, owner != draftOwner {
            var kept = parkedDrafts[owner] ?? .init(text: "", selection: NSRange(location: 0, length: 0), attachments: [])
            kept.text = [removed.draftText, kept.text].filter { !$0.isEmpty }.joined(separator: "\n")
            kept.selection = NSRange(location: (kept.text as NSString).length, length: 0)
            kept.attachments.insert(contentsOf: removed.stagedImages, at: 0)
            parkedDrafts[owner] = kept
            return
        }
        if !removed.stagedImages.isEmpty {
            imageAttachments.insert(contentsOf: removed.stagedImages, at: 0)
        }
        let text = removed.draftText
        if !text.isEmpty {
            draft = draft.isEmpty ? text : "\(text)\n\(draft)"
            draftSelection = NSRange(location: (draft as NSString).length, length: 0)
        }
    }

    /// The Transcript recorded these, so a step with no answer reached the
    /// program after all, and nothing is left to decide about them.
    func settleUnknownOutcomes(recorded: Set<Message.ID>) {
        for index in messages.indices
        where messages[index].state == .outcomeUnknown && recorded.contains(messages[index].id) {
            messages[index].state = .delivered(.acknowledged)
            releaseStagedImages(ofMessageAt: index)
        }
    }

    func workingInBackgroundOnlyDidChange(_ isBackgroundOnly: Bool) {
        guard isWorkingInBackgroundOnly != isBackgroundOnly else { return }
        isWorkingInBackgroundOnly = isBackgroundOnly
        if isBackgroundOnly {
            stop.agentStatusChanged(to: .idle, keepWaitingWhileBlocked: offersStopWhileBlocked)
        }
    }

    func agentStatusDidChange(_ status: AgentStatus) {
        guard agentStatus != status else { return }
        agentStatus = status
        statusRevision &+= 1
        if status != .blocked && !screenWriteInState.hasBlockedDialog {
            tappedWriteInTarget = nil
        }
        stop.agentStatusChanged(to: status, keepWaitingWhileBlocked: offersStopWhileBlocked)
        if notice?.refusal.endsWhenStatusBecomes(status) == true { notice = nil }
        for index in messages.indices {
            guard messages[index].tracksAgentProgress else { continue }
            if status == .working,
                messages[index].statusRevisionAtSend != statusRevision
            {
                messages[index].observedWorkingAfterSend = true
            }
            guard case .delivered(let progress) = messages[index].state else { continue }
            switch status {
            case .working
                where progress != .done && messages[index].observedWorkingAfterSend:
                messages[index].state = .delivered(.working)
            case .done
                where messages[index].observedWorkingAfterSend
                    || !messages[index].agentWasWorkingAtSend:
                messages[index].state = .delivered(.done)
            case .idle where messages[index].observedWorkingAfterSend:
                messages[index].state = .delivered(.done)
            default:
                break
            }
        }
    }

    private func deliver(_ id: Message.ID, policy: ComposerDeliveryPolicy) async -> SendResult {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return .ignored }
        if let refusal = draftRefusal(owner: messages[index].droidSessionID, route: policy.route) {
            returnToDraft(id)
            return refusal
        }
        let text = messages[index].text
        if let writeIn = activeWriteInTarget(for: policy),
           agentStatus == .blocked || writeIn.isDialogOnScreen || writeIn.isExplicitlySelected
        {
            return await deliverWriteIn(id, text: text, target: writeIn, policy: policy)
        }
        if let submit = policy.submitChat {
            guard agentStatus != .blocked else { return deliverWhileBlocked(id, text: text, policy: policy) }
            let outgoing = policy.outgoingText(text)
            let outcome = await submit(id, outgoing)
            return finishChecked(id, outgoing: outgoing, policy: policy, outcome: outcome, success: .deliveredViaPrompt)
        }
        if let checkedSend {
            return await deliverChecked(id, text: text, policy: policy, using: checkedSend)
        }
        if agentStatus == .blocked {
            return deliverWhileBlocked(id, text: text, policy: policy)
        }
        let outgoing = policy.outgoingText(text)
        let input = attachInput
        let generation = input?.liveGeneration
        do {
            let params = AgentPromptParams(target: target, text: outgoing)
            if policy.requiresSinglePrompt {
                if let refusal = await policy.writeVerification?.refusal() {
                    returnToDraft(id)
                    return .refused(refusal)
                }
                _ = try await prompt(params)
            }
            else { _ = try await promptWaitingOutLaunch(params) }
            guard let acknowledgedIndex = messages.firstIndex(where: { $0.id == id }) else {
                return .ignored
            }
            messages[acknowledgedIndex].state = .delivered(
                progressAfterAcknowledgment(for: messages[acknowledgedIndex]))
            releaseStagedImages(ofMessageAt: acknowledgedIndex)
            if let input, let generation {
                input.recordSubmitted(outgoing, generation: generation)
            }
            if let verify = policy.verify {
                Task { [weak self] in
                    guard !(await verify(outgoing)) else { return }
                    self?.markUndelivered(id)
                }
            }
            return .deliveredViaPrompt
        } catch {
            if Self.isAgentBlocked(error) {
                if let writeIn = activeWriteInTarget(for: policy) {
                    return await deliverWriteIn(id, text: text, target: writeIn, policy: policy)
                }
                return deliverWhileBlocked(id, text: text, policy: policy)
            }
            if policy.requiresSinglePrompt {
                if Self.isAgentNotReady(error) || error is HerdrAPIError {
                    returnToDraft(id)
                    return .refused(.inputNotReady(Self.message(for: error)))
                }
                return finishChecked(id, outgoing: outgoing, policy: policy, outcome: .outcomeUnknown, success: .deliveredViaPrompt)
            }
            return fail(id, message: Self.message(for: error))
        }
    }

    private func deliverChecked(
        _ id: Message.ID, text: String, policy: ComposerDeliveryPolicy, using checkedSend: any CheckedComposerSend
    ) async -> SendResult {
        let outgoing = policy.outgoingText(text)
        guard TerminalTextSafety.containsOnlySafeScalars(outgoing) else {
            return fail(id, message: Self.unsafeTextMessage)
        }
        let outcome = await checkedSend.send(
            outgoing, route: policy.route, attach: policy.coreAttach, verifying: policy.writeVerification,
            asShellCommand: policy.submitsAsShellCommand)
        if case .refused(.agentBlocked) = outcome,
           let writeIn = activeWriteInTarget(for: policy)
        {
            return await deliverWriteIn(id, text: text, target: writeIn, policy: policy)
        }
        return finishChecked(id, outgoing: outgoing, policy: policy, outcome: outcome, success: .submittedViaAttach)
    }

    private func finishChecked(
        _ id: Message.ID, outgoing: String, policy: ComposerDeliveryPolicy, outcome: CheckedSendOutcome, success: SendResult
    ) -> SendResult {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return .ignored }
        switch outcome {
        case .submitted:
            withheld = nil
            messages[index].state = .delivered(progressAfterAcknowledgment(for: messages[index]))
            releaseStagedImages(ofMessageAt: index)
            if let verify = policy.verify {
                Task { [weak self] in
                    guard !(await verify(outgoing)) else { return }
                    self?.markUndelivered(id)
                }
            }
            return success
        case .refused(let refusal):
            let held = messages[index]
            returnRefused(id, policy: policy)
            if case .notSubmitted = refusal, let ticket = checkedSend?.withheldTicket {
                withheld = (held, ticket)
            }
            return .refused(refusal)
        case .failed(let message):
            return fail(id, message: message)
        case .outcomeUnknown:
            AppLog.event(
                .warn, .composer, "Composer submission outcome unknown",
                fields: [
                    "route": "\(policy.route)",
                    "agentStatus": "\(agentStatus)",
                    "textLength": "\(outgoing.count)",
                ])
            messages[index].tracksAgentProgress = false
            messages[index].state = .outcomeUnknown
            return .outcomeUnknown
        }
    }

    /// The message a checked Send pasted and did not submit, which is back in
    /// the draft and also in the program's input box, with the typing's ticket
    /// for that paste.
    private var withheld: (message: Message, ticket: UUID)?

    /// Whether the draft is still the one pasted into the program's input
    /// box, and its ticket is still the typing's, so that Enter alone would
    /// send it.
    var canSendWithheld: Bool {
        guard let withheld, let notice, checkedSend?.withheldTicket == withheld.ticket,
            isConnectionAvailable, notice.route == withheld.message.route, notice.retried == nil,
            draft == withheld.message.draftText,
            imageAttachments.map(\.id) == withheld.message.stagedImages.map(\.id)
        else { return false }
        switch notice.refusal {
        case .notSubmitted, .inputNotReady: return true
        default: return false
        }
    }

    /// Presses Enter for the draft Kevin pasted and did not submit, once the
    /// typing has checked it is still there and nothing has moved. The
    /// draft's text and images are the message then, and anything typed
    /// since stays in the draft.
    @discardableResult
    func sendWithheld(policy: ComposerDeliveryPolicy) async -> SendResult {
        guard canSendWithheld, let held = withheld, let checkedSend, held.message.route == policy.route else {
            return .ignored
        }
        let outcome = await checkedSend.submitWithheld(ticket: held.ticket, verifying: policy.writeVerification)
        switch outcome {
        case .submitted, .outcomeUnknown:
            withheld = nil
            if draft == held.message.draftText {
                draft = ""
                draftSelection = NSRange(location: 0, length: 0)
            }
            if imageAttachments.map(\.id) == held.message.stagedImages.map(\.id) { imageAttachments = [] }
            var message = held.message
            message.state = .sending
            messages.append(message)
            let result = finishChecked(
                message.id, outgoing: message.text, policy: policy, outcome: outcome, success: .submittedViaAttach)
            return noting(result, policy: policy)
        case .refused(let refusal):
            if case .notSubmitted = refusal {} else { withheld = nil }
            return noting(.refused(refusal), policy: policy)
        case .failed(let message):
            withheld = nil
            return noting(.refused(.inputNotReady(message)), policy: policy)
        }
    }

    private func deliverWhileBlocked(
        _ id: Message.ID, text: String, policy: ComposerDeliveryPolicy
    ) -> SendResult {
        guard policy.insertsIntoAttachWhenBlocked else {
            returnToDraft(id)
            return .refused(.agentBlocked)
        }
        return deliverThroughAttach(id, text: text)
    }

    /// Delivers a write-in answer (text + Enter `\r`) directly to the terminal prompt,
    /// focusing the write-in option first if needed, without blocking or extra wrapping.
    private func deliverWriteIn(
        _ id: Message.ID,
        text: String,
        target: TerminalWriteInTarget,
        policy: ComposerDeliveryPolicy
    ) async -> SendResult {
        let singleLine = TerminalTextSafety.normalizingNewlines(text)
            .replacingOccurrences(of: "\n", with: " ")
        guard TerminalTextSafety.containsOnlySafeScalars(singleLine) else {
            return fail(id, message: Self.unsafeTextMessage)
        }
        if let customDeliver = policy.deliverBlockedWriteIn {
            let outcome = await customDeliver(singleLine, target)
            if case .submitted = outcome { tappedWriteInTarget = nil }
            return finishChecked(
                id, outgoing: singleLine, policy: policy, outcome: outcome, success: .submittedViaAttach)
        }
        if !target.isFocusedOnScreen {
            if let focusHandler = TerminalWriteInBridge.focusHandler(for: attachInput) {
                _ = await focusHandler(target)
            } else if !target.focusKeys.isEmpty, let attachInput {
                for key in target.focusKeys {
                    _ = attachInput.send(Data(key.utf8))
                }
            }
        }
        guard let attachInput,
              attachInput.insertComposerDraft(singleLine),
              attachInput.send(Data([0x0D]))
        else {
            return fail(id, message: Self.missingAttachMessage)
        }
        tappedWriteInTarget = nil
        guard let deliveredIndex = messages.firstIndex(where: { $0.id == id }) else {
            return .ignored
        }
        messages[deliveredIndex].tracksAgentProgress = false
        messages[deliveredIndex].state = .delivered(.acknowledged)
        releaseStagedImages(ofMessageAt: deliveredIndex)
        return .submittedViaAttach
    }

    private func markUndelivered(_ id: Message.ID) {
        guard let index = messages.firstIndex(where: { $0.id == id }),
            case .delivered = messages[index].state
        else { return }
        messages[index].tracksAgentProgress = false
        messages[index].state = .undelivered
        releaseStagedImages(ofMessageAt: index)
    }

    /// Delivers one `agent.prompt` request, waiting out a fresh launch's
    /// `agent_not_ready` rejections first. herdr 0.8.0+ answers `agent.start`
    /// while the pane's agent is still booting (`launch_pending`), so the
    /// first prompt of a just-started Agent can beat the agent's registration
    /// on the Host and be refused with "agent wX:pY is not an active named
    /// agent" — the pane id is correct, and re-entering the session later
    /// finds it active because only time was missing. Retrying on that code
    /// alone, at a fixed pace inside a bounded budget (the transport's
    /// shell-readiness wait shape), keeps that bubble off the user's first
    /// send while a genuinely absent Agent (`agent_not_found`) still fails
    /// immediately.
    private func promptWaitingOutLaunch(
        _ params: AgentPromptParams
    ) async throws -> Agent {
        let deadline = ContinuousClock.now + agentNotReadyRetryBudget
        while true {
            do {
                return try await prompt(params)
            } catch let error where Self.isAgentNotReady(error) {
                guard ContinuousClock.now + agentNotReadyRetryDelay < deadline else {
                    throw error
                }
                try await Task.sleep(for: agentNotReadyRetryDelay)
            }
        }
    }

    /// Types the draft into the live Attach PTY without submitting. Matches
    /// tools-keyboard writes: UTF-8 bytes, no bracketed paste, no Enter.
    /// Those bytes already cross `TerminalInputController`'s writer, which
    /// indexes them; do not also `record(submitted:)` here.
    private func deliverThroughAttach(_ id: Message.ID, text: String) -> SendResult {
        guard TerminalTextSafety.containsOnlySafeScalars(text) else {
            return fail(id, message: Self.unsafeTextMessage)
        }
        guard let attachInput, attachInput.insertComposerDraft(text) else {
            return fail(id, message: Self.missingAttachMessage)
        }
        guard let deliveredIndex = messages.firstIndex(where: { $0.id == id }) else {
            return .ignored
        }
        messages[deliveredIndex].tracksAgentProgress = false
        messages[deliveredIndex].state = .delivered(.acknowledged)
        releaseStagedImages(ofMessageAt: deliveredIndex)
        return .deliveredViaAttach
    }

    @discardableResult
    private func fail(_ id: Message.ID, message: String) -> SendResult {
        guard let failedIndex = messages.firstIndex(where: { $0.id == id }) else {
            return .ignored
        }
        AppLog.event(
            .error, .composer, "Composer failed to submit text",
            fields: [
                "message": message,
                "agentStatus": "\(agentStatus)",
                "textLength": "\(messages[failedIndex].text.count)",
            ])
        messages[failedIndex].state = .failed(message)
        return .failed
    }

    private static func isAgentNotReady(_ error: any Error) -> Bool {
        if let apiError = error as? HerdrAPIError {
            return apiError.code == "agent_not_ready"
        }
        if let transportError = error as? TransportError,
            case .apiRejected(let code, _) = transportError
        {
            return code == "agent_not_ready"
        }
        return false
    }

    private static func isAgentBlocked(_ error: any Error) -> Bool {
        if let apiError = error as? HerdrAPIError {
            return apiError.code == "agent_blocked"
        }
        if let transportError = error as? TransportError,
            case .apiRejected(let code, _) = transportError
        {
            return code == "agent_blocked"
        }
        return false
    }

    private func progressAfterAcknowledgment(for message: Message) -> AgentProgress {
        if message.observedWorkingAfterSend {
            switch agentStatus {
            case .working:
                return .working
            case .done, .idle:
                return .done
            default:
                break
            }
        } else if !message.agentWasWorkingAtSend,
            message.statusRevisionAtSend != statusRevision,
            agentStatus == .done
        {
            // The status stream keeps only the newest event. A fast
            // working-to-done pair can therefore arrive as Done alone.
            return .done
        }
        return message.agentWasWorkingAtSend ? .agentBusy : .acknowledged
    }

    private static let missingAttachMessage =
        String(localized: "The message could not be sent. Check the connection and retry.")
    private static let unsafeTextMessage =
        String(localized: "The message contains unsafe terminal control characters.")

    func imageStagingDidBegin(operationID: UInt64) {
        imageStagingDidBegin(operationID: operationID, kind: .image)
    }

    func imageStagingDidBegin(operationID: UInt64, kind: ComposerImageAttachment.MediaKind) {
        if let queuedID = startingQueuedAttachmentID,
            let index = imageAttachments.firstIndex(where: { $0.id == queuedID })
        {
            startingQueuedAttachmentID = nil
            queuedImageSelections[queuedID] = nil
            queuedVideoSelections[queuedID] = nil
            activeImageOperations[operationID] = queuedID
            imageAttachments[index].phase = .preparing
            return
        }
        startingQueuedAttachmentID = nil
        let id = UUID()
        activeImageOperations[operationID] = id
        imageAttachments.append(ComposerImageAttachment(id: id, kind: kind, preview: nil, phase: .preparing))
        bindPasteDestination(to: id)
    }

    func imageStagingDidPrepare(
        operationID: UInt64,
        preview: ComposerImageAttachment.Preview,
        progress: AttachmentStageProgress
    ) {
        guard let attachmentID = activeImageOperations[operationID],
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        else { return }
        imageAttachments[index].preview = preview
        imageAttachments[index].phase = .uploading(progress)
    }

    func imageStagingDidProgress(operationID: UInt64, progress: AttachmentStageProgress) {
        guard let attachmentID = activeImageOperations[operationID],
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        else { return }
        imageAttachments[index].phase = .uploading(progress)
    }

    func imageStagingDidComplete(
        operationID: UInt64,
        path: String,
        preview: ComposerImageAttachment.Preview?
    ) {
        if removedImageOperations.remove(operationID) != nil {
            releaseLocalPreviewIfUnreferenced(preview)
            return
        }
        if let attachmentID = activeImageOperations[operationID],
            let paste = terminalPastes.removeValue(forKey: attachmentID)
        {
            pasteStagedImage(path, operationID: operationID, preview: preview, using: paste)
            return
        }
        retainLocalPreview(preview)
        if let attachmentID = activeImageOperations.removeValue(forKey: operationID),
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        {
            if let preview {
                imageAttachments[index].preview = preview
            }
            imageAttachments[index].phase = .ready(path: path)
        } else if !isTearingDownImages {
            imageAttachments.append(
                ComposerImageAttachment(id: UUID(), preview: preview, phase: .ready(path: path)))
        } else {
            releaseLocalPreviewIfUnreferenced(preview)
        }
        notice = nil
    }

    /// While a terminal page shows this Composer on a Host that takes it, an
    /// image added from it goes into the Agent's input as its path, alone and
    /// with no Enter, in place of a pill. Chat leaves it nil. Which way an
    /// image goes is decided when it is added, so showing the other page
    /// while it uploads changes nothing about it.
    var pastesImagesIntoInput: (@MainActor (String) async throws -> Void)?
    private var terminalPastes: [UUID: @MainActor (String) async throws -> Void] = [:]

    private func bindPasteDestination(to attachmentID: UUID) {
        terminalPastes = terminalPastes.filter { key, _ in imageAttachments.contains { $0.id == key } }
        terminalPastes[attachmentID] = pastesImagesIntoInput
    }

    private func pasteStagedImage(
        _ path: String, operationID: UInt64, preview: ComposerImageAttachment.Preview?,
        using paste: @escaping @MainActor (String) async throws -> Void
    ) {
        if let attachmentID = activeImageOperations.removeValue(forKey: operationID),
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        {
            imageAttachments.remove(at: index)
        }
        releaseLocalPreviewIfUnreferenced(preview)
        notice = nil
        Task { [weak self] in
            do {
                try await paste(path)
            } catch {
                let reason = (error as? HerdrCoreChatTyping.Refusal)?.message ?? error.localizedDescription
                self?.notice = ComposerNotice(refusal: .inputNotReady(reason), route: .terminal)
            }
        }
    }

    func imageStagingDidFail(
        operationID: UInt64,
        failure: ComposerStagingStore.Failure,
        preview: ComposerImageAttachment.Preview?
    ) {
        if removedImageOperations.remove(operationID) != nil { return }
        guard let attachmentID = activeImageOperations[operationID],
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        else { return }
        if failure.isRetryable, let preview {
            imageAttachments[index].preview = preview
            imageAttachments[index].phase = .failed(
                message: failure.message,
                isRetryable: true)
            return
        }
        activeImageOperations[operationID] = nil
        let removed = imageAttachments.remove(at: index)
        releaseLocalPreviewIfUnreferenced(removed.preview)
    }

    func imageStagingDidCancel(operationID: UInt64) {
        if removedImageOperations.remove(operationID) != nil { return }
        if let attachmentID = activeImageOperations.removeValue(forKey: operationID),
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        {
            let removed = imageAttachments.remove(at: index)
            releaseLocalPreviewIfUnreferenced(removed.preview)
        }
    }

    func imageStagingDidDismiss(operationID: UInt64) {
        if removedImageOperations.remove(operationID) != nil { return }
        if let attachmentID = activeImageOperations.removeValue(forKey: operationID),
            let index = imageAttachments.firstIndex(where: { $0.id == attachmentID })
        {
            let removed = imageAttachments.remove(at: index)
            releaseLocalPreviewIfUnreferenced(removed.preview)
        }
    }

    func stagingDidSettle() {
        startNextQueuedImageIfNeeded()
        if tracksDraftSession { bindChatDraft(to: draftForeground) }
    }

    private func enqueueQueuedSelection(_ selection: any ImageSelection) {
        let id = UUID()
        queuedImageSelections[id] = selection
        imageAttachments.append(ComposerImageAttachment(id: id, preview: nil, phase: .queued))
        bindPasteDestination(to: id)
    }

    private func enqueueQueuedFile(_ selection: any FileSelection) {
        if let cleanupURL = selection.cleanupURL {
            _ = retainedInboxURLs.withLock { $0.insert(cleanupURL) }
        }
        if selection.isVideo {
            let id = UUID()
            queuedVideoSelections[id] = selection
            imageAttachments.append(ComposerImageAttachment(id: id, kind: .video, preview: nil, phase: .queued))
            bindPasteDestination(to: id)
        } else {
            queuedFileSelections.append(selection)
        }
    }

    private func startNextQueuedImageIfNeeded() {
        guard let staging, !isTearingDownImages else { return }
        guard activeImageOperations.isEmpty else { return }
        switch staging.state {
        case .idle, .completed:
            break
        case .failed, .backgroundInterrupted, .preparing, .uploading:
            return
        }
        if let next = imageAttachments.first(where: { $0.phase == .queued }) {
            if let selection = queuedImageSelections[next.id] {
                startingQueuedAttachmentID = next.id
                if staging.begin(.photo(selection), insertPathIntoComposer: false) == nil {
                    startingQueuedAttachmentID = nil
                }
                return
            }
            if let video = queuedVideoSelections[next.id] {
                startingQueuedAttachmentID = next.id
                if let cleanupURL = video.cleanupURL {
                    _ = retainedInboxURLs.withLock { $0.remove(cleanupURL) }
                }
                if staging.begin(.fileSelection(video), insertPathIntoComposer: false) == nil {
                    startingQueuedAttachmentID = nil
                    if let cleanupURL = video.cleanupURL {
                        _ = retainedInboxURLs.withLock { $0.insert(cleanupURL) }
                    }
                }
                return
            }
        }
        if !queuedFileSelections.isEmpty {
            let nextFile = queuedFileSelections.removeFirst()
            if let cleanupURL = nextFile.cleanupURL {
                _ = retainedInboxURLs.withLock { $0.remove(cleanupURL) }
            }
            if staging.begin(.fileSelection(nextFile)) == nil {
                nextFile.discard()
            }
        }
    }

    private func retainLocalPreview(_ preview: ComposerImageAttachment.Preview?) {
        guard let url = preview?.fileURL else { return }
        _ = retainedPreviewURLs.withLock { $0.insert(url) }
    }

    private func releaseStagedImages(ofMessageAt index: Int) {
        let released = messages[index].stagedImages
        guard !released.isEmpty else { return }
        messages[index].stagedImages = []
        for attachment in released {
            releaseLocalPreviewIfUnreferenced(attachment.preview)
        }
    }

    private func releaseLocalPreviewIfUnreferenced(_ preview: ComposerImageAttachment.Preview?) {
        guard let preview else { return }
        let url = preview.fileURL
        let stillReferencedInDraft = imageAttachments.contains { $0.preview?.fileURL == url }
            || parkedDrafts.values.contains { $0.attachments.contains { $0.preview?.fileURL == url } }
        let stillReferencedInMessages = messages.contains { message in
            message.stagedImages.contains { $0.preview?.fileURL == url }
        }
        guard !stillReferencedInDraft, !stillReferencedInMessages else { return }
        let removedFromTracking = retainedPreviewURLs.withLock { $0.remove(url) != nil }
        if removedFromTracking {
            preview.removeLocalFile()
        }
    }

    private static func clamped(_ range: NSRange, to text: String) -> NSRange {
        let length = (text as NSString).length
        guard range.location != NSNotFound else {
            return NSRange(location: length, length: 0)
        }
        let location = min(max(range.location, 0), length)
        let remaining = length - location
        let clampedLength = min(max(range.length, 0), remaining)
        return NSRange(location: location, length: clampedLength)
    }

    static func message(for error: any Error) -> String {
        switch error {
        case TransportError.sshUnreachable:
            String(localized: "The Host is not connected. Check the connection and retry.")
        case TransportError.timedOut:
            String(localized: "The Host did not answer. Check the connection and retry.")
        case let error as HerdrAPIError:
            String(localized: "Herdr rejected the message: \(error.message)")
        case let error as TransportError:
            error.presentation.message
        default:
            missingAttachMessage
        }
    }
}

extension AgentComposerSession {
    func end() {
        leaveStaging()
        composer.end()
    }
}

/// Persists non-empty composer drafts keyed by `(hostID, paneID)` to a JSON
/// file in Application Support so unsent prose survives iOS background eviction.
/// Enforces per-draft, entry-count, and file-size bounds, writes atomically off
/// `@MainActor`, and retains dirty state across failed writes for retry on flush.
@MainActor
final class ComposerDraftStore {
    static let defaultSaveDebounce: Duration = .milliseconds(400)
    static let defaultMaxDraftUTF8Bytes = 64 * 1024
    static let defaultMaxEntries = 64
    static let defaultMaxFileBytes = 512 * 1024

    static var defaultFileURL: URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "composer-drafts.json")
    }

    private let fileURL: URL?
    private let saveDebounce: Duration
    private let maxDraftUTF8Bytes: Int
    private let maxEntries: Int
    private let maxFileBytes: Int
    private let writer: SerialDraftFileWriter
    private var drafts: [String: String] = [:]
    /// LRU order of keys, oldest first.
    private var entryOrder: [String] = []
    private var mutationRevision: UInt64 = 0
    private let pendingSaveTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    /// Counts exact JSON byte-size probes for tests verifying the typing hot path avoids encoding.
    private(set) var jsonBoundEncodeCount = 0

    init(
        fileURL: URL? = nil,
        saveDebounce: Duration = ComposerDraftStore.defaultSaveDebounce,
        maxDraftUTF8Bytes: Int = ComposerDraftStore.defaultMaxDraftUTF8Bytes,
        maxEntries: Int = ComposerDraftStore.defaultMaxEntries,
        maxFileBytes: Int = ComposerDraftStore.defaultMaxFileBytes,
        writeData: (@Sendable (Data, URL) throws -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.saveDebounce = saveDebounce
        self.maxDraftUTF8Bytes = max(1, maxDraftUTF8Bytes)
        self.maxEntries = max(1, maxEntries)
        self.maxFileBytes = max(1, maxFileBytes)
        self.writer = SerialDraftFileWriter(writeData: writeData)
        if let fileURL {
            let loaded = Self.loadSync(
                from: fileURL,
                maxFileBytes: self.maxFileBytes,
                maxEntries: self.maxEntries,
                maxDraftUTF8Bytes: self.maxDraftUTF8Bytes)
            drafts = loaded
            entryOrder = loaded.keys.sorted()
        }
    }

    deinit {
        pendingSaveTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    static func storageKey(hostID: Host.ID, paneID: String) -> String {
        "\(hostID.uuidString)|\(paneID)"
    }

    /// True when at least one mutation has not yet been durably written to disk.
    var hasPendingWrite: Bool {
        fileURL != nil && writer.lastSucceededRevision < mutationRevision
    }

    var entryCount: Int { drafts.count }

    func draft(for hostID: Host.ID, paneID: String) -> String? {
        drafts[Self.storageKey(hostID: hostID, paneID: paneID)]
    }

    func setDraft(_ text: String, for hostID: Host.ID, paneID: String) {
        let key = Self.storageKey(hostID: hostID, paneID: paneID)
        let normalized: String?
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalized = nil
        } else {
            normalized = Self.clampedUTF8(text, maxBytes: maxDraftUTF8Bytes)
        }
        guard drafts[key] != normalized else { return }
        if let normalized {
            drafts[key] = normalized
            entryOrder.removeAll { $0 == key }
            entryOrder.append(key)
            enforceEntryCountBound()
        } else {
            drafts.removeValue(forKey: key)
            entryOrder.removeAll { $0 == key }
        }
        markDirtyAndScheduleSave()
    }

    func clearDraft(for hostID: Host.ID, paneID: String) {
        setDraft("", for: hostID, paneID: paneID)
    }

    func removeDrafts(forHost hostID: Host.ID) {
        let prefix = "\(hostID.uuidString)|"
        let before = drafts.count
        drafts = drafts.filter { !$0.key.hasPrefix(prefix) }
        entryOrder.removeAll { $0.hasPrefix(prefix) }
        if drafts.count != before {
            markDirtyAndScheduleSave()
        }
    }

    func retainHosts(_ hostIDs: Set<Host.ID>) {
        let allowed = Set(hostIDs.map(\.uuidString))
        let before = drafts.count
        drafts = drafts.filter { key, _ in
            guard let separator = key.firstIndex(of: "|") else { return false }
            return allowed.contains(String(key[..<separator]))
        }
        entryOrder.removeAll { key in
            guard let separator = key.firstIndex(of: "|") else { return true }
            return !allowed.contains(String(key[..<separator]))
        }
        if drafts.count != before {
            markDirtyAndScheduleSave()
        }
    }

    func pruneAbsentPanes(on hostID: Host.ID, keeping livePaneIDs: Set<String>) {
        let prefix = "\(hostID.uuidString)|"
        let before = drafts.count
        drafts = drafts.filter { key, _ in
            guard key.hasPrefix(prefix) else { return true }
            let paneID = String(key.dropFirst(prefix.count))
            return livePaneIDs.contains(paneID)
        }
        entryOrder.removeAll { key in
            guard key.hasPrefix(prefix) else { return false }
            let paneID = String(key.dropFirst(prefix.count))
            return !livePaneIDs.contains(paneID)
        }
        if drafts.count != before {
            markDirtyAndScheduleSave()
        }
    }

    /// Cancels any pending debounce timer, waits for in-flight async I/O, and
    /// writes synchronously if the latest revision has not yet succeeded on disk.
    /// Returns false only if a synchronous write attempt failed (retaining dirty
    /// state so a later flush can retry).
    @discardableResult
    func flush() -> Bool {
        pendingSaveTask.withLock { task in
            task?.cancel()
            task = nil
        }
        guard let fileURL else { return true }
        writer.drainSync()
        guard writer.lastSucceededRevision < mutationRevision else { return true }
        enforceFileByteBound()
        let snapshot = drafts
        let targetRevision = mutationRevision
        return writer.writeSync(snapshot, revision: targetRevision, to: fileURL)
    }

    private func enforceEntryCountBound() {
        while drafts.count > maxEntries, let oldest = entryOrder.first {
            entryOrder.removeFirst()
            drafts.removeValue(forKey: oldest)
        }
    }

    /// Worst-case UTF-8 byte length of `drafts` once JSON-encoded (`\u00XX` per byte plus
    /// quotes, colon, comma, and outer braces). When this fits within `maxFileBytes`,
    /// exact JSON encoding cannot exceed the limit.
    private var worstCaseEncodedByteCount: Int {
        var total = 2
        for (key, value) in drafts {
            total += (key.utf8.count + value.utf8.count) * 6 + 6
        }
        return total
    }

    private func enforceFileByteBound() {
        enforceEntryCountBound()
        guard worstCaseEncodedByteCount > maxFileBytes else { return }
        while entryOrder.count > 1, measureEncodedByteCount(drafts) > maxFileBytes, let oldest = entryOrder.first {
            entryOrder.removeFirst()
            drafts.removeValue(forKey: oldest)
        }
        // If even a single draft exceeds `maxFileBytes` after JSON escaping
        // (e.g. heavy backslash/control escaping), shrink that draft until
        // the encoded JSON fits cleanly within `maxFileBytes`.
        if let onlyKey = entryOrder.first, entryOrder.count == 1,
           measureEncodedByteCount(drafts) > maxFileBytes,
           let current = drafts[onlyKey]
        {
            if let fitted = Self.fitSingleDraft(current, forKey: onlyKey, maxFileBytes: maxFileBytes) {
                drafts[onlyKey] = fitted
            } else {
                entryOrder.removeAll()
                drafts.removeValue(forKey: onlyKey)
            }
        }
    }

    private func measureEncodedByteCount(_ payload: [String: String]) -> Int {
        jsonBoundEncodeCount += 1
        return Self.encodedByteCount(payload)
    }

    private static func encodedByteCount(_ payload: [String: String]) -> Int {
        (try? JSONEncoder().encode(payload).count) ?? Int.max
    }

    private static func fitSingleDraft(_ text: String, forKey key: String, maxFileBytes: Int) -> String? {
        guard encodedByteCount([key: ""]) <= maxFileBytes else { return nil }
        var low = 0
        var high = text.utf8.count
        var best = ""
        while low <= high {
            let mid = (low + high) / 2
            let candidate = clampedUTF8(text, maxBytes: mid)
            if encodedByteCount([key: candidate]) <= maxFileBytes {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : best
    }

    private func markDirtyAndScheduleSave() {
        mutationRevision &+= 1
        guard fileURL != nil else { return }
        let delay = saveDebounce
        let nextTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingSaveTask.withLock { $0 = nil }
            self.persistAsyncIfDirty()
        }
        pendingSaveTask.withLock { existing in
            existing?.cancel()
            existing = nextTask
        }
    }

    private func persistAsyncIfDirty() {
        guard let fileURL, writer.lastSucceededRevision < mutationRevision else { return }
        enforceFileByteBound()
        let snapshot = drafts
        let targetRevision = mutationRevision
        writer.writeAsync(snapshot, revision: targetRevision, to: fileURL)
    }

    private static func clampedUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: maxBytes)
        while end > text.startIndex, end.samePosition(in: text) == nil {
            text.utf8.formIndex(before: &end)
        }
        return String(text[..<end])
    }

    private static func loadSync(
        from url: URL,
        maxFileBytes: Int,
        maxEntries: Int,
        maxDraftUTF8Bytes: Int
    ) -> [String: String] {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > maxFileBytes
        {
            return [:]
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= maxFileBytes,
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        var bounded: [String: String] = [:]
        for key in decoded.keys.sorted() {
            guard bounded.count < maxEntries else { break }
            guard let raw = decoded[key],
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            let clamped = clampedUTF8(raw, maxBytes: maxDraftUTF8Bytes)
            var candidate = bounded
            candidate[key] = clamped
            if encodedByteCount(candidate) <= maxFileBytes {
                bounded = candidate
            } else if bounded.isEmpty, let fitted = fitSingleDraft(clamped, forKey: key, maxFileBytes: maxFileBytes) {
                bounded[key] = fitted
                break
            } else {
                break
            }
        }
        return bounded
    }
}

private final class SerialDraftFileWriter: Sendable {
    private let queue = DispatchQueue(label: "Heeler.ComposerDraftStore.io", qos: .utility)
    private let succeededRevision = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let writeData: @Sendable (Data, URL) throws -> Void

    init(writeData: (@Sendable (Data, URL) throws -> Void)? = nil) {
        self.writeData = writeData ?? { data, url in
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = url
            try mutableURL.setResourceValues(values)
        }
    }

    var lastSucceededRevision: UInt64 {
        succeededRevision.withLock { $0 }
    }

    func writeAsync(_ payload: [String: String], revision: UInt64, to url: URL) {
        queue.async { [self] in
            if writeNow(payload, to: url) {
                succeededRevision.withLock { $0 = max($0, revision) }
            }
        }
    }

    @discardableResult
    func writeSync(_ payload: [String: String], revision: UInt64, to url: URL) -> Bool {
        queue.sync { [self] in
            let ok = writeNow(payload, to: url)
            if ok {
                succeededRevision.withLock { $0 = max($0, revision) }
            }
            return ok
        }
    }

    func drainSync() {
        queue.sync {}
    }

    private func writeNow(_ payload: [String: String], to url: URL) -> Bool {
        do {
            let data = try JSONEncoder().encode(payload)
            try writeData(data, url)
            return true
        } catch {
            return false
        }
    }
}
