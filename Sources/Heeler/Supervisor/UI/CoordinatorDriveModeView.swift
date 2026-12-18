import SwiftUI
import UIKit

/// Fullscreen Live Voice / Drive Mode inspired by Claude and ChatGPT live
/// voice interfaces: a lightweight GPU Canvas orb isolated from transcript
/// updates (no per-frame Markdown re-parsing), speech-following word-highlighted
/// live transcript, hands-free voice barge-in, quick speech settings, and
/// foreground-only idle timer management.
struct CoordinatorDriveModeView: View {
    let controller: CoordinatorController
    let onExit: @MainActor () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingSpeechSettings = false
    @State private var isShowingCarousel = true

    var body: some View {
        let store = controller.store
        ZStack {
            ambientBackdrop(for: store.voiceState)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                topStrip(store: store)

                CoordinatorDriveModeOrbSection(
                    store: store,
                    reduceMotion: reduceMotion,
                    hasCompactCarousel: isShowingCarousel && !controller.carouselAgents.isEmpty,
                    onTapOrb: { Task { await handleOrbTap(store: store) } }
                )
                .padding(.top, 2)

                if isShowingCarousel && !controller.carouselAgents.isEmpty {
                    CoordinatorDriveModeSessionCarousel(
                        controller: controller,
                        store: store,
                        reduceMotion: reduceMotion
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
                Task { await controller.store.stopHandsFreeAndSilence() }
            }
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

    // MARK: - Ambient Backdrop

    private func ambientBackdrop(for state: CoordinatorStore.VoiceState) -> some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [
                    Self.orbAccentColor(for: state).opacity(0.18),
                    Self.orbSecondaryColor(for: state).opacity(0.06),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.25),
                startRadius: 20,
                endRadius: 340
            )
            .animation(.easeInOut(duration: 0.5), value: state)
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

            if store.voiceState == .speaking || store.activeSpokenSegmentIndex != nil {
                Button {
                    Task { await store.skipToEndOfSpeech() }
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.headline)
                        .frame(width: 54, height: 54)
                        .background(.white.opacity(0.16), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(.white.opacity(0.28), lineWidth: 1))
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("Skip to End")
                .accessibilityIdentifier("coordinator.driveMode.skipToEnd")
                .transition(.scale.combined(with: .opacity))
            }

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
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82), value: store.voiceState == .speaking || store.activeSpokenSegmentIndex != nil)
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

    static func orbCaption(for state: CoordinatorStore.VoiceState, activity: String?) -> String {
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

// MARK: - Isolated Orb Section (reads audio levels without invalidating transcript)

private struct CoordinatorDriveModeOrbSection: View {
    let store: CoordinatorStore
    let reduceMotion: Bool
    let hasCompactCarousel: Bool
    let onTapOrb: () -> Void

    var body: some View {
        let isCompact = store.pendingAction != nil || hasCompactCarousel
        let size: CGFloat = isCompact ? 116 : 196
        let state = store.voiceState
        let primary = CoordinatorDriveModeView.orbAccentColor(for: state)
        let secondary = CoordinatorDriveModeView.orbSecondaryColor(for: state)
        let caption = CoordinatorDriveModeView.orbCaption(for: state, activity: store.toolActivity)

        return VStack(spacing: isCompact ? 6 : 10) {
            Button(action: onTapOrb) {
                CoordinatorLiveVoiceOrbCanvas(
                    voiceState: state,
                    inputLevel: store.inputAudioLevel,
                    outputLevel: store.outputAudioLevel,
                    primaryColor: primary,
                    secondaryColor: secondary,
                    reduceMotion: reduceMotion,
                    isHandsFreeActive: store.isHandsFreeActive
                )
                .frame(width: size, height: size)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(caption)
            .accessibilityIdentifier("coordinator.driveMode.orb")

            HStack(spacing: 6) {
                if store.isPreparingVoice || state == .thinking || state == .executingTools || state == .transcribing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white.opacity(0.75))
                }
                Text(store.isPreparingVoice ? String(localized: "Loading voice…") : caption)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
        }
    }
}

/// GPU-accelerated single-pass Canvas orb: avoids offscreen `.blur()` and
/// dynamic `.shadow()` compositing passes that stalled Drive Mode on device.
private struct CoordinatorLiveVoiceOrbCanvas: View {
    let voiceState: CoordinatorStore.VoiceState
    let inputLevel: Double
    let outputLevel: Double
    let primaryColor: Color
    let secondaryColor: Color
    let reduceMotion: Bool
    let isHandsFreeActive: Bool

    private var activeLevel: Double {
        switch voiceState {
        case .listening: min(1.0, max(0.0, inputLevel))
        case .speaking: min(1.0, max(0.0, outputLevel))
        default: 0
        }
    }

    private var shouldAnimate: Bool {
        guard !reduceMotion else { return false }
        return voiceState != .idle || isHandsFreeActive
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !shouldAnimate)) { context in
            let t = shouldAnimate ? context.date.timeIntervalSinceReferenceDate : 0.0
            let isThinking = voiceState == .thinking || voiceState == .executingTools || voiceState == .transcribing
            let isSpeaking = voiceState == .speaking
            let isListening = voiceState == .listening
            let energy = activeLevel

            ZStack {
                Canvas { ctx, size in
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                    let radius = min(size.width, size.height) * 0.5
                    let breathe = sin(t * (isThinking ? 3.2 : (isSpeaking ? 4.4 : 1.6)))
                    let coreRadius = radius * (0.64 + energy * 0.08 + breathe * (isThinking ? 0.028 : 0.016))
                    let bloomRadius = radius * (0.95 + energy * 0.12 + breathe * 0.03)

                    // Outer ambient bloom (native radial gradient, zero offscreen blur).
                    let bloomRect = CGRect(
                        x: center.x - bloomRadius, y: center.y - bloomRadius,
                        width: bloomRadius * 2, height: bloomRadius * 2)
                    ctx.fill(
                        Path(ellipseIn: bloomRect),
                        with: .radialGradient(
                            Gradient(colors: [
                                primaryColor.opacity(0.36 + energy * 0.24),
                                secondaryColor.opacity(0.12 + energy * 0.08),
                                .clear,
                            ]),
                            center: center,
                            startRadius: coreRadius * 0.55,
                            endRadius: bloomRadius))

                    // Expanding acoustic ripple ring.
                    if (isListening || isSpeaking) && shouldAnimate {
                        let phase = (t * (isSpeaking ? 1.1 : 0.85)).truncatingRemainder(dividingBy: 1.0)
                        let rippleR = coreRadius * (1.02 + phase * (0.34 + energy * 0.18))
                        let rippleRect = CGRect(
                            x: center.x - rippleR, y: center.y - rippleR,
                            width: rippleR * 2, height: rippleR * 2)
                        ctx.stroke(
                            Path(ellipseIn: rippleRect),
                            with: .color(primaryColor.opacity((1.0 - phase) * (0.38 + energy * 0.4))),
                            lineWidth: 2)
                    }

                    // Swirling orbital arcs while thinking.
                    if isThinking {
                        let arcR1 = coreRadius * 1.18
                        let start1 = Angle.degrees(t * 140)
                        var p1 = Path()
                        p1.addArc(center: center, radius: arcR1, startAngle: start1, endAngle: start1 + .degrees(135), clockwise: false)
                        ctx.stroke(p1, with: .color(primaryColor.opacity(0.9)), style: StrokeStyle(lineWidth: 3, lineCap: .round))

                        let arcR2 = coreRadius * 1.29
                        let start2 = Angle.degrees(-t * 95 + 180)
                        var p2 = Path()
                        p2.addArc(center: center, radius: arcR2, startAngle: start2, endAngle: start2 + .degrees(110), clockwise: false)
                        ctx.stroke(p2, with: .color(secondaryColor.opacity(0.8)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }

                    // Core orb clipped circle with drifting internal aurora gradients.
                    let coreRect = CGRect(
                        x: center.x - coreRadius, y: center.y - coreRadius,
                        width: coreRadius * 2, height: coreRadius * 2)
                    let corePath = Path(ellipseIn: coreRect)
                    let focal = CGPoint(
                        x: center.x + cos(t * (isThinking ? 2.4 : 1.1)) * coreRadius * 0.24 - coreRadius * 0.1,
                        y: center.y + sin(t * (isThinking ? 2.0 : 0.9)) * coreRadius * 0.24 - coreRadius * 0.16)
                    ctx.fill(
                        corePath,
                        with: .radialGradient(
                            Gradient(colors: [
                                .white.opacity(0.92),
                                primaryColor,
                                secondaryColor.opacity(0.88),
                            ]),
                            center: focal,
                            startRadius: coreRadius * 0.06,
                            endRadius: coreRadius * 1.15))

                    let lobeCenter = CGPoint(
                        x: center.x - cos(t * 1.4) * coreRadius * 0.28,
                        y: center.y + sin(t * 1.2) * coreRadius * 0.28)
                    ctx.drawLayer { layer in
                        layer.clip(to: corePath)
                        layer.fill(
                            corePath,
                            with: .radialGradient(
                                Gradient(colors: [
                                    secondaryColor.opacity(0.62),
                                    primaryColor.opacity(0.15),
                                    .clear,
                                ]),
                                center: lobeCenter,
                                startRadius: 2,
                                endRadius: coreRadius * 0.85))
                    }

                    ctx.stroke(corePath, with: .color(.white.opacity(0.28 + energy * 0.2)), lineWidth: 1)

                    // Equalizer bars when listening or speaking.
                    if isListening || isSpeaking {
                        let barWidth = max(4.0, coreRadius * 0.075)
                        let spacing = barWidth * 1.25
                        let totalWidth = barWidth * 5 + spacing * 4
                        let startX = center.x - totalWidth * 0.5
                        for idx in 0..<5 {
                            let phase = sin(t * (isSpeaking ? 8.5 : 7.0) + Double(idx) * 1.05)
                            let envelope: Double = (idx == 2 ? 1.0 : (idx == 1 || idx == 3 ? 0.78 : 0.52))
                            let minH = coreRadius * 0.16
                            let maxH = coreRadius * (0.58 + energy * 0.52) * envelope
                            let barH = max(minH, minH + (maxH - minH) * (0.28 + 0.72 * abs(phase)) * (0.35 + energy * 0.85))
                            let rect = CGRect(
                                x: startX + CGFloat(idx) * (barWidth + spacing),
                                y: center.y - barH * 0.5,
                                width: barWidth,
                                height: barH)
                            ctx.fill(
                                Path(roundedRect: rect, cornerRadius: barWidth * 0.5),
                                with: .color(.white.opacity(0.94)))
                        }
                    }
                }

                if voiceState == .awaitingConfirmation {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                } else if voiceState == .error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                }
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

    private var latestUser: String? {
        store.messages.last(where: { $0.role == .user })?.text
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
                        if !liveSpeech.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("You")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.5))
                                Text(liveSpeech)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .id("driveMode.liveSpeech")
                        } else if let latestUser,
                            store.voiceState == .thinking || store.voiceState == .executingTools || store.voiceState == .transcribing
                        {
                            Text(latestUser)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.55))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
                        }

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
                .onChange(of: liveSpeech) { _, value in
                    guard !value.isEmpty else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        proxy.scrollTo("driveMode.liveSpeech", anchor: .top)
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
                        Text("Remote TTS").tag(CoordinatorTTSMode.studioTTSPreferred)
                        Text("System Speech").tag(CoordinatorTTSMode.onDeviceSpeech)
                    }

                    if settings.ttsMode == .onDeviceKokoro {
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
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Car Mode Visual Session Queue Carousel

private struct CoordinatorDriveModeSessionCarousel: View {
    let controller: CoordinatorController
    let store: CoordinatorStore
    let reduceMotion: Bool

    @State private var scrolledID: ConsoleAgent.ID?

    private var agents: [ConsoleAgent] {
        controller.carouselAgents
    }

    var body: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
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
                            onPerformChoice: { choice in
                                Task { _ = await controller.performActionQueueChoice(agentID: agent.id, choice: choice) }
                            },
                            onAskKev: {
                                let title = agent.agent.displayName
                                Task { await store.sendUserText("Brief me on \(title)", fromVoice: false) }
                            },
                            onOpen: {
                                controller.focusAgent(agent.id, surface: nil)
                            }
                        )
                        .scaleEffect(isActive || reduceMotion ? 1.0 : 0.95)
                        .opacity(isActive || reduceMotion ? 1.0 : 0.78)
                        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.80), value: isActive)
                        .containerRelativeFrame(.horizontal, count: 1, spacing: 12)
                        .id(agent.id)
                        .task(id: agent.agent.status == .blocked ? agent.id : nil) {
                            guard agent.agent.status == .blocked else { return }
                            await controller.enrichActionQueueItem(agentID: agent.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 2)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $scrolledID)

            if agents.count > 1 {
                HStack(spacing: 6) {
                    ForEach(agents, id: \.id) { agent in
                        let isSelected = (scrolledID ?? agents.first?.id) == agent.id
                        let isUrgent = agent.agent.status == .blocked || agent.agent.status == .error
                        Circle()
                            .fill(
                                isSelected
                                    ? (isUrgent ? Color.red : Color.white)
                                    : (isUrgent ? Color.red.opacity(0.45) : Color.white.opacity(0.24))
                            )
                            .frame(width: isSelected ? 7 : 5, height: isSelected ? 7 : 5)
                    }
                }
            }
        }
        .frame(maxWidth: 560)
        .onAppear {
            if scrolledID == nil {
                scrolledID = agents.first?.id
            }
        }
        .onChange(of: store.carouselCommand?.nonce) { _, _ in
            guard let command = store.carouselCommand, !agents.isEmpty else { return }
            let currentIdx = agents.firstIndex(where: { $0.id == scrolledID }) ?? 0
            let targetID: ConsoleAgent.ID?
            switch command.action {
            case .next:
                targetID = agents[(currentIdx + 1) % agents.count].id
            case .previous:
                targetID = agents[(currentIdx - 1 + agents.count) % agents.count].id
            case .focusAgent(let id):
                targetID = agents.contains(where: { $0.id == id }) ? id : nil
            case .showUrgent:
                targetID = agents.first(where: { $0.agent.status == .blocked || $0.agent.status == .error })?.id
                    ?? agents.first?.id
            }
            if let targetID, targetID != scrolledID {
                withAnimation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.80)) {
                    scrolledID = targetID
                }
            }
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
    let onPerformChoice: (ActionQueueChoice) -> Void
    let onAskKev: () -> Void
    let onOpen: () -> Void

    @AppStorage(AgentListMessagePreference.key) private var showLastMessage = AgentListMessagePreference.defaultValue
    @AppStorage(AgentDisplayDensity.key) private var densityRaw = AgentDisplayDensity.defaultValue.rawValue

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
        if isUrgent { return .red }
        switch highlight?.tone {
        case .urgent: return .red
        case .warning: return .orange
        case .success: return .green
        case .info, .none:
            switch agent.agent.status {
            case .working: return Color(red: 0.28, green: 0.68, blue: 1.0)
            case .done: return .green
            default: return .white.opacity(0.6)
            }
        }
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
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(cardAccent)
                        .frame(width: 8, height: 8)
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
                    Text(statusLabel)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(cardAccent.opacity(isUrgent ? 0.92 : 0.24), in: Capsule())
                        .foregroundStyle(isUrgent ? .white : cardAccent)
                        .fixedSize()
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
                    .fixedSize(horizontal: false, vertical: true)
            }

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
                                                .frame(width: max(4, geo.size.width * progress))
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

            if let markdownBody = highlight?.markdownBody, !markdownBody.isEmpty {
                ChatMarkdownView(blocks: ChatMarkdown.blocks(from: markdownBody))
                    .environment(\.chatTextPercent, 90)
                    .frame(maxHeight: 110, alignment: .topLeading)
                    .clipped()
            }

            if let queueItem, !queueItem.primaryInlineChoices.isEmpty {
                HStack(spacing: 8) {
                    ForEach(queueItem.primaryInlineChoices) { choice in
                        Button {
                            onPerformChoice(choice)
                        } label: {
                            Text(choice.label)
                                .font(.caption.weight(.bold))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .background(
                                    choice.isDestructive
                                        ? Color.white.opacity(0.14)
                                        : (choice.isPrimary ? Color.red : Color.white.opacity(0.18)),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .foregroundStyle(.white)
                        }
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
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    isUrgent ? Color.red.opacity(0.9) : cardAccent.opacity(0.32),
                    lineWidth: isUrgent ? 2 : 1
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coordinator.driveMode.card.\(agent.id.paneID)")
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
