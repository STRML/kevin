import SwiftUI
import UIKit

/// Fullscreen Live Voice / Drive Mode inspired by Gemini Live:
/// pure OLED black canvas, clean bubble-free transcript & speech-following
/// karaoke highlighting, a floating italic live user caption pill, and a
/// compact glowing control capsule isolated from 30Hz audio meter ticks.
struct CoordinatorDriveModeView: View {
    let controller: CoordinatorController
    var scope: CoordinatorAgentScope? = nil
    var onClearScope: @MainActor () -> Void = {}
    let onExit: @MainActor () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingSpeechSettings = false
    @State private var isShowingCarousel = true
    @State private var activeCardAccent: Color? = nil
    @State private var focusedAgentID: ConsoleAgent.ID? = nil
    @State private var userPausedAutoCycle = false
    @State private var exitDragOffset: CGSize = .zero
    @State private var exitDragAxis: ExitDragAxis? = nil
    @State private var exitThresholdCrossed = false
    @State private var isDismissingBySwipe = false

    private enum ExitDragAxis {
        case horizontal
        case vertical
    }

    private static let swipeEdgeWidth: CGFloat = 44
    private static let swipeTopZoneHeight: CGFloat = 140
    private static let swipeCommitDistance: CGFloat = 72
    private static let swipeCommitFlick: CGFloat = 120

    var body: some View {
        let store = controller.store
        let exitProgress = currentExitProgress
        GeometryReader { geo in
            let isWide = geo.size.width > geo.size.height && geo.size.width >= 560
            ZStack {
                Color.black
                    .ignoresSafeArea()
                    .opacity(Double(max(0.55, 1.0 - exitProgress * 0.35)))

                Group {
                    if isWide {
                        HStack(alignment: .center, spacing: 14) {
                            mainColumn(store: store, includeTopControls: false, availableHeight: geo.size.height)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            trailingRail
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    } else {
                        mainColumn(store: store, includeTopControls: true, availableHeight: geo.size.height)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                    }
                }
                .offset(
                    x: exitDragAxis == .horizontal ? max(0, exitDragOffset.width * 0.55) : 0,
                    y: exitDragAxis == .vertical ? max(0, exitDragOffset.height * 0.55) : 0)
                .scaleEffect(exitDragAxis == .vertical ? 1.0 - exitProgress * 0.05 : 1.0)
                .opacity(Double(1.0 - exitProgress * 0.22))

                if exitDragAxis == .horizontal, exitDragOffset.width > 8 {
                    HStack {
                        swipeExitIndicator(
                            systemImage: "chevron.left",
                            progress: exitProgress,
                            ready: exitThresholdCrossed)
                            .padding(.leading, 10 + min(exitDragOffset.width * 0.25, 28))
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                } else if exitDragAxis == .vertical, exitDragOffset.height > 8 {
                    VStack {
                        swipeExitIndicator(
                            systemImage: "chevron.down",
                            progress: exitProgress,
                            ready: exitThresholdCrossed)
                            .padding(.top, 12 + min(exitDragOffset.height * 0.22, 24))
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .simultaneousGesture(
            DragGesture(minimumDistance: 16, coordinateSpace: .local)
                .onChanged { value in
                    guard !isDismissingBySwipe else { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if exitDragAxis == nil {
                        if value.startLocation.x < Self.swipeEdgeWidth,
                            dx > 8,
                            dx > abs(dy) * 1.15
                        {
                            exitDragAxis = .horizontal
                        } else if value.startLocation.y < Self.swipeTopZoneHeight,
                            dy > 8,
                            dy > abs(dx) * 1.15
                        {
                            exitDragAxis = .vertical
                        } else {
                            return
                        }
                    }
                    switch exitDragAxis {
                    case .horizontal:
                        exitDragOffset = CGSize(width: max(0, dx), height: 0)
                    case .vertical:
                        exitDragOffset = CGSize(width: 0, height: max(0, dy))
                    case nil:
                        return
                    }
                    let crossed = currentExitProgress >= 1.0
                    if crossed != exitThresholdCrossed {
                        exitThresholdCrossed = crossed
                        if crossed {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                    }
                }
                .onEnded { value in
                    guard let axis = exitDragAxis, !isDismissingBySwipe else { return }
                    let shouldExit: Bool
                    switch axis {
                    case .horizontal:
                        shouldExit = value.translation.width >= Self.swipeCommitDistance
                            || (value.translation.width >= 32
                                && value.predictedEndTranslation.width >= Self.swipeCommitFlick)
                    case .vertical:
                        shouldExit = value.translation.height >= Self.swipeCommitDistance
                            || (value.translation.height >= 32
                                && value.predictedEndTranslation.height >= Self.swipeCommitFlick)
                    }
                    if shouldExit {
                        isDismissingBySwipe = true
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            exitDragOffset = axis == .horizontal
                                ? CGSize(width: 260, height: 0)
                                : CGSize(width: 0, height: 220)
                        }
                        onExit()
                    } else {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                            exitDragOffset = .zero
                            exitDragAxis = nil
                            exitThresholdCrossed = false
                        }
                    }
                }
        )
        .onAppear {
            controller.driveModeDidAppear()
            controller.store.prewarmTTS()
            updateIdleTimer(for: scenePhase)
            if let scope {
                controller.store.issueCarouselCommand(.focusAgent(scope.id))
            }
            if controller.settings.isEnabled, !controller.store.isHandsFreeActive {
                Task { await controller.store.startHandsFree() }
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            Task { await controller.driveModeDidDisappear() }
        }
        .onChange(of: scenePhase) { _, phase in
            updateIdleTimer(for: phase)
            if phase == .active {
                if controller.settings.isEnabled {
                    controller.driveModeDidAppear()
                    controller.store.prewarmTTS()
                    if !controller.store.isHandsFreeActive {
                        Task { await controller.store.startHandsFree() }
                    }
                }
            } else {
                Task { await controller.store.stopHandsFreeAndSilence() }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await CoordinatorTrackSkip.receive { await showBlockedAgent($0) }
        }
        .onChange(of: controller.settings.isEnabled) { _, enabled in
            if !enabled {
                UIApplication.shared.isIdleTimerDisabled = false
                Task { await controller.store.stopHandsFreeAndSilence() }
                onExit()
            }
        }
        .sheet(isPresented: $isShowingSpeechSettings) {
            CoordinatorQuickSpeechSettingsSheet(
                settings: controller.settings,
                controller: controller)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func showBlockedAgent(_ skip: CoordinatorTrackSkip) async {
        let blocked = controller.carouselAgents.filter { $0.agent.status == .blocked }.map(\.id)
        guard let target = await controller.store.skip(
            skip, from: focusedAgentID, scope: scope?.id, among: blocked)
        else { return }
        userPausedAutoCycle = true
        isShowingCarousel = true
        focusedAgentID = target
        if scope != nil { onClearScope() }
    }

    // MARK: - Swipe Exit Helpers

    private var currentExitProgress: CGFloat {
        let distance: CGFloat
        switch exitDragAxis {
        case .horizontal:
            distance = exitDragOffset.width
        case .vertical:
            distance = exitDragOffset.height
        case nil:
            distance = 0
        }
        return min(max(distance / Self.swipeCommitDistance, 0), 1)
    }

    private func swipeExitIndicator(systemImage: String, progress: CGFloat, ready: Bool) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(ready ? Color.black : Color.white)
            .frame(width: 34, height: 34)
            .background(
                Circle()
                    .fill(ready ? Color.white : Color.white.opacity(0.22))
            )
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5)
            )
            .scaleEffect(0.85 + 0.15 * progress)
            .opacity(Double(min(progress * 1.4, 1)))
    }

    // MARK: - Main Layout

    private func hasLongInputText(store: CoordinatorStore) -> Bool {
        let liveLen = store.liveCaption.trimmingCharacters(in: .whitespacesAndNewlines).count
        if liveLen >= 40 { return true }
        if store.voiceState == .thinking || store.voiceState == .executingTools || store.voiceState == .transcribing,
            let lastUserLen = store.messages.last(where: { $0.role == .user })?.text.count,
            lastUserLen >= 80
        {
            return true
        }
        return false
    }

    static func liveCaptionMaxHeight(for availableHeight: CGFloat) -> CGFloat {
        guard availableHeight > 0 else { return 96 }
        return min(96, max(44, (availableHeight * 0.18).rounded()))
    }

    static func pendingSummaryMaxHeight(for availableHeight: CGFloat) -> CGFloat {
        guard availableHeight > 0 else { return 160 }
        return min(180, max(44, availableHeight - 340))
    }

    static func pendingDisambiguationMaxHeight(for availableHeight: CGFloat) -> CGFloat {
        guard availableHeight > 0 else { return 200 }
        return min(220, max(56, availableHeight - 360))
    }

    private func mainColumn(
        store: CoordinatorStore,
        includeTopControls: Bool,
        availableHeight: CGFloat
    ) -> some View {
        let hideCards = hasLongInputText(store: store) || store.pendingAction != nil
        return VStack(spacing: 12) {
            if includeTopControls {
                topStrip(store: store)
            } else {
                compactStatusHeader
            }

            if let scope {
                CoordinatorAgentScopeChip(scope: scope, onClear: onClearScope)
                    .environment(\.colorScheme, .dark)
            }

            if !hideCards && isShowingCarousel && !controller.carouselAgents.isEmpty {
                if scope == nil && store.voiceState != .speaking && store.activeSpokenSegmentIndex == nil {
                    CoordinatorDriveModeRecapCard(
                        controller: controller,
                        store: store,
                        focusedAgentID: focusedAgentID,
                        reduceMotion: reduceMotion,
                        onSelectAgent: { agentID in
                            userPausedAutoCycle = true
                            controller.store.issueCarouselCommand(.focusAgent(agentID))
                        },
                        onBriefMe: {
                            userPausedAutoCycle = true
                            Task {
                                await store.sendUserText(
                                    "Give me a quick recap of my active sessions",
                                    fromVoice: false)
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                CoordinatorDriveModeSessionCarousel(
                    controller: controller,
                    store: store,
                    reduceMotion: reduceMotion,
                    initialFocusID: focusedAgentID ?? scope?.id,
                    autoCycleEnabled: scope == nil
                        && !userPausedAutoCycle
                        && (store.voiceState == .idle || store.voiceState == .listening),
                    onUserInteracted: {
                        userPausedAutoCycle = true
                    },
                    onOpenAgent: { agentID in
                        userPausedAutoCycle = true
                        Task { await store.stopHandsFreeAndSilence() }
                        controller.focusAgent(agentID, surface: nil)
                    },
                    onActiveAgentChanged: { agentID, accent in
                        if focusedAgentID != agentID {
                            focusedAgentID = agentID
                        }
                        if activeCardAccent != accent {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                                activeCardAccent = accent
                            }
                        }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            CoordinatorDriveModeTranscriptView(
                store: store,
                accentColor: Self.orbAccentColor(for: store.voiceState),
                reduceMotion: reduceMotion
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let pending = store.pendingAction {
                pendingBanner(pending, store: store, availableHeight: availableHeight)
            }

            CoordinatorDriveModeLiveCaptionPill(
                store: store,
                reduceMotion: reduceMotion,
                maxHeight: Self.liveCaptionMaxHeight(for: availableHeight))
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 10) {
            bottomControls(store: store)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: hideCards)
    }

    private var compactStatusHeader: some View {
        HStack(spacing: 8) {
            Text(controller.settings.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
            if controller.attentionCount > 0 {
                Text("\(controller.attentionCount) blocked")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(.orange, in: Capsule())
                    .foregroundStyle(.black)
            }
            if controller.workingCount > 0 {
                Text("\(controller.workingCount) working")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.12), in: Capsule())
                    .foregroundStyle(.white.opacity(0.9))
            }
            Spacer()
        }
        .frame(maxWidth: 580)
    }

    private var trailingRail: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)

            VStack(spacing: 6) {
                if !controller.carouselAgents.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            isShowingCarousel.toggle()
                        }
                    } label: {
                        Image(systemName: isShowingCarousel ? "rectangle.stack.fill" : "rectangle.stack")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .foregroundStyle(isShowingCarousel ? .white : .white.opacity(0.75))
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Session Cards")
                    .accessibilityIdentifier("coordinator.driveMode.carouselToggle")
                }

                Button {
                    isShowingSpeechSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white.opacity(0.9))
                        .contentShape(Circle())
                }
                .accessibilityLabel("Speech Settings")
                .accessibilityIdentifier("coordinator.driveMode.speechSettings")

                Button(action: onExit) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white.opacity(0.9))
                        .contentShape(Circle())
                }
                .accessibilityLabel("Exit Drive Mode")
                .accessibilityIdentifier("coordinator.driveMode.exit")
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(Color.white.opacity(0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

            Spacer(minLength: 0)
        }
    }

    // MARK: - Top Bar

    private func topStrip(store: CoordinatorStore) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(controller.settings.displayName)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                if controller.attentionCount > 0 {
                    Text("\(controller.attentionCount) blocked")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.orange, in: Capsule())
                        .foregroundStyle(.black)
                }
                if controller.workingCount > 0 {
                    Text("\(controller.workingCount) working")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.white.opacity(0.12), in: Capsule())
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            Spacer()

            if !controller.carouselAgents.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        isShowingCarousel.toggle()
                    }
                } label: {
                    Image(systemName: isShowingCarousel ? "rectangle.stack.fill" : "rectangle.stack")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(
                            isShowingCarousel ? Color.white.opacity(0.24) : Color.white.opacity(0.14),
                            in: Circle())
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("Session Cards")
                .accessibilityIdentifier("coordinator.driveMode.carouselToggle")
            }

            Button {
                isShowingSpeechSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.14), in: Circle())
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("Speech Settings")
            .accessibilityIdentifier("coordinator.driveMode.speechSettings")

            Button {
                Task { await controller.store.stopHandsFreeAndSilence() }
                onExit()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.14), in: Circle())
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("Exit")
            .accessibilityIdentifier("coordinator.driveMode.exit")
        }
    }

    // MARK: - Pending Confirmation Banner

    @ViewBuilder
    private func pendingBanner(
        _ action: CoordinatorPendingAction,
        store: CoordinatorStore,
        availableHeight: CGFloat
    ) -> some View {
        let summaryMaxHeight = Self.pendingSummaryMaxHeight(for: availableHeight)
        let disambiguationMaxHeight = Self.pendingDisambiguationMaxHeight(for: availableHeight)
        VStack(spacing: 12) {
            if case .blockedApproval(_, _, _, _, _, _, let code, _, _) = action {
                Text("Code: \(code)")
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(.orange, in: Capsule())
            }
            let summaryText = Text(action.spokenSummary)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                summaryText

                ScrollView(.vertical, showsIndicators: true) {
                    summaryText
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: summaryMaxHeight)
            }
            .frame(maxHeight: summaryMaxHeight)

            switch action {
            case .blockedApproval, .taintedWrite:
                HStack(spacing: 14) {
                    Button {
                        Task { await store.cancelPendingAction() }
                    } label: {
                        Text("Cancel")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .accessibilityIdentifier("coordinator.driveMode.cancel")

                    Button {
                        Task { await store.confirmPendingAction() }
                    } label: {
                        Text("Confirm")
                            .font(.headline.weight(.bold))
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(.orange, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .foregroundStyle(.black)
                    }
                    .accessibilityIdentifier("coordinator.driveMode.confirm")
                }
            case .disambiguation(_, let candidates, _, _, _):
                VStack(spacing: 10) {
                    ViewThatFits(in: .vertical) {
                        disambiguationCandidateButtons(candidates)

                        ScrollView(.vertical, showsIndicators: true) {
                            disambiguationCandidateButtons(candidates)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: disambiguationMaxHeight)
                    }
                    .frame(maxHeight: disambiguationMaxHeight)

                    Button {
                        Task { await store.cancelPendingAction() }
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.orange.opacity(0.7), lineWidth: 1.5))
    }

    private func disambiguationCandidateButtons(_ candidates: [CoordinatorDisambiguationCandidate]) -> some View {
        VStack(spacing: 10) {
            ForEach(Array(candidates.enumerated()), id: \.element.agentID) { index, candidate in
                Button {
                    Task { await controller.selectDisambiguationCandidate(candidate) }
                } label: {
                    Text("\(index + 1). \(candidate.spokenLabel)")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white)
                }
            }
        }
    }

    // MARK: - Bottom Voice Controls

    private func bottomControls(store: CoordinatorStore) -> some View {
        CoordinatorDriveModeControlPill(
            store: store,
            displayName: controller.settings.displayName,
            activeCardAccent: activeCardAccent,
            reduceMotion: reduceMotion,
            onTapStatus: { Task { await handleOrbTap(store: store) } }
        )
    }

    // MARK: - Helpers

    private func handleOrbTap(store: CoordinatorStore) async {
        switch store.voiceState {
        case .speaking, .thinking, .executingTools:
            await store.bargeIn()
        case .listening:
            await store.stopListening()
        default:
            await store.startListening()
        }
    }

    private func updateIdleTimer(for phase: ScenePhase) {
        UIApplication.shared.isIdleTimerDisabled = CoordinatorDriveModePolicy.shouldDisableIdleTimer(
            isDriveModeActive: true,
            scenePhase: phase)
    }

    static func orbAccentColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: Color(red: 0.25, green: 0.56, blue: 0.96)
        case .listening: Color(red: 0.22, green: 0.78, blue: 0.98)
        case .transcribing, .thinking, .executingTools: Color(red: 0.46, green: 0.42, blue: 0.98)
        case .speaking: Color(red: 0.20, green: 0.84, blue: 0.58)
        case .awaitingConfirmation: .orange
        case .error: .red
        }
    }

    static func orbSecondaryColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: Color(red: 0.16, green: 0.34, blue: 0.78)
        case .listening: Color(red: 0.14, green: 0.48, blue: 0.94)
        case .transcribing, .thinking, .executingTools: Color(red: 0.76, green: 0.36, blue: 0.96)
        case .speaking: Color(red: 0.14, green: 0.62, blue: 0.88)
        case .awaitingConfirmation: Color(red: 0.96, green: 0.44, blue: 0.16)
        case .error: Color(red: 0.72, green: 0.12, blue: 0.20)
        }
    }

    static func activeAudioLevel(
        for state: CoordinatorStore.VoiceState,
        input: Double,
        output: Double
    ) -> Double {
        switch state {
        case .listening: min(1.0, max(0.0, input))
        case .speaking: min(1.0, max(0.0, output))
        default: 0
        }
    }

    static func cardAccentColor(
        for agent: ConsoleAgent,
        highlight: CoordinatorSessionCardHighlight?,
        idleFallback: Color
    ) -> Color {
        if agent.agent.status == .blocked || agent.agent.status == .error || highlight?.tone == .urgent {
            return Color(AgentStatusPalette.redInk)
        }
        switch highlight?.tone {
        case .warning: return Color(AgentStatusPalette.yellowInk)
        case .success: return Color(AgentStatusPalette.greenInk)
        case .urgent: return Color(AgentStatusPalette.redInk)
        case .info, .none:
            switch agent.agent.status {
            case .working: return Color(AgentStatusPalette.yellowInk)
            case .done: return Color(AgentStatusPalette.greenInk)
            case .idle: return Color(AgentStatusPalette.mutedInk)
            default: return idleFallback
            }
        }
    }

    static func orbCaption(for state: CoordinatorStore.VoiceState, activity: String?) -> String {
        switch state {
        case .idle: String(localized: "Ask Kev")
        case .listening: String(localized: "Listening")
        case .transcribing: String(localized: "Transcribing")
        case .thinking: String(localized: "Thinking")
        case .executingTools:
            activity.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Checking")
        case .speaking: String(localized: "Speak to interrupt")
        case .awaitingConfirmation: String(localized: "Confirm Action")
        case .error: String(localized: "Voice Error")
        }
    }
}

// MARK: - Floating Live User Caption Pill

/// Displays the live italic speech-to-text transcript right above the bottom
/// control pill, keeping what Kev hears instantly visible without cluttering
/// the assistant reply stream.
private struct CoordinatorDriveModeLiveCaptionPill: View {
    let store: CoordinatorStore
    let reduceMotion: Bool
    let maxHeight: CGFloat

    private static let bottomAnchorID = "driveMode.liveCaption.bottom"

    private var liveSpeech: String {
        store.liveCaption.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pendingUserEcho: String? {
        guard liveSpeech.isEmpty,
            store.voiceState == .thinking || store.voiceState == .executingTools || store.voiceState == .transcribing
        else { return nil }
        return store.messages.last(where: { $0.role == .user })?.text
    }

    private var displayedText: String? {
        if !liveSpeech.isEmpty { return liveSpeech }
        return pendingUserEcho
    }

    var body: some View {
        Group {
            if let text = displayedText, !text.isEmpty {
                let innerMaxHeight = max(24, maxHeight - 22)
                ViewThatFits(in: .vertical) {
                    captionText(text)
                        .fixedSize(horizontal: false, vertical: true)

                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: 0) {
                                captionText(text)
                                    .fixedSize(horizontal: false, vertical: true)
                                Color.clear
                                    .frame(height: 1)
                                    .id(Self.bottomAnchorID)
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .defaultScrollAnchor(.bottom)
                        .frame(height: innerMaxHeight)
                        .onAppear {
                            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                        }
                        .onChange(of: text) { _, _ in
                            if reduceMotion {
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            } else {
                                withAnimation(.easeOut(duration: 0.12)) {
                                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(
                    Color(white: 0.13),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                .frame(maxWidth: 520)
                .frame(maxHeight: maxHeight)
                .clipped()
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: displayedText != nil)
    }

    private func captionText(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.italic())
            .foregroundStyle(.white.opacity(liveSpeech.isEmpty ? 0.62 : 0.92))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Glowing Control Pill (isolated from transcript invalidation)

/// Single Gemini-Live-inspired control capsule with an ambient bottom-edge
/// aurora keyed to voice state and audio level. Runs in a lightweight local
/// TimelineView so 24Hz metering never invalidates the transcript view.
private struct CoordinatorDriveModeControlPill: View {
    let store: CoordinatorStore
    let displayName: String
    let activeCardAccent: Color?
    let reduceMotion: Bool
    let onTapStatus: () -> Void

    @State private var isStopped = false

    var body: some View {
        let state = store.voiceState
        let isMicLive = store.isHandsFreeActive || state == .listening
        let isSpeaking = state == .speaking || store.activeSpokenSegmentIndex != nil
        let isBusy = store.isPreparingVoice || state == .thinking || state == .executingTools || state == .transcribing
        let primary = CoordinatorDriveModeView.orbAccentColor(for: state)
        let secondary = CoordinatorDriveModeView.orbSecondaryColor(for: state)
        let caption = store.isPreparingVoice
            ? String(localized: "Loading voice…")
            : (state == .idle ? String(localized: "Ask \(displayName)") : CoordinatorDriveModeView.orbCaption(for: state, activity: store.toolActivity))
        let level = CoordinatorDriveModeView.activeAudioLevel(
            for: state,
            input: store.inputAudioLevel,
            output: store.outputAudioLevel)
        let shouldAnimate = !reduceMotion && (state != .idle || store.isHandsFreeActive)

        HStack(spacing: 8) {
            if isSpeaking {
                Button {
                    Task { await store.skipToEndOfSpeech() }
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 40, height: 40)
                        .foregroundStyle(.white.opacity(0.92))
                        .background(Color.white.opacity(0.10), in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("Skip to End")
                .accessibilityIdentifier("coordinator.driveMode.skipToEnd")
                .transition(.scale.combined(with: .opacity))
            }

            Button(action: onTapStatus) {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white.opacity(0.85))
                    } else if state == .awaitingConfirmation {
                        Image(systemName: "hand.raised.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    } else if state == .error {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    Text(caption)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white.opacity(state == .idle ? 0.72 : 0.94))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(caption)
            .accessibilityIdentifier("coordinator.driveMode.orb")

            Button {
                Task {
                    if isMicLive {
                        await store.stopHandsFree()
                    } else {
                        await store.startHandsFree()
                    }
                }
            } label: {
                Image(systemName: isMicLive ? "mic.fill" : "mic.slash.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 42, height: 42)
                    .foregroundStyle(isMicLive ? .white : .orange)
                    .background(
                        isMicLive ? Color.white.opacity(0.08) : Color.orange.opacity(0.24),
                        in: Circle())
                    .overlay(
                        Circle().strokeBorder(
                            isMicLive ? Color.clear : Color.orange.opacity(0.55),
                            lineWidth: 1))
                    .contentShape(Circle())
            }
            .accessibilityLabel(isMicLive ? "Mute Microphone" : "Unmute Microphone")
            .accessibilityIdentifier("coordinator.driveMode.mute")

            Button {
                if isStopped {
                    isStopped = false
                    Task { await store.startHandsFree() }
                } else {
                    isStopped = true
                    Task { await store.stopAll() }
                }
            } label: {
                Image(systemName: isStopped ? "play.fill" : "stop.fill")
                    .font(.caption.weight(.bold))
                    .frame(width: 42, height: 42)
                    .foregroundStyle(.white)
                    .background(
                        isStopped ? Color.green.opacity(0.32) : Color.red.opacity(0.28),
                        in: Circle())
                    .overlay(
                        Circle().strokeBorder(
                            isStopped ? Color.green.opacity(0.58) : Color.red.opacity(0.52),
                            lineWidth: 1))
                    .contentShape(Circle())
            }
            .accessibilityLabel(isStopped ? "Resume Listening" : "Stop Everything")
            .accessibilityIdentifier("coordinator.driveMode.stop")
        }
        .onChange(of: isMicLive || isSpeaking || isBusy) { _, active in
            if active, isStopped {
                isStopped = false
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            CoordinatorDriveModePillAura(
                primary: primary,
                secondary: secondary,
                resonance: activeCardAccent,
                energy: level,
                isActive: state != .idle || store.isHandsFreeActive,
                shouldAnimate: shouldAnimate
            )
        }
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.20),
                            primary.opacity(state == .idle ? 0.25 : 0.65),
                        ],
                        startPoint: .top,
                        endPoint: .bottom),
                    lineWidth: 1))
        .shadow(
            color: primary.opacity(shouldAnimate ? (0.30 + level * 0.28) : 0.14),
            radius: shouldAnimate ? (18 + level * 10) : 10,
            x: 0,
            y: 4)
        .frame(maxWidth: 460)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82), value: isSpeaking)
    }
}

/// GPU-native glowing aurora clipped to the bottom control capsule.
private struct CoordinatorDriveModePillAura: View {
    let primary: Color
    let secondary: Color
    let resonance: Color?
    let energy: Double
    let isActive: Bool
    let shouldAnimate: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !shouldAnimate)) { context in
            let t = shouldAnimate ? context.date.timeIntervalSinceReferenceDate : 0.0
            Canvas { ctx, size in
                ctx.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .color(Color(red: 0.08, green: 0.09, blue: 0.12)))

                let drift = 0.5 + 0.24 * sin(t * 1.1)
                let baseAlpha = isActive ? (0.45 + energy * 0.35) : 0.20
                let leftCenter = CGPoint(x: size.width * drift, y: size.height * 1.18)
                let leftR = max(size.width * 0.52, size.height * 1.9) * (1.0 + energy * 0.18)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: leftCenter.x - leftR, y: leftCenter.y - leftR, width: leftR * 2, height: leftR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [
                            primary.opacity(baseAlpha),
                            secondary.opacity(baseAlpha * 0.55),
                            .clear,
                        ]),
                        center: leftCenter,
                        startRadius: 2,
                        endRadius: leftR))

                let rightColor = resonance ?? secondary
                let rightCenter = CGPoint(x: size.width * (0.78 - 0.18 * cos(t * 0.85)), y: size.height * 1.24)
                let rightR = max(size.width * 0.44, size.height * 1.7)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: rightCenter.x - rightR, y: rightCenter.y - rightR, width: rightR * 2, height: rightR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [
                            rightColor.opacity(baseAlpha * 0.85),
                            .clear,
                        ]),
                        center: rightCenter,
                        startRadius: 2,
                        endRadius: rightR))
            }
        }
    }
}

// MARK: - Isolated Speech-Following Transcript View

/// Renders the live transcript completely isolated from 30Hz audio meter ticks.
/// While Kev is speaking, displays sentences in order with word-by-word karaoke
/// highlighting and smoothly scrolls to keep the currently spoken sentence centered.
private struct CoordinatorDriveModeTranscriptView: View {
    let store: CoordinatorStore
    let accentColor: Color
    let reduceMotion: Bool

    @State private var cachedMarkdownText = ""
    @State private var cachedMarkdownBlocks: [ChatMarkdownBlock] = []
    @State private var showSpeechMode = false
    @State private var collapseTask: Task<Void, Never>?

    private var latestAssistant: String? {
        store.messages.last(where: { $0.role == .assistant })?.text
    }

    private var liveSpeech: String {
        store.liveCaption.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isFollowingSpeech: Bool {
        !store.spokenSegments.isEmpty
            && (store.voiceState == .speaking || store.activeSpokenSegmentIndex != nil)
    }

    var body: some View {
        VStack(spacing: 8) {
            if let errorMessage = store.errorMessage {
                Text(errorMessage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        if showSpeechMode && !store.spokenSegments.isEmpty {
                            let activeIndex = store.activeSpokenSegmentIndex ?? store.spokenSegments.first?.id ?? 0
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(store.spokenSegments) { segment in
                                    Group {
                                        if segment.id == activeIndex {
                                            CoordinatorHighlightedSpeechSegment(
                                                text: segment.text,
                                                startedAt: store.activeSpokenSegmentStartedAt ?? Date(),
                                                duration: store.activeSpokenSegmentDuration,
                                                accentColor: accentColor,
                                                reduceMotion: reduceMotion
                                            )
                                        } else {
                                            let alreadySpoken = segment.id < activeIndex
                                            Text(segment.text)
                                                .font(.title3.weight(.regular))
                                                .foregroundStyle(.white.opacity(alreadySpoken ? 0.92 : 0.30))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        Task { await store.seekToSpokenSegment(id: segment.id) }
                                    }
                                    .id("driveMode.seg.\(segment.id)")
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityHint("Tap to jump speech here")
                                }
                            }
                            .padding(.vertical, 6)
                            .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
                        } else if let latestAssistant, !latestAssistant.isEmpty {
                            ChatMarkdownView(blocks: cachedMarkdownBlocks)
                                .environment(\.chatTextPercent, 106)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .transition(.opacity)
                        } else if liveSpeech.isEmpty && store.errorMessage == nil {
                            Text(store.isHandsFreeActive ? "Start talking anytime." : "Mic muted. Tap Unmute to talk.")
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.45))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 12)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("driveMode.transcript.bottom")
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear {
                    refreshMarkdownCache(for: latestAssistant)
                    showSpeechMode = isFollowingSpeech
                }
                .onChange(of: isFollowingSpeech) { _, active in
                    collapseTask?.cancel()
                    if active {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            showSpeechMode = true
                        }
                    } else {
                        // Brief hold so the final spoken sentence settles before smoothly
                        // collapsing into the compact Markdown summary view.
                        collapseTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            guard !Task.isCancelled else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) {
                                showSpeechMode = false
                            }
                        }
                    }
                }
                .onChange(of: latestAssistant) { _, updated in
                    refreshMarkdownCache(for: updated)
                    // Only auto-scroll to bottom when NOT following active speech segments.
                    if !isFollowingSpeech {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            proxy.scrollTo("driveMode.transcript.bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: store.activeSpokenSegmentIndex) { _, activeIndex in
                    guard let activeIndex else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                        proxy.scrollTo("driveMode.seg.\(activeIndex)", anchor: .center)
                    }
                }
            }
        }
    }

    private func refreshMarkdownCache(for text: String?) {
        let next = text ?? ""
        guard next != cachedMarkdownText else { return }
        cachedMarkdownText = next
        cachedMarkdownBlocks = next.isEmpty ? [] : ChatMarkdown.blocks(from: next)
    }
}

/// Highlights the currently spoken sentence word-by-word in sync with its
/// scheduled audio buffer duration, using a lightweight 15fps local timeline
/// scoped ONLY to this single active sentence.
private struct CoordinatorHighlightedSpeechSegment: View {
    let text: String
    let startedAt: Date
    let duration: TimeInterval
    let accentColor: Color
    let reduceMotion: Bool

    private let tokens: [String]
    private let cumulativeWeights: [Double]

    init(
        text: String,
        startedAt: Date,
        duration: TimeInterval,
        accentColor: Color,
        reduceMotion: Bool
    ) {
        self.text = text
        self.startedAt = startedAt
        self.duration = max(0.25, duration)
        self.accentColor = accentColor
        self.reduceMotion = reduceMotion

        let split = Self.tokenize(text)
        self.tokens = split
        var weights: [Double] = []
        weights.reserveCapacity(split.count)
        var running = 0.0
        for token in split {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let w = trimmed.isEmpty ? 0.2 : Double(max(2, trimmed.count))
            running += w
            weights.append(running)
        }
        let total = max(1.0, running)
        self.cumulativeWeights = weights.map { $0 / total }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: reduceMotion)) { context in
            let progress: Double = reduceMotion
                ? 1.0
                : min(1.0, max(0.0, context.date.timeIntervalSince(startedAt)) / duration)
            Text(attributedLine(progress: progress))
                .font(.title3.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attributedLine(progress: Double) -> AttributedString {
        guard !tokens.isEmpty else { return AttributedString(text) }
        let activeIdx = cumulativeWeights.firstIndex(where: { $0 >= progress }) ?? (tokens.count - 1)
        var result = AttributedString()
        for (idx, token) in tokens.enumerated() {
            var part = AttributedString(token)
            if idx < activeIdx {
                part.foregroundColor = .white.opacity(0.95)
            } else if idx == activeIdx {
                part.foregroundColor = .white
                part.backgroundColor = accentColor.opacity(0.28)
            } else {
                part.foregroundColor = .white.opacity(0.42)
            }
            result.append(part)
        }
        return result
    }

    private static func tokenize(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for ch in text {
            if ch.isWhitespace {
                current.append(ch)
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

// MARK: - Quick Speech Settings Sheet

private struct CoordinatorQuickSpeechSettingsSheet: View {
    @Bindable var settings: CoordinatorSettings
    let controller: CoordinatorController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Voice & Speech") {
                    Picker("Voice Replies", selection: $settings.ttsMode) {
                        Text("On-Device Kokoro").tag(CoordinatorTTSMode.onDeviceKokoro)
                        Text("On-Device PocketTTS").tag(CoordinatorTTSMode.onDevicePocketTTS)
                        Text("Remote TTS").tag(CoordinatorTTSMode.studioTTSPreferred)
                        Text("System Speech").tag(CoordinatorTTSMode.onDeviceSpeech)
                    }
                    .onChange(of: settings.ttsMode) { _, _ in
                        controller.store.prewarmTTS()
                    }

                    if settings.ttsMode == .onDevicePocketTTS {
                        Picker("Voice", selection: $settings.ttsVoice) {
                            ForEach(PocketTTSCoreMLProvider.curatedVoices) { voice in
                                Text(voice.label).tag(voice.id)
                            }
                        }
                        .onChange(of: settings.ttsVoice) { _, newVoice in
                            controller.store.prewarmTTS(voice: newVoice)
                        }

                        if controller.store.isPreparingVoice {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading PocketTTS model…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        switch controller.pocketTTSState {
                        case .notDownloaded:
                            Button("Download PocketTTS Model") {
                                controller.downloadPocketTTSModel()
                            }
                        case .downloading:
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Downloading PocketTTS…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Cancel", role: .cancel) {
                                    controller.cancelPocketTTSDownload()
                                }
                                .font(.footnote)
                            }
                        case .ready(let byteCount):
                            HStack {
                                Text("Ready (\(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    Task { await controller.removePocketTTSModel() }
                                }
                                .font(.footnote)
                            }
                        case .failed(let message):
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                Button("Retry Download") {
                                    controller.downloadPocketTTSModel()
                                }
                                .font(.footnote)
                            }
                        }
                    } else if settings.ttsMode == .onDeviceKokoro {
                        Picker("Voice", selection: $settings.ttsVoice) {
                            ForEach(KokoroCoreMLTTSProvider.curatedVoices) { voice in
                                Text(voice.label).tag(voice.id)
                            }
                            if !KokoroCoreMLTTSProvider.curatedVoices.contains(where: { $0.id == settings.ttsVoice }),
                                !settings.ttsVoice.isEmpty
                            {
                                Text(settings.ttsVoice).tag(settings.ttsVoice)
                            }
                        }
                        .onChange(of: settings.ttsVoice) { _, newVoice in
                            controller.store.prewarmTTS(voice: newVoice)
                        }

                        if controller.store.isPreparingVoice {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading voice model…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Speech Speed")
                            Spacer()
                            Text(String(format: "%.2fx", settings.ttsSpeed))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.ttsSpeed, in: 0.5...2.0, step: 0.05)
                            .accessibilityIdentifier("coordinator.driveMode.ttsSpeed")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Pause Before Sending")
                            Spacer()
                            Text(String(format: "%.2fs", settings.vadSilenceSeconds))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.vadSilenceSeconds, in: 0.25...5.0, step: 0.05)
                            .accessibilityIdentifier("coordinator.driveMode.vadSilence")
                            .onChange(of: settings.vadSilenceSeconds) { _, newSeconds in
                                controller.store.updateVADSilenceDuration(newSeconds)
                            }
                    }
                }

                Section("Audio & Listening") {
                    Picker("Speech-to-Text", selection: $settings.sttMode) {
                        Text("On Device").tag(CoordinatorSTTMode.onDevicePreferred)
                        Text("Remote STT").tag(CoordinatorSTTMode.studioASR)
                    }

                    Toggle("Use Connected Bluetooth Device", isOn: $settings.useCarHandsFreeHFP)
                    Toggle("Proactive Alerts in Drive Mode", isOn: $settings.proactiveAlertsInDriveMode)
                    if let timings = controller.store.lastTurnTimings, !timings.summaryLine.isEmpty {
                        LabeledContent("Last Reply Timing") {
                            Text(timings.summaryLine)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                CoordinatorDriveModeCardSettingsSection()

                Section {
                    NavigationLink {
                        CoordinatorSettingsView(settings: settings, controller: controller, isSheet: false)
                    } label: {
                        Label("All Coordinator Settings", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("coordinator.driveMode.allSettings")
                }
            }
            .navigationTitle("Speech Settings")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await controller.refreshPocketTTSStatus()
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Startup Recap Header

/// Glanceable Gemini-Live-inspired overview shown at the top of Kev when no
/// specific session is scoped. Summarizes live fleet counts and highlights the
/// top sessions in sync with the auto-cycling carousel underneath.
private struct CoordinatorDriveModeRecapCard: View {
    let controller: CoordinatorController
    let store: CoordinatorStore
    let focusedAgentID: ConsoleAgent.ID?
    let reduceMotion: Bool
    let onSelectAgent: (ConsoleAgent.ID) -> Void
    let onBriefMe: () -> Void

    private var allAgents: [ConsoleAgent] {
        controller.carouselAgents
    }

    private var pulseSummary: String {
        let agents = controller.carouselAgents
        let blocked = controller.attentionCount
        let working = controller.workingCount
        let idle = max(0, agents.count - blocked - working)

        var parts: [String] = []
        if blocked > 0 { parts.append("\(blocked) need you") }
        if working > 0 { parts.append("\(working) working") }
        if parts.isEmpty, idle > 0 {
            parts.append(idle == 1 ? "1 idle session" : "\(idle) idle sessions")
        } else if idle > 0 {
            parts.append("\(idle) idle")
        }
        return parts.joined(separator: " · ")
    }

    private var headlineText: String {
        if controller.attentionCount > 0 {
            return String(localized: "Needs attention")
        } else if controller.workingCount > 0 {
            return String(localized: "Active right now")
        } else {
            return String(localized: "Session recap")
        }
    }

    private func rowSnippet(for agent: ConsoleAgent) -> String {
        if let highlight = store.sessionCardHighlights[agent.id]?.headline, !highlight.isEmpty {
            return highlight
        }
        if let preview = controller.lastMessagePreview(for: agent)?.text, !preview.isEmpty {
            return preview.replacingOccurrences(of: "\n", with: " ")
        }
        if let repo = agent.repositoryCheckout?.repoName, !repo.isEmpty {
            return repo
        }
        return controller.hostName(for: agent.hostID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headlineText)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    if !pulseSummary.isEmpty {
                        Text(pulseSummary)
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.60))
                    }
                }
                Spacer(minLength: 8)
                Button(action: onBriefMe) {
                    Label("Recap", systemImage: "waveform")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("coordinator.driveMode.recapButton")
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(allAgents, id: \.id) { agent in
                            let isFocused = agent.id == focusedAgentID
                            let accent = CoordinatorDriveModeView.cardAccentColor(
                                for: agent,
                                highlight: store.sessionCardHighlights[agent.id],
                                idleFallback: Color(AgentStatusPalette.mutedInk))
                            Button {
                                onSelectAgent(agent.id)
                            } label: {
                                HStack(spacing: 8) {
                                    AgentStatusAvatar(
                                        mark: AgentKindMark(kind: agent.agent.kind),
                                        status: agent.agent.status,
                                        diameter: 20)
                                    Text(agent.agent.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white.opacity(isFocused ? 1.0 : 0.80))
                                        .lineLimit(1)
                                    Text(rowSnippet(for: agent))
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(isFocused ? 0.72 : 0.48))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    isFocused ? accent.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(
                                            isFocused ? accent.opacity(0.32) : Color.clear,
                                            lineWidth: 1))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(agent.id)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isFocused)
                        }
                    }
                }
                .frame(minHeight: 72, maxHeight: 112)
                .scrollBounceBehavior(.basedOnSize)
                .onAppear {
                    if let focusedAgentID {
                        proxy.scrollTo(focusedAgentID, anchor: .center)
                    }
                }
                .onChange(of: focusedAgentID) { _, nextID in
                    guard let nextID else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        proxy.scrollTo(nextID, anchor: .center)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 580, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }
}

// MARK: - Car Mode Visual Session Queue Carousel

private struct CoordinatorDriveModeSessionCarousel: View {
    let controller: CoordinatorController
    let store: CoordinatorStore
    let reduceMotion: Bool
    let initialFocusID: ConsoleAgent.ID?
    let autoCycleEnabled: Bool
    let onUserInteracted: () -> Void
    let onOpenAgent: (ConsoleAgent.ID) -> Void
    let onActiveAgentChanged: (ConsoleAgent.ID, Color) -> Void

    @State private var scrolledID: ConsoleAgent.ID?
    @State private var isProgrammaticScroll = false

    private var agents: [ConsoleAgent] {
        controller.carouselAgents
    }

    private var cycleCandidates: [ConsoleAgent] {
        let active = agents.filter {
            $0.agent.status == .blocked || $0.agent.status == .error || $0.agent.status == .working
        }
        return active.count >= 2 ? active : agents
    }

    private func cardAccent(for agent: ConsoleAgent) -> Color {
        CoordinatorDriveModeView.cardAccentColor(
            for: agent,
            highlight: store.sessionCardHighlights[agent.id],
            idleFallback: Color(AgentStatusPalette.mutedInk))
    }

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 12) {
                    ForEach(agents, id: \.id) { agent in
                        let queueItem = controller.actionQueueItem(for: agent.id)
                        let highlight = store.sessionCardHighlights[agent.id]
                        let preview = controller.lastMessagePreview(for: agent)
                        let hasStagedDraft = controller.hasStagedDraft(for: agent.id)
                        let isActive = (scrolledID ?? agents.first?.id) == agent.id
                        CoordinatorDriveModeSessionCard(
                            agent: agent,
                            hostName: controller.hostName(for: agent.hostID),
                            preview: preview,
                            hasStagedDraft: hasStagedDraft,
                            queueItem: queueItem,
                            highlight: highlight,
                            isActive: isActive,
                            reduceMotion: reduceMotion,
                            onPerformChoice: { choice in
                                Task { _ = await controller.performActionQueueChoice(agentID: agent.id, choice: choice) }
                            },
                            onAskKev: {
                                let prompt = briefMePrompt(for: agent)
                                Task { await store.sendUserText(prompt, fromVoice: false) }
                            },
                            onOpen: {
                                onOpenAgent(agent.id)
                            }
                        )
                        .containerRelativeFrame(.horizontal, count: 1, spacing: 14)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            let isCenter = phase.isIdentity
                            let scale = isCenter ? 1.0 : (reduceMotion ? 1.0 : 0.90)
                            let alpha = isCenter ? 1.0 : (reduceMotion ? 0.82 : 0.62)
                            let lift = (isCenter || reduceMotion) ? 0.0 : 7.0
                            let tilt = reduceMotion ? 0.0 : (phase.value * -9.0)
                            return content
                                .scaleEffect(scale)
                                .opacity(alpha)
                                .offset(y: lift)
                                .rotation3DEffect(
                                    .degrees(tilt),
                                    axis: (x: 0, y: 1, z: 0),
                                    perspective: 0.45)
                        }
                        .id(agent.id)
                        .task(id: agent.agent.status == .blocked ? agent.id : nil) {
                            guard agent.agent.status == .blocked else { return }
                            await controller.enrichActionQueueItem(agentID: agent.id)
                        }
                    }
                }
                .padding(.vertical, 6)
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, agents.count > 1 ? 14 : 2, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $scrolledID)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: 164)
            .simultaneousGesture(
                DragGesture(minimumDistance: 8).onChanged { _ in
                    onUserInteracted()
                }
            )

            if agents.count > 8 {
                let activeIndex = agents.firstIndex(where: { $0.id == (scrolledID ?? agents.first?.id) }) ?? 0
                let activeAgent = agents[activeIndex]
                HStack(spacing: 6) {
                    Circle()
                        .fill(cardAccent(for: activeAgent))
                        .frame(width: 6, height: 6)
                    Text("\(activeIndex + 1) / \(agents.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.08), in: Capsule())
            } else if agents.count > 1 {
                HStack(spacing: 6) {
                    ForEach(agents, id: \.id) { agent in
                        let isSelected = (scrolledID ?? agents.first?.id) == agent.id
                        let isUrgent = agent.agent.status == .blocked || agent.agent.status == .error
                        let dotColor = cardAccent(for: agent)
                        Capsule()
                            .fill(
                                isSelected
                                    ? dotColor
                                    : (isUrgent ? Color.red.opacity(0.55) : Color.white.opacity(0.24))
                            )
                            .frame(width: isSelected ? 22 : 6, height: 6)
                            .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.72), value: isSelected)
                    }
                }
            }
        }
        .frame(maxWidth: 580)
        .onAppear {
            if scrolledID == nil {
                scrolledID = agents.first { $0.id == initialFocusID }?.id ?? agents.first?.id
            }
            if let active = agents.first(where: { $0.id == (scrolledID ?? agents.first?.id) }) {
                onActiveAgentChanged(active.id, cardAccent(for: active))
            }
        }
        .onChange(of: scrolledID) { oldID, newID in
            guard let newID, newID != oldID,
                let active = agents.first(where: { $0.id == newID })
            else { return }
            if !isProgrammaticScroll {
                let isUrgent = active.agent.status == .blocked || active.agent.status == .error
                UIImpactFeedbackGenerator(style: isUrgent ? .medium : .soft).impactOccurred()
            }
            onActiveAgentChanged(active.id, cardAccent(for: active))
        }
        .onChange(of: store.carouselCommand?.nonce) { _, _ in
            guard let command = store.carouselCommand,
                let targetID = resolveCarouselTarget(for: command),
                targetID != scrolledID
            else { return }
            isProgrammaticScroll = true
            withAnimation(reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78)) {
                scrolledID = targetID
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                isProgrammaticScroll = false
            }
        }
        .task(id: "\(autoCycleEnabled)-\(cycleCandidates.count)-\(reduceMotion)") {
            guard autoCycleEnabled, !reduceMotion, cycleCandidates.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4.5))
                guard !Task.isCancelled else { return }
                let pool = cycleCandidates
                guard pool.count > 1 else { return }
                let currentIdx = pool.firstIndex(where: { $0.id == scrolledID }) ?? -1
                let nextID = pool[(currentIdx + 1) % pool.count].id
                isProgrammaticScroll = true
                withAnimation(.spring(response: 0.55, dampingFraction: 0.84)) {
                    scrolledID = nextID
                }
                try? await Task.sleep(for: .milliseconds(600))
                isProgrammaticScroll = false
            }
        }
    }

    private func briefMePrompt(for agent: ConsoleAgent) -> String {
        let title = agent.agent.displayName
        var context: [String] = []
        if let repo = agent.repositoryCheckout?.repoName, !repo.isEmpty {
            context.append(repo)
        }
        if let workspace = agent.workspaceLabel, !workspace.isEmpty,
            workspace != agent.repositoryCheckout?.repoName
        {
            context.append(workspace)
        }
        context.append(controller.hostName(for: agent.hostID))
        if let sessionID = agent.agent.agentSession?.value, !sessionID.isEmpty {
            context.append("session \(sessionID)")
        } else if !agent.id.paneID.isEmpty {
            context.append("pane \(agent.id.paneID)")
        }
        return "Brief me on \(title) (\(context.joined(separator: " · ")))"
    }

    private func resolveCarouselTarget(for command: CoordinatorCarouselCommand) -> ConsoleAgent.ID? {
        guard !agents.isEmpty else { return nil }
        let currentIdx = agents.firstIndex(where: { $0.id == scrolledID }) ?? 0
        switch command.action {
        case .next:
            return agents[(currentIdx + 1) % agents.count].id
        case .previous:
            return agents[(currentIdx - 1 + agents.count) % agents.count].id
        case .focusAgent(let id):
            return agents.contains(where: { $0.id == id }) ? id : nil
        case .showUrgent:
            if let urgent = agents.first(where: { $0.agent.status == .blocked || $0.agent.status == .error }) {
                return urgent.id
            }
            return agents.first?.id
        }
    }
}

private struct CoordinatorDriveModeCardSettingsSection: View {
    @AppStorage(AgentListMessagePreference.key) private var showLastMessage = AgentListMessagePreference.defaultValue
    @AppStorage(AgentDisplayDensity.key) private var densityRaw = AgentDisplayDensity.defaultValue.rawValue

    var body: some View {
        Section {
            Toggle("Show Last Message", isOn: $showLastMessage)
                .accessibilityIdentifier("coordinator.driveMode.showLastMessage")
            Picker("Card Density", selection: $densityRaw) {
                ForEach(AgentDisplayDensity.allCases, id: \.rawValue) { density in
                    Text(density.title).tag(density.rawValue)
                }
            }
            .accessibilityIdentifier("coordinator.driveMode.cardDensity")
        } header: {
            Text("Session Cards")
        } footer: {
            Text("Shared with the Agents list.")
        }
    }
}

private struct CoordinatorDriveModeSessionCard: View {
    let agent: ConsoleAgent
    let hostName: String
    let preview: (text: String, activityAt: Date?)?
    let hasStagedDraft: Bool
    let queueItem: ActionQueueItem?
    let highlight: CoordinatorSessionCardHighlight?
    let isActive: Bool
    let reduceMotion: Bool
    let onPerformChoice: (ActionQueueChoice) -> Void
    let onAskKev: () -> Void
    let onOpen: () -> Void

    @AppStorage(AgentListMessagePreference.key) private var showLastMessage = AgentListMessagePreference.defaultValue
    @AppStorage(AgentDisplayDensity.key) private var densityRaw = AgentDisplayDensity.defaultValue.rawValue
    @State private var cachedMarkdownText = ""
    @State private var cachedMarkdownBlocks: [ChatMarkdownBlock] = []
    @State private var optimisticChoiceID: String?
    @State private var animateBars = false

    private var isCompactDensity: Bool {
        AgentDisplayDensity(rawValue: densityRaw) == .compact
    }

    private var isUrgent: Bool {
        agent.agent.status == .blocked
            || agent.agent.status == .error
            || highlight?.tone == .urgent
    }

    private var harnessBadge: String {
        CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind).uppercased()
    }

    private var locationSubtitle: String {
        var parts: [String] = []
        if let repo = agent.repositoryCheckout?.repoName, !repo.isEmpty {
            parts.append(repo)
        }
        if let workspace = agent.workspaceLabel, !workspace.isEmpty, workspace != agent.repositoryCheckout?.repoName {
            parts.append(workspace)
        }
        let place = parts.joined(separator: " / ")
        if !place.isEmpty {
            return "\(place) · \(hostName)"
        }
        return hostName
    }

    private var cardAccent: Color {
        CoordinatorDriveModeView.cardAccentColor(
            for: agent,
            highlight: highlight,
            idleFallback: .white.opacity(0.6))
    }

    private var statusLabel: String {
        switch agent.agent.status {
        case .blocked: String(localized: "Needs You")
        case .error: String(localized: "Error")
        case .working: String(localized: "Working")
        case .done: String(localized: "Done")
        case .idle: String(localized: "Idle")
        default: String(localized: "Live")
        }
    }

    private var bodyPreviewText: String? {
        if let highlight, !highlight.headline.isEmpty {
            return highlight.headline
        }
        if let queueItem, !queueItem.summaryText.isEmpty {
            return queueItem.summaryText
        }
        if showLastMessage, let text = preview?.text, !text.isEmpty {
            return text
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompactDensity ? 7 : 10) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: isCompactDensity ? 7 : 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            AgentStatusAvatar(
                                mark: AgentKindMark(kind: agent.agent.kind),
                                status: agent.agent.status,
                                diameter: 26)
                            Text(agent.agent.displayName)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(harnessBadge)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(.white.opacity(0.85))
                                .fixedSize()
                            Spacer(minLength: 4)
                            if agent.agent.status.displayTitle != nil {
                                AgentStatusBadge(status: agent.agent.status, isCompact: true)
                                    .fixedSize()
                            } else {
                                Text(statusLabel)
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(cardAccent.opacity(isUrgent ? 0.92 : 0.24), in: Capsule())
                                    .foregroundStyle(isUrgent ? .white : cardAccent)
                                    .fixedSize()
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.45))
                        }

                        HStack(spacing: 6) {
                            Text(locationSubtitle)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                            if hasStagedDraft {
                                Text("Draft staged")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.orange.opacity(0.24), in: Capsule())
                                    .foregroundStyle(.orange)
                                    .fixedSize()
                            }
                            Spacer(minLength: 4)
                            if let activityAt = preview?.activityAt {
                                Text(activityAt, style: .relative)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.5))
                                    .fixedSize()
                            }
                        }
                    }

                    if let bodyPreviewText {
                        Text(bodyPreviewText)
                            .font(.footnote.weight(isUrgent ? .semibold : .regular))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(isCompactDensity ? 2 : 3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(agent.agent.displayName)")
            .accessibilityHint("Opens the session to inspect context and respond")
            .accessibilityIdentifier("coordinator.driveMode.card.open.\(agent.id.paneID)")

            if let metrics = highlight?.metrics, !metrics.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(metrics) { metric in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(metric.label.uppercased())
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.55))
                                Text(metric.value)
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                if let progress = metric.progress {
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(.white.opacity(0.14))
                                            Capsule()
                                                .fill(Self.metricColor(metric.tone, fallback: cardAccent))
                                                .frame(width: max(4, geo.size.width * (animateBars || reduceMotion ? progress : 0.04)))
                                                .animation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.78), value: animateBars)
                                        }
                                    }
                                    .frame(width: 64, height: 4)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }

            if !cachedMarkdownBlocks.isEmpty {
                ChatMarkdownView(blocks: cachedMarkdownBlocks)
                    .environment(\.chatTextPercent, 90)
                    .frame(maxHeight: 110, alignment: .topLeading)
                    .clipped()
            }

            if let queueItem, !queueItem.primaryInlineChoices.isEmpty {
                HStack(spacing: 8) {
                    ForEach(queueItem.primaryInlineChoices) { choice in
                        let isOptimistic = optimisticChoiceID == choice.id
                        Button {
                            // 0ms optimistic visual confirmation while SSH key delivery runs async.
                            withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72)) {
                                optimisticChoiceID = choice.id
                            }
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onPerformChoice(choice)
                        } label: {
                            HStack(spacing: 5) {
                                if isOptimistic {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                }
                                Text(choice.label)
                                    .font(.caption.weight(.bold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(
                                isOptimistic
                                    ? Color.green.opacity(0.85)
                                    : (choice.isDestructive
                                        ? Color.white.opacity(0.14)
                                        : (choice.isPrimary ? Color.red : Color.white.opacity(0.18))),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                            .scaleEffect(isOptimistic ? 0.96 : 1.0)
                        }
                        .disabled(optimisticChoiceID != nil)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Button(action: onAskKev) {
                        Label("Brief me", systemImage: "waveform")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.12), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Button(action: onOpen) {
                        Text("Open")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.08), in: Capsule())
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer()
                    Text(hostName)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    isUrgent
                        ? Color(red: 0.36, green: 0.06, blue: 0.09).opacity(0.92)
                        : Color.white.opacity(0.08)
                )
        )
        .overlay(
            CoordinatorCardBorderSheen(
                accent: isUrgent ? .red : cardAccent,
                isUrgent: isUrgent,
                isWorking: agent.agent.status == .working,
                isActive: isActive,
                reduceMotion: reduceMotion
            )
        )
        .onAppear {
            refreshMarkdownCache(for: highlight?.markdownBody)
            if isActive { animateBars = true }
        }
        .onChange(of: highlight?.markdownBody) { _, updated in
            refreshMarkdownCache(for: updated)
        }
        .onChange(of: isActive) { _, active in
            if active {
                animateBars = true
            }
        }
        .onChange(of: queueItem?.id) { _, _ in
            optimisticChoiceID = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coordinator.driveMode.card.\(agent.id.paneID)")
    }

    private func refreshMarkdownCache(for text: String?) {
        let next = text ?? ""
        guard next != cachedMarkdownText else { return }
        cachedMarkdownText = next
        cachedMarkdownBlocks = next.isEmpty ? [] : ChatMarkdown.blocks(from: next)
    }

    private static func metricColor(_ tone: String?, fallback: Color) -> Color {
        switch tone?.lowercased() {
        case "red": .red
        case "orange", "amber", "yellow": .orange
        case "green": .green
        case "blue", "cyan": .cyan
        default: fallback
        }
    }
}

/// GPU-native rotating conic border sheen: liquid-ruby pulse on blocked/error
/// red cards, luminous sapphire comet on working cards, and crisp static edge
/// on idle/done cards. Zero offscreen blur passes.
private struct CoordinatorCardBorderSheen: View {
    let accent: Color
    let isUrgent: Bool
    let isWorking: Bool
    let isActive: Bool
    let reduceMotion: Bool

    var body: some View {
        let shouldSweep = !reduceMotion && isActive && (isUrgent || isWorking)
        if shouldSweep {
            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let degrees = (t * (isUrgent ? 72.0 : 54.0)).truncatingRemainder(dividingBy: 360.0)
                let pulse = isUrgent ? (0.72 + 0.28 * sin(t * 2.8)) : 0.78
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                accent.opacity(0.22),
                                accent.opacity(pulse),
                                Color.white.opacity(isUrgent ? 0.55 : 0.42),
                                accent.opacity(pulse),
                                accent.opacity(0.22),
                            ]),
                            center: .center,
                            angle: .degrees(degrees)
                        ),
                        lineWidth: isUrgent ? 2.2 : 1.6
                    )
            }
        } else {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    accent.opacity(isUrgent ? 0.9 : (isActive ? 0.45 : 0.22)),
                    lineWidth: isUrgent ? 2.0 : 1.0
                )
        }
    }
}
