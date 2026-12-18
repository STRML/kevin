import SwiftUI

/// Persistent Duet-style voice and text supervisor conversation view.
/// Supports hands-free streaming voice, push-to-talk, instant barge-in,
/// typed prompts, proactive attention cards, nonce-bound confirmations,
/// fullscreen Drive Mode, and redacted Send to Desktop Session hand-off.
struct CoordinatorChatView: View {
    let controller: CoordinatorController
    let console: ConsoleStore
    var initialDriveMode: Bool = false
    let onOpenAgent: @MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.themeColors) private var themeColors

    @State private var draftText = ""
    @State private var isShowingSettings = false
    @State private var isShowingHandOffSheet = false
    @State private var isShowingDriveMode = false
    @State private var hasAppliedInitialDriveMode = false

    var body: some View {
        let store = controller.store
        NavigationStack {
            VStack(spacing: 0) {
                statusHeader(store: store)
                Divider()
                conversationScroll(store: store)
                if let pending = store.pendingAction {
                    pendingActionCard(pending, store: store)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                if let errorMessage = store.errorMessage {
                    errorBanner(errorMessage)
                }
                if !store.liveCaption.isEmpty {
                    liveCaptionStrip(store.liveCaption)
                }
                Divider()
                composerBar(store: store)
            }
            .background(themeColors.background.ignoresSafeArea())
            .navigationTitle("Coordinator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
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

                    Button {
                        isShowingDriveMode = true
                    } label: {
                        Label("Drive Mode", systemImage: "car.fill")
                    }
                    .accessibilityIdentifier("coordinator.driveMode")

                    Menu {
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

                        Divider()

                        Button(role: .destructive) {
                            Task {
                                await store.clearConversation()
                                controller.clearProactiveCards()
                            }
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
        .onAppear {
            controller.isCoordinatorPresented = true
            controller.onFocusAgent = { agentID, surface in
                dismiss()
                onOpenAgent(agentID, surface)
            }
            controller.refreshProactiveAlerts()
            if initialDriveMode, !hasAppliedInitialDriveMode {
                hasAppliedInitialDriveMode = true
                isShowingDriveMode = true
            }
        }
        .onDisappear {
            Task { await controller.coordinatorDidDisappear() }
        }
        .onChange(of: controller.settings.isEnabled) { _, enabled in
            if !enabled {
                isShowingDriveMode = false
                dismiss()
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
                    dismiss()
                    onOpenAgent(agentID, .chat)
                })
        }
        .fullScreenCover(isPresented: $isShowingDriveMode) {
            CoordinatorDriveModeView(
                controller: controller,
                onExit: { isShowingDriveMode = false })
        }
    }

    private func statusHeader(store: CoordinatorStore) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(stateAccentColor(for: store.voiceState))
                .frame(width: 9, height: 9)
            Text(stateLabel(for: store.voiceState))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)

            if let activity = store.toolActivity, !activity.isEmpty {
                Text(activity)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if controller.attentionCount > 0 {
                Label("\(controller.attentionCount)", systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.orange)
            }
            if controller.workingCount > 0 {
                Label("\(controller.workingCount)", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func conversationScroll(store: CoordinatorStore) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !controller.proactiveCards.isEmpty {
                        ForEach(controller.proactiveCards) { card in
                            proactiveCardView(card)
                        }
                    }

                    if store.messages.isEmpty {
                        emptyPromptView
                    } else {
                        ForEach(store.messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }
                        if store.voiceState == .thinking || store.voiceState == .executingTools {
                            thinkingRow(activity: store.toolActivity)
                                .id("coordinator.thinkingRow")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .onChange(of: store.messages.count) { _, _ in
                scrollToLatest(proxy: proxy, store: store)
            }
            .onChange(of: store.messages.last?.text) { _, _ in
                scrollToLatest(proxy: proxy, store: store)
            }
            .onChange(of: store.voiceState) { _, state in
                if state == .thinking || state == .executingTools {
                    scrollToLatest(proxy: proxy, store: store)
                }
            }
        }
    }

    private func scrollToLatest(proxy: ScrollViewProxy, store: CoordinatorStore) {
        let target: AnyHashable?
        if store.voiceState == .thinking || store.voiceState == .executingTools {
            target = AnyHashable("coordinator.thinkingRow")
        } else if let lastID = store.messages.last?.id {
            target = AnyHashable(lastID)
        } else {
            target = nil
        }
        guard let target else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            proxy.scrollTo(target, anchor: .bottom)
        }
    }

    private func thinkingRow(activity: String?) -> some View {
        HStack {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(activity?.isEmpty == false ? (activity ?? "") : String(localized: "Thinking…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            Spacer(minLength: 36)
        }
    }

    private var emptyPromptView: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(.tint)
            Text("Talk or type to control Kevin")
                .font(.headline)
            Text(
                "Ask which sessions need attention, inspect an Agent, send follow-up prompts, or switch to Drive Mode for hands-free voice."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)

            if !controller.hasActiveConsent {
                Button("Finish Coordinator Setup") {
                    isShowingSettings = true
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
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
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Button("Open Chat") {
                    dismiss()
                    onOpenAgent(card.alert.agentID, .chat)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Open Terminal") {
                    dismiss()
                    onOpenAgent(card.alert.agentID, .terminal)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func messageRow(_ message: CoordinatorStore.ConversationMessage) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 4) {
                Text(message.text)
                    .font(.body)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                message.role == .user
                    ? AnyShapeStyle(Color.accentColor.opacity(0.18))
                    : AnyShapeStyle(.secondary.opacity(0.12)),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if message.role != .user { Spacer(minLength: 36) }
        }
    }

    @ViewBuilder
    private func pendingActionCard(_ action: CoordinatorPendingAction, store: CoordinatorStore) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.orange)
                Text("Confirmation Required")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if case .blockedApproval(_, _, _, _, _, _, let code, _, _) = action {
                    Text(verbatim: code)
                        .font(.headline.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.orange.opacity(0.2), in: Capsule())
                }
            }
            Text(action.spokenSummary)
                .font(.subheadline)
                .foregroundStyle(.primary)

            switch action {
            case .blockedApproval, .taintedWrite:
                HStack(spacing: 10) {
                    Button("Confirm") {
                        Task { await store.confirmPendingAction() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .accessibilityIdentifier("coordinator.pending.confirm")

                    Button("Cancel", role: .cancel) {
                        Task { await store.cancelPendingAction() }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("coordinator.pending.cancel")
                }
            case .disambiguation(_, let candidates, _, _, _):
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(candidates.enumerated()), id: \.element.agentID) { index, candidate in
                        Button {
                            Task { await controller.selectDisambiguationCandidate(candidate) }
                        } label: {
                            HStack {
                                Text("\(index + 1). \(candidate.spokenLabel)")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("Cancel", role: .cancel) {
                        Task { await store.cancelPendingAction() }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.orange.opacity(0.45), lineWidth: 1))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button("Settings") {
                isShowingSettings = true
            }
            .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }

    private func liveCaptionStrip(_ caption: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .foregroundStyle(.tint)
            Text(caption)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func composerBar(store: CoordinatorStore) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await handleVoiceOrbTap(store: store) }
            } label: {
                ZStack {
                    Circle()
                        .fill(stateAccentColor(for: store.voiceState).opacity(0.18))
                        .frame(width: 42, height: 42)
                    Image(systemName: voiceOrbSymbol(for: store))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(stateAccentColor(for: store.voiceState))
                }
            }
            .accessibilityLabel(voiceOrbAccessibilityLabel(for: store))
            .accessibilityIdentifier("coordinator.voiceOrb")

            TextField("Ask Coordinator...", text: $draftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .onSubmit { submitDraft(store: store) }
                .accessibilityIdentifier("coordinator.textField")

            if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    Task {
                        if store.isHandsFreeActive {
                            await store.stopHandsFree()
                        } else {
                            await store.startHandsFree()
                        }
                    }
                } label: {
                    Text(store.isHandsFreeActive ? "Live" : "Hands-Free")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            store.isHandsFreeActive ? Color.green.opacity(0.22) : Color.secondary.opacity(0.15),
                            in: Capsule())
                        .foregroundStyle(store.isHandsFreeActive ? .green : .primary)
                }
                .accessibilityIdentifier("coordinator.handsFreeToggle")
            } else {
                Button {
                    submitDraft(store: store)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                }
                .accessibilityLabel("Send")
                .accessibilityIdentifier("coordinator.sendButton")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func submitDraft(store: CoordinatorStore) {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftText = ""
        Task { await store.sendUserText(text) }
    }

    private func handleVoiceOrbTap(store: CoordinatorStore) async {
        switch store.voiceState {
        case .speaking, .thinking, .executingTools:
            await store.bargeIn()
        case .listening:
            await store.stopListening()
        case .idle, .awaitingConfirmation, .error, .transcribing:
            await store.startListening()
        }
    }

    private func voiceOrbSymbol(for store: CoordinatorStore) -> String {
        switch store.voiceState {
        case .listening: "stop.fill"
        case .speaking: "speaker.wave.2.fill"
        case .thinking, .executingTools, .transcribing: "ellipsis"
        case .awaitingConfirmation: "mic.badge.plus"
        case .idle, .error: "mic.fill"
        }
    }

    private func voiceOrbAccessibilityLabel(for store: CoordinatorStore) -> String {
        switch store.voiceState {
        case .listening: String(localized: "Stop listening")
        case .speaking: String(localized: "Interrupt speech")
        case .thinking, .executingTools: String(localized: "Cancel turn")
        default: String(localized: "Start voice input")
        }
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

    private func stateAccentColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: .accentColor
        case .listening: .red
        case .transcribing, .thinking, .executingTools: .indigo
        case .speaking: .green
        case .awaitingConfirmation: .orange
        case .error: .red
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
        case .blocked: .orange
        case .error: .red
        case .done: .green
        }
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

/// Pinned quick-access Coordinator row shown at the top of the Agents list
/// whenever Coordinator is enabled in Settings.
struct CoordinatorPinnedRow: View {
    let controller: CoordinatorController
    let onOpenChat: @MainActor () -> Void
    let onOpenDriveMode: @MainActor () -> Void

    var body: some View {
        let store = controller.store
        HStack(spacing: 12) {
            Button(action: onOpenChat) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(accentColor(for: store).opacity(0.18))
                            .frame(width: 36, height: 36)
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(accentColor(for: store))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Coordinator")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            if let badge = statusBadge(for: store) {
                                Text(badge.text)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(badge.color)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(badge.color.opacity(0.16), in: Capsule())
                            }
                        }
                        Text(subtitle(for: store))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("console.agents.coordinator")

            Button(action: onOpenDriveMode) {
                Image(systemName: "car.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 30)
                    .background(.secondary.opacity(0.18), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Coordinator Drive Mode")
            .accessibilityIdentifier("console.agents.coordinator.driveMode")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1))
    }

    private func accentColor(for store: CoordinatorStore) -> Color {
        if store.pendingAction != nil { return .orange }
        if store.isHandsFreeActive || store.voiceState == .listening { return .green }
        if store.voiceState == .error { return .red }
        return .accentColor
    }

    private func statusBadge(for store: CoordinatorStore) -> (text: String, color: Color)? {
        if store.pendingAction != nil {
            return (String(localized: "Confirm"), .orange)
        }
        if store.isHandsFreeActive {
            return (String(localized: "Live"), .green)
        }
        if store.voiceState == .thinking || store.voiceState == .executingTools {
            return (String(localized: "Working"), .orange)
        }
        if controller.attentionCount > 0 {
            return (String(localized: "\(controller.attentionCount) waiting"), .orange)
        }
        return nil
    }

    private func subtitle(for store: CoordinatorStore) -> String {
        if let pending = store.pendingAction {
            return pending.spokenSummary
        }
        if let last = store.messages.last {
            return last.text
        }
        if controller.workingCount > 0 {
            return String(localized: "\(controller.workingCount) working across Hosts")
        }
        return String(localized: "Ask across all Hosts or tap Drive Mode")
    }
}
