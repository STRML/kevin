import SwiftUI
import UIKit

/// Local detail destination for an ordinary shell terminal.
/// Reuses Agent mode's exact input surface (`AgentComposerView`,
/// `AgentDirectInputChrome`, `AgentTerminalKeyStrip`, and `AgentToolsKeyboard`)
/// so shell terminals share the same composer, voice dictation, image paste,
/// customizable quick-key strip, and system-keyboard direct input mode.
struct ShellTerminalView: View {
    let store: ShellTerminalStore
    let agentID: ConsoleAgent.ID
    let terminal: TerminalSettings
    let activity: AppActivityCoordinator
    let isReturning: Bool
    /// Nil hides the Close Terminal action entirely (previews, tests).
    var isClosingTerminal: Bool = false
    var onCloseTerminal: (@MainActor () -> Void)? = nil
    /// What Terminal Ended says instead of its own words.
    var finishedMessage: String? = nil
    var managesLifecycle = true
    /// False on a Host whose terminals have no Take Over: any viewer may type.
    var offersTakeOver = true
    var surfaceRetention: TerminalSurfaceRetention?
    var title = String(localized: "Terminal")
    var hostName: String?
    var backTitle = String(localized: "Back to Agent")
    /// The Pane's id for the More menu's Copy Pane ID. Nil hides the entry.
    var copyablePaneID: String? = nil
    /// Edge-docked Workspace navigation; nil on surfaces with nowhere to route.
    var workspaceDrawer: WorkspaceTerminalDrawer?
    /// Carries the keyboard state in from the screen that opened this
    /// terminal and back out to the Agent it leaves for; nil (previews,
    /// tests) opens with the keyboard down.
    var keyboardHandoff: TerminalKeyboardHandoff? = nil
    /// Whether Back and Close Terminal land on `agentID`'s detail. False on
    /// the Console's terminal detail, whose Back returns to the Agent list.
    var backReturnsToAgent = true
    /// An Agent this shell has started, whose screen takes this one over by
    /// itself through `onAgentStarted`; see `leave(_:)`.
    var startedAgentID: ConsoleAgent.ID? = nil
    var onAgentStarted: (@MainActor (ConsoleAgent.ID) -> Void)? = nil
    /// Which Agents' screens open on Chat rather than their terminal, for a
    /// started Agent or a drawer row, and where a departure for one waits for
    /// the keyboard to go down; nil counts every Agent as opening on its
    /// terminal. See `leave(_:)`.
    var chatDepartures: AgentChatDepartures<AgentDeparture>? = nil
    /// Where this screen hears and measures the keyboard. Nil gives it one of
    /// its own on UIKit's center; a test passes one it drives.
    var keyboardInsetOverride: TerminalKeyboardInset? = nil
    /// Stages pasted clipboard media (images/videos) on the Host and pastes its path.
    var onPasteMedia: (@MainActor (ClipboardAttachment) -> Void)? = nil
    let onBack: @MainActor () async -> Void

    /// An Agent's screen this one leaves for: one its shell started, or an
    /// Agent row picked in the Workspace drawer.
    enum AgentDeparture: Equatable {
        case started(ConsoleAgent.ID)
        case drawer(ConsoleTerminal, agentID: ConsoleAgent.ID)

        var agentID: ConsoleAgent.ID {
            switch self {
            case .started(let id), .drawer(_, agentID: let id): id
            }
        }
    }

    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()
    @State private var inputMode: AgentInputMode = .composer
    @State private var composer: AgentComposerStore
    @State private var composerKeyboardPresentation: AgentComposerKeyboardPresentation = .hidden
    @State private var composerFocusRequest = 0
    @State private var composerKeyboardDismissRequest = 0
    @State private var keyboardControl = TerminalKeyboardControl()
    @State private var directKeyboardMode: TerminalKeyboardMode = .text
    @State private var ownKeyboardInset = TerminalKeyboardInset()
    @State private var fallbackKeyboardHandoff = TerminalKeyboardHandoff(hardwareKeyboard: .system)
    private var keyboardInset: TerminalKeyboardInset { keyboardInsetOverride ?? ownKeyboardInset }
    @State private var isConfirmingClose = false
    @State private var isShowingSnippets = false
    @State private var passwordPrompts = ShellTerminalPasswordPrompts()
    /// Where the size notice sits, away from where the output ends.
    @State private var sizeNoticeEdge: VerticalEdge = .top
    @State private var passwordRequest: ShellTerminalPasswordRequest?
    /// Whether the terminal takes the keyboard back once the password sheet
    /// has gone: it had it before, or a password went in and Return is next.
    @State private var passwordReturnsKeyboard = false
    @Environment(\.portPreviewOpener) private var portPreview
    @Environment(\.themeAppearance) private var themeAppearance
    /// The scene root's window, known before this screen first renders.
    @Environment(\.sceneWindow) private var sceneWindow
    @Environment(\.detailCrossfade) private var detailCrossfade
    /// This view's own window, for hosts without a scene root.
    @State private var mountedWindow = WindowReference()
    @Environment(\.detailTopChromeInset) private var topChromeInset
    @Environment(\.detailBarRow) private var barRow
    @Environment(\.detailSurfaceEdges) private var surfaceEdges
    @Environment(\.revealDetailSidebar) private var revealDetailSidebar
    @Environment(\.showsDetailBackButton) private var showsBackButton
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    /// Shared with Agent detail's header: folding it is one reading
    /// preference across both kinds of terminal.
    @AppStorage("agent.back-header-expanded") private var isBackHeaderExpanded = false
    /// The Workspace drawer's panel, while the back header's menu owns it.
    @State private var isHeaderDrawerOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The window's own controls over this screen's top-leading corner, on
    /// a windowed iPad; see `onWindowControlsHeightChange`.
    @State private var windowControlsHeight: CGFloat = 0

    init(
        store: ShellTerminalStore,
        agentID: ConsoleAgent.ID,
        terminal: TerminalSettings,
        activity: AppActivityCoordinator,
        isReturning: Bool,
        isClosingTerminal: Bool = false,
        onCloseTerminal: (@MainActor () -> Void)? = nil,
        finishedMessage: String? = nil,
        managesLifecycle: Bool = true,
        offersTakeOver: Bool = true,
        surfaceRetention: TerminalSurfaceRetention? = nil,
        title: String = String(localized: "Terminal"),
        hostName: String? = nil,
        backTitle: String = String(localized: "Back to Agent"),
        copyablePaneID: String? = nil,
        workspaceDrawer: WorkspaceTerminalDrawer? = nil,
        keyboardHandoff: TerminalKeyboardHandoff? = nil,
        backReturnsToAgent: Bool = true,
        startedAgentID: ConsoleAgent.ID? = nil,
        onAgentStarted: (@MainActor (ConsoleAgent.ID) -> Void)? = nil,
        chatDepartures: AgentChatDepartures<AgentDeparture>? = nil,
        keyboardInsetOverride: TerminalKeyboardInset? = nil,
        onPasteMedia: (@MainActor (ClipboardAttachment) -> Void)? = nil,
        onBack: @escaping @MainActor () async -> Void
    ) {
        self.store = store
        self.agentID = agentID
        self.terminal = terminal
        self.activity = activity
        self.isReturning = isReturning
        self.isClosingTerminal = isClosingTerminal
        self.onCloseTerminal = onCloseTerminal
        self.finishedMessage = finishedMessage
        self.managesLifecycle = managesLifecycle
        self.offersTakeOver = offersTakeOver
        self.surfaceRetention = surfaceRetention
        self.title = title
        self.hostName = hostName
        self.backTitle = backTitle
        self.copyablePaneID = copyablePaneID
        self.workspaceDrawer = workspaceDrawer
        self.keyboardHandoff = keyboardHandoff
        self.backReturnsToAgent = backReturnsToAgent
        self.startedAgentID = startedAgentID
        self.onAgentStarted = onAgentStarted
        self.chatDepartures = chatDepartures
        self.keyboardInsetOverride = keyboardInsetOverride
        self.onPasteMedia = onPasteMedia
        self.onBack = onBack
        _composer = State(initialValue: AgentComposerStore(
            target: store.identity.paneID,
            initialStatus: .idle,
            prompt: { _ in
                throw TransportError.hostFeatureUnavailable(feature: String(localized: "Shell terminal"))
            }))
    }

    private var isDirectInput: Bool { inputMode == .direct }

    private var activeKeyboardHandoff: TerminalKeyboardHandoff {
        keyboardHandoff ?? fallbackKeyboardHandoff
    }

    private var chromeColorScheme: ColorScheme {
        terminal.themes.selection(for: themeAppearance).chromeColorScheme(for: themeAppearance)
    }

    /// The status bar height of the window this terminal is in; see
    /// `AgentTerminalView.statusBarInset`.
    private var statusBarInset: CGFloat {
        (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.top ?? 0
    }

    private var terminalScreen: TerminalScreenView {
        var screen = TerminalScreenView(feed: store.terminalFeed)
        screen.inputController = store.input
        screen.retention = surfaceRetention
        screen.onSizeChanged = { cols, rows in
            store.viewDidResize(cols: cols, rows: rows)
        }
        screen.onSend = { store.send($0) }
        screen.onScroll = { sequence, rows in
            store.scroll(sequence, rows: rows)
        }
        screen.onScrollDragBegan = { store.beginScrollDrag() }
        screen.onPaste = { text, bracketed in
            store.requestPaste(text, bracketedPaste: bracketed)
        }
        screen.onPasteMedia = onPasteMedia
        screen.onViewportTextChanged = { [passwordPrompts, noticeEdge = $sizeNoticeEdge] text in
            passwordPrompts.viewportDidChange(text)
            let edge = TerminalSizeNotice.edge(forViewport: text)
            if edge != noticeEdge.wrappedValue { noticeEdge.wrappedValue = edge }
        }
        screen.keyboardControl = keyboardControl
        screen.isLocalInputEnabled = isDirectInput
        screen.isRemoteScrollEnabled = store.takesInput && store.terminalStatus == .live
        screen.claimsKeyboard = { [keyboardInset, keyboardControl, keyboardHandoff, sceneWindow, isDirectInput] in
            guard isDirectInput else { return false }
            let claims: Bool
            if let previous = keyboardControl.terminal {
                claims = previous.wantsKeyboard
            } else {
                claims = keyboardHandoff?.consumeShellTerminal() ?? false
            }
            guard claims else { return false }
            if let window = sceneWindow?.window {
                keyboardInset.attach(to: window)
            }
            Self.prepareKeyboardMode(.text, inset: keyboardInset)
            return true
        }
        screen.theme = terminal.themes.terminalTheme(for: themeAppearance)
        screen.displayColors = terminal.themes.colors(for: themeAppearance)
        screen.fontSize = terminal.zoom.fontSize
        screen.hostColumnCap = store.hostColumnCap
        screen.fontFamily = terminal.fonts.familyName
        screen.onFontSizeChanged = { terminal.zoom.setFontSize($0) }
        return screen
    }

    private var activeKeyboardPresentation: AgentComposerKeyboardPresentation {
        if isDirectInput {
            return Self.keyboardPresentation(
                mode: directKeyboardMode,
                insetHeight: keyboardInset.height,
                keyboardIsUp: keyboardControl.isKeyboardUp)
        }
        return composerKeyboardPresentation
    }

    /// Switching back to Text re-presents the system keyboard in place, and
    /// UIKit passes through a transient will-hide that zeroes the measured
    /// inset on the way — while the terminal keeps first responder the whole
    /// time. Deriving hidden from the height alone tore the input row down
    /// for that beat and let it ride back up with the keyboard.
    static func keyboardPresentation(
        mode: TerminalKeyboardMode,
        insetHeight: CGFloat,
        keyboardIsUp: Bool
    ) -> AgentComposerKeyboardPresentation {
        if mode == .controls { return .tools }
        if insetHeight > 0 || keyboardIsUp { return .system }
        return .hidden
    }

    private var keyboardLayout: AgentComposerKeyboardLayout {
        Self.keyboardLayout(
            inset: keyboardInset,
            presentation: activeKeyboardPresentation,
            height: keySettings.keyboardHeight)
    }

    /// A hardware keyboard attaching hides the system keyboard while the
    /// terminal keeps first responder, so Text stays `.system`; the
    /// confirmed dismissal is what releases its pin to the last footprint.
    static func keyboardLayout(
        inset: TerminalKeyboardInset,
        presentation: AgentComposerKeyboardPresentation, height: CustomKeyboardHeight = .standard
    ) -> AgentComposerKeyboardLayout {
        AgentComposerKeyboardLayout(
            currentHeight: inset.height,
            lastPresentedHeight: inset.lastPresentedHeight,
            presentation: presentation,
            softwareKeyboardDismissed: inset.isSoftwareKeyboardDismissed,
            keyboardHeight: height, windowHeight: inset.windowHeight)
    }

    /// Controls mode suppresses the system keyboard, so UIKit really hides it
    /// and the dismissal is confirmed while the dock is up. Returning to Text
    /// expects the keyboard again, keeping the pre-show pin until its frame
    /// arrives.
    static func prepareKeyboardMode(
        _ mode: TerminalKeyboardMode, inset: TerminalKeyboardInset
    ) {
        switch mode {
        case .controls:
            inset.pauseHeightCapture()
        case .text:
            inset.resumeHeightCapture()
            inset.expectSoftwareKeyboard()
        }
    }

    private var isToolsKeyboardPresented: Bool {
        activeKeyboardPresentation == .tools
    }

    private var terminalKeysContext: TerminalKeysContext {
        TerminalKeysContext(
            settings: terminal,
            skills: nil,
            manageSnippets: {
                hideKeyboard()
                isShowingSnippets = true
            })
    }

    private var shellSendPolicy: ComposerDeliveryPolicy {
        ComposerDeliveryPolicy(
            route: .terminal,
            insertsIntoAttachWhenBlocked: false,
            outgoingText: { $0 },
            validate: { _ in nil },
            preflight: nil,
            verify: nil,
            submitChat: { [store] _, text in
                guard store.takesInput else {
                    return .failed(String(localized: "The terminal is not accepting input right now."))
                }
                if text.contains("\n") {
                    store.send(Data("\u{1B}[200~".utf8))
                    store.send(Data(text.utf8))
                    store.send(Data("\u{1B}[201~\r".utf8))
                } else {
                    store.send(Data((text + "\r").utf8))
                }
                return .submitted
            })
    }

    private var shellSwitcher: TerminalAgentSwitcher {
        TerminalAgentSwitcher(items: [], selectedID: nil, onSelect: { _ in }, onTogglePin: { _ in })
    }

    private var pasteImageHandler: ((ClipboardImageSelection) -> Void)? {
        onPasteMedia.map { handler in
            { selection in handler(.image(selection)) }
        }
    }

    private var shellComposerActions: AgentComposerActions {
        AgentComposerActions(
            canBegin: store.takesInput,
            attachLinkCount: 0,
            addImage: nil,
            pasteImage: onPasteMedia == nil
                ? nil
                : { [onPasteMedia] in
                    for attachment in ClipboardAttachment.currentAll() {
                        onPasteMedia?(attachment)
                    }
                },
            addFile: nil,
            showAttachLinks: {},
            openTerminal: nil,
            isOpeningTerminal: false,
            showChanges: nil,
            startAgent: nil,
            manageSnippets: {
                hideKeyboard()
                isShowingSnippets = true
            },
            showSkills: nil,
            showWorktreeDetails: nil,
            renameAgent: nil,
            renameWorkspace: nil,
            closeAgent: onCloseTerminal == nil ? nil : { isConfirmingClose = true },
            backToConsole: { Task { await goBack() } },
            closeConfirmation: onCloseTerminal == nil
                ? nil
                : AgentCloseConfirmation(
                    title: title,
                    isPresented: $isConfirmingClose,
                    request: .closeAgent,
                    removeSavedChat: {},
                    closeAgent: { closeTerminal() }))
    }

    private var composerModeControl: TerminalAgentSwitcherModeControl {
        .button(
            systemImage: AgentDirectInputPresentation.messageBoxSymbol,
            accessibilityLabel: AgentDirectInputPresentation.messageBoxLabel,
            accessibilityHint: AgentDirectInputPresentation.messageBoxHint,
            action: { selectInputMode(.direct) })
    }

    @ViewBuilder
    private var inputChrome: some View {
        if isDirectInput {
            AgentDirectInputChrome(
                context: AgentDirectInputChromeContext(
                    presentation: .init(
                        textPercent: terminal.zoom.percent,
                        status: .idle,
                        hostTelemetry: nil,
                        changes: nil,
                        chromeColorScheme: chromeColorScheme,
                        isKeyboardUp: isKeyboardShown,
                        isToolsKeyboardPresented: isToolsKeyboardPresented),
                    interactions: .init(
                        switcher: shellSwitcher,
                        actions: shellComposerActions,
                        toggleKeyboard: toggleDirectKeyboard,
                        switchKeyboard: {
                            setDirectKeyboardMode(directKeyboardMode == .controls ? .text : .controls)
                        },
                        keyboardControl: keyboardControl,
                        sendQuickKey: keyboardControl.sendTerminalKey,
                        paste: { keyboardControl.paste($0) },
                        pasteImage: pasteImageHandler,
                        showComposer: { selectInputMode(.composer) },
                        restoreComposerThen: { action in
                            selectInputMode(.composer)
                            action()
                        })))
        } else {
            AgentComposerView(
                store: composer,
                status: .idle,
                hostTelemetry: nil,
                chromeColorScheme: chromeColorScheme,
                switcher: shellSwitcher,
                bottomSafeAreaInset: (sceneWindow?.window ?? mountedWindow.window)?.safeAreaInsets.bottom ?? 0,
                windowHeight: (sceneWindow?.window ?? mountedWindow.window)?.bounds.height ?? 0,
                keyboardHandoff: activeKeyboardHandoff,
                inheritsKeyboardHandoff: keyboardHandoff != nil,
                keyboardHeight: keyboardLayout.availableToolsHeight,
                hasSoftwareKeyboard: keyboardInset.height > 0,
                actions: shellComposerActions,
                attachLinksPopover: AttachLinksPopover(
                    origin: .composerChip,
                    presentedOrigin: .constant(nil),
                    links: [],
                    open: { _ in },
                    copy: { _ in }),
                skills: nil,
                keyboardPresentation: $composerKeyboardPresentation,
                prepareKeyboardPresentation: prepareComposerKeyboardPresentation,
                modeControl: composerModeControl,
                sendPolicy: shellSendPolicy,
                focusRequest: composerFocusRequest,
                keyboardDismissRequest: composerKeyboardDismissRequest,
                collapsesWithoutKeyboard: false,
                terminalKeys: {
                    AgentTerminalKeyStrip(
                        surface: .agentComposer,
                        percent: terminal.zoom.percent,
                        keyboardControl: keyboardControl,
                        sendKey: keyboardControl.sendTerminalKey,
                        paste: composer.insertIntoDraft,
                        pasteImage: pasteImageHandler,
                        customKeyboard: composerKeyboardPresentation == .tools,
                        restoresInParent: true) { EmptyView() }
                },
                offersSend: store.takesInput)
        }
    }

    @ViewBuilder
    private var edgeKeyColumn: some View {
        if isDirectInput {
            AgentTerminalKeyStrip(
                surface: .directInput,
                percent: terminal.zoom.percent,
                keyboardControl: keyboardControl,
                sendKey: keyboardControl.sendTerminalKey,
                paste: { keyboardControl.paste($0) },
                pasteImage: pasteImageHandler,
                customKeyboard: isToolsKeyboardPresented,
                restoresInParent: true,
                placement: .rightEdge) {
                    AgentDirectInputMoreMenu(
                        actions: shellComposerActions,
                        restoreComposerThen: { action in
                            selectInputMode(.composer)
                            action()
                        })
                }
        } else {
            AgentTerminalKeyStrip(
                surface: .agentComposer,
                percent: terminal.zoom.percent,
                keyboardControl: keyboardControl,
                sendKey: keyboardControl.sendTerminalKey,
                paste: composer.insertIntoDraft,
                pasteImage: pasteImageHandler,
                customKeyboard: composerKeyboardPresentation == .tools,
                restoresInParent: true,
                placement: .rightEdge) { EmptyView() }
        }
    }

    private var terminalSurface: some View {
        terminalScreen
            .portPreviewLinks(portPreview) { hideKeyboard() }
            .id(store.terminalID)
            .onAppear { TerminalKeyConfiguration.migrateShellRow(in: .standard) }
            .onChange(of: store.takesInput, initial: true) { _, takes in
                composer.isConnectionAvailable = takes
            }
            .modifier(TerminalSizeNoticeOverlay(
                store: store, palette: themePalette,
                colorScheme: chromeColorScheme,
                edge: sizeNoticeEdge, top: sizeNoticeTop,
                bottom: sizeNoticeBottom, isHidden: isHeaderDrawerOpen))
            .overlay(alignment: .bottomTrailing) { passwordButton }
            .overlay { statusOverlay }
            .overlay {
                if let workspaceDrawer {
                    let drawer = keyboardCarryingDrawer(workspaceDrawer).palette(themePalette)
                    if isBackHeaderExpanded {
                        drawer.openedFromHeader(
                            $isHeaderDrawerOpen,
                            panelTop: backHeaderTop + AgentDetailHeader.controlSize + 8)
                    } else {
                        drawer
                    }
                }
            }
            .overlay(alignment: .leading) {
                if !usesSystemBackSwipe, revealDetailSidebar == nil {
                    ShellTerminalEdgeBackGesture(isEnabled: !isReturning) { await goBack() }
                }
            }
    }

    private var chromeSurface: some View {
        terminalSurface
            .safeAreaInset(edge: .trailing, spacing: 0) { edgeKeyColumn }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                inputChrome
                    .ridesKeyboard(
                        keyboardInset, layoutInset: keyboardLayout.contentInset,
                        isEnabled: !isToolsKeyboardPresented)
            }
            .padding(.bottom, keyboardLayout.contentInset)
            .overlay(alignment: .bottom) {
                if activeKeyboardPresentation != .hidden {
                    AgentToolsKeyboard(
                        insertText: { text in
                            if isDirectInput {
                                keyboardControl.paste(text)
                            } else {
                                composer.insertIntoDraft(text)
                            }
                        },
                        context: terminalKeysContext,
                        keyboardControl: keyboardControl,
                        inputMode: inputMode,
                        height: keyboardLayout.availableToolsHeight,
                        quickKeysEnabled: store.takesInput,
                        sendQuickKey: keyboardControl.sendTerminalKey)
                    .customKeyboardForTabNavigation(isToolsKeyboardPresented)
                    .opacity(isToolsKeyboardPresented ? 1 : 0)
                    .disabled(!isToolsKeyboardPresented)
                    .allowsHitTesting(isToolsKeyboardPresented)
                    .accessibilityElement(children: isToolsKeyboardPresented ? .contain : .ignore)
                    .accessibilityHidden(!isToolsKeyboardPresented)
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .overlay(alignment: .top) {
                AgentDetailHeader(
                    palette: themePalette,
                    isExpanded: $isBackHeaderExpanded,
                    onBack: showsBackButton && !usesVerticalToolbar
                        ? {
                            guard !isReturning else { return }
                            Task { await goBack() }
                        } : nil,
                    actions: backHeaderActions,
                    controlPlacement: headerControlPlacement)
                .environment(\.colorScheme, chromeColorScheme)
                .padding(.horizontal, 12)
                .padding(.top, backHeaderTop)
                .onChange(of: isBackHeaderExpanded) { _, expanded in
                    if !expanded { isHeaderDrawerOpen = false }
                }
            }
            .onWindowControlsHeightChange { windowControlsHeight = $0 }
            .background {
                WindowReader(
                    onWindow: { window in
                        keyboardInset.attach(to: window)
                        mountedWindow.attach(window)
                    },
                    onView: { window, view in
                        keyboardInset.attach(to: window, contentAnchor: view)
                    }, onLayout: keyboardInset.contentEdgeDidChange)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .background {
                terminal.themes.selection(for: themeAppearance)
                    .surfaceBackground(for: themeAppearance)
                    .ignoresSafeArea(.all, edges: surfaceEdges)
            }
            .ignoresSafeArea(.container, edges: .top)
    }

    var body: some View {
        chromeSurface
            .toolbarColorScheme(chromeColorScheme, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
            .interactivePopGestureEnabled(usesSystemBackSwipe)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.clear, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar(.visible, for: .navigationBar)
            .detailHeaderBarControls(
                headerControlPlacement, palette: themePalette,
                isExpanded: $isBackHeaderExpanded,
                actions: backHeaderActions,
                onBack: showsBackButton
                    ? {
                        guard !isReturning else { return }
                        Task { await goBack() }
                    } : nil)
            .prioritizesVerticalDetailToolbar()
            .sheet(
                isPresented: Binding(
                    get: { store.pendingPaste != nil },
                    set: { if !$0 { store.cancelPaste() } })
            ) {
                pasteReviewSheet
            }
            .sheet(item: $passwordRequest, onDismiss: passwordSheetDidDismiss) { request in
                ShellTerminalPasswordSheet(
                    prompt: request.prompt,
                    canInsert: store.canInsertPassword,
                    onInsert: insertPassword,
                    onCancel: { passwordRequest = nil })
            }
            .sheet(isPresented: $isShowingSnippets) {
                SnippetsManagementView(store: terminal.snippets)
            }
            .alert(
                "Paste Blocked",
                isPresented: Binding(
                    get: { store.pasteErrorMessage != nil },
                    set: { if !$0 { store.clearPasteError() } })
            ) {
                Button("OK", role: .cancel) { store.clearPasteError() }
            } message: {
                Text(store.pasteErrorMessage ?? "")
            }
            .modifier(ConsoleDetailPresentationRegistration(
                agentID: agentID,
                isPresenting: isConfirmingClose || store.pendingPaste != nil
                    || store.pasteErrorMessage != nil || passwordRequest != nil || isShowingSnippets))
            .onChange(of: activity.activationCount, initial: true) { _, _ in
                store.didBecomeActive(
                    afterPossibleSuspension: activity.lastAbsenceMayHaveSuspended)
            }
            .onChange(of: store.terminalID) { _, _ in
                setDirectKeyboardMode(.text, restoresSystemKeyboard: false)
                passwordPrompts.reset()
            }
            .onChange(of: keyboardControl.isFirstResponder) { _, isUp in
                guard isDirectInput, isUp, directKeyboardMode == .controls,
                      TerminalKeyboardMode.controlsReleaseFirstResponder
                else { return }
                setDirectKeyboardMode(.text)
            }
            .onAppear {
                detailCrossfade?.contentDidAppear()
                if let window = sceneWindow?.window {
                    keyboardInset.inheritPresentedKeyboard(in: window)
                }
                if managesLifecycle { store.rejoin() }
            }
            .onDisappear {
                composer.end()
                if keyboardHandoff?.isArmed != true {
                    keyboardControl.dismissKeyboard()
                }
                if managesLifecycle { store.leave() }
            }
            .onChange(of: startedAgentID, initial: true) { _, id in
                if let id, onAgentStarted != nil { leave(.started(id)) }
            }
    }

    private func selectInputMode(_ next: AgentInputMode) {
        guard next != inputMode else { return }
        if next == .direct {
            prepareComposerKeyboardPresentation(.hidden)
            composerKeyboardPresentation = .hidden
            composerKeyboardDismissRequest += 1
            directKeyboardMode = .text
            keyboardControl.setKeyboardMode(.text)
            inputMode = .direct
            Task { @MainActor in
                await Task.yield()
                guard isDirectInput else { return }
                Self.prepareKeyboardMode(.text, inset: keyboardInset)
                keyboardControl.requestKeyboard()
            }
        } else {
            let wasKeyboardUp = isKeyboardShown
            hideDirectKeyboard()
            inputMode = .composer
            if wasKeyboardUp {
                Task { @MainActor in
                    await Task.yield()
                    guard !isDirectInput else { return }
                    composerFocusRequest += 1
                }
            }
        }
    }

    private func prepareComposerKeyboardPresentation(_ presentation: AgentComposerKeyboardPresentation) {
        switch presentation {
        case .tools:
            keyboardInset.pauseHeightCapture()
        case .hidden:
            keyboardInset.resumeHeightCapture()
            keyboardInset.reconcileDismissedIfNeeded()
        case .system:
            keyboardInset.resumeHeightCapture()
            keyboardInset.expectSoftwareKeyboard()
        }
        if composerKeyboardPresentation == .tools, presentation != .tools {
            keyboardInset.skipKeyboardRideLeavingToolsDock()
        }
    }

    private var terminalTopInset: CGFloat {
        max(statusBarInset, topChromeInset, windowControlsHeight)
    }

    private var backHeaderTop: CGFloat {
        AgentDetailHeader.top(outputTop: terminalTopInset, barRow: barRow)
    }

    private var sizeNoticeTop: CGFloat {
        max(backHeaderTop + AgentDetailHeader.controlSize, terminalTopInset) + 8
    }

    private var sizeNoticeBottom: CGFloat {
        showsPasswordButton ? 44 + 4 + 8 : 8
    }

    private var showsPasswordButton: Bool {
        passwordPrompts.offered != nil && store.canInsertPassword && passwordRequest == nil
    }

    private var headerSharesBar: Bool { AgentDetailHeader.levelsWithBar(barRow) }

    private var headerControlPlacement: AgentDetailHeaderControlPlacement {
        AgentDetailHeaderControlPlacement(
            headerSharesBar: headerSharesBar, usesVerticalToolbar: usesVerticalToolbar)
    }

    private var usesSystemBackSwipe: Bool {
        showsBackButton && !backReturnsToAgent
    }

    private var backHeaderActions: [AgentDetailHeaderAction] {
        var actions: [AgentDetailHeaderAction] = []
        if workspaceDrawer != nil {
            actions.append(AgentDetailHeaderAction(id: "terminals", title: "Terminals", systemImage: "apple.terminal.on.rectangle") {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    isBackHeaderExpanded = true
                    isHeaderDrawerOpen.toggle()
                }
            })
        }
        if store.canInsertPassword {
            actions.append(AgentDetailHeaderAction(id: "password", title: "Enter Password", systemImage: "key.fill") {
                openPasswordSheet()
            })
        }
        if let portPreview, portPreview.isOffered {
            actions.append(AgentDetailHeaderAction(id: "ports", title: "Ports", systemImage: PortPreviewCopy.symbol) {
                hideKeyboard()
                portPreview.showPorts()
            })
        }
        if let copyablePaneID {
            actions.append(AgentDetailHeaderAction(id: "copy-pane", title: "Copy Pane ID", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = copyablePaneID
            })
        }
        return actions
    }

    private func setDirectKeyboardMode(
        _ mode: TerminalKeyboardMode, restoresSystemKeyboard: Bool = true
    ) {
        guard mode != directKeyboardMode else { return }
        if directKeyboardMode == .controls {
            keyboardInset.skipKeyboardRideLeavingToolsDock()
        }
        Self.prepareKeyboardMode(mode, inset: keyboardInset)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            directKeyboardMode = mode
        }
        keyboardControl.setKeyboardMode(mode)
        guard TerminalKeyboardMode.controlsReleaseFirstResponder else { return }
        switch mode {
        case .controls:
            keyboardControl.dismissKeyboard()
        case .text:
            if restoresSystemKeyboard, !keyboardControl.isFirstResponder {
                keyboardControl.requestKeyboard()
            }
        }
    }

    private var isKeyboardShown: Bool {
        isKeyboardUpForHandoff || keyboardInset.height > 0
    }

    private func toggleDirectKeyboard() {
        if isKeyboardUpForHandoff {
            hideDirectKeyboard()
        } else {
            keyboardControl.requestKeyboard()
        }
    }

    private func hideDirectKeyboard() {
        if directKeyboardMode == .controls {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                directKeyboardMode = .text
            }
            keyboardInset.resumeHeightCapture()
            keyboardControl.setKeyboardMode(.text)
        }
        keyboardControl.dismissKeyboard()
    }

    private func hideKeyboard() {
        if isDirectInput {
            hideDirectKeyboard()
        } else {
            composerKeyboardPresentation = .hidden
            composerKeyboardDismissRequest += 1
        }
    }

    private func leave(_ departure: AgentDeparture) {
        chatDepartures?.awaitingKeyboardHide.wrappedValue = nil
        guard let chatDepartures, chatDepartures.opensOnChat(departure.agentID),
              isKeyboardUpForHandoff
        else {
            armAgentKeyboardHandoffIfKeyboardIsUp(for: departure.agentID)
            complete(departure)
            return
        }
        let animatesHide = keyboardInset.height > 0
        if animatesHide { chatDepartures.awaitingKeyboardHide.wrappedValue = departure }
        hideKeyboard()
        if !animatesHide { complete(departure) }
    }

    private func complete(_ departure: AgentDeparture) {
        switch departure {
        case .started(let id):
            onAgentStarted?(id)
        case .drawer(let target, _):
            workspaceDrawer?.onSelect(target)
        }
    }

    private func closeTerminal() {
        if backReturnsToAgent {
            armAgentKeyboardHandoffIfKeyboardIsUp(for: agentID)
        }
        onCloseTerminal?()
    }

    private func goBack() async {
        if backReturnsToAgent {
            armAgentKeyboardHandoffIfKeyboardIsUp(for: agentID)
        }
        await onBack()
    }

    private var isKeyboardUpForHandoff: Bool {
        if isDirectInput {
            return keyboardControl.isKeyboardUp || directKeyboardMode == .controls
        }
        return composerKeyboardPresentation != .hidden || keyboardInset.height > 0
    }

    private func armAgentKeyboardHandoffIfKeyboardIsUp(for id: ConsoleAgent.ID) {
        guard let keyboardHandoff, isKeyboardUpForHandoff else { return }
        keyboardHandoff.arm(for: id, mode: isToolsKeyboardPresented ? .controls : .text)
    }

    private func armShellTerminalKeyboardHandoffIfKeyboardIsUp() {
        guard let keyboardHandoff else { return }
        if isKeyboardUpForHandoff {
            keyboardHandoff.armShellTerminal()
        } else {
            keyboardHandoff.cancelShellTerminal()
        }
    }

    private func keyboardCarryingDrawer(_ drawer: WorkspaceTerminalDrawer) -> WorkspaceTerminalDrawer {
        var carrying = drawer
        let onSelect = drawer.onSelect
        carrying.onSelect = { target in
            if let agentID = target.agentID {
                leave(.drawer(target, agentID: agentID))
                return
            }
            if target.paneID != store.identity.paneID {
                armShellTerminalKeyboardHandoffIfKeyboardIsUp()
            }
            onSelect(target)
        }
        if let onNewTerminal = drawer.onNewTerminal {
            carrying.onNewTerminal = {
                armShellTerminalKeyboardHandoffIfKeyboardIsUp()
                onNewTerminal()
            }
        }
        return carrying
    }

    private var themePalette: TerminalThemePalette {
        terminal.themes.selection(for: themeAppearance).palette(for: themeAppearance)
    }

    @ViewBuilder
    private var passwordButton: some View {
        Group {
            if showsPasswordButton {
                ShellTerminalPasswordButton(palette: themePalette, action: openPasswordSheet)
                    .padding(.trailing, MessageJumpPlacement.trailingPadding)
                    .padding(.bottom, 4)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: passwordPrompts.offered)
    }

    private func openPasswordSheet() {
        guard passwordRequest == nil else { return }
        passwordReturnsKeyboard = isKeyboardUpForHandoff
        passwordRequest = ShellTerminalPasswordRequest(prompt: passwordPrompts.onScreen)
    }

    private func insertPassword(_ password: String) -> Bool {
        guard store.insertPassword(password) else { return false }
        passwordPrompts.didFill()
        passwordReturnsKeyboard = true
        passwordRequest = nil
        return true
    }

    private func passwordSheetDidDismiss() {
        defer { passwordReturnsKeyboard = false }
        guard passwordReturnsKeyboard, isDirectInput, !keyboardControl.isFirstResponder else { return }
        if directKeyboardMode == .controls, TerminalKeyboardMode.controlsReleaseFirstResponder { return }
        keyboardControl.requestKeyboard()
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if let presentation = TerminalStatusPresentation(status: store.terminalStatus) {
            switch presentation.kind {
            case .connecting:
                HostLinkStatus(
                    link: presentation.hostLink,
                    hostName: hostName,
                    title: presentation.title,
                    detail: presentation.message,
                    theme: terminal.themes.selection(for: themeAppearance),
                    appearance: themeAppearance,
                    backdrop: true)
            case .ended:
                TerminalStatusDialog(
                    systemImage: "cable.connector.slash",
                    title: presentation.title,
                    message: presentation.message,
                    palette: themePalette,
                    dimsBackground: presentation.dimsBackground
                ) {
                    Button("Reattach") { store.retryTerminal() }
                        .buttonStyle(.terminalStatusPrimary)
                    if !managesLifecycle, offersTakeOver {
                        Button("Take Over") { store.takeOverTerminal() }
                            .buttonStyle(.terminalStatusSecondary)
                            .accessibilityHint("Disconnects another client's attachment to this terminal")
                    }
                }
            case .finished:
                TerminalStatusDialog(
                    systemImage: "stop.circle",
                    title: presentation.title,
                    message: finishedMessage ?? presentation.message,
                    palette: themePalette,
                    dimsBackground: presentation.dimsBackground)
            }
        }
    }

    @ViewBuilder
    private var pasteReviewSheet: some View {
        if let review = store.pendingPaste {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(review.lineCount) lines, \(review.characterCount) characters")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(review.preview)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .background(.quaternary, in: .rect(cornerRadius: 10))
                }
                .padding()
                .navigationTitle("Review Paste")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { store.cancelPaste() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Paste") { store.confirmPaste() }
                            .disabled(!store.canConfirmPaste)
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

/// Goes back on an edge swipe.
private struct ShellTerminalEdgeBackGesture: View {
    let isEnabled: Bool
    let onBack: @MainActor () async -> Void
    private static let hitWidth: CGFloat = 24
    private static let minimumTranslation: CGFloat = 72

    var body: some View {
        Color.clear
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onEnded { value in
                        let horizontal = value.translation.width
                        guard isEnabled,
                            value.startLocation.x <= Self.hitWidth,
                            horizontal >= Self.minimumTranslation,
                            abs(value.translation.height) <= horizontal * 0.75
                        else { return }
                        Task { await onBack() }
                    }
            )
            .accessibilityHidden(true)
    }
}
