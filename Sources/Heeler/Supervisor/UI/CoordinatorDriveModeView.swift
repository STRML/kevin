import SwiftUI
import UIKit

/// Fullscreen Live Voice / Drive Mode inspired by Claude and ChatGPT live
/// voice interfaces: a fluid, audio-reactive organic orb for listening,
/// thinking, and speaking; full scrollable live Markdown transcript (never
/// truncated); hands-free voice barge-in; and foreground-only idle timer
/// management.
struct CoordinatorDriveModeView: View {
    let controller: CoordinatorController
    let onExit: @MainActor () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let store = controller.store
        ZStack {
            ambientBackdrop(for: store.voiceState)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                topStrip(store: store)

                orbStage(store: store)
                    .padding(.top, 8)

                transcriptStage(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let pending = store.pendingAction {
                    pendingBanner(pending, store: store)
                }

                bottomControls(store: store)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            controller.driveModeDidAppear()
            controller.store.prewarmTTS()
            updateIdleTimer(for: scenePhase)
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
                Task { await controller.store.stopHandsFree() }
            }
        }
        .onChange(of: controller.settings.isEnabled) { _, enabled in
            if !enabled {
                UIApplication.shared.isIdleTimerDisabled = false
                onExit()
            }
        }
    }

    // MARK: - Ambient Backdrop

    private func ambientBackdrop(for state: CoordinatorStore.VoiceState) -> some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [
                    orbAccentColor(for: state).opacity(0.18),
                    orbSecondaryColor(for: state).opacity(0.06),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.28),
                startRadius: 20,
                endRadius: 340
            )
            .animation(.easeInOut(duration: 0.55), value: state)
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
            Button {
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

    // MARK: - Fluid Living Voice Orb

    private func orbStage(store: CoordinatorStore) -> some View {
        let isCompact = store.pendingAction != nil
        return VStack(spacing: isCompact ? 8 : 14) {
            Button {
                Task { await handleOrbTap(store: store) }
            } label: {
                CoordinatorLiveVoiceOrb(
                    voiceState: store.voiceState,
                    inputLevel: store.inputAudioLevel,
                    outputLevel: store.outputAudioLevel,
                    primaryColor: orbAccentColor(for: store.voiceState),
                    secondaryColor: orbSecondaryColor(for: store.voiceState),
                    reduceMotion: reduceMotion
                )
                .scaleEffect(isCompact ? 0.62 : 1.0)
                .frame(width: isCompact ? 136 : 216, height: isCompact ? 136 : 216)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(orbCaption(for: store.voiceState, activity: store.toolActivity))
            .accessibilityIdentifier("coordinator.driveMode.orb")

            HStack(spacing: 6) {
                if store.voiceState == .thinking || store.voiceState == .executingTools || store.voiceState == .transcribing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white.opacity(0.75))
                }
                Text(orbCaption(for: store.voiceState, activity: store.toolActivity))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
            .animation(.easeInOut(duration: 0.2), value: store.voiceState)
        }
    }

    // MARK: - Full Scrollable Live Transcript

    private func transcriptStage(store: CoordinatorStore) -> some View {
        let latestAssistant = latestAssistantMessage(in: store)
        let latestUser = latestUserMessage(in: store)
        let liveSpeech = store.liveCaption.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(spacing: 8) {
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
                        if !liveSpeech.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("You")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.5))
                                Text(liveSpeech)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        } else if let latestUser,
                            store.voiceState == .thinking || store.voiceState == .executingTools || store.voiceState == .transcribing
                        {
                            Text(latestUser)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.55))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
                        }

                        if let latestAssistant, !latestAssistant.isEmpty {
                            let blocks = ChatMarkdown.blocks(from: latestAssistant)
                            ChatMarkdownView(blocks: blocks)
                                .environment(\.chatTextPercent, 106)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        } else if liveSpeech.isEmpty && store.errorMessage == nil {
                            Text(store.isHandsFreeActive ? "Start talking anytime." : "Tap the orb or turn Hands-Free on.")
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
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: 14)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 18)
                    }
                )
                .onChange(of: latestAssistant) { _, _ in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        proxy.scrollTo("driveMode.transcript.bottom", anchor: .bottom)
                    }
                }
                .onChange(of: liveSpeech) { _, _ in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        proxy.scrollTo("driveMode.transcript.bottom", anchor: .bottom)
                    }
                }
            }
        }
    }

    // MARK: - Pending Confirmation Banner

    @ViewBuilder
    private func pendingBanner(_ action: CoordinatorPendingAction, store: CoordinatorStore) -> some View {
        VStack(spacing: 12) {
            if case .blockedApproval(_, _, _, _, _, _, let code, _, _) = action {
                Text("Code: \(code)")
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(.orange, in: Capsule())
            }
            Text(action.spokenSummary)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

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

    // MARK: - Bottom Voice Controls

    private func bottomControls(store: CoordinatorStore) -> some View {
        HStack(spacing: 20) {
            Button {
                Task {
                    if store.isHandsFreeActive {
                        await store.stopHandsFree()
                    } else {
                        await store.startHandsFree()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: store.isHandsFreeActive ? "mic.fill" : "mic.slash.fill")
                        .font(.headline)
                    Text(store.isHandsFreeActive ? "Hands-Free On" : "Hands-Free Off")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(
                    store.isHandsFreeActive ? Color.green.opacity(0.24) : Color.white.opacity(0.12),
                    in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            store.isHandsFreeActive ? Color.green.opacity(0.55) : Color.white.opacity(0.14),
                            lineWidth: 1))
                .foregroundStyle(.white)
            }
            .accessibilityIdentifier("coordinator.driveMode.handsFree")

            Button {
                Task { await store.bargeIn() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                        .font(.subheadline)
                    Text("Stop")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(minWidth: 108, minHeight: 54)
                .background(.red.opacity(0.28), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(.red.opacity(0.55), lineWidth: 1))
                .foregroundStyle(.white)
            }
            .accessibilityIdentifier("coordinator.driveMode.stop")
        }
        .frame(maxWidth: 460)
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

    private func latestAssistantMessage(in store: CoordinatorStore) -> String? {
        store.messages.last(where: { $0.role == .assistant })?.text
    }

    private func latestUserMessage(in store: CoordinatorStore) -> String? {
        store.messages.last(where: { $0.role == .user })?.text
    }

    private func orbAccentColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: Color(red: 0.25, green: 0.56, blue: 0.96)
        case .listening: Color(red: 0.22, green: 0.78, blue: 0.98)
        case .transcribing, .thinking, .executingTools: Color(red: 0.46, green: 0.42, blue: 0.98)
        case .speaking: Color(red: 0.20, green: 0.84, blue: 0.58)
        case .awaitingConfirmation: .orange
        case .error: .red
        }
    }

    private func orbSecondaryColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: Color(red: 0.16, green: 0.34, blue: 0.78)
        case .listening: Color(red: 0.14, green: 0.48, blue: 0.94)
        case .transcribing, .thinking, .executingTools: Color(red: 0.76, green: 0.36, blue: 0.96)
        case .speaking: Color(red: 0.14, green: 0.62, blue: 0.88)
        case .awaitingConfirmation: Color(red: 0.96, green: 0.44, blue: 0.16)
        case .error: Color(red: 0.72, green: 0.12, blue: 0.20)
        }
    }

    private func orbCaption(for state: CoordinatorStore.VoiceState, activity: String?) -> String {
        switch state {
        case .idle: String(localized: "Tap to Speak")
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

/// Fluid, organic audio-reactive orb inspired by Claude and ChatGPT Live Voice
/// Mode: breathes softly at rest, ripples with live microphone levels while
/// listening, swirls luminous aurora lobes while thinking, and blooms in sync
/// with Kev's speech output while speaking.
private struct CoordinatorLiveVoiceOrb: View {
    let voiceState: CoordinatorStore.VoiceState
    let inputLevel: Double
    let outputLevel: Double
    let primaryColor: Color
    let secondaryColor: Color
    let reduceMotion: Bool

    private var activeLevel: Double {
        switch voiceState {
        case .listening: min(1.0, max(0.0, inputLevel))
        case .speaking: min(1.0, max(0.0, outputLevel))
        default: 0
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 : 1.0 / 30.0, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0.0 : context.date.timeIntervalSinceReferenceDate
            let isThinking = voiceState == .thinking || voiceState == .executingTools || voiceState == .transcribing
            let isSpeaking = voiceState == .speaking
            let isListening = voiceState == .listening

            let breathe = sin(t * (isThinking ? 3.2 : (isSpeaking ? 4.4 : 1.6)))
            let energy = activeLevel
            let coreScale = 1.0 + (energy * 0.14) + (breathe * (isThinking ? 0.045 : 0.025))
            let outerScale = 1.0 + (energy * 0.26) + (breathe * 0.05)

            ZStack {
                // Soft ambient outer bloom
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                primaryColor.opacity(0.32 + energy * 0.25),
                                secondaryColor.opacity(0.12 + energy * 0.1),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 36,
                            endRadius: 112))
                    .frame(width: 224, height: 224)
                    .scaleEffect(outerScale)

                // Expanding acoustic ripple ring when listening or speaking
                if (isListening || isSpeaking) && !reduceMotion {
                    let ripplePhase = (t * (isSpeaking ? 1.15 : 0.85)).truncatingRemainder(dividingBy: 1.0)
                    Circle()
                        .strokeBorder(
                            primaryColor.opacity((1.0 - ripplePhase) * (0.35 + energy * 0.45)),
                            lineWidth: 2)
                        .frame(width: 152, height: 152)
                        .scaleEffect(1.0 + ripplePhase * (0.32 + energy * 0.24))
                }

                // Swirling orbital halo arcs while thinking or running tools
                if isThinking {
                    Circle()
                        .trim(from: 0.04, to: 0.42)
                        .stroke(
                            AngularGradient(
                                colors: [.clear, primaryColor, .white.opacity(0.85)],
                                center: .center),
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .frame(width: 174, height: 174)
                        .rotationEffect(.degrees(t * 140))

                    Circle()
                        .trim(from: 0.54, to: 0.86)
                        .stroke(
                            AngularGradient(
                                colors: [.clear, secondaryColor, primaryColor.opacity(0.9)],
                                center: .center),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .frame(width: 190, height: 190)
                        .rotationEffect(.degrees(-t * 95))
                }

                // Liquid multi-lobe orb body
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    .white.opacity(0.92),
                                    primaryColor,
                                    secondaryColor.opacity(0.88),
                                ],
                                center: UnitPoint(
                                    x: 0.44 + cos(t * (isThinking ? 2.4 : 1.1)) * 0.14,
                                    y: 0.38 + sin(t * (isThinking ? 2.0 : 0.9)) * 0.14),
                                startRadius: 6,
                                endRadius: 84))

                    // Drifting fluid aurora highlight lobe
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    secondaryColor.opacity(0.75),
                                    primaryColor.opacity(0.25),
                                    .clear,
                                ],
                                center: .center,
                                startRadius: 4,
                                endRadius: 62))
                        .frame(width: 112, height: 112)
                        .offset(
                            x: cos(t * (isThinking ? 2.8 : 1.4)) * (16 + energy * 10),
                            y: sin(t * (isThinking ? 2.3 : 1.1)) * (16 + energy * 10))
                        .blur(radius: 14)

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    .white.opacity(0.55 + energy * 0.25),
                                    .clear,
                                ],
                                center: .center,
                                startRadius: 2,
                                endRadius: 46))
                        .frame(width: 82, height: 82)
                        .offset(
                            x: -cos(t * 1.3) * 14,
                            y: -sin(t * 1.5) * 14 - 8)
                        .blur(radius: 10)
                }
                .frame(width: 144, height: 144)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(.white.opacity(0.28 + energy * 0.2), lineWidth: 1))
                .shadow(color: primaryColor.opacity(0.5), radius: 22 + energy * 14)
                .scaleEffect(coreScale)

                // Crisp voice equalizer bars when listening or speaking
                if isListening || isSpeaking {
                    HStack(spacing: 6) {
                        ForEach(0..<5, id: \.self) { index in
                            let phase = sin(t * (isSpeaking ? 9.0 : 7.5) + Double(index) * 1.05)
                            let envelope: Double = (index == 2 ? 1.0 : (index == 1 || index == 3 ? 0.78 : 0.52))
                            let baseHeight: Double = isSpeaking ? 12 : 9
                            let dynamicHeight = (26 + energy * 34) * envelope * (0.45 + 0.55 * abs(phase))
                            Capsule()
                                .fill(.white.opacity(0.92))
                                .frame(width: 5, height: max(8, baseHeight + dynamicHeight * (0.3 + energy * 0.9)))
                        }
                    }
                    .shadow(color: .black.opacity(0.25), radius: 4)
                } else if voiceState == .awaitingConfirmation {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(.white)
                } else if voiceState == .error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 216, height: 216)
        }
    }
}
