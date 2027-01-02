@preconcurrency import AVFoundation
import Foundation

/// Identifies a subsystem holding a lease on the process-wide `AVAudioSession`.
enum AppAudioOwner: String, Hashable, Sendable {
    case composerVoiceInput
    case coordinatorVoice
    case mediaPlayer
}

/// Configuration requested by an active `AppAudioOwner`.
struct AppAudioLeaseConfiguration: Equatable, Sendable {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions
    let preferBuiltInMicrophone: Bool
    let allowHapticsDuringRecording: Bool
    let wantsExclusiveCapture: Bool

    init(
        category: AVAudioSession.Category = .playAndRecord,
        mode: AVAudioSession.Mode = .default,
        options: AVAudioSession.CategoryOptions,
        preferBuiltInMicrophone: Bool = false,
        allowHapticsDuringRecording: Bool = true,
        wantsExclusiveCapture: Bool = true
    ) {
        self.category = category
        self.mode = mode
        self.options = options
        self.preferBuiltInMicrophone = preferBuiltInMicrophone
        self.allowHapticsDuringRecording = allowHapticsDuringRecording
        self.wantsExclusiveCapture = wantsExclusiveCapture
    }
}

/// Hardware seam behind `AppAudioSessionCoordinator` so unit tests verify lease
/// ownership, category reconciliation, and deactivation without touching a real
/// `AVAudioSession`.
@MainActor
protocol AppAudioSessionBackend: AnyObject {
    func applyConfiguration(_ config: AppAudioLeaseConfiguration) throws
    func setActive(_ active: Bool, notifyOthers: Bool) throws
}

/// Live `AVAudioSession.sharedInstance()` backend.
@MainActor
final class SystemAppAudioSessionBackend: AppAudioSessionBackend {
    func applyConfiguration(_ config: AppAudioLeaseConfiguration) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(config.category, mode: config.mode, options: config.options)
        if config.category == .playAndRecord || config.category == .record {
            try? session.setPreferredInput(
                config.preferBuiltInMicrophone
                    ? session.availableInputs?.first { $0.portType == .builtInMic }
                    : nil)
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(config.allowHapticsDuringRecording)
        }
    }

    func setActive(_ active: Bool, notifyOthers: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if active {
            try session.setActive(true)
        } else {
            try session.setActive(false, options: notifyOthers ? .notifyOthersOnDeactivation : [])
        }
    }
}

/// Single process-wide owner of `AVAudioSession` category/options, preferred
/// input, haptics, active state, and exclusive microphone capture across
/// Composer Voice Input and Kevin Coordinator.
///
/// Deactivates the shared `AVAudioSession` ONLY when the last owner releases,
/// and guarantees at most one active microphone capture tap at a time by
/// preempting any prior capture holder via its registered `onPreemptCapture`
/// callback.
@MainActor
final class AppAudioSessionCoordinator {
    static let shared = AppAudioSessionCoordinator()

    private struct LeaseEntry {
        var config: AppAudioLeaseConfiguration
        var onPreemptCapture: (@MainActor () -> Void)?
    }

    private let backend: any AppAudioSessionBackend
    private var leases: [AppAudioOwner: LeaseEntry] = [:]
    private(set) var activeCaptureOwner: AppAudioOwner?
    private(set) var isSessionActive = false

    init(backend: any AppAudioSessionBackend = SystemAppAudioSessionBackend()) {
        self.backend = backend
    }

    var activeOwners: Set<AppAudioOwner> { Set(leases.keys) }

    /// Acquires (or updates) a lease for `owner`. If `config.wantsExclusiveCapture`
    /// is true and another owner currently holds the capture tap, that owner's
    /// `onPreemptCapture` runs first so two `AVAudioEngine` input taps never
    /// overlap.
    func acquire(
        owner: AppAudioOwner,
        configuration: AppAudioLeaseConfiguration,
        onPreemptCapture: (@MainActor () -> Void)? = nil
    ) throws {
        if configuration.wantsExclusiveCapture,
            let currentCapture = activeCaptureOwner,
            currentCapture != owner
        {
            let preempt = leases[currentCapture]?.onPreemptCapture
            activeCaptureOwner = nil
            preempt?()
        }

        leases[owner] = LeaseEntry(config: configuration, onPreemptCapture: onPreemptCapture)
        if configuration.wantsExclusiveCapture {
            activeCaptureOwner = owner
        } else if activeCaptureOwner == owner {
            activeCaptureOwner = nil
        }

        do {
            try reconcileAndActivate(preferredOwner: owner)
        } catch {
            leases.removeValue(forKey: owner)
            if activeCaptureOwner == owner { activeCaptureOwner = nil }
            if leases.isEmpty {
                deactivateSessionIfNeeded()
            } else {
                try? reconcileAndActivate(preferredOwner: nil)
            }
            throw error
        }
    }

    /// Releases `owner`'s lease. Deactivates `AVAudioSession` only when no other
    /// owners remain; otherwise reconciles the session back to the remaining
    /// owner's configuration.
    func release(owner: AppAudioOwner) {
        guard leases.removeValue(forKey: owner) != nil else { return }
        if activeCaptureOwner == owner {
            activeCaptureOwner = nil
        }
        if leases.isEmpty {
            deactivateSessionIfNeeded()
        } else {
            try? reconcileAndActivate(preferredOwner: nil)
        }
    }

    /// Re-applies the active configuration after an interruption or hardware
    /// route change.
    func reactivateIfNeeded() throws {
        guard !leases.isEmpty else { return }
        try reconcileAndActivate(preferredOwner: activeCaptureOwner)
    }

    private func reconcileAndActivate(preferredOwner: AppAudioOwner?) throws {
        let captureOwner = activeCaptureOwner.flatMap { leases[$0] != nil ? $0 : nil }
        let primaryOwner = captureOwner
            ?? preferredOwner.flatMap { leases[$0] != nil ? $0 : nil }
            ?? leases.keys.sorted(by: { $0.rawValue < $1.rawValue }).first
        guard let primaryOwner, let entry = leases[primaryOwner] else { return }
        try backend.applyConfiguration(entry.config)
        try backend.setActive(true, notifyOthers: false)
        isSessionActive = true
    }

    private func deactivateSessionIfNeeded() {
        guard isSessionActive else { return }
        try? backend.setActive(false, notifyOthers: true)
        isSessionActive = false
    }
}
