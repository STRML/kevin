import SwiftUI
import UIKit

/// High-contrast dark fullscreen Drive Mode for eyes-free / glanceable voice
/// control across connected Hosts. Foreground-only: unconditionally restores
/// `isIdleTimerDisabled = false` and tears down microphone capture on
/// backgrounding or dismissal.
struct CoordinatorDriveModeView: View {
    let controller: CoordinatorController
    let onExit: @MainActor () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let store = controller.store
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 24) {
                topStrip

                Spacer(minLength: 12)

                orbStage(store: store)

                captionArea(store: store)

                if let pending = store.pendingAction {
                    pendingBanner(pending, store: store)
                }

                Spacer(minLength: 16)

                bottomControls(store: store)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            controller.driveModeDidAppear()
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

    private var topStrip: some View {
        HStack {
            HStack(spacing: 12) {
                Label("Drive Mode", systemImage: "car.fill")
                    .font(.subheadline.weight(.bold))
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
                        .background(.white.opacity(0.14), in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            Spacer()
            Button {
                onExit()
            } label: {
                Text("Exit")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.16), in: Capsule())
                    .foregroundStyle(.white)
            }
            .accessibilityIdentifier("coordinator.driveMode.exit")
        }
    }

    private func orbStage(store: CoordinatorStore) -> some View {
        Button {
            Task { await handleOrbTap(store: store) }
        } label: {
            ZStack {
                Circle()
                    .fill(orbColor(for: store.voiceState).opacity(0.22))
                    .frame(width: 248, height: 248)
                    .scaleEffect(isActiveOrbState(store.voiceState) && !reduceMotion ? 1.06 : 1.0)
                    .animation(
                        reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                        value: isActiveOrbState(store.voiceState))

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                orbColor(for: store.voiceState),
                                orbColor(for: store.voiceState).opacity(0.65),
                            ],
                            center: .center,
                            startRadius: 12,
                            endRadius: 96))
                    .frame(width: 184, height: 184)

                VStack(spacing: 8) {
                    Image(systemName: orbSymbol(for: store.voiceState))
                        .font(.system(size: 46, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(orbCaption(for: store.voiceState))
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(orbCaption(for: store.voiceState))
        .accessibilityIdentifier("coordinator.driveMode.orb")
    }

    private func captionArea(store: CoordinatorStore) -> some View {
        VStack(spacing: 8) {
            if let activity = store.toolActivity, !activity.isEmpty {
                Text(activity)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            let primaryCaption = displayCaption(store: store)
            if !primaryCaption.isEmpty {
                Text(primaryCaption)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(maxWidth: 420)
            }
            if let errorMessage = store.errorMessage {
                Text(errorMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
        .frame(minHeight: 72)
    }

    @ViewBuilder
    private func pendingBanner(_ action: CoordinatorPendingAction, store: CoordinatorStore) -> some View {
        VStack(spacing: 12) {
            if case .blockedApproval(_, _, _, _, _, _, let code, _, _) = action {
                Text("Code: \(code)")
                    .font(.title2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(.orange, in: Capsule())
            }
            Text(action.spokenSummary)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)

            switch action {
            case .blockedApproval, .taintedWrite:
                HStack(spacing: 14) {
                    Button {
                        Task { await store.cancelPendingAction() }
                    } label: {
                        Text("Cancel")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .accessibilityIdentifier("coordinator.driveMode.cancel")

                    Button {
                        Task { await store.confirmPendingAction() }
                    } label: {
                        Text("Confirm")
                            .font(.headline.weight(.bold))
                            .frame(maxWidth: .infinity, minHeight: 54)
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
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
        .padding(16)
        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.orange.opacity(0.7), lineWidth: 1.5))
    }

    private func bottomControls(store: CoordinatorStore) -> some View {
        HStack(spacing: 16) {
            Button {
                Task {
                    if store.isHandsFreeActive {
                        await store.stopHandsFree()
                    } else {
                        await store.startHandsFree()
                    }
                }
            } label: {
                Label(
                    store.isHandsFreeActive ? "Hands-Free On" : "Hands-Free Off",
                    systemImage: store.isHandsFreeActive ? "mic.fill" : "mic.slash.fill"
                )
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(
                    store.isHandsFreeActive ? Color.green.opacity(0.28) : Color.white.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(.white)
            }
            .accessibilityIdentifier("coordinator.driveMode.handsFree")

            Button {
                Task { await store.bargeIn() }
            } label: {
                Label("Stop", systemImage: "stop.circle.fill")
                    .font(.headline)
                    .frame(minWidth: 112, minHeight: 54)
                    .background(.red.opacity(0.32), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }
            .accessibilityIdentifier("coordinator.driveMode.stop")
        }
    }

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

    private func displayCaption(store: CoordinatorStore) -> String {
        if !store.liveCaption.isEmpty {
            return store.liveCaption
        }
        return store.messages.last?.text ?? ""
    }

    private func isActiveOrbState(_ state: CoordinatorStore.VoiceState) -> Bool {
        switch state {
        case .listening, .speaking, .thinking, .executingTools:
            true
        case .idle, .transcribing, .awaitingConfirmation, .error:
            false
        }
    }

    private func orbColor(for state: CoordinatorStore.VoiceState) -> Color {
        switch state {
        case .idle: .blue
        case .listening: .red
        case .transcribing, .thinking, .executingTools: .indigo
        case .speaking: .green
        case .awaitingConfirmation: .orange
        case .error: .red
        }
    }

    private func orbSymbol(for state: CoordinatorStore.VoiceState) -> String {
        switch state {
        case .idle: "mic.fill"
        case .listening: "waveform"
        case .transcribing, .thinking, .executingTools: "sparkles"
        case .speaking: "speaker.wave.3.fill"
        case .awaitingConfirmation: "hand.raised.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private func orbCaption(for state: CoordinatorStore.VoiceState) -> String {
        switch state {
        case .idle: String(localized: "Tap to Speak")
        case .listening: String(localized: "Listening")
        case .transcribing: String(localized: "Transcribing")
        case .thinking: String(localized: "Thinking")
        case .executingTools: String(localized: "Checking")
        case .speaking: String(localized: "Tap to Interrupt")
        case .awaitingConfirmation: String(localized: "Confirm Action")
        case .error: String(localized: "Try Again")
        }
    }
}
