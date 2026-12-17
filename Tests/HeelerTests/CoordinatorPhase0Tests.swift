@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Coordinator Phase 0 contracts and AppAudioSessionCoordinator")
struct CoordinatorPhase0Tests {
    private final class FakeAudioBackend: AppAudioSessionBackend {
        var appliedConfigs: [AppAudioLeaseConfiguration] = []
        var activeCalls: [(active: Bool, notifyOthers: Bool)] = []
        var failNextApply = false

        func applyConfiguration(_ config: AppAudioLeaseConfiguration) throws {
            if failNextApply {
                failNextApply = false
                throw VoiceRecorderError.microphoneUnavailable
            }
            appliedConfigs.append(config)
        }

        func setActive(_ active: Bool, notifyOthers: Bool) throws {
            activeCalls.append((active, notifyOthers))
        }
    }

    @Test func audioCoordinatorRefCountsDeactivationAndPreemptsPriorCapture() throws {
        let backend = FakeAudioBackend()
        let coordinator = AppAudioSessionCoordinator(backend: backend)

        var coordinatorPreempted = 0
        let coordConfig = AppAudioLeaseConfiguration(
            options: [.allowBluetoothA2DP, .defaultToSpeaker],
            wantsExclusiveCapture: true)
        try coordinator.acquire(owner: .coordinatorVoice, configuration: coordConfig) {
            coordinatorPreempted += 1
        }
        #expect(coordinator.isSessionActive)
        #expect(coordinator.activeCaptureOwner == .coordinatorVoice)

        // Composer mic acquires exclusive capture -> preempts Coordinator tap without deactivating session.
        let composerConfig = AppAudioLeaseConfiguration(
            options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker],
            preferBuiltInMicrophone: true,
            wantsExclusiveCapture: true)
        try coordinator.acquire(owner: .composerVoiceInput, configuration: composerConfig)
        #expect(coordinatorPreempted == 1)
        #expect(coordinator.activeCaptureOwner == .composerVoiceInput)
        #expect(coordinator.activeOwners == [.coordinatorVoice, .composerVoiceInput])

        // Releasing Composer keeps the shared session active and restores Coordinator's config.
        coordinator.release(owner: .composerVoiceInput)
        #expect(coordinator.isSessionActive)
        #expect(backend.activeCalls.filter { !$0.active }.isEmpty)
        #expect(backend.appliedConfigs.last == coordConfig)

        // Releasing the final owner deactivates with notifyOthers = true.
        coordinator.release(owner: .coordinatorVoice)
        #expect(!coordinator.isSessionActive)
        #expect(backend.activeCalls.last?.active == false)
        #expect(backend.activeCalls.last?.notifyOthers == true)
    }

    @Test func voiceInputWellFormedKeyValidatorIsSharedAndRejectsHeaderInjection() {
        #expect(VoiceInputSettings.isWellFormedKey("sk-valid-token_123"))
        #expect(!VoiceInputSettings.isWellFormedKey("bad\r\nX-Injected: 1"))
        #expect(!VoiceInputSettings.isWellFormedKey("bad token"))
    }
}
