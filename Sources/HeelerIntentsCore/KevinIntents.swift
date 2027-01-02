import AppIntents
import Foundation
import Observation

/// Where an intent asked the app to go. An intent runs in the app and leaves
/// its destination here; the app's root view takes it and navigates.
@MainActor
@Observable
final class KevinIntentNavigator {
    enum Destination: Equatable, Sendable {
        case driveMode
        case nextBlockedAgent
        case usage
    }

    struct Request: Equatable, Sendable {
        let destination: Destination
        let requestedAt: Date
    }

    static let shared = KevinIntentNavigator()
    /// A request the app was not ready for does not fire long after the tap,
    /// least of all one that opens the microphone.
    nonisolated static let lifetime: TimeInterval = 60

    private(set) var request: Request?

    func open(_ destination: Destination, now: Date = .now) {
        request = Request(destination: destination, requestedAt: now)
    }

    func takeDestination(now: Date = .now) -> Destination? {
        guard let taken = request else { return nil }
        request = nil
        let age = now.timeIntervalSince(taken.requestedAt)
        return (0..<Self.lifetime).contains(age) ? taken.destination : nil
    }
}

/// The only way into Drive Mode from outside the app. It opens the
/// microphone, so the device has to be unlocked by its owner first.
struct StartDriveModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Drive Mode"
    static let description = IntentDescription("Opens Drive Mode in Kevin.")
    static let openAppWhenRun = true
    static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        KevinIntentNavigator.shared.open(.driveMode)
        return .result()
    }
}

struct TriageNextBlockedIntent: AppIntent {
    static let title: LocalizedStringResource = "Triage Next Blocked"
    static let description = IntentDescription("Opens the next Agent waiting on you in Kevin.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        KevinIntentNavigator.shared.open(.nextBlockedAgent)
        return .result()
    }
}

struct OpenUsageIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Usage"
    static let description = IntentDescription("Opens Usage in Kevin.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        KevinIntentNavigator.shared.open(.usage)
        return .result()
    }
}
