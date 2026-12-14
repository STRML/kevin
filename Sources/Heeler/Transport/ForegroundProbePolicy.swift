import Foundation

/// How long the probe sent on a return to the foreground waits before it
/// calls the link dead. A link that answers in milliseconds and then stays
/// silent for half a second is dead; a slow link gets six round trips.
enum ForegroundProbePolicy {
    static let floor: Duration = .milliseconds(500)
    static let ceiling: Duration = .seconds(3)
    static let unknownLatencyTimeout: Duration = .milliseconds(1500)
    private static let roundTrips = 6

    static func timeout(latency: Duration?) -> Duration {
        guard let latency else { return unknownLatencyTimeout }
        return min(max(latency * roundTrips, floor), ceiling)
    }

    /// How long to wait on a foreground probe before starting a speculative
    /// replacement SSH dial in parallel. If the existing link answers before
    /// the timeout, the speculative dial is cancelled cleanly.
    static func hedgeDelay(latency: Duration?) -> Duration {
        guard let latency else { return .milliseconds(350) }
        return min(max(latency * 3, .milliseconds(200)), .milliseconds(450))
    }
}
