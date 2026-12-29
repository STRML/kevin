import PDFKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum CoordinatorChatLayoutMetrics {
    static func pendingPreviewMaxHeight(
        availableHeight: CGFloat,
        hasLiveCaption: Bool,
        hasErrorBanner: Bool
    ) -> CGFloat {
        guard availableHeight > 0 else { return 200 }
        // Reserve room for multi-line composer bar, card header/target/buttons,
        // optional live caption / error strip, and conversation context above.
        var reserved: CGFloat = 228
        if hasLiveCaption { reserved += 56 }
        if hasErrorBanner { reserved += 48 }
        return min(220, max(44, availableHeight - reserved))
    }

    static func proactiveStripMaxHeight(availableHeight: CGFloat) -> CGFloat {
        guard availableHeight > 0 else { return 160 }
        return min(160, max(64, (availableHeight * 0.24).rounded()))
    }
}

/// Persistent Duet-style voice and text supervisor conversation view.
/// Reuses Kevin's Agent Chat timeline (`ChatTimelineView`, `ChatRowView`,
/// `ChatMarkdownView`, `ChatVisualStyle`) so typography, markdown rendering,
/// Emerald OLED surfaces, copy/select actions, jump-to-latest, and automatic
/// scroll-to-bottom on open match every Agent Chat screen.
struct CoordinatorChatView<TabMenu: View>: View {
    let controller: CoordinatorController
    let console: ConsoleStore
    var initialDriveMode: Bool = false
    var isEmbeddedInTab: Bool = false
    var showsTabMenu: Bool = false
    var hidesTabBar: Bool = false
    let onOpenAgent: @MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void
    var onOpenAgentsList: (@MainActor () -> Void)? = nil
    private let tabMenu: () -> TabMenu

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @AppStorage(ChatTextSettings.sizeOffsetKey) private var storedChatSize = ChatTextSettings.defaultPercent
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @AppStorage(ChatTextSettings.fontKey) private var chatFont = ChatFontOption.system

    @State private var draftClearGeneration = 0
    @State private var pendingAttachments: [CoordinatorAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isShowingCamera = false
    @State private var isShowingCameraAccessAlert = false
    @State private var isShowingPhotoPicker = false
    @State private var isShowingFileImporter = false
    @State private var attachmentError: String?
    @State private var isShowingSettings = false
    @State private var isShowingHandOffSheet = false
    @State private var bugReportRequest: BugReportRequest?
    @State private var hasAppliedInitialDriveMode = false
    @State private var pendingOpenAgent: (id: ConsoleAgent.ID, surface: AgentDetailSurface?)?
    @State private var timelineAdapter = CoordinatorTimelineAdapter()
    @State private var followRequest = 0
    @State private var jumpToLatestRequest = 0
    @State private var scrollToRowRequest = ChatScrollToRowRequest()
    @State private var stickyUserMessage: ChatStickyUserMessage?
    @State private var isFollowingTimeline = true
    @State private var availableHeight: CGFloat = 0
    @State private var scopedAgentID: ConsoleAgent.ID?

    init(
        controller: CoordinatorController,
        console: ConsoleStore,
        initialDriveMode: Bool = false,
        initialScopedAgentID: ConsoleAgent.ID? = nil,
        isEmbeddedInTab: Bool = false,
        showsTabMenu: Bool = false,
        hidesTabBar: Bool = false,
        onOpenAgent: @escaping @MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void,
        onOpenAgentsList: (@MainActor () -> Void)? = nil,
        @ViewBuilder tabMenu: @escaping () -> TabMenu
    ) {
        self.controller = controller
        self.console = console
        self.initialDriveMode = initialDriveMode
        self._scopedAgentID = State(initialValue: initialScopedAgentID)
        self.isEmbeddedInTab = isEmbeddedInTab
        self.showsTabMenu = showsTabMenu
        self.hidesTabBar = hidesTabBar
        self.onOpenAgent = onOpenAgent
        self.onOpenAgentsList = onOpenAgentsList
        self.tabMenu = tabMenu
    }

    init(
        controller: CoordinatorController,
        console: ConsoleStore,
        initialDriveMode: Bool = false,
        initialScopedAgentID: ConsoleAgent.ID? = nil,
        onOpenAgent: @escaping @MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void,
        onOpenAgentsList: (@MainActor () -> Void)? = nil
    ) where TabMenu == EmptyView {
        self.init(
            controller: controller,
            console: console,
            initialDriveMode: initialDriveMode,
            initialScopedAgentID: initialScopedAgentID,
            isEmbeddedInTab: false,
            showsTabMenu: false,
            hidesTabBar: false,
            onOpenAgent: onOpenAgent,
            onOpenAgentsList: onOpenAgentsList,
            tabMenu: { EmptyView() })
    }

    private var agentScope: CoordinatorAgentScope? {
        guard let scopedAgentID else { return nil }
        let agent = console.chatDisplayAgents.first { $0.id == scopedAgentID }
            ?? console.agents.first { $0.id == scopedAgentID }
        guard let agent else { return nil }
        return CoordinatorAgentScope(id: agent.id, label: agent.agent.displayName, hostName: agent.hostName)
    }

    private var chatThemeColors: ThemeColors {
        ChatVisualStyle.themeColors(for: colorScheme)
    }

    var body: some View {
        let store = controller.store
        NavigationStack {
            VStack(spacing: 0) {
                if !controller.proactiveCards.isEmpty {
                    proactiveStrip
                }

                conversationStage(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomAccessories(store: store)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                pinnedComposerChrome(store: store)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                if abs(height - availableHeight) > 0.5 {
                    availableHeight = height
                }
            }
            .overlay(alignment: .leading) {
                if let onOpenAgentsList {
                    CoordinatorEdgeSwipeToAgents(onOpenAgentsList: onOpenAgentsList)
                }
            }
            .background(ChatVisualStyle.canvas.ignoresSafeArea())
            .wearsTheme(chatThemeColors)
            .environment(\.agentDisplayDensity, density)
            .environment(\.chatTextPercent, ChatTextSettings.percent(stored: storedChatSize))
            .navigationTitle(controller.settings.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isEmbeddedInTab {
                    if showsTabMenu {
                        ToolbarItem(placement: .topBarLeading) {
                            tabMenu()
                        }
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                clearChat(store: store)
                            } label: {
                                Label("New Conversation", systemImage: "square.and.pencil")
                            }
                            .disabled(store.messages.isEmpty && controller.proactiveCards.isEmpty)
                            .accessibilityIdentifier("coordinator.clearButton")
                        }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                ToolbarItem(placement: .principal) {
                    navigationStatusHeader(store: store)
                }
                if isEmbeddedInTab && showsTabMenu {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            clearChat(store: store)
                        } label: {
                            Label("New Conversation", systemImage: "square.and.pencil")
                        }
                        .disabled(store.messages.isEmpty && controller.proactiveCards.isEmpty)
                        .accessibilityIdentifier("coordinator.clearButton")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.setVoiceRepliesEnabled(!store.isVoiceRepliesEnabled) }
                    } label: {
                        let speakingOn = store.isVoiceRepliesEnabled || store.isHandsFreeActive
                        Label(
                            speakingOn ? "Voice Replies On" : "Voice Replies Off",
                            systemImage: speakingOn ? "speaker.wave.2.fill" : "speaker.slash"
                        )
                    }
                    .accessibilityIdentifier("coordinator.voiceRepliesToggle")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        controller.isDriveModeRequested = true
                    } label: {
                        Label("Drive Mode", systemImage: "car.fill")
                    }
                    .accessibilityIdentifier("coordinator.driveMode")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let linked = controller.linkedHostSession {
                            Button {
                                if !isEmbeddedInTab { dismiss() }
                                onOpenAgent(linked.id, .chat)
                            } label: {
                                Label("Open Host Session", systemImage: "terminal")
                            }
                        }

                        Button {
                            isShowingHandOffSheet = true
                        } label: {
                            Label("Send to Desktop Session", systemImage: HandOffCopy.symbol)
                        }
                        .disabled(store.messages.isEmpty)

                        Button {
                            isShowingSettings = true
                        } label: {
                            Label("Coordinator Settings", systemImage: "gearshape")
                        }

                        Button {
                            reportBug()
                        } label: {
                            Label("Report Bug", systemImage: "ladybug")
                        }
                        .accessibilityIdentifier("coordinator.reportBug")

                        Divider()

                        Button(role: .destructive) {
                            clearChat(store: store)
                        } label: {
                            Label("Clear Conversation", systemImage: "trash")
                        }
                        .disabled(store.messages.isEmpty && controller.proactiveCards.isEmpty)
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("coordinator.menu")
                }
            }
        }
        .toolbarVisibility(isEmbeddedInTab && hidesTabBar ? .hidden : .automatic, for: .tabBar)
        .onAppear {
            controller.isCoordinatorPresented = true
            controller.onFocusAgent = { agentID, surface in
                if controller.isDriveModeRequested {
                    pendingOpenAgent = (agentID, surface)
                    controller.isDriveModeRequested = false
                } else {
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(agentID, surface)
                }
            }
            controller.refreshProactiveAlerts()
            timelineAdapter.reloadToBottom(for: store)
            followRequest += 1
            Task { await store.syncFromHostSessionIfNeeded() }
            if initialDriveMode, !hasAppliedInitialDriveMode {
                hasAppliedInitialDriveMode = true
                controller.isDriveModeRequested = true
            }
        }
        .onDisappear {
            Task { await controller.coordinatorDidDisappear() }
        }
        .onChange(of: controller.settings.isEnabled) { _, enabled in
            if !enabled {
                controller.isDriveModeRequested = false
                if !isEmbeddedInTab { dismiss() }
            }
        }
        .onChange(of: store.messages) { _, _ in
            timelineAdapter.sync(with: store)
        }
        .onChange(of: store.voiceState) { _, _ in
            timelineAdapter.sync(with: store)
        }
        .onChange(of: store.toolActivity) { _, _ in
            timelineAdapter.sync(with: store)
        }
        .onChange(of: store.pendingAction?.nonce) { _, nonce in
            if nonce != nil {
                dismissKeyboard()
            }
        }
        .sheet(isPresented: $isShowingSettings) {
            NavigationStack {
                CoordinatorSettingsView(settings: controller.settings, controller: controller, isSheet: true)
            }
        }
        .sheet(isPresented: $isShowingHandOffSheet) {
            CoordinatorHandOffSheet(
                controller: controller,
                console: console,
                onHandedOff: { agentID in
                    isShowingHandOffSheet = false
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(agentID, .chat)
                })
        }
        .modifier(
            BugReportSheetPresenter(request: $bugReportRequest, console: console, hosts: controller.hosts) { id in
                if !isEmbeddedInTab { dismiss() }
                onOpenAgent(id, .chat)
            })
        .fullScreenCover(
            isPresented: Binding(
                get: { controller.isDriveModeRequested },
                set: { controller.isDriveModeRequested = $0 }),
            onDismiss: {
                if let pending = pendingOpenAgent {
                    pendingOpenAgent = nil
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(pending.id, pending.surface)
                }
            }
        ) {
            CoordinatorDriveModeView(
                controller: controller,
                scope: agentScope,
                onClearScope: { scopedAgentID = nil },
                onExit: { controller.isDriveModeRequested = false })
        }
        .background {
            Color.clear
                .fullScreenCover(isPresented: $isShowingCamera) {
                    CameraPhotoPicker(
                        onCapture: { image in
                            isShowingCamera = false
                            if let attachment = Self.makeImageAttachment(from: image, filename: "camera-photo.jpg") {
                                pendingAttachments.append(attachment)
                            } else {
                                attachmentError = "Couldn't read captured photo."
                            }
                        },
                        onCancel: {
                            isShowingCamera = false
                        })
                    .ignoresSafeArea()
                }
        }
        .alert("Camera Access Needed", isPresented: $isShowingCameraAccessAlert) {
            Button("Open Settings") { CameraAccess.openSettings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow camera access in Settings to take and attach photos.")
        }
        .photosPicker(
            isPresented: $isShowingPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 6,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotoItems = []
            Task { await loadPickedPhotos(items) }
        }
        .fileImporter(
            isPresented: $isShowingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleImportedFiles(result)
        }
    }

    private func navigationStatusHeader(store: CoordinatorStore) -> some View {
        let subtitle = statusSubtitle(for: store)
        return HStack(spacing: 8) {
            KevAvatarView(
                style: controller.settings.avatarStyle,
                color: controller.settings.avatarColor,
                customSymbol: controller.settings.avatarCustomSymbol,
                voiceState: store.voiceState,
                size: 24)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(controller.settings.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if controller.attentionCount > 0 {
                        Label("\(controller.attentionCount)", systemImage: "exclamationmark.circle.fill")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(ChatVisualStyle.amberInk)
                    }
                    if controller.workingCount > 0 {
                        Label("\(controller.workingCount)", systemImage: "bolt.fill")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(ChatVisualStyle.mutedInk)
                    }
                }

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(statusSubtitleColor(for: store.voiceState))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(controller.settings.displayName), \(subtitle)")
        .accessibilityIdentifier("coordinator.statusHeader")
    }

    private func statusSubtitle(for store: CoordinatorStore) -> String {
        if let activity = store.toolActivity, !activity.isEmpty {
            return activity
        }
        if store.voiceState == .idle, let badge = controller.hostSessionStatusBadge {
            return badge
        }
        return stateLabel(for: store.voiceState)
    }

    private func statusSubtitleColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: ChatVisualStyle.mutedInk
        case .listening, .error: ChatVisualStyle.diffRemovedInk
        case .awaitingConfirmation: ChatVisualStyle.amberInk
        case .transcribing, .thinking, .executingTools, .speaking:
            controller.settings.avatarColor.swatchColor
        }
    }

    private var proactiveStrip: some View {
        let maxHeight = CoordinatorChatLayoutMetrics.proactiveStripMaxHeight(availableHeight: availableHeight)
        return ViewThatFits(in: .vertical) {
            proactiveCardsStack

            ScrollView(.vertical, showsIndicators: true) {
                proactiveCardsStack
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: maxHeight)
        }
        .frame(maxHeight: maxHeight)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
    }

    private var proactiveCardsStack: some View {
        VStack(spacing: 8) {
            ForEach(controller.proactiveCards) { card in
                proactiveCardView(card)
            }
        }
    }

    private func conversationStage(store: CoordinatorStore) -> some View {
        let isThinking = store.voiceState == .thinking || store.voiceState == .executingTools
        return ZStack(alignment: .bottom) {
            if store.messages.isEmpty && !isThinking {
                ScrollView {
                    emptyPromptView
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                ChatTimelineView(
                    state: timelineAdapter.state,
                    followRequest: followRequest,
                    jumpToLatestRequest: jumpToLatestRequest,
                    scrollToRowRequest: scrollToRowRequest,
                    topObstruction: 8,
                    textSize: dynamicTypeSize,
                    textPercent: ChatTextSettings.percent(stored: storedChatSize),
                    density: density,
                    font: chatFont,
                    actions: ChatTimelineActions(
                        followingChanged: { following in
                            if isFollowingTimeline != following {
                                isFollowingTimeline = following
                            }
                        },
                        stickyUserMessageChanged: { sticky in
                            if stickyUserMessage != sticky {
                                stickyUserMessage = sticky
                            }
                        }
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    ChatStickyUserMessageBar(message: stickyUserMessage) { rowID in
                        scrollToRowRequest = ChatScrollToRowRequest(
                            nonce: scrollToRowRequest.nonce &+ 1, rowID: rowID)
                    }
                    .padding(.top, 4)
                }

                ChatJumpToLatestButton(isVisible: !isFollowingTimeline) {
                    jumpToLatestRequest += 1
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func bottomAccessories(store: CoordinatorStore) -> some View {
        VStack(spacing: 0) {
            if let pending = store.pendingAction {
                pendingActionCard(pending, store: store)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)
            } else if let staged = store.lastStagedDelivery {
                stagedDeliveryCard(staged, store: store)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)
            }
            if let errorMessage = store.errorMessage {
                errorBanner(errorMessage)
            }
            if !store.liveCaption.isEmpty {
                liveCaptionStrip(store.liveCaption)
            }
        }
        .background(ChatVisualStyle.canvas)
    }

    private func pinnedComposerChrome(store: CoordinatorStore) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ChatVisualStyle.dividerLine)
                .frame(height: 1)
            if let agentScope {
                CoordinatorAgentScopeChip(scope: agentScope) { scopedAgentID = nil }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            CoordinatorComposerBar(
                store: store,
                displayName: controller.settings.displayName,
                hasConversationContent: !store.messages.isEmpty || !controller.proactiveCards.isEmpty,
                density: density,
                pendingAttachments: $pendingAttachments,
                attachmentError: $attachmentError,
                clearGeneration: draftClearGeneration,
                onMicTap: { Task { await handleMicButtonTap(store: store) } },
                onTakePhoto: CameraAccess.isAvailable
                    ? {
                        Task { @MainActor in
                            switch await CameraAccess.request() {
                            case .authorized: isShowingCamera = true
                            case .denied: isShowingCameraAccessAlert = true
                            case .unavailable: break
                            }
                        }
                    } : nil,
                onShowPhotoPicker: { isShowingPhotoPicker = true },
                onPasteImage: { pasteClipboardImage() },
                onShowFileImporter: { isShowingFileImporter = true },
                onShowDriveMode: { controller.isDriveModeRequested = true },
                onReportBug: { reportBug() },
                onClearChat: { clearChat(store: store) },
                onSubmit: { text in submitDraft(text, store: store) })
        }
        .background(ChatVisualStyle.canvas)
    }

    private func reportBug() {
        Task { @MainActor in
            bugReportRequest = await console.captureBugReportRequest(
                activeAgent: nil, hosts: controller.hosts, session: nil)
        }
    }

    private var emptyPromptView: some View {
        let name = controller.settings.displayName
        return VStack(spacing: 16) {
            KevAvatarView(
                style: controller.settings.avatarStyle,
                color: controller.settings.avatarColor,
                customSymbol: controller.settings.avatarCustomSymbol,
                voiceState: controller.store.voiceState,
                size: 68)
            Text("Talk or type to \(name)")
                .font(.headline)
            Text(
                "Ask what needs attention, inspect full session transcripts, send prompts, switch voices or settings, or hop into Drive Mode."
            )
            .font(.subheadline)
            .foregroundStyle(ChatVisualStyle.mutedInk)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)

            if !controller.hasActiveConsent {
                Button("Finish \(name) Setup") {
                    isShowingSettings = true
                }
                .buttonStyle(.borderedProminent)
                .tint(ChatVisualStyle.emerald)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 48)
    }

    private func proactiveCardView(_ card: CoordinatorController.ProactiveCard) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: proactiveIcon(for: card.alert.kind))
                    .foregroundStyle(proactiveColor(for: card.alert.kind))
                Text(card.alert.spokenText)
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Button {
                    controller.dismissProactiveCard(card.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatVisualStyle.mutedInk)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Button("Open Chat") {
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(card.alert.agentID, .chat)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Open Terminal") {
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(card.alert.agentID, .terminal)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(ChatVisualStyle.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ChatVisualStyle.dividerLine, lineWidth: 1))
    }

    @ViewBuilder
    private func pendingActionCard(_ action: CoordinatorPendingAction, store: CoordinatorStore) -> some View {
        let voiceActive = store.isVoiceRepliesEnabled || store.isHandsFreeActive
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(ChatVisualStyle.amberInk)
                Text(pendingTitle(for: action))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if case .blockedApproval(_, _, _, _, _, _, let code, _, _) = action {
                    Text(verbatim: code)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(ChatVisualStyle.amberInk)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(ChatVisualStyle.amberPillFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(ChatVisualStyle.amberPillBorder, lineWidth: 1))
                }
            }

            switch action {
            case .taintedWrite(_, let agentID, _, let writeSpec, let spokenSummary, _):
                taintedWriteBody(agentID: agentID, writeSpec: writeSpec, fallbackSummary: spokenSummary)
                if voiceActive {
                    Text("Say \"confirm\" or \"cancel\"")
                        .font(.caption)
                        .foregroundStyle(ChatVisualStyle.mutedInk)
                }
                confirmCancelButtons(
                    confirmLabel: pendingConfirmLabel(for: writeSpec),
                    store: store)

            case .blockedApproval(_, _, _, _, _, let spokenSummary, _, _, _):
                confirmPreviewBox(spokenSummary)
                confirmCancelButtons(confirmLabel: String(localized: "Confirm"), store: store)

            case .disambiguation(_, let candidates, _, _, _):
                Text("Choose which session should receive this prompt:")
                    .font(.subheadline)
                    .foregroundStyle(ChatVisualStyle.mutedInk)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(candidates.enumerated()), id: \.element.agentID) { index, candidate in
                            Button {
                                Task { await controller.selectDisambiguationCandidate(candidate) }
                            } label: {
                                HStack {
                                    Text("\(index + 1). \(candidate.spokenLabel)")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(
                                    ChatVisualStyle.approvalOptionSurface,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(ChatVisualStyle.approvalSecondaryBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: pendingPreviewMaxHeight)
                Button("Cancel", role: .cancel) {
                    Task { await store.cancelPendingAction() }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChatVisualStyle.mutedInk)
                .padding(.top, 2)
                .accessibilityIdentifier("coordinator.pending.cancel")
            }
        }
        .padding(14)
        .background(ChatVisualStyle.approvalCardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatVisualStyle.approvalCardBorder, lineWidth: 1))
    }

    /// Maximum height for the scrollable message preview inside a confirmation
    /// card. Adapts to short screens (such as Duo Outer with the keyboard open)
    /// so the Send and Cancel buttons always stay unobstructed above the
    /// composer and keyboard.
    private var pendingPreviewMaxHeight: CGFloat {
        let store = controller.store
        return CoordinatorChatLayoutMetrics.pendingPreviewMaxHeight(
            availableHeight: availableHeight,
            hasLiveCaption: !store.liveCaption.isEmpty,
            hasErrorBanner: store.errorMessage != nil)
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    @ViewBuilder
    private func taintedWriteBody(
        agentID: ConsoleAgent.ID?,
        writeSpec: CoordinatorWriteSpec,
        fallbackSummary: String
    ) -> some View {
        switch writeSpec {
        case .sendPrompt(let prompt), .sendStagedMessage(let prompt), .clearStagedMessage(let prompt):
            if let target = resolvedTargetLabel(for: agentID) {
                Text(target)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatVisualStyle.mutedInk)
            }
            let preview = CoordinatorSecretRedactor.redact(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            if !preview.isEmpty {
                confirmPreviewBox(prompt)
            } else {
                confirmPreviewBox(fallbackSummary)
            }
        case .createSession, .stopSession, .deleteMemory, .deleteSkill:
            confirmPreviewBox(fallbackSummary)
        case .saveMemory(let key, let content):
            Text(key)
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatVisualStyle.mutedInk)
            confirmPreviewBox(content)
        case .saveSkill(let name, let description, let instructions):
            Text(description.isEmpty ? name : "\(name) · \(description)")
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatVisualStyle.mutedInk)
            confirmPreviewBox(instructions)
        }
    }

    @ViewBuilder
    private func confirmPreviewBox(_ rawText: String) -> some View {
        let preview = CoordinatorSecretRedactor.redact(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        if !preview.isEmpty {
            let maxHeight = pendingPreviewMaxHeight
            let minScrollHeight = min(maxHeight, 120)
            ViewThatFits(in: .vertical) {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                ScrollView {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: minScrollHeight, maxHeight: maxHeight)
            }
            .frame(maxHeight: maxHeight)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                ChatVisualStyle.approvalOptionSurface,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ChatVisualStyle.approvalSecondaryBorder, lineWidth: 1))
        }
    }

    private func confirmCancelButtons(confirmLabel: String, store: CoordinatorStore) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await store.confirmPendingAction() }
            } label: {
                Text(confirmLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatVisualStyle.emeraldOnAccent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(ChatVisualStyle.emerald, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("coordinator.pending.confirm")

            Button(role: .cancel) {
                Task { await store.cancelPendingAction() }
            } label: {
                Text("Cancel")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(ChatVisualStyle.approvalSecondaryFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(ChatVisualStyle.approvalSecondaryBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("coordinator.pending.cancel")
        }
    }

    private func stagedDeliveryCard(
        _ staged: CoordinatorStore.StagedDelivery,
        store: CoordinatorStore
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.up")
                    .foregroundStyle(ChatVisualStyle.amberInk)
                Text("Staged in Composer")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    store.dismissLastStagedDelivery()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatVisualStyle.mutedInk)
                }
                .buttonStyle(.plain)
            }
            if let target = resolvedTargetLabel(for: staged.agentID) {
                Text(target)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatVisualStyle.mutedInk)
            }
            if !staged.reason.isEmpty {
                Text(staged.reason)
                    .font(.caption)
                    .foregroundStyle(ChatVisualStyle.mutedInk)
                    .lineLimit(3)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await store.sendLastStagedDelivery() }
                } label: {
                    Text("Send Staged")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatVisualStyle.emeraldOnAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(ChatVisualStyle.emerald, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("coordinator.staged.send")

                Button {
                    if !isEmbeddedInTab { dismiss() }
                    onOpenAgent(staged.agentID, .chat)
                } label: {
                    Text("Open Session")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(ChatVisualStyle.approvalSecondaryFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(ChatVisualStyle.approvalSecondaryBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(ChatVisualStyle.approvalCardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatVisualStyle.amberPillBorder, lineWidth: 1))
    }

    private func pendingTitle(for action: CoordinatorPendingAction) -> String {
        switch action {
        case .taintedWrite(_, _, _, let writeSpec, _, _):
            switch writeSpec {
            case .sendPrompt: String(localized: "Confirm Send")
            case .sendStagedMessage: String(localized: "Confirm Send Staged Draft")
            case .clearStagedMessage: String(localized: "Confirm Discard Staged Draft")
            case .createSession: String(localized: "Confirm New Session")
            case .stopSession: String(localized: "Confirm Stop Session")
            case .saveMemory: String(localized: "Confirm Save Memory")
            case .deleteMemory: String(localized: "Confirm Delete Memory")
            case .saveSkill: String(localized: "Confirm Save Skill")
            case .deleteSkill: String(localized: "Confirm Delete Skill")
            }
        case .blockedApproval:
            String(localized: "Approval Required")
        case .disambiguation:
            String(localized: "Choose Session")
        }
    }

    private func pendingConfirmLabel(for writeSpec: CoordinatorWriteSpec) -> String {
        switch writeSpec {
        case .sendPrompt, .sendStagedMessage: String(localized: "Send")
        case .clearStagedMessage: String(localized: "Discard")
        case .createSession: String(localized: "Create")
        case .stopSession: String(localized: "Stop")
        case .saveMemory, .saveSkill: String(localized: "Save")
        case .deleteMemory, .deleteSkill: String(localized: "Delete")
        }
    }

    private func resolvedTargetLabel(for agentID: ConsoleAgent.ID?) -> String? {
        guard let agentID, let agent = console.agents.first(where: { $0.id == agentID }) else {
            return nil
        }
        let kind = CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind)
        let title = CoordinatorWorldSnapshot.preferredSessionTitle(for: agent)
        var label = "\(kind) on \(agent.hostName)"
        if !title.isEmpty, title.lowercased() != kind.lowercased() {
            label += " · \(title)"
        }
        return label
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ChatVisualStyle.amberInk)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(3)
            Spacer(minLength: 4)
            Button("Settings") {
                isShowingSettings = true
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(ChatVisualStyle.emerald)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(ChatVisualStyle.amberPillFill)
    }

    private func liveCaptionStrip(_ caption: String) -> some View {
        let maxHeight: CGFloat = 56
        let captionView = Text(caption)
            .font(.footnote)
            .foregroundStyle(ChatVisualStyle.mutedInk)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "waveform")
                .foregroundStyle(ChatVisualStyle.emerald)
                .padding(.top, 2)
            ViewThatFits(in: .vertical) {
                captionView

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            captionView
                            Color.clear
                                .frame(height: 1)
                                .id("chat.liveCaption.bottom")
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .defaultScrollAnchor(.bottom)
                    .frame(height: maxHeight)
                    .onAppear {
                        proxy.scrollTo("chat.liveCaption.bottom", anchor: .bottom)
                    }
                    .onChange(of: caption) { _, _ in
                        proxy.scrollTo("chat.liveCaption.bottom", anchor: .bottom)
                    }
                }
            }
            .frame(maxHeight: maxHeight)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func clearChat(store: CoordinatorStore) {
        draftClearGeneration += 1
        pendingAttachments.removeAll()
        attachmentError = nil
        Task {
            await store.clearConversation()
            controller.clearProactiveCards()
            timelineAdapter.reset()
        }
    }

    private func submitDraft(_ rawText: String, store: CoordinatorStore) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments
        guard !text.isEmpty || !attachments.isEmpty else { return }
        if attachments.isEmpty {
            let lower = text.lowercased()
            if lower == "/clear" || lower == "/new" {
                clearChat(store: store)
                return
            }
        }
        pendingAttachments.removeAll()
        attachmentError = nil
        followRequest += 1
        let outbound = agentScope.map { "\($0.routingHeader)\n\(text)" } ?? text
        Task { await store.sendUserText(outbound, attachments: attachments) }
    }

    private func handleMicButtonTap(store: CoordinatorStore) async {
        if store.voiceState == .listening {
            await store.stopListening()
        } else if store.isHandsFreeActive {
            await store.stopHandsFree()
        } else {
            await store.startListening()
        }
    }

    private func pasteClipboardImage() {
        let selections = ClipboardImageSelection.currentAll()
        if selections.count == 1, case .noImage = selections[0].content {
            attachmentError = String(localized: "No image is on the clipboard.")
            return
        }
        attachmentError = nil
        Task { @MainActor in
            var added = 0
            for (index, selection) in selections.enumerated() {
                do {
                    let data = try await selection.loadData()
                    let filename = selections.count == 1 ? "pasted-image.jpg" : "pasted-image-\(index + 1).jpg"
                    if let image = UIImage(data: data),
                        let attachment = Self.makeImageAttachment(from: image, filename: filename)
                    {
                        pendingAttachments.append(attachment)
                        added += 1
                    }
                } catch {
                    continue
                }
            }
            if added == 0 {
                attachmentError = String(localized: "Couldn't read the pasted image.")
            }
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        for (index, item) in items.enumerated() {
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                    let image = UIImage(data: data)
                else { continue }
                let filename = "photo-\(index + 1).jpg"
                if let attachment = Self.makeImageAttachment(from: image, filename: filename) {
                    pendingAttachments.append(attachment)
                }
            } catch {
                attachmentError = String(localized: "Couldn't load one of the selected photos.")
            }
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .failure:
            attachmentError = String(localized: "Couldn't open the selected file.")
        case .success(let urls):
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    let filename = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
                    let ext = url.pathExtension.lowercased()
                    let utType = UTType(filenameExtension: ext)
                    if utType?.conforms(to: .image) == true, let image = UIImage(data: data),
                        let imageAttachment = Self.makeImageAttachment(from: image, filename: filename)
                    {
                        pendingAttachments.append(imageAttachment)
                        continue
                    }
                    let mime = utType?.preferredMIMEType ?? "application/octet-stream"
                    var extractedText: String?
                    if utType?.conforms(to: .pdf) == true, let pdf = PDFDocument(data: data) {
                        extractedText = pdf.string
                    } else if data.count <= 2 * 1024 * 1024, let utf8 = String(data: data, encoding: .utf8) {
                        extractedText = utf8
                    }
                    pendingAttachments.append(
                        CoordinatorAttachment(
                            filename: filename,
                            kind: .file(textContent: extractedText, byteCount: data.count, mimeType: mime)))
                } catch {
                    attachmentError = String(localized: "Couldn't read \(url.lastPathComponent).")
                }
            }
        }
    }

    private static func makeImageAttachment(from image: UIImage, filename: String) -> CoordinatorAttachment? {
        let maxDimension: CGFloat = 1536
        let size = image.size
        let longest = max(size.width, size.height)
        let prepared: UIImage
        if longest > maxDimension, longest > 0 {
            let scale = maxDimension / longest
            let targetSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            prepared = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            prepared = image
        }
        guard let jpeg = prepared.jpegData(compressionQuality: 0.82), !jpeg.isEmpty else { return nil }
        return CoordinatorAttachment(
            filename: filename,
            kind: .image(jpegData: jpeg, mimeType: "image/jpeg"))
    }

    private func stateLabel(for state: CoordinatorStore.VoiceState) -> String {
        switch state {
        case .idle: String(localized: "Ready")
        case .listening: String(localized: "Listening")
        case .transcribing: String(localized: "Transcribing")
        case .thinking: String(localized: "Thinking")
        case .executingTools: String(localized: "Checking Sessions")
        case .speaking: String(localized: "Speaking")
        case .awaitingConfirmation: String(localized: "Awaiting Confirmation")
        case .error: String(localized: "Needs Attention")
        }
    }

    private func proactiveIcon(for kind: CoordinatorProactiveAlert.Kind) -> String {
        switch kind {
        case .blocked: "hand.raised.fill"
        case .error: "exclamationmark.triangle.fill"
        case .done: "checkmark.circle.fill"
        }
    }

    private func proactiveColor(for kind: CoordinatorProactiveAlert.Kind) -> Color {
        switch kind {
        case .blocked: ChatVisualStyle.amberInk
        case .error: ChatVisualStyle.diffRemovedInk
        case .done: ChatVisualStyle.emerald
        }
    }
}

/// Maps `CoordinatorStore` messages and live thinking state into a
/// `ChatTimelineState` consumed by Kevin's real `ChatTimelineView`, caching
/// parsed `ChatMarkdownBlock`s per message so unchanged rows keep pointer
/// identity and O(1) incremental diffing.
@MainActor
@Observable
private final class CoordinatorTimelineAdapter {
    private(set) var state = ChatTimelineState.empty

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var rowCache: [UUID: (text: String, rowRevision: Int, row: ChatRow)] = [:]

    func reloadToBottom(for store: CoordinatorStore) {
        generation &+= 1
        rebuild(for: store)
    }

    func sync(with store: CoordinatorStore) {
        rebuild(for: store)
    }

    func reset() {
        generation &+= 1
        revision &+= 1
        rowCache.removeAll()
        state = ChatTimelineState(
            generation: generation,
            revision: revision,
            rows: [],
            isReady: true,
            signals: ChatTurnSignals(activity: .idle, foldsFinishedTurns: false, isLive: true))
    }

    private func rebuild(for store: CoordinatorStore) {
        revision &+= 1
        var rows: [ChatRow] = []
        rows.reserveCapacity(store.messages.count + 1)
        var liveIDs = Set<UUID>()
        var previousRole: CoordinatorStore.ConversationMessage.Role?

        for message in store.messages {
            liveIDs.insert(message.id)
            let topSpacing: CGFloat = previousRole == nil ? 0 : (previousRole == message.role ? 8 : 16)
            previousRole = message.role

            if let cached = rowCache[message.id], cached.text == message.text {
                var reused = cached.row
                reused.topSpacing = topSpacing
                rows.append(reused)
                continue
            }

            let nextRowRev = (rowCache[message.id]?.rowRevision ?? 0) + 1
            let entryID = ChatEntryID(rawValue: "coordinator.\(message.id.uuidString)")
            let content: ChatRow.Content
            switch message.role {
            case .user:
                content = .user(ChatUserMessage(text: message.text))
            case .assistant, .tool:
                let blocks = ChatMarkdown.blocks(from: message.text)
                content = .assistant(source: message.text, blocks: blocks)
            }
            let marked = ChatRow.computeMarkedText(for: content)
            let row = ChatRow(
                id: .entry(entryID),
                content: content,
                revision: nextRowRev,
                topSpacing: topSpacing,
                precomputedMarkedText: marked,
                precomputedMinimumLines: ChatRow.computeMinimumLines(for: content),
                precomputedUserDisplayedBytes: ChatRow.computeUserDisplayedBytes(
                    for: content, markedText: marked))
            rowCache[message.id] = (text: message.text, rowRevision: nextRowRev, row: row)
            rows.append(row)
        }

        if rowCache.count > liveIDs.count {
            rowCache = rowCache.filter { liveIDs.contains($0.key) }
        }

        let isThinking = store.voiceState == .thinking || store.voiceState == .executingTools
        if isThinking {
            let liveStep = store.toolActivity?.isEmpty == false ? store.toolActivity : String(localized: "Thinking")
            let header = ChatTurnHeader(
                state: .working(since: store.turnStartedAt),
                isOpen: false,
                stepCount: 0,
                liveStep: liveStep)
            rows.append(
                ChatRow(
                    id: .liveTurn,
                    content: .turnHeader(header),
                    revision: revision,
                    topSpacing: rows.isEmpty ? 0 : 12))
        }

        state = ChatTimelineState(
            generation: generation,
            revision: revision,
            rows: rows,
            isReady: true,
            signals: ChatTurnSignals(
                activity: isThinking ? .working : .idle,
                foldsFinishedTurns: false,
                isLive: true))
    }
}

/// Stages a redacted Coordinator conversation record into a chosen desktop
/// Agent's Composer (or a freshly launched Agent via `StartAgentView`),
/// without ever auto-sending.
private struct CoordinatorHandOffSheet: View {
    let controller: CoordinatorController
    let console: ConsoleStore
    let onHandedOff: @MainActor (ConsoleAgent.ID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var isStartingNewAgent = false
    @State private var stagedRecordURL: URL?

    var body: some View {
        let targets = controller.handOffTargets
        let launchHosts = controller.handOffLaunchHosts
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    if targets.isEmpty {
                        Text("No connected Agents on upload-capable Hosts are available.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(targets) { agent in
                            Button {
                                Task { await deliver(to: agent.id) }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(AgentTerminalView.displayTitle(for: agent))
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(agent.hostName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isWorking)
                        }
                    }
                    if !launchHosts.isEmpty {
                        Button {
                            prepareNewAgentHandOff()
                        } label: {
                            Label("Start New Agent Session", systemImage: "plus.circle")
                        }
                        .disabled(isWorking)
                    }
                } header: {
                    Text("Send Redacted Record To")
                } footer: {
                    Text(
                        "Kevin writes a redacted Markdown summary (excluding raw untrusted tool output and credentials) and stages it in that Agent's Composer. Nothing is sent until you tap Send."
                    )
                }
            }
            .navigationTitle("Send to Desktop Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $isStartingNewAgent) {
                StartAgentView(
                    hosts: launchHosts,
                    console: console,
                    onStarted: { startedID in
                        guard let url = stagedRecordURL else { return }
                        Task { await deliver(recordURL: url, toStarted: startedID) }
                    })
            }
        }
    }

    private func deliver(to agentID: ConsoleAgent.ID) async {
        await performDelivery(
            fallbackError: String(localized: "Could not stage the Coordinator record into that Agent's Composer."),
            agentID: agentID
        ) {
            try await controller.handOffConversation(to: agentID)
        }
    }

    private func prepareNewAgentHandOff() {
        do {
            stagedRecordURL = try controller.writeRedactedHandOffRecord()
            errorMessage = nil
            isStartingNewAgent = true
        } catch let error as CoordinatorControllerError {
            errorMessage = error.errorDescription
        } catch {
            errorMessage = String(localized: "Could not write the Coordinator conversation record.")
        }
    }

    private func deliver(recordURL: URL, toStarted agentID: ConsoleAgent.ID) async {
        await performDelivery(
            fallbackError: String(localized: "Could not stage the Coordinator record into the new Agent."),
            agentID: agentID
        ) {
            try await controller.handOffConversation(recordURL: recordURL, toStarted: agentID)
        }
    }

    private func performDelivery(
        fallbackError: String,
        agentID: ConsoleAgent.ID,
        operation: () async throws -> Void
    ) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await operation()
            onHandedOff(agentID)
        } catch let error as CoordinatorControllerError {
            errorMessage = error.errorDescription
        } catch let error as HandOffError {
            errorMessage = error.message
        } catch {
            errorMessage = fallbackError
        }
    }
}

/// Compact toolbar control for Coordinator (Kev): 1-tap opens Coordinator Chat,
/// long-press opens a menu with Drive Mode and Chat, freeing vertical space in
/// the Agents list.
struct CoordinatorToolbarButton: View {
    let controller: CoordinatorController
    let onOpenChat: @MainActor () -> Void
    let onOpenDriveMode: @MainActor () -> Void

    private var statusDotColor: Color? {
        let store = controller.store
        if store.pendingAction != nil { return .orange }
        if store.isHandsFreeActive { return .green }
        if store.voiceState == .thinking || store.voiceState == .executingTools { return .orange }
        return nil
    }

    var body: some View {
        let store = controller.store
        let name = controller.settings.displayName
        Menu {
            Button {
                onOpenDriveMode()
            } label: {
                Label(String(localized: "Drive Mode"), systemImage: "car.fill")
            }
            .accessibilityIdentifier("console.agents.coordinator.driveMode")
            Button {
                onOpenChat()
            } label: {
                Label(String(localized: "Chat with \(name)"), systemImage: "bubble.left.and.text.bubble.right")
            }
        } label: {
            KevAvatarView(
                style: controller.settings.avatarStyle,
                color: controller.settings.avatarColor,
                customSymbol: controller.settings.avatarCustomSymbol,
                voiceState: store.voiceState,
                size: 22)
                .overlay(alignment: .topTrailing) {
                    if let dotColor = statusDotColor {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 2, y: -2)
                    }
                }
        } primaryAction: {
            onOpenChat()
        }
        .accessibilityLabel(name)
        .accessibilityHint(String(localized: "Opens \(name) chat; hold for Drive Mode"))
        .accessibilityIdentifier("console.agents.coordinator")
    }
}

extension CoordinatorAvatarColor {
    var swatchColor: Color {
        switch self {
        case .emerald: ChatVisualStyle.emerald
        case .cyan: ChatVisualStyle.cyanInk
        case .violet: ChatVisualStyle.violetBadgeFill
        case .amber: ChatVisualStyle.amberInk
        case .rose: ChatVisualStyle.diffRemovedInk
        case .blue: Color(red: 0.24, green: 0.56, blue: 0.98)
        }
    }
}

/// Renders and caches the green Kev avatar logo as an `.alwaysOriginal` UIImage
/// for the main navigation `Tab` icon so UIKit's tab bar preserves its color.
@MainActor
enum CoordinatorTabIcon {
    private struct CacheKey: Hashable {
        let style: CoordinatorAvatarStyle
        let color: CoordinatorAvatarColor
        let customSymbol: String
    }

    private static var cache: [CacheKey: UIImage] = [:]

    static func image(for settings: CoordinatorSettings?) -> UIImage {
        let style = settings?.avatarStyle ?? .spark
        let color = settings?.avatarColor ?? .emerald
        let customSymbol = settings?.avatarCustomSymbol ?? CoordinatorPersonaDefaults.customSymbol
        let key = CacheKey(style: style, color: color, customSymbol: customSymbol)
        if let cached = cache[key] {
            return cached
        }
        let renderer = ImageRenderer(
            content: KevAvatarView(
                style: style,
                color: color,
                customSymbol: customSymbol,
                voiceState: .idle,
                size: 24)
                .padding(1)
        )
        renderer.scale = 3
        let rendered = (renderer.uiImage ?? UIImage(systemName: ConsoleTab.coordinator.symbol) ?? UIImage())
            .withRenderingMode(.alwaysOriginal)
        cache[key] = rendered
        return rendered
    }
}

/// Animated expressive avatar for Kev (and custom personas), reacting smoothly
/// to idle breathing/blinking, listening sonar pulses, thinking scans,
/// speaking voice energy, confirmation alerts, and error states.
struct KevAvatarView: View {
    let style: CoordinatorAvatarStyle
    let color: CoordinatorAvatarColor
    let customSymbol: String
    let voiceState: CoordinatorStore.VoiceState
    var size: CGFloat = 36

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isBlinking = false
    @State private var pulsePhase = false
    @State private var orbitAngle: Double = 0
    @State private var glanceOffset: CGFloat = 0

    static func shouldAnimate(
        voiceState: CoordinatorStore.VoiceState,
        reduceMotion: Bool,
        scenePhase: ScenePhase
    ) -> Bool {
        !reduceMotion && scenePhase == .active && voiceState != .idle
    }

    private var isAnimationActive: Bool {
        Self.shouldAnimate(voiceState: voiceState, reduceMotion: reduceMotion, scenePhase: scenePhase)
    }

    private var activeTint: Color {
        switch voiceState {
        case .awaitingConfirmation: ChatVisualStyle.amberInk
        case .error: ChatVisualStyle.diffRemovedInk
        case .listening: ChatVisualStyle.diffRemovedInk
        default: color.swatchColor
        }
    }

    var body: some View {
        ZStack {
            // Soft outer halo / sonar ring
            Circle()
                .fill(activeTint.opacity(pulsePhase ? 0.24 : 0.10))
                .frame(width: size, height: size)
                .scaleEffect(pulsePhase ? 1.18 : 1.0)

            // Thinking / executing orbiting arc
            if voiceState == .thinking || voiceState == .executingTools || voiceState == .transcribing {
                Circle()
                    .trim(from: 0.0, to: 0.34)
                    .stroke(
                        activeTint,
                        style: StrokeStyle(lineWidth: max(1.5, size * 0.065), lineCap: .round))
                    .frame(width: size * 1.06, height: size * 1.06)
                    .rotationEffect(.degrees(orbitAngle))
            }

            // Core obsidian-tinted disc
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            activeTint.opacity(0.32),
                            Color(red: 0.09, green: 0.10, blue: 0.12),
                        ],
                        center: .topLeading,
                        startRadius: size * 0.05,
                        endRadius: size * 0.62))
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .strokeBorder(activeTint.opacity(0.75), lineWidth: max(1, size * 0.045)))

            avatarGlyph
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onAppear { startAnimations() }
        .onDisappear { stopAnimations() }
        .onChange(of: voiceState) { _, _ in startAnimations() }
        .onChange(of: reduceMotion) { _, _ in startAnimations() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                startAnimations()
            } else {
                stopAnimations()
            }
        }
        .task(id: isAnimationActive) {
            guard isAnimationActive else {
                isBlinking = false
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int.random(in: 2800...5200)))
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.10)) { isBlinking = true }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.12)) { isBlinking = false }
            }
        }
    }

    @ViewBuilder
    private var avatarGlyph: some View {
        switch style {
        case .orb:
            expressiveFace(hasEars: false, hasAntenna: false)
        case .bot:
            expressiveFace(hasEars: false, hasAntenna: true)
        case .cat:
            expressiveFace(hasEars: true, hasAntenna: false)
        case .spark:
            Image(systemName: "sparkle")
                .font(.system(size: size * 0.46, weight: .bold))
                .foregroundStyle(activeTint)
                .scaleEffect(pulsePhase ? 1.12 : 0.94)
        case .emoji:
            let trimmed = customSymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            Text(trimmed.isEmpty ? CoordinatorPersonaDefaults.customSymbol : trimmed)
                .font(.system(size: size * 0.50))
                .scaleEffect(pulsePhase ? 1.06 : 0.96)
        }
    }

    private func expressiveFace(hasEars: Bool, hasAntenna: Bool) -> some View {
        let eyeW = max(2.2, size * 0.125)
        let baseEyeH = max(3.0, size * (voiceState == .listening ? 0.22 : 0.18))
        let eyeH: CGFloat = isBlinking ? max(1.2, size * 0.03) : (voiceState == .speaking ? baseEyeH * 0.78 : baseEyeH)
        let spacing = size * 0.16

        return ZStack {
            if hasEars {
                HStack(spacing: size * 0.30) {
                    Image(systemName: "triangle.fill")
                        .font(.system(size: size * 0.20))
                        .foregroundStyle(activeTint.opacity(0.85))
                        .rotationEffect(.degrees(-14))
                    Image(systemName: "triangle.fill")
                        .font(.system(size: size * 0.20))
                        .foregroundStyle(activeTint.opacity(0.85))
                        .rotationEffect(.degrees(14))
                }
                .offset(y: -size * 0.35)
            }
            if hasAntenna {
                VStack(spacing: 0) {
                    Circle()
                        .fill(activeTint)
                        .frame(width: max(2.5, size * 0.10), height: max(2.5, size * 0.10))
                    Rectangle()
                        .fill(activeTint.opacity(0.75))
                        .frame(width: max(1.2, size * 0.04), height: size * 0.10)
                }
                .offset(y: -size * 0.42)
            }

            VStack(spacing: size * 0.08) {
                HStack(spacing: spacing) {
                    Capsule()
                        .fill(activeTint)
                        .frame(width: eyeW, height: eyeH)
                    Capsule()
                        .fill(activeTint)
                        .frame(width: eyeW, height: eyeH)
                }
                .offset(x: glanceOffset)

                if voiceState == .speaking || voiceState == .listening {
                    HStack(spacing: max(1.5, size * 0.05)) {
                        ForEach(0..<3, id: \.self) { index in
                            let h: CGFloat = pulsePhase
                                ? size * (index == 1 ? 0.16 : 0.09)
                                : size * (index == 1 ? 0.08 : 0.14)
                            Capsule()
                                .fill(activeTint.opacity(0.9))
                                .frame(width: max(1.6, size * 0.055), height: h)
                        }
                    }
                }
            }
        }
    }

    private func stopAnimations() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pulsePhase = false
            orbitAngle = 0
            glanceOffset = 0
            isBlinking = false
        }
    }

    private func startAnimations() {
        guard isAnimationActive else {
            stopAnimations()
            return
        }
        stopAnimations()
        let pulseDuration: Double
        switch voiceState {
        case .listening, .speaking: pulseDuration = 0.45
        case .thinking, .executingTools, .transcribing: pulseDuration = 0.85
        case .awaitingConfirmation, .error: pulseDuration = 0.70
        case .idle: return
        }
        withAnimation(.easeInOut(duration: pulseDuration).repeatForever(autoreverses: true)) {
            pulsePhase = true
        }
        if voiceState == .thinking || voiceState == .executingTools || voiceState == .transcribing {
            var resetTransaction = Transaction()
            resetTransaction.disablesAnimations = true
            withTransaction(resetTransaction) {
                glanceOffset = -size * 0.08
            }
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                orbitAngle = 360
            }
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                glanceOffset = size * 0.08
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                glanceOffset = 0
            }
        }
    }
}

/// Leading-edge swipe strip for compact screens so swiping from the left edge
/// inside Kev interactively previews and opens the Agents list.
private struct CoordinatorEdgeSwipeToAgents: View {
    let onOpenAgentsList: @MainActor () -> Void
    private static let hitWidth: CGFloat = 32
    private static let edgeStartLimit: CGFloat = 44
    private static let commitDistance: CGFloat = 72
    private static let commitFlick: CGFloat = 120

    @State private var dragWidth: CGFloat = 0
    @State private var thresholdCrossed = false

    private var progress: CGFloat {
        min(max(dragWidth / Self.commitDistance, 0), 1)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear
                .frame(width: Self.hitWidth)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .onChanged { value in
                            guard value.startLocation.x <= Self.edgeStartLimit else { return }
                            let horizontal = value.translation.width
                            guard horizontal > 0, horizontal >= abs(value.translation.height) * 0.9 else { return }
                            dragWidth = horizontal
                            let crossed = horizontal >= Self.commitDistance
                            if crossed != thresholdCrossed {
                                thresholdCrossed = crossed
                                if crossed {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                            }
                        }
                        .onEnded { value in
                            let horizontal = value.translation.width
                            let isValidEdgeDrag = value.startLocation.x <= Self.edgeStartLimit
                                && horizontal >= 0
                                && abs(value.translation.height) <= max(60, horizontal * 0.85)
                            let shouldCommit = isValidEdgeDrag && (
                                horizontal >= Self.commitDistance
                                    || (horizontal >= 32 && value.predictedEndTranslation.width >= Self.commitFlick)
                            )
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                dragWidth = 0
                                thresholdCrossed = false
                            }
                            if shouldCommit {
                                onOpenAgentsList()
                            }
                        }
                )

            if dragWidth > 8 {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .bold))
                    if dragWidth >= 36 {
                        Text("Agents")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .foregroundStyle(thresholdCrossed ? Color.black : Color.white)
                .padding(.horizontal, dragWidth >= 36 ? 12 : 10)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(thresholdCrossed ? Color.white : Color.white.opacity(0.22))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5)
                )
                .scaleEffect(0.88 + 0.12 * progress)
                .offset(x: min(dragWidth * 0.35, 34))
                .opacity(Double(min(progress * 1.4, 1)))
                .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Isolated composer bar owning `@State private var draftText` so typing in
/// Kev never invalidates `CoordinatorChatView.body` or its conversation timeline.
private struct CoordinatorComposerBar: View {
    let store: CoordinatorStore
    let displayName: String
    let hasConversationContent: Bool
    let density: AgentDisplayDensity
    @Binding var pendingAttachments: [CoordinatorAttachment]
    @Binding var attachmentError: String?
    let clearGeneration: Int
    let onMicTap: () -> Void
    let onTakePhoto: (() -> Void)?
    let onShowPhotoPicker: () -> Void
    let onPasteImage: () -> Void
    let onShowFileImporter: () -> Void
    let onShowDriveMode: () -> Void
    let onReportBug: () -> Void
    let onClearChat: () -> Void
    let onSubmit: (String) -> Void

    @State private var draftText = ""

    private var hasDraftOrAttachments: Bool {
        !pendingAttachments.isEmpty || draftText.contains(where: { !$0.isWhitespace })
    }

    private var isBusy: Bool {
        switch store.voiceState {
        case .thinking, .executingTools, .transcribing, .speaking: true
        default: false
        }
    }

    private func submit() {
        let text = draftText
        guard hasDraftOrAttachments else { return }
        draftText = ""
        onSubmit(text)
    }

    var body: some View {
        let showStopButton = isBusy && !hasDraftOrAttachments
        let secondaryTint = Color(uiColor: .secondaryLabel)

        VStack(spacing: 6) {
            if let attachmentError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(ChatVisualStyle.amberInk)
                    Text(attachmentError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        self.attachmentError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
            }

            if !pendingAttachments.isEmpty {
                attachmentPreviewStrip
            }

            HStack(alignment: .bottom, spacing: density.spacing) {
                Button(action: onMicTap) {
                    let isMicActive = store.voiceState == .listening || store.isHandsFreeActive
                    let micTint = isMicActive ? Color(uiColor: .systemRed) : secondaryTint
                    Image(systemName: isMicActive ? "mic.fill" : "mic")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(micTint)
                        .frame(width: 32, height: 32)
                        .background(micTint.opacity(0.14), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.voiceState == .listening ? "Stop Listening" : "Voice Input")
                .accessibilityIdentifier("coordinator.voiceOrb")

                Menu {
                    if let onTakePhoto {
                        Button("Take Photo", systemImage: "camera", action: onTakePhoto)
                    }
                    Button("Add Photo", systemImage: "photo.on.rectangle", action: onShowPhotoPicker)
                    Button("Paste Image", systemImage: "doc.on.clipboard", action: onPasteImage)
                    Button("Add File", systemImage: "doc", action: onShowFileImporter)
                    Divider()
                    Button(
                        store.isHandsFreeActive ? "Stop Hands-Free Voice" : "Hands-Free Voice",
                        systemImage: store.isHandsFreeActive ? "waveform.circle.fill" : "waveform.circle"
                    ) {
                        Task {
                            if store.isHandsFreeActive {
                                await store.stopHandsFree()
                            } else {
                                await store.startHandsFree()
                            }
                        }
                    }
                    Button("Drive Mode", systemImage: "car.fill", action: onShowDriveMode)
                    Button("Report Bug", systemImage: "ladybug", action: onReportBug)
                    if hasConversationContent {
                        Divider()
                        Button("New Conversation", systemImage: "square.and.pencil", action: onClearChat)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(secondaryTint)
                        .frame(width: 32, height: 32)
                        .background(secondaryTint.opacity(0.14), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                        .accessibilityLabel("Add")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("coordinator.addMenu")

                HStack(alignment: .bottom, spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        if draftText.isEmpty {
                            Text("Ask \(displayName)...")
                                .font(.body)
                                .foregroundStyle(Color(uiColor: .placeholderText))
                                .padding(.vertical, 10)
                                .allowsHitTesting(false)
                        }
                        CoordinatorComposerTextEditor(
                            text: $draftText,
                            placeholderLabel: String(localized: "Ask \(displayName)"),
                            onHardwareReturn: submit,
                            onPasteImage: onPasteImage
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if showStopButton {
                        AgentComposerStopButton(
                            isStopping: false,
                            accessibilityHint: String(localized: "Stops the current response")
                        ) {
                            Task { await store.bargeIn() }
                        }
                        .accessibilityIdentifier("coordinator.stopButton")
                    } else {
                        AgentComposerSendButton(
                            isEnabled: hasDraftOrAttachments,
                            usesChatEmeraldAccent: true,
                            accessibilityHint: String(localized: "Sends your message to \(displayName)")
                        ) {
                            submit()
                        }
                        .accessibilityIdentifier("coordinator.sendButton")
                    }
                }
                .padding(.leading, 14)
                .frame(minHeight: AgentDisplayDensity.controlHeight)
                .background(
                    ChatVisualStyle.composerPillFill,
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(
                            store.voiceState == .listening ? Color.red : ChatVisualStyle.composerPillBorder,
                            lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .onChange(of: clearGeneration) { _, _ in
            draftText = ""
        }
    }

    private var attachmentPreviewStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        switch attachment.kind {
                        case .image(let data, _):
                            if let image = UIImage(data: data) {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(ChatVisualStyle.toolBorder, lineWidth: 1))
                            }
                        case .file(_, let bytes, _):
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text.fill")
                                    .font(.caption)
                                    .foregroundStyle(ChatVisualStyle.emerald)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(attachment.filename)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: 180)
                            .background(
                                ChatVisualStyle.toolSurface,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(ChatVisualStyle.toolBorder, lineWidth: 1))
                        }

                        Button {
                            pendingAttachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.white, Color(uiColor: .secondaryLabel))
                                .background(Color.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 4, y: -4)
                        .accessibilityLabel("Remove \(attachment.filename)")
                    }
                    .padding(.top, 5)
                    .padding(.trailing, 5)
                }
            }
            .padding(.horizontal, 14)
        }
    }
}

/// Thin SwiftUI wrapper around Agent Chat's `AgentComposerUITextView` so Kev's
/// composer natively supports image paste (edit menu, keyboard suggestion, and
/// Cmd+V), hardware Return-to-send, and multi-line auto-sizing identically to
/// every Agent Chat screen.
struct CoordinatorComposerTextEditor: UIViewRepresentable {
    @Binding var text: String
    let placeholderLabel: String
    let onHardwareReturn: () -> Void
    let onPasteImage: () -> Void

    private static let lineLimit = 5
    private static let verticalInset: CGFloat = 10

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> AgentComposerUITextView {
        let textView = AgentComposerUITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.adjustsFontForContentSizeCategory = false
        textView.textContainer.lineFragmentPadding = 0
        textView.accessibilityLabel = placeholderLabel
        textView.accessibilityIdentifier = "coordinator.textField"
        textView.onHardwareReturn = onHardwareReturn
        textView.onPasteImage = onPasteImage
        return textView
    }

    func updateUIView(_ textView: AgentComposerUITextView, context: Context) {
        let coordinator = context.coordinator
        let dynamicTypeSize = context.environment.dynamicTypeSize
        let chatTextPercent = context.environment.chatTextPercent
        if coordinator.lastDynamicTypeSize != dynamicTypeSize
            || coordinator.lastChatTextPercent != chatTextPercent
        {
            let traits = UITraitCollection(
                preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
            let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
            let font = body.withSize(body.pointSize * CGFloat(chatTextPercent) / 100)
            let inset = UIEdgeInsets(
                top: Self.verticalInset, left: 0, bottom: Self.verticalInset, right: 0)
            coordinator.lastDynamicTypeSize = dynamicTypeSize
            coordinator.lastChatTextPercent = chatTextPercent
            if textView.font != font || textView.textContainerInset != inset {
                textView.font = font
                textView.textContainerInset = inset
                textView.resetReportedHeight()
                textView.requestCaretLayout()
                textView.invalidateIntrinsicContentSize()
            }
        }
        let syncedFromEditor =
            coordinator.lastReportedRevision == textView.currentDraftRevision
            && coordinator.lastReportedText == text
        if !syncedFromEditor, textView.text != text {
            textView.text = text
            coordinator.lastReportedText = text
            coordinator.lastReportedRevision = textView.currentDraftRevision
            textView.resetReportedHeight()
            textView.requestCaretLayout()
            textView.invalidateIntrinsicContentSize()
        }
        textView.updateLineLimit(Self.lineLimit)
        textView.accessibilityLabel = placeholderLabel
        textView.onHardwareReturn = onHardwareReturn
        textView.onPasteImage = onPasteImage
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: AgentComposerUITextView,
        context _: Context
    ) -> CGSize? {
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            width = proposed
        } else if uiView.bounds.width > 0 {
            width = uiView.bounds.width
        } else {
            return nil
        }
        let height = uiView.clampedHeight(fitting: width, lineLimit: Self.lineLimit)
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        private var text: Binding<String>
        var lastDynamicTypeSize: DynamicTypeSize?
        var lastChatTextPercent: Int?
        var lastReportedText: String?
        var lastReportedRevision: Int?

        init(text: Binding<String>) {
            self.text = text
        }

        func textViewDidChange(_ textView: UITextView) {
            let value = textView.text ?? ""
            lastReportedText = value
            lastReportedRevision = (textView as? AgentComposerUITextView)?.currentDraftRevision
            text.wrappedValue = value
            textView.invalidateIntrinsicContentSize()
            (textView as? AgentComposerUITextView)?.requestCaretLayout()
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn _: NSRange,
            replacementText replacement: String
        ) -> Bool {
            (textView as? AgentComposerUITextView)?.acceptsReplacement(replacement) ?? true
        }
    }
}

/// The one Agent a Coordinator conversation was opened for.
struct CoordinatorAgentScope: Equatable {
    let id: ConsoleAgent.ID
    let label: String
    let hostName: String

    var routingHeader: String {
        "[Target session: \(label) on \(hostName) (pane \(id.paneID))]"
    }
}

/// Names the scoped Agent; the clear button returns to the whole Console.
struct CoordinatorAgentScopeChip: View {
    let scope: CoordinatorAgentScope
    let onClear: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ChatVisualStyle.emerald)
            Text(scope.label)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Stop talking to \(scope.label)"))
            .accessibilityIdentifier("coordinator.scopeChip.clear")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .background(ChatVisualStyle.emerald.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Talking to \(scope.label)"))
        .accessibilityIdentifier("coordinator.scopeChip")
    }
}
