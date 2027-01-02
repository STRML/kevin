import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum AgentComposerKeyboardPresentation: Equatable, Sendable {
    case hidden
    case system
    case tools

    /// The tools dock follows the Keys dock's responder policy; see
    /// `TerminalKeyboardMode.controlsReleaseFirstResponder`.
    @MainActor static var toolsDockReleasesFocus: Bool {
        TerminalKeyboardMode.controlsReleaseFirstResponder
    }
}

/// Pulling the Composer's grabber down to hide the keyboard. The system's
/// interactive dismissal belongs to scroll views and starts only once the
/// finger reaches the keyboard, a whole card away from here. So the grabber
/// alone follows the finger, against growing resistance, and the keyboard
/// goes the moment the pull is long enough, without waiting for the release.
enum AgentComposerKeyboardPull {
    /// The grabber's touch area: it reaches this far above the card, into
    /// the gap under the status line, and stops short of the input's text.
    static let touchOverhang: CGFloat = 6
    static let touchHeight: CGFloat = 22
    /// Narrower than the card, clear of the screen edge's back gesture.
    static let touchWidth: CGFloat = 160

    private static let hidingDistance: CGFloat = 44
    private static let flickDistance: CGFloat = 120
    /// How far the grabber could go, however long the pull.
    private static let travel: CGFloat = 18
    /// `UIScrollView`'s rubber-band coefficient.
    private static let resistance: CGFloat = 0.55

    /// Downward only, each point of the finger moving the grabber less.
    static func grabberOffset(translation: CGFloat) -> CGFloat {
        let pull = max(0, translation)
        return (1 - 1 / (pull * resistance / travel + 1)) * travel
    }

    static func reachesHidingDistance(translation: CGFloat) -> Bool {
        translation >= hidingDistance
    }

    /// A release short of the distance that was still heading down fast.
    static func isFlickDown(translation: CGFloat, predictedTranslation: CGFloat) -> Bool {
        translation > 0 && predictedTranslation >= flickDistance
    }
}

struct AgentComposerKeyboardLayout: Equatable {
    /// Used only when `lastPresentedHeight` is still zero. Any positive
    /// measurement is the tools footprint as-is, even when it is shorter
    /// than this value.
    static let minimumToolsHeight: CGFloat = 260

    let contentInset: CGFloat
    let availableToolsHeight: CGFloat

    /// `softwareKeyboardDismissed` releases the `.system` pin once the
    /// software keyboard really left while focus stayed (a hardware keyboard
    /// attached); see ``TerminalKeyboardInset/isSoftwareKeyboardDismissed``.
    init(
        currentHeight: CGFloat,
        lastPresentedHeight: CGFloat,
        presentation: AgentComposerKeyboardPresentation,
        softwareKeyboardDismissed: Bool = false,
        keyboardHeight: CustomKeyboardHeight = .standard, windowHeight: CGFloat? = nil
    ) {
        switch presentation {
        case .hidden:
            availableToolsHeight = lastPresentedHeight
            contentInset = currentHeight
        case .system:
            availableToolsHeight = lastPresentedHeight
            // The pin bridges transient dips (Tools→iOS pre-show, input-view
            // swaps), never a confirmed dismissal.
            contentInset =
                softwareKeyboardDismissed
                ? currentHeight : max(currentHeight, lastPresentedHeight)
        case .tools:
            // Only the unmeasured path may invent a height. A positive
            // measurement, including compact landscape footprints below
            // `minimumToolsHeight`, is the tools dock's exact size.
            let toolsHeight =
                lastPresentedHeight > 0
                ? lastPresentedHeight : Self.minimumToolsHeight
            availableToolsHeight = keyboardHeight.points(measured: toolsHeight, windowHeight: windowHeight)
            contentInset = availableToolsHeight
        }
    }
}

struct AgentComposerActions {
    let canBegin: Bool
    let attachLinkCount: Int
    /// Nil hides the entry, as it does for every optional action here: a Host
    /// that does not offer it.
    var takePhoto: (() -> Void)? = nil
    let addImage: (() -> Void)?
    /// Stages the clipboard's image as Add Image would. Nil hides the entry.
    var pasteImage: (() -> Void)? = nil
    /// Stages explicit media item providers handed to `paste(itemProviders:)`
    /// (such as iPad drag-and-drop or Edit Menu item-provider pastes) without
    /// reading `UIPasteboard.general`.
    var pasteMedia: (([ClipboardAttachment]) -> Void)? = nil
    let addFile: (() -> Void)?
    let showAttachLinks: () -> Void
    let openTerminal: (() -> Void)?
    let isOpeningTerminal: Bool
    /// Opens the Changes of the Checkout containing the Agent's directory.
    /// Nil when the Agent has no directory, which hides the entry; it is
    /// never gated on the Agent's worktree metadata.
    let showChanges: (() -> Void)?
    let startAgent: (() -> Void)?
    let manageSnippets: () -> Void
    /// Opens the explicit Skill picker. Nil for agent kinds without a skills
    /// source catalog, which hides the More-menu entry entirely rather than
    /// offering a dead button.
    let showSkills: (() -> Void)?
    let showWorktreeDetails: (() -> Void)?
    let renameAgent: (() -> Void)?
    let renameWorkspace: (() -> Void)?
    let closeAgent: (() -> Void)?
    /// Leaves the Agent: back to the Console list, or out to the sidebar
    /// beside a regular-width detail column.
    let backToConsole: () -> Void
    /// Swaps the detail to Chat or back to the Agent terminal. Nil hides the
    /// entry: the surface already showing it, or an Agent without Chat.
    var showChat: (() -> Void)? = nil
    var showAgentTerminal: (() -> Void)? = nil
    /// Close Agent's confirmation, set only on the More menu that is on
    /// screen so the dialog has a single anchor.
    var closeConfirmation: AgentCloseConfirmation? = nil
    /// A saved Chat entry has no pane to close while its Host is away: the
    /// close entry removes it from this device instead.
    var removesSavedChat = false
    /// Opens the in-app Bug Report sheet after capturing a screenshot and the
    /// full live app state. Nil hides the entry.
    var reportBug: (() -> Void)? = nil
    /// Opens the Coordinator scoped to this Agent. Nil hides the entry.
    var talkToAgent: (() -> Void)? = nil
}

/// What removing a saved Chat entry says, from its row or its detail.
enum SavedChatRemovalCopy {
    static let action = String(localized: "Remove Saved Chat")
    static let question = String(localized: "Remove Saved Chat?")
    static let confirm = String(localized: "Remove")

    static func message(naming name: String) -> String {
        String(localized: "Removes \u{201C}\(name)\u{201D} and its saved messages from this device. If the Agent is still running, it returns when the Host connects.")
    }
}

/// What Close Agent's dialog asks for, fixed when it opens. A Host that
/// connects behind the dialog must not turn the removal it promised into a
/// remote close, so the dialog never rereads whether the Chat is still saved.
enum AgentCloseRequest: Equatable, Sendable {
    case closeAgent
    case removeSavedChat
}

/// Close Agent's confirmation, hung off the More button that asked for it:
/// on iOS 26 the dialog is a popover, and anchored to the whole Agent screen
/// its arrow pointed at nothing in the middle of the terminal.
struct AgentCloseConfirmation {
    let title: String
    let isPresented: Binding<Bool>
    let request: AgentCloseRequest
    let removeSavedChat: () -> Void
    let closeAgent: () -> Void

    var question: String {
        switch request {
        case .closeAgent: String(localized: "Close \(title)?")
        case .removeSavedChat: SavedChatRemovalCopy.question
        }
    }

    var confirmLabel: String {
        switch request {
        case .closeAgent: String(localized: "Close Agent")
        case .removeSavedChat: SavedChatRemovalCopy.confirm
        }
    }

    var message: String {
        switch request {
        case .closeAgent:
            String(localized: "This closes the pane on the Host and removes the agent everywhere. This can't be undone.")
        case .removeSavedChat:
            SavedChatRemovalCopy.message(naming: title)
        }
    }

    func confirm() {
        switch request {
        case .closeAgent: closeAgent()
        case .removeSavedChat: removeSavedChat()
        }
    }
}

extension View {
    @ViewBuilder
    func agentCloseConfirmation(_ confirmation: AgentCloseConfirmation?) -> some View {
        if let confirmation {
            confirmationDialog(
                confirmation.question,
                isPresented: confirmation.isPresented,
                titleVisibility: .visible
            ) {
                Button(confirmation.confirmLabel, role: .destructive) { confirmation.confirm() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmation.message)
            }
        } else {
            self
        }
    }
}

struct AgentComposerLinkPresentation: Equatable {
    let count: Int

    init?(count: Int) {
        guard count > 0 else { return nil }
        self.count = count
    }

    var accessibilityValue: String {
        count == 1 ? String(localized: "1 distinct link") : String(localized: "\(count) distinct links")
    }
}

/// Decides whether the Composer shows Chat's leading `/` command + snippet
/// menu, `@file` path completion, or inline skill suggestions (`$skill`,
/// mid-message `/skill`, etc.).
enum AgentComposerSuggestionPresentation: Equatable {
    case none
    case commands([ChatCommand], snippets: [Snippet] = [])
    case files(ChatFileCompletion, paths: [String])
    case skills(SkillSuggestionTrigger)

    static func resolve(
        draft: String,
        commandMenu: [ChatCommand]?,
        skillsPhase: SkillsPaneStore.Phase?,
        skillTriggerPrefixes: [String]
    ) -> AgentComposerSuggestionPresentation {
        resolve(
            draft: draft,
            commandMenu: commandMenu,
            skillsPhase: skillsPhase,
            skillTriggerPrefixes: skillTriggerPrefixes,
            snippets: [],
            filePaths: [])
    }

    static func resolve(
        draft: String,
        commandMenu: [ChatCommand]?,
        skillsPhase: SkillsPaneStore.Phase?,
        skillTriggerPrefixes: [String],
        snippets: [Snippet],
        filePaths: [String]
    ) -> AgentComposerSuggestionPresentation {
        if draft.hasPrefix("/") {
            let commandMatches = commandMenu.flatMap { ChatCommandMenu.suggestions(for: draft, in: $0) }
            let snippetMatches = snippets.isEmpty ? nil : ChatSnippetCompletion.matches(for: draft, in: snippets)
            if commandMatches != nil || snippetMatches != nil {
                let cmds = commandMatches ?? []
                let snips = snippetMatches ?? []
                if !cmds.isEmpty || !snips.isEmpty {
                    return .commands(cmds, snippets: snips)
                }
                if commandMenu != nil, let skillsPhase {
                    switch skillsPhase {
                    case .loading, .failed:
                        return .commands(cmds, snippets: snips)
                    case .idle, .loaded:
                        break
                    }
                }
                return .none
            }
        }
        if !filePaths.isEmpty, let trigger = ChatFileCompletion.detect(draft: draft) {
            let matches = trigger.matches(in: filePaths)
            if !matches.isEmpty {
                return .files(trigger, paths: matches)
            }
        }
        if !skillTriggerPrefixes.isEmpty,
           let trigger = SkillSuggestionTrigger.detect(draft: draft, prefixes: skillTriggerPrefixes)
        {
            return .skills(trigger)
        }
        return .none
    }
}

/// The native, local-first input surface beneath the live terminal. Drafting
/// stays on device; Send emits one `agent.prompt` request except when Agent
/// Status is Blocked, in which case it inserts the draft into Attach without
/// Enter and presents the tools keyboard. Explicit tool-keyboard controls
/// send terminal sequences through Attach. While the Agent is Working and
/// the draft is blank, Send becomes Stop (`AgentComposerStopStore`).
struct AgentComposerView<InputReplacement: View>: View {
    let store: AgentComposerStore
    let status: AgentStatus
    /// Read-only projection of the Host's own connection telemetry; nil
    /// whenever there is nothing proven to show.
    let hostTelemetry: HostTelemetryPresentation?
    /// Optional lazy telemetry reader so Host latency updates redraw only the
    /// status row without invalidating `AgentComposerView.body` or the text editor.
    var hostTelemetryProvider: (@MainActor () -> HostTelemetryPresentation?)? = nil
    /// The Agent's Checkout totals for the status row.
    var changes: AgentDetailChanges? = nil
    /// The conversation's model and permission mode for the status row.
    var session: AgentSessionSettings? = nil
    var sessionControls: AgentSessionControls? = nil
    /// The terminal theme's luminance, not the system appearance. The status
    /// row sits directly on the themed terminal surface, so hierarchical
    /// styles and the status inks must resolve against that background — a
    /// dark theme under a light system otherwise renders light-mode grays
    /// into near-black and the row disappears.
    let chromeColorScheme: ColorScheme
    let switcher: TerminalAgentSwitcher
    /// Optional lazy switcher reader so `chatDisplayAgents` churn across other
    /// Agents redraws only `TerminalAgentSwitcherRow` instead of `AgentComposerView`.
    var switcherProvider: (@MainActor () -> TerminalAgentSwitcher)? = nil
    /// Optional unified all-bottom control bar replacing the horizontal agent chips.
    var bottomBar: AgentBottomControlBarModel? = nil
    /// Optional lazy reader isolating bottom-bar state observation to `ComposerSwitcherSlot`.
    var bottomBarProvider: (@MainActor () -> AgentBottomControlBarModel)? = nil
    /// Optional lightweight title/files overrides for `statusChrome` so the
    /// status bar avoids invoking `bottomBarProvider` (which reads attention
    /// count, usage summary, and context tokens).
    var statusTitle: AgentDetailHeaderTitle? = nil
    var statusOnOpenFiles: (@MainActor () -> Void)? = nil
    /// Window bottom safe-area inset so the closed footer can occupy the upper
    /// band of the home-indicator area without shrinking the conversation above.
    var bottomSafeAreaInset: CGFloat = 0
    var windowHeight: CGFloat = 0
    let keyboardHandoff: TerminalKeyboardHandoff
    /// False for the placeholder Agent detail builds before its retained
    /// terminal is prepared: that instance is torn down a moment later, and
    /// spending the one-shot handoff there would leave the real screen
    /// without it. See `AgentDetailView.prepareRetainedAgent`.
    var inheritsKeyboardHandoff = true
    let keyboardHeight: CGFloat
    var hasSoftwareKeyboard = false
    let actions: AgentComposerActions
    /// Anchors the Attach Links list to the link chip that opens it.
    let attachLinksPopover: AttachLinksPopover
    /// The screen's one Skills store, shared with the tools keyboard and the
    /// explicit picker. Nil for kinds without a skills source catalog, which
    /// disables inline suggestions.
    let skills: SkillsPaneStore?
    @Binding var keyboardPresentation: AgentComposerKeyboardPresentation
    let prepareKeyboardPresentation: (AgentComposerKeyboardPresentation) -> Void
    /// Optional Hide Composer control on the switcher trail.
    var modeControl: TerminalAgentSwitcherModeControl? = nil
    var keyboardHandoffID: UUID?
    var isKeyboardHandoffCurrent: (UUID) -> Bool = { _ in false }
    var onFirstResponderRequest: (UUID, Bool) -> Void = { _, _ in }
    var onKeyboardHandoffSettled: (UUID) -> Void = { _ in }
    /// Drop is Composer-only. Defaults to Composer so existing call sites stay
    /// a drop target; Direct Input must pass `.direct` to keep this inert.
    var inputMode: AgentInputMode = .composer
    /// How Send, Retry and ⌘↩ deliver. Chat passes its own.
    var sendPolicy: ComposerDeliveryPolicy = .terminal
    /// Chat's `/` menu, in place of the inline Skill suggestions; nil
    /// outside Chat.
    var commandMenu: [ChatCommand]? = nil
    /// Optional snippet catalog enabling `/` snippet completion in the strip.
    var snippets: SnippetStore? = nil
    /// Optional static file paths for `@file` completion.
    var fileCompletionPaths: [String] = []
    /// Optional lazy provider for `@file` paths so transcript updates never rebuild `AgentComposerView.body`.
    var fileCompletionProvider: (@MainActor () -> [String])? = nil
    /// Offered beside a refusal the terminal can carry out.
    var openAgentTerminal: (() -> Void)? = nil
    /// Shown in the input's place, above the switcher: Chat's Blocked card.
    let inputReplacement: InputReplacement?
    /// Bumped to put the caret in the input.
    var focusRequest = 0
    /// Bumped to put the keyboard away, as the switcher row's keyboard
    /// button does.
    var keyboardDismissRequest = 0
    /// Chat folds the input to one line while the keyboard is down; see
    /// `AgentComposerCollapse`. The terminal keeps its height, since every
    /// fold would resize the PTY, so each surface says which it wants.
    let collapsesWithoutKeyboard: Bool
    /// Focus has left but the keyboard has not started down. The fold waits, so
    /// that it and the keyboard move the conversation as one motion.
    var keyboardIsLeaving = false
    /// Terminal supplies keys here; Chat uses the same composer without a key row.
    var terminalKeys: (() -> AgentTerminalKeyStrip<EmptyView>)?
    /// What Stop presses in the Agent's program, its wait and its hint; nil
    /// keeps Send.
    var interrupt: AgentComposerInterrupt? = nil
    /// False on a Host that cannot deliver a draft yet: no Send, no Stop, and
    /// Return and ⌘↩ send nothing.
    var offersSend = true
    /// The app's microphone owner; absent in previews and tests, which
    /// leaves the mic out.
    @Environment(VoiceInputSession.self) private var voiceInput: VoiceInputSession?
    @Environment(CoordinatorController.self) private var coordinator: CoordinatorController?
    @State private var isVoiceSetupPresented = false
    @State private var previewedImage: ComposerImagePreviewSheet.Item?
    @State private var isInputFocused = false
    @State private var suggestionDismissal = ComposerSuggestionDismissal()
    /// Until `onAppear` has settled where the keyboard goes; see
    /// `inheritsPendingKeyboard`.
    @State private var isOpening = true
    @State private var isDropTargeted = false
    @Environment(\.themeColors) private var themeColors
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @Environment(\.chatFonts) private var chatFonts
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()
    @State private var revealsStatus = false
    private var canPullKeyboard: Bool { isKeyboardPresented && (hasSoftwareKeyboard || isToolsKeyboardPresented) }

    private var isToolsKeyboardPresented: Bool {
        keyboardPresentation == .tools
    }

    private var toolsDockReleasesFocus: Bool {
        AgentComposerKeyboardPresentation.toolsDockReleasesFocus
    }

    private var hasBottomBar: Bool {
        bottomBar != nil || bottomBarProvider != nil
    }

    private var hidesKeyboardButtonWhenClosed: Bool {
        inputMode == .composer && hasBottomBar
    }

    private var showsTopStatusChrome: Bool {
        guard density.showsStatus(typing: isKeyboardPresented, revealed: revealsStatus) else {
            return false
        }
        // When the keyboard-closed footer beneath the bottom bar already shows
        // status, branch/diff, and latency, avoid duplicating the top strip
        // unless the user explicitly swiped up to reveal it.
        if hidesKeyboardButtonWhenClosed, !isKeyboardPresented, !revealsStatus {
            return false
        }
        return true
    }

    var body: some View {
        let _ = PerfTrace.count("AgentComposerView.body")
        VStack(spacing: 0) {
            if showsTopStatusChrome {
                statusChrome.padding(.horizontal, density.horizontalInset)
            }
            if let terminalKeys { terminalKeys() }
            composerInputContent
                .padding(.top, density.rowInset)
                .padding(.bottom, density.inputBottomInset)
                .padding(.horizontal, density.horizontalInset)
                .modifier(AgentCompactStatusGesture(density: density, revealed: $revealsStatus))
            ComposerSwitcherSlot(
                fallback: switcher, provider: switcherProvider,
                bottomBarFallback: bottomBar, bottomBarProvider: bottomBarProvider,
                hidesKeyboardButtonWhenClosed: hidesKeyboardButtonWhenClosed,
                bottomSafeAreaInset: bottomSafeAreaInset,
                windowHeight: windowHeight,
                chromeColorScheme: chromeColorScheme,
                changes: changes,
                hostTelemetry: hostTelemetry,
                hostTelemetryProvider: hostTelemetryProvider,
                isInputFocused: isInputFocused, keyboardHandoff: keyboardHandoff,
                isKeyboardUp: isKeyboardPresented, toggleKeyboard: dismissOrPresentKeyboard,
                isToolsKeyboardPresented: isToolsKeyboardPresented, switchKeyboard: keyboardSwitchAction,
                modeControl: modeControl, minimumHeight: AgentDisplayDensity.controlHeight)
        }
        .padding(.top, density.outerInset)
        .padding(.bottom, density.cardBottomInset(keyboardVisible: canPullKeyboard))
        .background(themeColors.background.ignoresSafeArea(edges: .bottom))
        .composerDropDestination(
            isEnabled: ComposerDropPolicy.acceptsDrops(in: inputMode) && offersAdd,
            isTargeted: $isDropTargeted, accept: { store.acceptDrop($0) })
        .font(chatFonts.body)
        .modifier(ConsoleComposerCommandRegistration(
            agentID: switcher.selectedID,
            isFocused: isInputFocused,
            hasDraft: { offersSend && store.canSend },
            send: { await deliverDraft { await store.send(policy: sendPolicy) } }))
        .sheet(isPresented: $isVoiceSetupPresented) {
            if let voiceInput {
                NavigationStack {
                    VoiceInputSettingsView(settings: voiceInput.settings, isSheet: true)
                }
            }
        }
        .sheet(item: $previewedImage) { item in
            switch item.kind {
            case .image:
                ComposerImagePreviewSheet(item: item) {
                    previewedImage = nil
                }
                .presentationDetents([.large])
                .ignoresSafeArea()
            case .video:
                ComposerVideoPreviewSheet(item: item) {
                    previewedImage = nil
                }
                .presentationDetents([.large])
            }
        }
        .onChange(of: store.imageAttachments.map(\.id)) { _, ids in
            if let current = previewedImage, !ids.contains(current.id) {
                previewedImage = nil
            }
        }
        .onAppear {
            defer { isOpening = false }
            guard inheritsKeyboardHandoff else { return }
            // A handoff carries the keyboard up from the screen before. With
            // none, a hardware keyboard still opens the Agent ready to type.
            let inherits = switcher.selectedID.map { keyboardHandoff.consume($0) } ?? false
            guard inherits || opensFocusedOnHardwareKeyboard else { return }
            setKeyboardPresentation(.system)
            isInputFocused = true
        }
        .onChange(of: focusRequest) { _, _ in
            // A card still in the input's place keeps the keyboard down.
            if inputReplacement == nil, !showsLiveVoiceRecorder { isInputFocused = true }
        }
        // The recorder takes the input's place, so the keyboard has nothing
        // to type into.
        .onChange(of: store.voice.showsRecorder) { _, shows in
            if shows { hideKeyboard() }
        }
        .onChange(of: store.voiceFocusRequests) { _, _ in
            guard inputReplacement == nil else { return }
            setKeyboardPresentation(.system)
            isInputFocused = true
        }
        .onChange(of: store.writeInFocusRequests) { _, _ in
            guard inputReplacement == nil, sendPolicy.route == .terminal else { return }
            setKeyboardPresentation(.system)
            isInputFocused = true
        }
        .onChange(of: keyboardDismissRequest) { _, _ in
            if isKeyboardPresented { hideKeyboard() }
        }
        .onChange(of: isInputFocused) { _, isFocused in
            keyboardPresentationFollowsFocus(isFocused)
            if isFocused { keyboardHandoff.keyboardCameUp() }
        }
    }

    @ViewBuilder
    private var statusChrome: some View {
        if let hostTelemetryProvider {
            ComposerStatusChromeSlot(
                status: status,
                hostTelemetryProvider: hostTelemetryProvider,
                changes: changes,
                statusTitle: statusTitle,
                statusOnOpenFiles: statusOnOpenFiles,
                bottomBarFallback: bottomBar,
                bottomBarProvider: bottomBarProvider,
                session: session,
                sessionControls: sessionControls,
                chromeColorScheme: chromeColorScheme)
        } else {
            let resolvedTitle: AgentDetailHeaderTitle? = statusTitle ?? (bottomBarProvider?() ?? bottomBar)?.title
            let resolvedOnOpenFiles: (@MainActor () -> Void)? =
                statusTitle != nil ? statusOnOpenFiles : (bottomBarProvider?() ?? bottomBar)?.onOpenFiles
            AgentDetailStatusChrome(
                status: status,
                hostTelemetry: hostTelemetry,
                changes: changes,
                title: resolvedTitle,
                onOpenFiles: resolvedOnOpenFiles,
                session: session,
                sessionControls: sessionControls,
                chromeColorScheme: chromeColorScheme)
        }
    }

    /// The input with its suggestions, notices and actions; a card in its
    /// place replaces all of it.
    private var inputArea: some View {
        VStack(alignment: .leading, spacing: density.spacing) {
            suggestions
            if let writeIn = store.activeWriteInPrompt, sendPolicy.route == .terminal {
                writeInBanner(writeIn)
            }
            if !store.imageAttachments.isEmpty {
                ComposerImageStrip(
                    attachments: store.imageAttachments,
                    horizontalMargin: 12,
                    onPreview: { previewedImage = $0 },
                    onRetry: { store.retryImageAttachment(id: $0) },
                    onRemove: { store.removeImageAttachment(id: $0) })
            }
            editorRow
            if let failure = latestFailure {
                failureRow(failure)
            }
            if let unanswered = latestOutcomeUnknown {
                outcomeUnknownRow(unanswered)
            }
            if let voiceInput, let failure = store.voice.failure {
                ComposerVoiceFailureRow(
                    failure: failure,
                    retry: { voiceInput.retry(store.voice) },
                    openVoiceInputSettings: { isVoiceSetupPresented = true },
                    dismiss: { store.voice.dismissFailure() })
            }
            if let notice = store.notice, notice.route == sendPolicy.route {
                noticeRow(notice)
            }
            if status == .working, let stopNotice = store.stop.notice {
                noticeLabel(stopNotice)
                    .accessibilityIdentifier("composer.stop-notice")
            }
            if let leftRunning = store.stop.leftRunning {
                leftRunningRow(leftRunning)
            }
        }
        .background {
            ComposerSuggestionsDraftObserver(
                store: store,
                commandMenu: commandMenu,
                skills: skills,
                snippets: snippets,
                filePaths: fileCompletionPaths,
                fileCompletionProvider: fileCompletionProvider,
                dismissal: suggestionDismissal)
        }
    }

    private var suggestions: some View {
        ComposerSuggestionsSlot(
            store: store,
            isInputFocused: isInputFocused,
            commandMenu: commandMenu,
            skills: skills,
            snippets: snippets,
            filePaths: fileCompletionPaths,
            fileCompletionProvider: fileCompletionProvider,
            dismissal: suggestionDismissal)
    }

    private var editorRow: some View {
        HStack(alignment: .bottom, spacing: density.spacing) {
            if terminalKeys != nil {
                TerminalQuickRowButton(custom: isToolsKeyboardPresented)
            }
            voiceButton
            talkToAgentButton
            addMenu
                .modifier(attachLinksPopover)
            HStack(alignment: .bottom, spacing: 0) {
                editor
                primaryButton
            }
            .padding(.leading, 14)
            .frame(minHeight: AgentDisplayDensity.controlHeight)
            .background(
                sendPolicy.route == .chat ? AnyShapeStyle(ChatVisualStyle.composerPillFill) : AnyShapeStyle(.quaternary),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                if store.voice.isInRecordingMode || isDropTargeted {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(store.voice.isInRecordingMode ? Color.red : ChatVisualStyle.emerald)
                        .allowsHitTesting(false)
                } else if sendPolicy.route == .chat {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(ChatVisualStyle.composerPillBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .modifier(ComposerVoiceCover(isCovered: isVoiceBarShown))
            .overlay {
                if isVoiceBarShown { voiceBar }
            }
        }
    }

    private func writeInBanner(_ target: TerminalWriteInTarget) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "text.cursor")
                .font(chatFonts.caption)
                .foregroundStyle(.secondary)
            if let number = target.optionNumber {
                Text("Answer option \(number): \(target.label)")
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("Answer: \(target.label)")
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if store.canDismissWriteInPrompt {
                Button {
                    store.dismissWriteInTarget()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(chatFonts.caption)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss write-in prompt")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.writeInBanner")
    }

    /// Keep one text view mounted through expansion, keyboard handoff and recording.
    private var editor: some View {
        ComposerEditorSlot(
            store: store,
            placeholder: sendPolicy.route == .terminal
                ? (store.writeInPlaceholder ?? String(localized: "Message"))
                : String(localized: "Message"),
            isFocused: inputFocus,
            keyboardPresentation: keyboardPresentation,
            lineLimit: isCollapsed ? 1 : 5,
            verticalInset: density.editorVerticalInset,
            keyboardHandoffID: keyboardHandoffID,
            isKeyboardHandoffCurrent: isKeyboardHandoffCurrent,
            onFirstResponderRequest: onFirstResponderRequest,
            onKeyboardHandoffSettled: onKeyboardHandoffSettled,
            onHardwareReturn: sendDraft,
            onPasteImage: actions.pasteImage,
            onPasteMedia: actions.pasteMedia)
    }

    private func failureRow(
        _ failure: (id: AgentComposerStore.Message.ID, detail: String)
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(failure.detail, systemImage: "exclamationmark.triangle")
                .font(chatFonts.footnote)
                .foregroundStyle(.errorInk)
                .lineLimit(2)
            HStack(spacing: 8) {
                Button("Retry") {
                    Task {
                        await deliverDraft {
                            await store.retry(failure.id, policy: sendPolicy)
                        }
                    }
                }
                .disabled(!store.isConnectionAvailable)
                Button("Edit Draft") {
                    store.withdrawToDraft(failure.id)
                    isInputFocused = true
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// A step got no answer: Send cannot say what reached the program, and
    /// nothing here sends it again.
    private func outcomeUnknownRow(_ id: AgentComposerStore.Message.ID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            noticeLabel(
                String(localized: "The Host did not answer, so the message may or may not have reached the Agent. Check the terminal. It will not be sent again."))
            Button("Edit Draft") {
                store.withdrawToDraft(id)
                isInputFocused = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.outcomeUnknown")
    }

    private func noticeRow(_ notice: ComposerNotice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            noticeLabel(notice.refusal.message)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { noticeActions(notice) }
                VStack(alignment: .leading, spacing: 6) { noticeActions(notice) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.notice")
    }

    @ViewBuilder
    private func noticeActions(_ notice: ComposerNotice) -> some View {
        if notice.refusal.suggestsTerminal, let openAgentTerminal {
            Button("Open in Terminal", action: openAgentTerminal)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        if store.canSendWithheld {
            Button("Send it") {
                Task { await deliverDraft { await store.sendWithheld(policy: sendPolicy) } }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityHint(String(localized: "Presses Enter for the draft Kevin already pasted into the terminal"))
            .accessibilityIdentifier("composer.sendWithheld")
        }
        // A command outside the menu may still be one the program runs
        // without a picker, such as Claude Code's /clear. The send still
        // reads the input box first, and the terminal is one tap away if
        // the command opens a menu.
        if store.isShellCommandConfirmation {
            Button("Run Command") {
                Task { await deliverDraft { await store.sendAnyway(policy: sendPolicy) } }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityHint(String(localized: "Types ! to enter shell mode and runs this command in the Agent"))
            .accessibilityIdentifier("composer.runShellCommand")
        } else if store.canSendAnyway {
            Button("Send Anyway") {
                Task { await deliverDraft { await store.sendAnyway(policy: sendPolicy) } }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityHint(sendAnywayAccessibilityHint(for: notice.refusal))
            .accessibilityIdentifier("composer.sendAnyway")
        }
    }

    private func sendAnywayAccessibilityHint(for refusal: ComposerRefusal) -> String {
        switch refusal {
        case .unconfirmedInputBox:
            String(localized: "Sends the message even though Kevin couldn't confirm the input box is clear")
        default:
            String(localized: "Sends the command as typed, though Chat's menu doesn't offer it")
        }
    }

    /// What a Stop that ended the turn left running, which the terminal can
    /// end.
    private func leftRunningRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            noticeLabel(text)
            if let openAgentTerminal {
                Button("Open in Terminal", action: openAgentTerminal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.stop-left-running")
    }

    /// Why a send was refused, or why Stop pressed nothing or the Agent
    /// still shows Working, then what to do. Six lines hold the longest
    /// notices whole on a phone at the default text size.
    private func noticeLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.bubble")
            .font(chatFonts.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(6)
    }

    @ViewBuilder
    private var voiceButton: some View {
        if let voiceInput, inputMode == .composer {
            AgentComposerVoiceButton(voice: store.voice, tint: secondaryActionTint) {
                let wasRecording = store.voice.isRecording
                let wasResting = !store.voice.isBusy
                if wasRecording {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                if voiceInput.toggle(store.voice) == .needsSetup {
                    isVoiceSetupPresented = true
                } else if wasResting, store.voice.phase == .starting {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
        }
    }

    @ViewBuilder
    private var talkToAgentButton: some View {
        if let talkToAgent = actions.talkToAgent, coordinator?.settings.isEnabled == true {
            Button(action: talkToAgent) {
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(secondaryActionTint)
                    .frame(width: 32, height: 32)
                    .background(secondaryActionTint.opacity(0.14), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Talk to this agent"))
            .accessibilityIdentifier("composer.talkToAgent")
        }
    }

    /// The recording replaces the message pill while the mic stays in place.
    private var isVoiceBarShown: Bool {
        voiceInput != nil && inputMode == .composer && store.voice.isBusy
    }

    private var voiceBar: some View {
        ComposerVoiceBar(voice: store.voice) { store.voice.cancel() }
    }

    private var offersAdd: Bool {
        actions.takePhoto != nil || actions.addImage != nil || actions.addFile != nil
    }

    @State private var addMenuActions = ComposerAddMenuActionBox()

    private var addMenu: some View {
        addMenuActions.current = actions
        let fingerprint = ComposerAddMenuFingerprint(
            actions: actions,
            linkAccessibilityValue: linkPresentation?.accessibilityValue,
            usesChatEmeraldAccent: sendPolicy.route == .chat)
        return ComposerAddMenu(
            fingerprint: fingerprint,
            actionBox: addMenuActions,
            tint: secondaryActionTint
        )
        .equatable()
        .agentCloseConfirmation(actions.closeConfirmation)
    }

    private func sendDraft() {
        guard offersSend else { return }
        Task { await deliverDraft { await store.send(policy: sendPolicy) } }
    }

    /// Send, or Stop while the Agent works and the draft is blank.
    @ViewBuilder
    private var primaryButton: some View {
        if offersSend {
            ComposerPrimaryButtonSlot(
                store: store,
                status: status,
                usesChatEmeraldAccent: sendPolicy.route == .chat,
                interrupt: interrupt,
                sendDraft: sendDraft)
        }
    }

    private var isCollapsed: Bool {
        AgentComposerCollapse.isCollapsed(
            isEnabled: collapsesWithoutKeyboard,
            isInputFocused: isInputFocused,
            keyboardPresentation: keyboardPresentation,
            inheritsKeyboard: inheritsPendingKeyboard,
            hasInputReplacement: inputReplacement != nil || showsLiveVoiceRecorder,
            keyboardIsLeaving: keyboardIsLeaving)
    }

    /// Streaming Voice Input in the input's place, from the first tap until
    /// its text lands in the draft (ADR 0043).
    private var showsLiveVoiceRecorder: Bool {
        voiceInput != nil && inputMode == .composer && store.voice.showsRecorder
    }

    @ViewBuilder
    private var composerInputContent: some View {
        if let inputReplacement {
            inputReplacement
        } else if let voiceInput, inputMode == .composer, store.voice.showsRecorder {
            ComposerLiveVoiceRecorder(
                voice: store.voice,
                draft: store.draft,
                stop: { voiceInput.stop(store.voice) },
                send: { store.sendVoice(using: voiceInput, policy: sendPolicy) },
                downloadModel: { voiceInput.downloadModel(store.voice) },
                restart: { voiceInput.start(store.voice) },
                retry: { voiceInput.retry(store.voice) },
                openVoiceInputSettings: { isVoiceSetupPresented = true })
        } else {
            inputArea
        }
    }

    /// A keyboard on its way as the Composer opens, so the first frame is
    /// already open: one handed over by the screen this one replaces, read
    /// without consuming it (`onAppear` does), or a hardware keyboard's.
    private var inheritsPendingKeyboard: Bool {
        guard inheritsKeyboardHandoff else { return false }
        if isOpening, opensFocusedOnHardwareKeyboard { return true }
        guard let selectedID = switcher.selectedID else { return false }
        return keyboardHandoff.mode(for: selectedID) != nil
    }

    /// Whether a hardware keyboard puts the caret in the input as the
    /// Composer opens (`TerminalKeyboardHandoff.opensFocused`). Not while a
    /// responder handoff is settling the keyboard itself, and not under a
    /// card or the recorder in the input's place, which have nothing to type
    /// into.
    private var opensFocusedOnHardwareKeyboard: Bool {
        keyboardHandoff.opensFocused && keyboardHandoffID == nil
            && inputReplacement == nil && !showsLiveVoiceRecorder
    }

    private var isKeyboardPresented: Bool {
        isInputFocused || isToolsKeyboardPresented
    }

    private var keyboardSwitchAction: (() -> Void)? {
        guard keyboardHeight > 0 else { return nil }
        return { switchKeyboard() }
    }

    private func dismissOrPresentKeyboard() {
        if isKeyboardPresented {
            hideKeyboard()
            keyboardHandoff.keyboardWasPutAway()
        } else {
            setKeyboardPresentation(.system)
            isInputFocused = true
        }
    }

    private func hideKeyboard() {
        setKeyboardPresentation(.hidden)
        isInputFocused = false
    }

    private func switchKeyboard() {
        let expectsSystemKeyboard = isToolsKeyboardPresented
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            setKeyboardPresentation(expectsSystemKeyboard ? .system : .tools)
            isInputFocused = expectsSystemKeyboard || !toolsDockReleasesFocus
        }
    }

    /// The editor's focus, with the presentation changing in the same update
    /// so that the surface animates the fold as one change.
    private var inputFocus: Binding<Bool> {
        Binding {
            isInputFocused
        } set: { isFocused in
            keyboardPresentationFollowsFocus(isFocused)
            isInputFocused = isFocused
        }
    }

    private func keyboardPresentationFollowsFocus(_ isFocused: Bool) {
        if isFocused {
            // A tap into the text while the iPad tools dock is up asks for the
            // system keyboard; on iPhone the dock keeps the caret.
            if keyboardPresentation != .tools || toolsDockReleasesFocus {
                setKeyboardPresentation(.system)
            }
        } else if !(toolsDockReleasesFocus && keyboardPresentation == .tools) {
            setKeyboardPresentation(.hidden)
        }
    }

    private func setKeyboardPresentation(_ presentation: AgentComposerKeyboardPresentation) {
        guard presentation != keyboardPresentation else { return }
        prepareKeyboardPresentation(presentation)
        keyboardPresentation = presentation
    }

    /// Blocked delivery types into Attach without Enter; the tools keyboard
    /// is what submits or cancels. A refusal stays as the store's notice and
    /// keeps the keyboard where it is.
    private func deliverDraft(
        _ deliver: () async -> AgentComposerStore.SendResult
    ) async {
        let result = await deliver()
        guard result == .deliveredViaAttach else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            setKeyboardPresentation(.tools)
            isInputFocused = !toolsDockReleasesFocus
        }
    }

    /// Only this surface's own messages: a failure from the other one is
    /// retried there, the way it was sent.
    private var latestFailure: (id: AgentComposerStore.Message.ID, detail: String)? {
        guard let message = store.messages.last(where: { $0.route == sendPolicy.route }),
              case .failed(let detail) = message.state
        else { return nil }
        return (message.id, detail)
    }

    private var latestOutcomeUnknown: AgentComposerStore.Message.ID? {
        guard let message = store.messages.last(where: { $0.route == sendPolicy.route }),
              message.state == .outcomeUnknown
        else { return nil }
        return message.id
    }

    private var linkPresentation: AgentComposerLinkPresentation? {
        AgentComposerLinkPresentation(count: actions.attachLinkCount)
    }

    private var secondaryActionTint: Color {
        Color(uiColor: .label).opacity(0.72)
    }
}

extension AgentComposerView where InputReplacement == EmptyView {
    init(
        store: AgentComposerStore,
        status: AgentStatus,
        hostTelemetry: HostTelemetryPresentation?,
        hostTelemetryProvider: (@MainActor () -> HostTelemetryPresentation?)? = nil,
        changes: AgentDetailChanges? = nil,
        session: AgentSessionSettings? = nil,
        sessionControls: AgentSessionControls? = nil,
        chromeColorScheme: ColorScheme,
        switcher: TerminalAgentSwitcher,
        switcherProvider: (@MainActor () -> TerminalAgentSwitcher)? = nil,
        bottomBar: AgentBottomControlBarModel? = nil,
        bottomBarProvider: (@MainActor () -> AgentBottomControlBarModel)? = nil,
        statusTitle: AgentDetailHeaderTitle? = nil,
        statusOnOpenFiles: (@MainActor () -> Void)? = nil,
        bottomSafeAreaInset: CGFloat = 0,
        windowHeight: CGFloat = 0,
        keyboardHandoff: TerminalKeyboardHandoff,
        inheritsKeyboardHandoff: Bool = true,
        keyboardHeight: CGFloat,
        hasSoftwareKeyboard: Bool = false,
        actions: AgentComposerActions,
        attachLinksPopover: AttachLinksPopover,
        skills: SkillsPaneStore?,
        keyboardPresentation: Binding<AgentComposerKeyboardPresentation>,
        prepareKeyboardPresentation: @escaping (AgentComposerKeyboardPresentation) -> Void,
        modeControl: TerminalAgentSwitcherModeControl? = nil,
        keyboardHandoffID: UUID? = nil,
        isKeyboardHandoffCurrent: @escaping (UUID) -> Bool = { _ in false },
        onFirstResponderRequest: @escaping (UUID, Bool) -> Void = { _, _ in },
        onKeyboardHandoffSettled: @escaping (UUID) -> Void = { _ in },
        inputMode: AgentInputMode = .composer,
        sendPolicy: ComposerDeliveryPolicy = .terminal,
        commandMenu: [ChatCommand]? = nil,
        snippets: SnippetStore? = nil,
        fileCompletionPaths: [String] = [],
        fileCompletionProvider: (@MainActor () -> [String])? = nil,
        openAgentTerminal: (() -> Void)? = nil,
        focusRequest: Int = 0,
        keyboardDismissRequest: Int = 0,
        collapsesWithoutKeyboard: Bool,
        keyboardIsLeaving: Bool = false,
        terminalKeys: (() -> AgentTerminalKeyStrip<EmptyView>)? = nil,
        interrupt: AgentComposerInterrupt? = nil,
        offersSend: Bool = true
    ) {
        self.init(
            store: store,
            status: status,
            hostTelemetry: hostTelemetry,
            hostTelemetryProvider: hostTelemetryProvider,
            changes: changes,
            session: session,
            sessionControls: sessionControls,
            chromeColorScheme: chromeColorScheme,
            switcher: switcher,
            switcherProvider: switcherProvider,
            bottomBar: bottomBar,
            bottomBarProvider: bottomBarProvider,
            statusTitle: statusTitle,
            statusOnOpenFiles: statusOnOpenFiles,
            bottomSafeAreaInset: bottomSafeAreaInset,
            windowHeight: windowHeight,
            keyboardHandoff: keyboardHandoff,
            inheritsKeyboardHandoff: inheritsKeyboardHandoff,
            keyboardHeight: keyboardHeight,
            hasSoftwareKeyboard: hasSoftwareKeyboard,
            actions: actions,
            attachLinksPopover: attachLinksPopover,
            skills: skills,
            keyboardPresentation: keyboardPresentation,
            prepareKeyboardPresentation: prepareKeyboardPresentation,
            modeControl: modeControl,
            keyboardHandoffID: keyboardHandoffID,
            isKeyboardHandoffCurrent: isKeyboardHandoffCurrent,
            onFirstResponderRequest: onFirstResponderRequest,
            onKeyboardHandoffSettled: onKeyboardHandoffSettled,
            inputMode: inputMode,
            sendPolicy: sendPolicy,
            commandMenu: commandMenu,
            snippets: snippets,
            fileCompletionPaths: fileCompletionPaths,
            fileCompletionProvider: fileCompletionProvider,
            openAgentTerminal: openAgentTerminal,
            inputReplacement: nil,
            focusRequest: focusRequest,
            keyboardDismissRequest: keyboardDismissRequest,
            collapsesWithoutKeyboard: collapsesWithoutKeyboard,
            keyboardIsLeaving: keyboardIsLeaving,
            terminalKeys: terminalKeys,
            interrupt: interrupt,
            offersSend: offersSend)
    }
}

/// Whether the user dismissed the current suggestion list. Shared by the slot
/// and its draft observer so neither rebuilds `AgentComposerView.body`.
@MainActor @Observable
private final class ComposerSuggestionDismissal {
    var isDismissed = false
}

/// Isolates `store.draft` and suggestion matching to a leaf view so keystrokes
/// never rebuild `AgentComposerView.body`.
private struct ComposerSuggestionsSlot: View {
    let store: AgentComposerStore
    let isInputFocused: Bool
    let commandMenu: [ChatCommand]?
    let skills: SkillsPaneStore?
    let snippets: SnippetStore?
    let filePaths: [String]
    let fileCompletionProvider: (@MainActor () -> [String])?
    let dismissal: ComposerSuggestionDismissal

    private var presentation: AgentComposerSuggestionPresentation {
        let resolvedFiles = fileCompletionProvider?() ?? filePaths
        return AgentComposerSuggestionPresentation.resolve(
            draft: store.draft,
            commandMenu: commandMenu,
            skillsPhase: skills?.phase,
            skillTriggerPrefixes: skills?.triggerPrefixes ?? [],
            snippets: snippets?.snippets ?? [],
            filePaths: resolvedFiles)
    }

    var body: some View {
        if isInputFocused, !dismissal.isDismissed {
            switch presentation {
            case .commands(let commands, let matchedSnippets):
                ChatCommandSuggestions(
                    commands: commands,
                    snippets: matchedSnippets,
                    skillsPhase: skills?.phase,
                    onRetrySkills: skills.map { store in
                        { Task { await store.refresh() } }
                    },
                    onSelect: { command in
                        store.replaceDraft(with: "/\(command.name) ")
                    },
                    onSelectSnippet: { snippet in
                        store.replaceDraft(with: snippet.body)
                    },
                    onDismiss: { dismissal.isDismissed = true })
            case .files(let trigger, let paths):
                ChatFilePathSuggestions(
                    trigger: trigger,
                    paths: paths,
                    onSelect: { path in
                        store.replaceTrailingToken(
                            trigger.token, with: ChatFileCompletion.insertionText(for: path))
                    },
                    onDismiss: { dismissal.isDismissed = true })
            case .skills(let trigger):
                if let skills {
                    AgentComposerSkillSuggestions(
                        skills: skills,
                        trigger: trigger,
                        onSelect: { skill in
                            store.replaceTrailingToken(
                                trigger.token, with: skill.insertionText)
                        },
                        onDismiss: { dismissal.isDismissed = true })
                }
            case .none:
                EmptyView()
            }
        }
    }
}

/// Always present behind the input area, so a dismissed (and therefore
/// empty) suggestions slot still learns when its trigger goes away.
private struct ComposerSuggestionsDraftObserver: View {
    let store: AgentComposerStore
    let commandMenu: [ChatCommand]?
    let skills: SkillsPaneStore?
    let snippets: SnippetStore?
    let filePaths: [String]
    let fileCompletionProvider: (@MainActor () -> [String])?
    let dismissal: ComposerSuggestionDismissal

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: store.draft) { _, draft in
                resetDismissalIfNeeded(for: draft)
            }
    }

    private func resetDismissalIfNeeded(for draft: String) {
        let resolvedFiles = fileCompletionProvider?() ?? filePaths
        let hasSlashTrigger =
            (commandMenu.flatMap { ChatCommandMenu.suggestions(for: draft, in: $0) } != nil)
            || (snippets.flatMap { ChatSnippetCompletion.matches(for: draft, in: $0.snippets) } != nil)
        let hasFileTrigger = !resolvedFiles.isEmpty && ChatFileCompletion.detect(draft: draft) != nil
        let hasSkillTrigger = skills.flatMap { SkillSuggestionTrigger.detect(draft: draft, prefixes: $0.triggerPrefixes) } != nil
        let hasActiveTrigger = hasSlashTrigger || hasFileTrigger || hasSkillTrigger
        if !hasActiveTrigger {
            dismissal.isDismissed = false
        } else if !dismissal.isDismissed, (commandMenu != nil && hasSlashTrigger) || hasSkillTrigger, let skills {
            // Typing the prefix is the pane-selection moment: load once,
            // then reuse (the ConsoleStore caches underneath).
            Task { await skills.loadIfNeeded() }
        }
    }
}

/// Isolates `store.draft` and `store.draftSelection` observation to the editor
/// and placeholder so typing never re-evaluates `AgentComposerView.body`.
private struct ComposerEditorSlot: View {
    let store: AgentComposerStore
    let placeholder: String
    @Binding var isFocused: Bool
    let keyboardPresentation: AgentComposerKeyboardPresentation
    let lineLimit: Int
    let verticalInset: CGFloat
    let keyboardHandoffID: UUID?
    let isKeyboardHandoffCurrent: (UUID) -> Bool
    let onFirstResponderRequest: (UUID, Bool) -> Void
    let onKeyboardHandoffSettled: (UUID) -> Void
    let onHardwareReturn: () -> Void
    let onPasteImage: (() -> Void)?
    var onPasteMedia: (([ClipboardAttachment]) -> Void)? = nil
    @Environment(\.chatFonts) private var chatFonts

    var body: some View {
        ZStack(alignment: .topLeading) {
            AgentComposerTextEditor(
                text: store.draft, selectedRange: store.draftSelection,
                onEdit: { store.applyEditorDraft($0, selection: $1) },
                isFocused: $isFocused, keyboardPresentation: keyboardPresentation,
                lineLimit: lineLimit, verticalInset: verticalInset,
                keyboardHandoffID: keyboardHandoffID, isKeyboardHandoffCurrent: isKeyboardHandoffCurrent,
                onFirstResponderRequest: onFirstResponderRequest, onKeyboardHandoffSettled: onKeyboardHandoffSettled,
                onHardwareReturn: onHardwareReturn, onComposingChange: { store.setEditorComposing($0) },
                onPasteImage: onPasteImage,
                onPasteMedia: onPasteMedia)
            if store.draft.isEmpty {
                Text(placeholder)
                    .font(chatFonts.body)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.top, verticalInset)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, minHeight: AgentDisplayDensity.controlHeight, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// Isolates Send/Stop button updates from `AgentComposerView.body` so
/// keystrokes only toggle this leaf when `draft` or `canSend` changes.
private struct ComposerPrimaryButtonSlot: View {
    let store: AgentComposerStore
    let status: AgentStatus
    let usesChatEmeraldAccent: Bool
    let interrupt: AgentComposerInterrupt?
    let sendDraft: () -> Void

    private var primaryControl: AgentComposerPrimaryControl {
        AgentComposerPrimaryControl(
            status: status, draft: store.draft,
            hasAttachments: !store.imageAttachments.isEmpty,
            canStop: store.isConnectionAvailable && interrupt != nil && !store.stop.isHeldAfterSend
                && !store.isWorkingInBackgroundOnly,
            alsoWhileBlocked: store.offersStopWhileBlocked)
    }

    var body: some View {
        switch primaryControl {
        case .send:
            AgentComposerSendButton(
                isEnabled: store.canSend,
                usesChatEmeraldAccent: usesChatEmeraldAccent,
                accessibilityHint: store.sendAccessibilityHint,
                action: sendDraft)
        case .stop:
            AgentComposerStopButton(
                isStopping: store.stop.isStopping,
                accessibilityHint: interrupt?.accessibilityHint ?? AgentComposerInterrupt.escapeHint
            ) {
                guard let interrupt else { return }
                store.stop.stop(waiting: interrupt.wait, using: interrupt.perform)
            }
        }
    }
}

/// Isolates `HostTelemetryPresentation` observation to the status line so
/// periodic SSH latency samples never re-evaluate `AgentComposerView.body`
/// or `AgentComposerTextEditor.sizeThatFits`.
private struct ComposerStatusChromeSlot: View {
    let status: AgentStatus
    let hostTelemetryProvider: @MainActor () -> HostTelemetryPresentation?
    let changes: AgentDetailChanges?
    let statusTitle: AgentDetailHeaderTitle?
    let statusOnOpenFiles: (@MainActor () -> Void)?
    let bottomBarFallback: AgentBottomControlBarModel?
    let bottomBarProvider: (@MainActor () -> AgentBottomControlBarModel)?
    let session: AgentSessionSettings?
    let sessionControls: AgentSessionControls?
    let chromeColorScheme: ColorScheme

    var body: some View {
        let resolvedTitle: AgentDetailHeaderTitle?
        let resolvedOnOpenFiles: (@MainActor () -> Void)?
        if let statusTitle {
            resolvedTitle = statusTitle
            resolvedOnOpenFiles = statusOnOpenFiles
        } else {
            let resolvedBottomBar = bottomBarProvider?() ?? bottomBarFallback
            resolvedTitle = resolvedBottomBar?.title
            resolvedOnOpenFiles = resolvedBottomBar?.onOpenFiles
        }
        return AgentDetailStatusChrome(
            status: status,
            hostTelemetry: hostTelemetryProvider(),
            changes: changes,
            title: resolvedTitle,
            onOpenFiles: resolvedOnOpenFiles,
            session: session,
            sessionControls: sessionControls,
            chromeColorScheme: chromeColorScheme)
    }
}

/// Isolates `TerminalAgentSwitcher` item building & `chatDisplayAgents`
/// observation to the switcher strip so status updates on other Agents never
/// rebuild `AgentComposerView.body` or `AgentComposerTextEditor`.
private struct ComposerSwitcherSlot: View {
    let fallback: TerminalAgentSwitcher
    let provider: (@MainActor () -> TerminalAgentSwitcher)?
    let bottomBarFallback: AgentBottomControlBarModel?
    let bottomBarProvider: (@MainActor () -> AgentBottomControlBarModel)?
    let hidesKeyboardButtonWhenClosed: Bool
    let bottomSafeAreaInset: CGFloat
    let windowHeight: CGFloat
    let chromeColorScheme: ColorScheme
    let changes: AgentDetailChanges?
    let hostTelemetry: HostTelemetryPresentation?
    let hostTelemetryProvider: (@MainActor () -> HostTelemetryPresentation?)?
    let isInputFocused: Bool
    let keyboardHandoff: TerminalKeyboardHandoff
    let isKeyboardUp: Bool
    let toggleKeyboard: () -> Void
    let isToolsKeyboardPresented: Bool
    let switchKeyboard: (() -> Void)?
    let modeControl: TerminalAgentSwitcherModeControl?
    let minimumHeight: CGFloat

    var body: some View {
        let base = provider?() ?? fallback
        let wrapped = TerminalAgentSwitcher(
            items: base.items,
            selectedID: base.selectedID,
            onSelect: { id in
                if isInputFocused {
                    keyboardHandoff.arm(for: id)
                }
                base.onSelect(id)
            },
            onTogglePin: base.onTogglePin)
        TerminalAgentSwitcherRow(
            switcher: wrapped,
            isKeyboardUp: isKeyboardUp,
            toggleKeyboard: toggleKeyboard,
            isToolsKeyboardPresented: isToolsKeyboardPresented,
            switchKeyboard: switchKeyboard,
            modeControl: modeControl,
            bottomBar: bottomBarProvider?() ?? bottomBarFallback,
            hidesKeyboardButtonWhenClosed: hidesKeyboardButtonWhenClosed,
            bottomSafeAreaInset: bottomSafeAreaInset,
            windowHeight: windowHeight,
            chromeColorScheme: chromeColorScheme,
            changes: changes,
            hostTelemetry: hostTelemetry,
            hostTelemetryProvider: hostTelemetryProvider,
            minimumHeight: minimumHeight)
    }
}

struct AgentCompactStatusGesture: ViewModifier {
    let density: AgentDisplayDensity
    @Binding var revealed: Bool

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { drag in
                let delta = drag.translation
                guard density == .compact, abs(delta.height) > abs(delta.width) else { return }
                revealed = delta.height < 0
            })
            .accessibilityActions {
                if density == .compact {
                    Button(revealed ? String(localized: "Hide Agent Status") : String(localized: "Show Agent Status")) {
                        revealed.toggle()
                    }
                }
            }
    }
}

/// The inline suggestion menu above the Composer's text area: the Skills the
/// typed trigger token matches, or the load in progress behind them. Selecting
/// a row swaps the token for the full invocation in the draft — nothing is
/// sent. Renders nothing when a loaded catalogue has no match, so prose that
/// happens to contain a prefix is not nagged.
private struct AgentComposerSkillSuggestions: View {
    @Environment(\.chatFonts) private var chatFonts
    let skills: SkillsPaneStore
    let trigger: SkillSuggestionTrigger
    let onSelect: (AgentSkill) -> Void
    let onDismiss: () -> Void
    /// The suggestion list's measured content height. The scroll view is
    /// sized to it so one match does not reserve the full cap of empty
    /// space; the cap only bounds long lists.
    @State private var listHeight: CGFloat = Self.maximumListHeight

    private static let maximumListHeight: CGFloat = 176

    var body: some View {
        switch skills.phase {
        case .idle, .loading:
            header {
                ProgressView()
                    .controlSize(.small)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                header {
                    Button("Retry") { Task { await skills.refresh() } }
                        .font(chatFonts.caption)
                }
                Text(message)
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        case .loaded:
            let matches = trigger.matches(in: skills.skills)
            if !matches.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    header { EmptyView() }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(matches) { @Sendable skill in
                                MainActorContent { row(for: skill) }
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            listHeight = height
                        }
                    }
                    .frame(height: min(listHeight, Self.maximumListHeight))
                    .scrollBounceBehavior(.basedOnSize)
                    Divider()
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Skill Suggestions")
            }
        }
    }

    private func header(@ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text("Skills")
                .font(chatFonts.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            trailing()
            Spacer(minLength: 0)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(chatFonts.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Skill Suggestions")
        }
    }

    private func row(for skill: AgentSkill) -> some View {
        Button {
            onSelect(skill)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(skill.command)
                    .font(chatFonts.subheadline.weight(.medium))
                    .fontDesign(.monospaced)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let description = skill.description {
                    Text(description)
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 7)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(skill.name)
        .accessibilityHint("Inserts \(skill.command) without sending it")
    }
}

struct AgentComposerSendButton: View {
    let isEnabled: Bool
    var usesChatEmeraldAccent: Bool = false
    var accessibilityHint: String = String(localized: "Delivers the complete draft to the Agent")
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(AgentComposerSendButtonStyle(usesChatEmeraldAccent: usesChatEmeraldAccent))
        .disabled(!isEnabled)
        .accessibilityLabel("Send")
        .accessibilityHint(accessibilityHint)
    }
}

struct AgentComposerSendButtonStyle: ButtonStyle {
    var usesChatEmeraldAccent: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .frame(width: 32, height: 32)
            .background(background, in: Circle())
            .frame(width: 44, height: 44)
            .opacity(configuration.isPressed && isEnabled ? 0.72 : 1)
            .contentShape(.circle)
    }

    private var foreground: Color {
        guard isEnabled else { return Color(uiColor: .secondaryLabel) }
        return usesChatEmeraldAccent ? ChatVisualStyle.emeraldOnAccent : Color(uiColor: .systemBackground)
    }

    private var background: Color {
        guard isEnabled else { return Color(uiColor: .label).opacity(0.12) }
        return usesChatEmeraldAccent ? ChatVisualStyle.emerald : Color(uiColor: .label)
    }
}

private struct AgentComposerVoiceButton: View {
    let voice: ComposerVoiceInput
    let tint: Color
    let action: () -> Void

    var body: some View {
        let activeTint = voice.isRecording ? Color(uiColor: .systemRed) : tint
        Button(action: action) {
            ZStack {
                switch voice.phase {
                case .starting, .transcribing, .downloadingModel:
                    ProgressView()
                        .controlSize(.small)
                case .recording:
                    Image(systemName: "mic.fill")
                        .font(.system(size: 15, weight: .semibold))
                case .idle, .failed:
                    Image(systemName: "mic")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .foregroundStyle(activeTint)
            .frame(width: 32, height: 32)
            .background(activeTint.opacity(0.14), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isWaiting)
        .accessibilityRespondsToUserInteraction(!isWaiting)
        .accessibilityLabel("Voice Input")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(accessibilityHint)
        .accessibilityIdentifier("composer.voice")
    }

    private var isWaiting: Bool {
        switch voice.phase {
        case .starting, .transcribing, .downloadingModel: true
        case .idle, .recording, .failed: false
        }
    }

    private var accessibilityValue: String {
        switch voice.phase {
        case .starting: String(localized: "Starting")
        case .recording: String(localized: "Recording")
        case .transcribing: String(localized: "Transcribing")
        case .downloadingModel: String(localized: "Downloading Speech Model…")
        case .idle, .failed: ""
        }
    }

    private var accessibilityHint: String {
        switch voice.phase {
        case .idle, .failed: String(localized: "Records speech and adds its text to the draft")
        case .recording: String(localized: "Stops recording and adds its text to the draft")
        case .starting, .transcribing, .downloadingModel: ""
        }
    }
}

private struct ComposerVoiceCover: ViewModifier {
    let isCovered: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)
            .accessibilityHidden(isCovered)
    }
}

/// Send's place while the Agent works on a blank draft: one press of the
/// surface's Stop keys per tap, then a spinner until Agent Status leaves
/// Working or the store's window passes.
struct AgentComposerStopButton: View {
    let isStopping: Bool
    var accessibilityHint = AgentComposerInterrupt.escapeHint
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isStopping {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                }
            }
            .frame(width: 18, height: 18)
        }
        .buttonStyle(AgentComposerStopButtonStyle())
        .disabled(isStopping)
        .accessibilityLabel("Stop")
        .accessibilityValue(isStopping ? "Stopping" : "")
        .accessibilityHint(accessibilityHint)
    }
}

/// Send's geometry in system red, which stays apart from Blocked's red in
/// `AgentStatusPalette`.
private struct AgentComposerStopButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(Color(uiColor: .systemRed), in: Circle())
            .frame(width: 44, height: 44)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(.circle)
    }
}

private struct AgentComposerTextEditor: UIViewRepresentable {
    let text: String
    let selectedRange: NSRange
    let onEdit: (String, NSRange) -> Void
    @Binding var isFocused: Bool
    let keyboardPresentation: AgentComposerKeyboardPresentation
    /// How many lines show before the draft scrolls; one folds it to its
    /// first line.
    let lineLimit: Int
    let verticalInset: CGFloat
    let keyboardHandoffID: UUID?
    let isKeyboardHandoffCurrent: (UUID) -> Bool
    let onFirstResponderRequest: (UUID, Bool) -> Void
    let onKeyboardHandoffSettled: (UUID) -> Void
    let onHardwareReturn: () -> Void
    /// Whether the input method holds marked text, which a draft write
    /// from the store would destroy.
    let onComposingChange: (Bool) -> Void
    /// Paste Image, for a system paste of a clipboard holding an image and no text.
    var onPasteImage: (() -> Void)? = nil
    var onPasteMedia: (([ClipboardAttachment]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onEdit: onEdit, onComposingChange: onComposingChange, isFocused: $isFocused)
    }

    static func dismantleUIView(_: AgentComposerUITextView, coordinator: Coordinator) {
        coordinator.onComposingChange(false)
    }

    func makeUIView(context: Context) -> AgentComposerUITextView {
        let textView = AgentComposerUITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.adjustsFontForContentSizeCategory = false
        textView.textContainer.lineFragmentPadding = 0
        textView.accessibilityLabel = String(localized: "Message the Agent")
        textView.onKeyboardHandoffSettled = onKeyboardHandoffSettled
        textView.onHardwareReturn = onHardwareReturn
        textView.onPasteImage = onPasteImage
        textView.onPasteMedia = onPasteMedia
        return textView
    }

    func updateUIView(_ textView: AgentComposerUITextView, context: Context) {
        let coordinator = context.coordinator
        let dynamicTypeSize = context.environment.dynamicTypeSize
        let chatTextPercent = context.environment.chatTextPercent
        if coordinator.lastDynamicTypeSize != dynamicTypeSize
            || coordinator.lastChatTextPercent != chatTextPercent
            || coordinator.lastVerticalInset != verticalInset
        {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
            let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
            let font = body.withSize(body.pointSize * CGFloat(chatTextPercent) / 100)
            let inset = UIEdgeInsets(top: verticalInset, left: 0, bottom: verticalInset, right: 0)
            coordinator.lastDynamicTypeSize = dynamicTypeSize
            coordinator.lastChatTextPercent = chatTextPercent
            coordinator.lastVerticalInset = verticalInset
            if textView.font != font || textView.textContainerInset != inset {
                textView.font = font
                textView.textContainerInset = inset
                textView.resetReportedHeight()
                textView.requestCaretLayout()
                textView.invalidateIntrinsicContentSize()
            }
        }
        coordinator.onEdit = onEdit
        coordinator.onComposingChange = onComposingChange
        let syncedFromEditor =
            coordinator.lastReportedRevision == textView.currentDraftRevision
            && coordinator.lastReportedText == text
        if !syncedFromEditor, textView.text != text {
            textView.text = text
            coordinator.lastReportedText = text
            coordinator.lastReportedRevision = textView.currentDraftRevision
        }
        if !(syncedFromEditor && coordinator.lastReportedSelection == selectedRange),
           textView.selectedRange != selectedRange
        {
            textView.selectedRange = selectedRange
            coordinator.lastReportedSelection = selectedRange
        }
        textView.updateLineLimit(lineLimit)
        textView.updateKeyboard(presentation: keyboardPresentation)
        textView.onKeyboardHandoffSettled = onKeyboardHandoffSettled
        textView.onHardwareReturn = onHardwareReturn
        textView.onPasteImage = onPasteImage
        textView.onPasteMedia = onPasteMedia
        let shouldFocus = isFocused
        let focusChanged = coordinator.lastSwiftUIFocus != shouldFocus
        let handoffChanged =
            keyboardHandoffID != nil && coordinator.lastKeyboardHandoffID != keyboardHandoffID
        coordinator.lastSwiftUIFocus = shouldFocus
        coordinator.lastKeyboardHandoffID = keyboardHandoffID
        guard focusChanged || handoffChanged else { return }
        coordinator.wantsFocus = shouldFocus
        guard shouldFocus != textView.isFirstResponder else { return }
        // Focus asked for before the view has a window is a keyboard
        // inherited from the screen being replaced (see `onAppear`); it is
        // claimed as the view reaches the window, not a turn later.
        textView.claimsKeyboardWhenReady =
            shouldFocus && keyboardHandoffID == nil && textView.window == nil
        DispatchQueue.main.async { [weak textView] in
            guard let textView else { return }
            if shouldFocus {
                // UIKit can resign first responder (e.g. `.onDrag` while
                // scrolling Chat) before `textViewDidEndEditing` propagates
                // `false` back to SwiftUI. Never re-focus over that dismissal.
                guard coordinator.wantsFocus, !textView.isFirstResponder else { return }
                if let keyboardHandoffID {
                    guard textView.window != nil,
                          isKeyboardHandoffCurrent(keyboardHandoffID)
                    else {
                        onFirstResponderRequest(keyboardHandoffID, false)
                        return
                    }
                    onFirstResponderRequest(
                        keyboardHandoffID,
                        textView.requestKeyboardHandoff(id: keyboardHandoffID))
                } else {
                    textView.becomeFirstResponder()
                }
            } else {
                // UIKit can flush a pending update from inside
                // `becomeFirstResponder`, after the view is first responder
                // but before `textViewDidBeginEditing` records it. That
                // update's stale `false` must not undo the focus it raced.
                guard !coordinator.wantsFocus else { return }
                _ = textView.resignFirstResponder()
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: AgentComposerUITextView,
        context _: Context
    ) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let span = PerfTrace.begin("chat.composer.size")
        defer { PerfTrace.end(span) }
        let height = uiView.clampedHeight(fitting: width, lineLimit: lineLimit)
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onEdit: (String, NSRange) -> Void
        var onComposingChange: (Bool) -> Void
        var lastDynamicTypeSize: DynamicTypeSize?
        var lastChatTextPercent: Int?
        var lastVerticalInset: CGFloat?
        var lastReportedText: String?
        var lastReportedSelection: NSRange?
        var lastReportedRevision: Int?
        /// The latest focus intent, from either SwiftUI or UIKit, so a
        /// deferred focus change can recheck it before acting.
        var wantsFocus = false
        /// Last focus value observed from SwiftUI `updateUIView`, so an
        /// unrelated SwiftUI re-render with a stale binding value never fights
        /// an in-flight UIKit `resignFirstResponder` or `becomeFirstResponder`.
        var lastSwiftUIFocus: Bool? = nil
        var lastKeyboardHandoffID: UUID? = nil
        private var isFocused: Binding<Bool>
        private var foldedSelection: NSRange?

        init(
            onEdit: @escaping (String, NSRange) -> Void,
            onComposingChange: @escaping (Bool) -> Void,
            isFocused: Binding<Bool>
        ) {
            self.onEdit = onEdit
            self.onComposingChange = onComposingChange
            self.isFocused = isFocused
        }

        private func publishEditIfNeeded(_ textView: UITextView) {
            let text = textView.text ?? ""
            let selection = textView.selectedRange
            let revision = (textView as? AgentComposerUITextView)?.currentDraftRevision
            if lastReportedText == text, lastReportedSelection == selection, lastReportedRevision == revision {
                return
            }
            lastReportedText = text
            lastReportedSelection = selection
            lastReportedRevision = revision
            onEdit(text, selection)
        }

        func textViewDidChange(_ textView: UITextView) {
            publishEditIfNeeded(textView)
            onComposingChange(textView.markedTextRange != nil)
            textView.invalidateIntrinsicContentSize()
            (textView as? AgentComposerUITextView)?.requestCaretLayout()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? AgentComposerUITextView)?.requestCaretLayout()
            publishEditIfNeeded(textView)
            onComposingChange(textView.markedTextRange != nil)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { (scrollView as? AgentComposerUITextView)?.resumeDeferredCaretLayout() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            (scrollView as? AgentComposerUITextView)?.resumeDeferredCaretLayout()
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn _: NSRange,
            replacementText text: String
        ) -> Bool {
            (textView as? AgentComposerUITextView)?.acceptsReplacement(text) ?? true
        }

        /// A tap into the folded input lands in the one line it shows; the
        /// caret goes back where the draft was left.
        func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
            foldedSelection = textView.textContainer.maximumNumberOfLines == 1
                ? textView.selectedRange : nil
            return true
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            wantsFocus = true
            isFocused.wrappedValue = true
            guard let selection = foldedSelection else { return }
            foldedSelection = nil
            // UIKit places a tap's caret after editing begins.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, textView.isFirstResponder,
                      NSMaxRange(selection) <= (textView.text as NSString).length
                else { return }
                textView.selectedRange = selection
                onEdit(textView.text, selection)
                textView.scrollRangeToVisible(selection)
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            wantsFocus = false
            (textView as? AgentComposerUITextView)?.claimsKeyboardWhenReady = false
            isFocused.wrappedValue = false
            onComposingChange(textView.markedTextRange != nil)
        }
    }
}

/// What a hardware Return does in the Composer.
enum ComposerHardwareReturn {
    /// Return and keypad Enter send. Any of Shift, Option, Control or Command
    /// leaves the press to UIKit: a new line, or ⌘↩'s scene command. So does
    /// text the input method is still composing, which Return commits.
    static func sends(
        keyCode: UIKeyboardHIDUsage,
        modifierFlags: UIKeyModifierFlags,
        hasMarkedText: Bool
    ) -> Bool {
        (keyCode == .keyboardReturnOrEnter || keyCode == .keypadEnter)
            && !hasMarkedText
            && modifierFlags.isDisjoint(with: [.shift, .alternate, .control, .command])
    }
}

/// Keeps the Composer first-responder while switching between the system
/// keyboard and an app-owned tools dock. Tools mode suppresses UIKit's soft
/// keyboard with a zero-height input view; the dock already occupies the
/// measured keyboard footprint behind it, so removing the candidate row never
/// exposes an intermediate gap.
final class AgentComposerUITextView: UITextView {
    static var toolsDockReleasesFocus: Bool {
        AgentComposerKeyboardPresentation.toolsDockReleasesFocus
    }

    private lazy var suppressedSoftKeyboard = TerminalSuppressedSoftKeyboardView()
    private var keyboardPresentation: AgentComposerKeyboardPresentation = .hidden
    var onKeyboardHandoffSettled: ((UUID) -> Void)?
    private var activeKeyboardHandoffID: UUID?
    private var isRequestingKeyboardHandoff = false
    /// Focus requested before the view is in a window. The keyboard is then
    /// taken over in the same pass the view is inserted — while the surface
    /// it inherits from is still first responder — so UIKit moves it between
    /// responders instead of hiding it when that surface leaves the window
    /// and presenting it again a turn later. `HeelerTerminalView` claims an
    /// inherited keyboard the same way from `didMoveToWindow`.
    var claimsKeyboardWhenReady = false
    private var laidOutSize: CGSize = .zero
    private var needsCaretLayout = true
    private var deferredCaretLayout = false
    private var endOfDraftHeight: CGFloat = 0
    private var nativeContentSize: CGSize?

    // UIKit can publish the previous viewport's extent after text is added
    // or rewrapped. Keep the measured draft and its end caret reachable.
    override var contentSize: CGSize {
        get { super.contentSize }
        set {
            nativeContentSize = newValue
            super.contentSize = CGSize(width: newValue.width, height: max(newValue.height, endOfDraftHeight))
        }
    }
    /// Sends the draft for a hardware Return, the way the Send button does.
    var onHardwareReturn: (() -> Void)?
    /// Stages the clipboard's image or video. A text view takes only text, so
    /// without it a paste of media from the edit menu or keyboard does nothing.
    var onPasteImage: (() -> Void)? {
        didSet { updatePasteConfiguration() }
    }
    /// Stages media directly from `NSItemProvider`s handed to `paste(itemProviders:)`,
    /// avoiding reading `UIPasteboard.general` on drag-and-drop or provider pastes.
    var onPasteMedia: (([ClipboardAttachment]) -> Void)? {
        didSet { updatePasteConfiguration() }
    }

    private func updatePasteConfiguration() {
        if onPasteImage != nil || onPasteMedia != nil {
            let config = UIPasteConfiguration(forAccepting: NSString.self)
            config.addTypeIdentifiers(forAccepting: UIImage.self)
            config.acceptableTypeIdentifiers += [UTType.movie.identifier, UTType.video.identifier]
            pasteConfiguration = config
        } else {
            pasteConfiguration = nil
        }
    }

    private var pastesAttachment: Bool {
        onPasteImage != nil && ClipboardAttachment.canPasteInTextView(in: .general)
    }

    private static func itemProvidersCarryMediaOnly(_ itemProviders: [NSItemProvider]) -> Bool {
        let hasVideo = itemProviders.contains {
            ClipboardAttachment.preferredVideoType(in: $0.registeredTypeIdentifiers) != nil
        }
        if hasVideo { return true }
        let hasImage = itemProviders.contains { ClipboardImageSelection.providerHasImage($0) }
        let hasText = itemProviders.contains { $0.canLoadObject(ofClass: NSString.self) }
        return hasImage && !hasText
    }

    private static func mediaAttachments(from itemProviders: [NSItemProvider]) -> [ClipboardAttachment] {
        var attachments: [ClipboardAttachment] = []
        for provider in itemProviders {
            if let videoType = ClipboardAttachment.preferredVideoType(in: provider.registeredTypeIdentifiers) {
                attachments.append(.file(ClipboardVideoSelection.fromItemProvider(provider, preferredType: videoType)))
            } else if ClipboardImageSelection.providerHasImage(provider) {
                attachments.append(.image(ClipboardImageSelection.fromItemProvider(provider)))
            }
        }
        return attachments
    }

    /// The keyboard's clipboard suggestion, the edit menu and ⌘V all send this.
    override func paste(_ sender: Any?) {
        if pastesAttachment, let onPasteImage {
            onPasteImage()
        } else {
            super.paste(sender)
        }
    }

    /// When the caret is mid-draft or a word is selected, iOS's Edit Menu can
    /// route Paste through `UITextPasteConfigurationSupporting`. Inspect the
    /// passed `itemProviders` directly so text pastes still use UIKit's default
    /// insertion while image/video pastes stage without erasing selected text
    /// or reading a stale clipboard on drag-and-drop.
    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        if (onPasteMedia != nil || onPasteImage != nil), Self.itemProvidersCarryMediaOnly(itemProviders) {
            return true
        }
        return super.canPaste(itemProviders)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if Self.itemProvidersCarryMediaOnly(itemProviders) {
            if let onPasteMedia {
                let attachments = Self.mediaAttachments(from: itemProviders)
                if !attachments.isEmpty {
                    onPasteMedia(attachments)
                    return
                }
            }
            if let onPasteImage {
                onPasteImage()
                return
            }
        }
        super.paste(itemProviders: itemProviders)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)), pastesAttachment { return true }
        return super.canPerformAction(action, withSender: sender)
    }
    /// Return presses taken for sending. Their releases stay here too, and
    /// UIKit's own new line for them is refused (see `acceptsReplacement`).
    private var sendingReturnPresses: Set<ObjectIdentifier> = []

    override func didMoveToWindow() {
        isMovingToWindow = true
        defer { isMovingToWindow = false }
        super.didMoveToWindow()
        guard window != nil, claimsKeyboardWhenReady else { return }
        claimsKeyboardWhenReady = false
        holdingViewChainUntilNextTurn { _ = becomeFirstResponder() }
    }

    /// A hardware Return sends and Shift-Return starts a new line. The
    /// software keyboard's Return arrives as text, not a press, so it keeps
    /// starting a new line.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var forwarded: Set<UIPress> = []
        for press in presses {
            if let key = press.key,
               ComposerHardwareReturn.sends(
                   keyCode: key.keyCode,
                   modifierFlags: key.modifierFlags,
                   hasMarkedText: markedTextRange != nil)
            {
                beginHardwareReturn(token: ObjectIdentifier(press))
            } else {
                forwarded.insert(press)
            }
        }
        guard !forwarded.isEmpty else { return }
        super.pressesBegan(forwarded, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let forwarded = presses.filter { !endHardwareReturn(token: ObjectIdentifier($0)) }
        guard !forwarded.isEmpty else { return }
        super.pressesEnded(forwarded, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let forwarded = presses.filter { !endHardwareReturn(token: ObjectIdentifier($0)) }
        guard !forwarded.isEmpty else { return }
        super.pressesCancelled(forwarded, with: event)
    }

    /// The consume path `pressesBegan` uses. Tests drive it directly because
    /// `UIPress` cannot be constructed in the suite.
    func beginHardwareReturn(token: ObjectIdentifier) {
        sendingReturnPresses.insert(token)
        onHardwareReturn?()
    }

    /// Whether the press was one taken for sending.
    @discardableResult
    func endHardwareReturn(token: ObjectIdentifier) -> Bool {
        sendingReturnPresses.remove(token) != nil
    }

    /// While a Return taken for sending is down, a new line UIKit types for it
    /// anyway is not the user's.
    func acceptsReplacement(_ text: String) -> Bool {
        sendingReturnPresses.isEmpty || text != "\n"
    }

    /// A press's release goes to whichever responder holds the keyboard then,
    /// so one taken for sending is forgotten here rather than left to refuse
    /// every later new line.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            sendingReturnPresses.removeAll()
        }
        return resigned
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        applyComposerInputTraits()
        installKeyboardObservers()
        installDraftObserver()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        applyComposerInputTraits()
        installKeyboardObservers()
        installDraftObserver()
    }

    /// The draft is local text until Send, so it autocorrects and spell
    /// checks like any message field; the terminal never does, because its
    /// keystrokes reach the PTY at once. The candidate bar this adds changes
    /// the keyboard's height across the Direct Input handoff, which
    /// `TerminalKeyboardInset` settles. Smart punctuation and inline
    /// predictions stay off: prompts often carry code.
    private func applyComposerInputTraits() {
        autocorrectionType = .yes
        spellCheckingType = .yes
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
    }

    private func installKeyboardObservers() {
        for name: Notification.Name in [
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardDidChangeFrameNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(keyboardFrameDidSettle(_:)),
                name: name,
                object: nil)
        }
    }

    @objc private func keyboardFrameDidSettle(_ notification: Notification) {
        guard isFirstResponder, let window, window.isKeyWindow,
              let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                as? CGRect,
              let guideFrame = TerminalKeyboardInset.keyboardLayoutGuideFrame(in: window)
        else { return }
        let frameInWindow = window.convert(endFrame, from: window.screen.coordinateSpace)
        guard TerminalKeyboardInset.keyboardFrame(
            frameInWindow,
            matches: guideFrame,
            in: window)
        else { return }
        guard let activeKeyboardHandoffID else { return }
        self.activeKeyboardHandoffID = nil
        guard isRequestingKeyboardHandoff else {
            onKeyboardHandoffSettled?(activeKeyboardHandoffID)
            return
        }
        // iOS 26 publishes the settled frame from inside
        // `becomeFirstResponder`, before the requester has learned the
        // request succeeded; reporting it now would be discarded as unknown
        // and leave the handoff to its fallback.
        DispatchQueue.main.async { [weak self] in
            self?.onKeyboardHandoffSettled?(activeKeyboardHandoffID)
        }
    }

    @discardableResult
    func requestKeyboardHandoff(id: UUID) -> Bool {
        guard window != nil else { return false }
        activeKeyboardHandoffID = id
        isRequestingKeyboardHandoff = true
        let accepted = becomeFirstResponder()
        isRequestingKeyboardHandoff = false
        if !accepted {
            activeKeyboardHandoffID = nil
        }
        return accepted
    }

    /// A finger scroll changes the bounds origin. Only an edit, selection change
    /// or resize should bring the insertion point back into view.
    func requestCaretLayout() {
        needsCaretLayout = true
        setNeedsLayout()
    }

    func resumeDeferredCaretLayout() {
        if deferredCaretLayout { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        defer { updateEdgeFade() }
        if deferredIntrinsicInvalidation,
           !isMovingToWindow,
           window != nil,
           textLayoutManager?.textContentManager?.hasEditingTransaction != true
        {
            deferredIntrinsicInvalidation = false
            isEvaluatingDeferredInvalidation = true
            defer { isEvaluatingDeferredInvalidation = false }
            invalidateIntrinsicContentSize()
        }
        let size = bounds.size
        if size.width > 0, size.height > 0,
           textLayoutManager?.textContentManager?.hasEditingTransaction != true,
           hasPendingHeightInvalidation
            || lastReportedHeight?.width != size.width
            || lastReportedHeight?.lineLimit != activeLineLimit
            || lastMeasuredDraftRevision != draftRevision
        {
            let committed = measureClampedHeight(fitting: size.width, lineLimit: activeLineLimit)
            lastMeasuredDraftRevision = draftRevision
            if abs(size.height - committed) <= 1.0 {
                lastReportedHeight = (size.width, activeLineLimit, committed)
                hasPendingHeightInvalidation = false
            }
        }
        let scrolling = isTracking || isDragging || isDecelerating
        guard size.width > 0, size.height > 0,
              needsCaretLayout || size != laidOutSize || (deferredCaretLayout && !scrolling)
        else { return }
        needsCaretLayout = false
        deferredCaretLayout = false
        laidOutSize = size

        updateDraftScrolling(in: size)
        guard isScrollEnabled, isFirstResponder, let selection = selectedTextRange, selection.isEmpty else { return }
        if scrolling {
            deferredCaretLayout = true
            return
        }
        let caret = caretRect(for: selection.end)
        if caret.isEmpty {
            // TextKit can publish the insertion fragment on the next layout
            // after the text container grows. Keep the reveal pending.
            deferredCaretLayout = true
            if selectedRange.location == textStorage.length {
                let bottom = max(0, contentSize.height - textContainerInset.bottom - 1)
                scrollRectToVisible(CGRect(x: bounds.minX, y: bottom, width: 1, height: 1), animated: false)
            } else {
                scrollRangeToVisible(selectedRange)
            }
        } else if !bounds.inset(by: adjustedContentInset).contains(caret) {
            scrollRectToVisible(caret, animated: false)
        }
    }

    private func updateDraftScrolling(in size: CGSize) {
        // SwiftUI can measure other widths before choosing this one. The actual
        // viewport determines whether UIKit's vertical pan recognizer is enabled.
        let expanded = textContainer.maximumNumberOfLines == 0
        let fittedHeight = expanded ? draftSize(fitting: size.width).height : 0
        let lastLineBottom: CGFloat
        if expanded {
            let key = DraftFitting(
                width: size.width, revision: draftRevision, font: font, inset: textContainerInset,
                padding: textContainer.lineFragmentPadding, maximumLines: textContainer.maximumNumberOfLines)
            if let cached = cachedEndOfDraftBottom, cached.key == key {
                lastLineBottom = cached.bottom
            } else {
                let lastCaret = caretRect(for: endOfDocument)
                let computed = lastCaret.isEmpty ? 0 : ceil(lastCaret.maxY + textContainerInset.bottom)
                if !lastCaret.isEmpty {
                    cachedEndOfDraftBottom = (key, computed)
                }
                lastLineBottom = computed
            }
        } else {
            lastLineBottom = 0
        }
        let draftHeight = max(fittedHeight, lastLineBottom)
        let scrolls = expanded && draftHeight > size.height + 1.5
        let minimumHeight = scrolls ? draftHeight : 0
        if endOfDraftHeight != minimumHeight {
            let measured = nativeContentSize ?? super.contentSize
            endOfDraftHeight = minimumHeight
            if super.contentSize.height != max(measured.height, minimumHeight) {
                contentSize = measured
            }
        }
        if isScrollEnabled != scrolls {
            isScrollEnabled = scrolls
            if !scrolls { setContentOffset(CGPoint(x: 0, y: -adjustedContentInset.top), animated: false) }
        }
        let containerHeight = textContainer.size.height
        let textHeight = draftHeight - textContainerInset.top - textContainerInset.bottom
        if scrolls, containerHeight > 0, containerHeight < textHeight {
            // Enabling scrolling can leave TextKit bounded to the editor's
            // previous height. Zero removes the vertical limit and preserves
            // the wrapping width. The text view still has its five-line cap.
            textContainer.size.height = 0
            requestCaretLayout()
        }
    }

    /// The height one line of the draft takes as laid out, in whichever
    /// script it is written: Chinese falls back to a taller face than the
    /// body font, so a limit counted in body lines cut its lines short.
    var draftLineHeight: CGFloat {
        guard let font else { return 20 }
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        if let lineHeight, lineHeight.font == font, lineHeight.scale == scale {
            return lineHeight.height
        }
        func pitch(_ sample: String) -> CGFloat {
            func height(_ text: String) -> CGFloat {
                NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
                    with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                ).height
            }
            return height(sample + "\n" + sample) - height(sample)
        }
        let height = (max(font.lineHeight, pitch("Ag"), pitch("中")) * scale).rounded(.up) / scale
        lineHeight = (font, scale, height)
        return height
    }

    /// `draftLineHeight` as last worked out, for the font and scale it was
    /// worked out in.
    private var lineHeight: (font: UIFont, scale: CGFloat, height: CGFloat)?

    /// The size the whole draft takes at `width`, measured again only after
    /// the draft, its font, or how it wraps has changed. SwiftUI asks for it
    /// many times in one layout, and again whenever a view around the
    /// Composer updates, and each measurement lays the text out.
    func draftSize(fitting width: CGFloat) -> CGSize {
        let key = DraftFitting(
            width: width, revision: draftRevision, font: font, inset: textContainerInset,
            padding: textContainer.lineFragmentPadding, maximumLines: textContainer.maximumNumberOfLines)
        if let match = fittedCache.first(where: { $0.key == key }) { return match.size }
        let size = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        if fittedCache.count >= 4 { fittedCache.removeFirst() }
        fittedCache.append((key, size))
        return size
    }

    /// What a measurement of the draft depends on.
    private struct DraftFitting: Equatable {
        let width: CGFloat
        let revision: Int
        let font: UIFont?
        let inset: UIEdgeInsets
        let padding: CGFloat
        let maximumLines: Int
    }

    private var fittedCache: [(key: DraftFitting, size: CGSize)] = []
    private var cachedEndOfDraftBottom: (key: DraftFitting, bottom: CGFloat)?
    private var lastMeasuredDraftRevision = -1
    private var activeLineLimit = 5
    private var lastReportedHeight: (width: CGFloat, lineLimit: Int, height: CGFloat)?
    private var hasPendingHeightInvalidation = false
    private var deferredIntrinsicInvalidation = false
    private var isEvaluatingDeferredInvalidation = false
    private var isMovingToWindow = false
    /// Counts the draft's edits, to its text and to how it is styled.
    private var draftRevision = 0
    var currentDraftRevision: Int { draftRevision }
    /// Counts intrinsic-size invalidations forwarded to UIKit/SwiftUI for tests.
    private(set) var intrinsicInvalidationCount = 0

    func resetReportedHeight() {
        lastReportedHeight = nil
        lastMeasuredDraftRevision = -1
        hasPendingHeightInvalidation = false
        deferredIntrinsicInvalidation = false
    }

    private func measureClampedHeight(fitting width: CGFloat, lineLimit: Int) -> CGFloat {
        let measured = draftSize(fitting: width)
        let maximumHeight = draftLineHeight * CGFloat(lineLimit)
            + textContainerInset.top
            + textContainerInset.bottom
        return min(max(AgentDisplayDensity.controlHeight, ceil(measured.height)), maximumHeight)
    }

    func clampedHeight(fitting width: CGFloat, lineLimit: Int) -> CGFloat {
        activeLineLimit = max(1, lineLimit)
        let height = measureClampedHeight(fitting: width, lineLimit: activeLineLimit)
        // SwiftUI can probe unrelated widths before choosing this view's actual width;
        // only record the height for the view's laid-out width so probes don't defeat gating.
        if bounds.width > 0, abs(width - bounds.width) <= 0.5 {
            lastReportedHeight = (width, activeLineLimit, height)
            hasPendingHeightInvalidation = false
        }
        return height
    }

    /// Invalidates SwiftUI's intrinsic-size measurement only when the editor's
    /// clamped height changed, avoiding a full safe-area layout pass on every
    /// character typed on the same line or past the line-limit scroll cap.
    override func invalidateIntrinsicContentSize() {
        // Never run TextKit 2 sizeThatFits re-entrantly while UIKit moves the view
        // between windows or inside NSTextStorage.processEditing / dictation updates.
        if isMovingToWindow || window == nil {
            resetReportedHeight()
            intrinsicInvalidationCount += 1
            super.invalidateIntrinsicContentSize()
            return
        }
        let width = bounds.width
        if width > 0, let last = lastReportedHeight,
           abs(last.width - width) <= 0.5, last.lineLimit == activeLineLimit
        {
            if hasPendingHeightInvalidation {
                return
            }
            if !isEvaluatingDeferredInvalidation
                || textLayoutManager?.textContentManager?.hasEditingTransaction == true
            {
                deferredIntrinsicInvalidation = true
                setNeedsLayout()
                return
            }
            let nextHeight = measureClampedHeight(fitting: width, lineLimit: activeLineLimit)
            if abs(nextHeight - last.height) <= 0.5 {
                return
            }
            hasPendingHeightInvalidation = true
        }
        intrinsicInvalidationCount += 1
        super.invalidateIntrinsicContentSize()
    }

    private func installDraftObserver() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(draftDidChange),
            name: NSTextStorage.didProcessEditingNotification, object: textStorage)
    }

    @objc private func draftDidChange() {
        draftRevision &+= 1
        requestCaretLayout()
    }

    /// The caret keeps the inset's padding around it, so the line it is on
    /// never ends in the faded band at the editor's edge.
    override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
        let padding = UIEdgeInsets(
            top: -textContainerInset.top, left: 0, bottom: -textContainerInset.bottom, right: 0)
        super.scrollRectToVisible(rect.inset(by: padding), animated: animated)
    }

    private struct EdgeFadeState: Equatable {
        let bounds: CGRect
        let fadesTop: Bool
        let fadesBottom: Bool
        let insetTop: CGFloat
        let insetBottom: CGFloat
    }

    private lazy var edgeFade = CAGradientLayer()
    private var lastEdgeFadeState: EdgeFadeState?

    /// A draft taller than the editor fades out across the inset at the
    /// edge it continues past, rather than a line cut off against the
    /// Composer's border.
    private func updateEdgeFade() {
        let overflow = contentSize.height - bounds.height
        let fadesTop = isScrollEnabled && overflow > 0.5 && contentOffset.y > 0.5
        let fadesBottom = isScrollEnabled && overflow > 0.5 && contentOffset.y < overflow - 0.5
        guard fadesTop || fadesBottom, bounds.height > 0 else {
            lastEdgeFadeState = nil
            if layer.mask != nil { layer.mask = nil }
            return
        }
        let nextState = EdgeFadeState(
            bounds: bounds, fadesTop: fadesTop, fadesBottom: fadesBottom,
            insetTop: textContainerInset.top, insetBottom: textContainerInset.bottom)
        if lastEdgeFadeState == nextState, layer.mask === edgeFade { return }
        lastEdgeFadeState = nextState
        // Clear through most of the inset, where only the next line's edge
        // shows, and opaque just past it, where a whole line starts.
        func stop(_ y: CGFloat) -> NSNumber { NSNumber(value: Double(min(1, max(0, y / bounds.height)))) }
        let top = textContainerInset.top
        let bottom = bounds.height - textContainerInset.bottom
        let clear = UIColor.clear.cgColor
        let opaque = UIColor.black.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFade.frame = bounds
        edgeFade.colors = [
            fadesTop ? clear : opaque, fadesTop ? clear : opaque, opaque,
            opaque, fadesBottom ? clear : opaque, fadesBottom ? clear : opaque,
        ]
        edgeFade.locations = [0, stop(top - 3), stop(top + 2), stop(bottom - 2), stop(bottom + 3), 1]
        layer.mask = edgeFade
        CATransaction.commit()
    }

    /// One line truncates the draft after its first line, shown from the
    /// top; more wraps it in full, as typing needs.
    func updateLineLimit(_ lineLimit: Int) {
        activeLineLimit = max(1, lineLimit)
        let maximumLines = lineLimit == 1 ? 1 : 0
        guard textContainer.maximumNumberOfLines != maximumLines else { return }
        textContainer.maximumNumberOfLines = maximumLines
        textContainer.lineBreakMode = maximumLines == 1 ? .byTruncatingTail : .byWordWrapping
        resetReportedHeight()
        requestCaretLayout()
        if maximumLines == 1 {
            setContentOffset(.zero, animated: false)
        }
        invalidateIntrinsicContentSize()
    }

    func updateKeyboard(presentation: AgentComposerKeyboardPresentation) {
        guard presentation != keyboardPresentation else { return }
        keyboardPresentation = presentation
        let previousInputView = inputView
        switch presentation {
        case .hidden, .tools:
            inputView = suppressedSoftKeyboard
        case .system:
            inputView = nil
        }
        guard isFirstResponder, inputView !== previousInputView else { return }
        // On iPad the tools dock resigns instead (see `toolsDockReleasesFocus`);
        // reloading here would flash the suppressed keyboard's toolbar first.
        if presentation == .tools, Self.toolsDockReleasesFocus { return }
        UIView.performWithoutAnimation {
            reloadInputViews()
        }
    }
}

/// The tools dock's tab row: the terminal's dock and Chat's.
struct ToolsKeyboardTabBar: View {
    let tabs: [TerminalKeysTab]
    @Binding var selection: TerminalKeysTab

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tabs) { @Sendable tab in
                MainActorContent {
                    let isSelected = selection == tab
                    Button {
                        selection = tab
                    } label: {
                        Image(systemName: tab.systemImageName)
                            .font(.body)
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(
                                isSelected ? Color(uiColor: .secondarySystemFill) : .clear,
                                in: .rect(cornerRadius: 8))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.accessibilityLabel)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
    }
}

struct AgentToolsKeyboard: View {
    /// The screen routes authored text according to the active input mode.
    let insertText: (String) -> Void
    let context: TerminalKeysContext
    let keyboardControl: TerminalKeyboardControl
    let inputMode: AgentInputMode
    let height: CGFloat
    let quickKeysEnabled: Bool
    let sendQuickKey: (AgentQuickKey) -> Void
    @State private var selectedTab: TerminalKeysTab = .controls

    private var tabs: [TerminalKeysTab] {
        context.tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch selectedTab {
                case .controls:
                    AgentControlKeyboard(
                        isEnabled: quickKeysEnabled,
                        keyboardControl: keyboardControl,
                        send: sendQuickKey)
                case .skills:
                    if let skills = context.skills {
                        SkillsKeyboardPane(
                            store: skills.store,
                            onInsert: { skill in
                                insertText(skill.insertionText)
                                selectedTab = .controls
                            },
                            onViewContent: skills.viewContent)
                    }
                case .snippets:
                    SnippetsKeyboardPane(
                        store: context.settings.snippets,
                        onSend: { snippet in
                            insertText(snippet.body)
                            selectedTab = .controls
                        },
                        onManage: context.manageSnippets)
                case .appearance:
                    TerminalAppearancePane(
                        themes: context.settings.themes,
                        zoom: context.settings.zoom,
                        fonts: context.settings.fonts)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            ToolsKeyboardTabBar(tabs: tabs, selection: $selectedTab)
        }
        .frame(height: height)
        .clipped()
        .background(Color(uiColor: .systemBackground).ignoresSafeArea(edges: .bottom))
        .onChange(of: selectedTab) { _, tab in
            guard tab == .skills, let skills = context.skills else { return }
            Task { await skills.store.loadIfNeeded() }
        }
    }
}

@MainActor
private final class ComposerAddMenuActionBox {
    var current: AgentComposerActions?
}

/// Value fingerprint of every item rendered inside the Composer `+` menu.
/// Isolates `ComposerAddMenu` via `.equatable()` so unrelated Agent/status/timer
/// churn never rebuilds the open `UIMenu` and resets its scroll position.
struct ComposerAddMenuFingerprint: Equatable {
    struct ItemState: Equatable, Hashable {
        let item: AgentActionMenuItem
        let title: String
        let isEnabled: Bool
    }

    let addSections: [[ItemState]]
    let linkAccessibilityValue: String?
    let moreSections: [[ItemState]]
    let usesChatEmeraldAccent: Bool

    @MainActor
    init(
        actions: AgentComposerActions,
        linkAccessibilityValue: String?,
        usesChatEmeraldAccent: Bool
    ) {
        addSections = Self.buildSections(AgentActionMenuPolicy.composerAddSections, actions: actions)
        self.linkAccessibilityValue = linkAccessibilityValue
        moreSections = Self.buildSections(AgentActionMenuPolicy.composerMoreSections, actions: actions)
        self.usesChatEmeraldAccent = usesChatEmeraldAccent
    }

    @MainActor
    private static func buildSections(
        _ sections: [AgentActionMenuSection], actions: AgentComposerActions
    ) -> [[ItemState]] {
        sections.compactMap { section in
            let visible = section.items.compactMap { item -> ItemState? in
                guard AgentActionMenuPolicy.isVisible(item, actions: actions) else { return nil }
                return ItemState(
                    item: item,
                    title: AgentActionMenuPolicy.title(of: item, actions: actions),
                    isEnabled: AgentActionMenuPolicy.isEnabled(item, actions: actions))
            }
            return visible.isEmpty ? nil : visible
        }
    }
}

private struct ComposerAddMenu: View, Equatable {
    let fingerprint: ComposerAddMenuFingerprint
    let actionBox: ComposerAddMenuActionBox
    let tint: Color

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fingerprint == rhs.fingerprint
    }

    var body: some View {
        Menu {
            sectionViews(fingerprint.addSections)
            if let linkValue = fingerprint.linkAccessibilityValue {
                Button("Attach Links", systemImage: "link") {
                    actionBox.current?.showAttachLinks()
                }
                .accessibilityValue(linkValue)
            }
            sectionViews(fingerprint.moreSections)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.14), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(.circle)
                .accessibilityLabel("Add")
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityHint("Opens attachments and Agent actions")
    }

    @ViewBuilder
    private func sectionViews(_ sections: [[ComposerAddMenuFingerprint.ItemState]]) -> some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { @Sendable _, items in
            MainActorContent {
                Section {
                    ForEach(items, id: \.item) { @Sendable state in
                        MainActorContent {
                            Button(role: state.item.role) {
                                guard let actions = actionBox.current else { return }
                                AgentActionMenuPolicy.dispatch(state.item, actions: actions)
                            } label: {
                                Label(state.title, glyph: state.item.glyph, role: state.item.role)
                            }
                            .disabled(!state.isEnabled)
                        }
                    }
                }
            }
        }
    }
}
