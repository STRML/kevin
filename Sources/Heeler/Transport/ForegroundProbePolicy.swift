import Foundation

/// How long the probe sent on a return to the foreground waits before it
/// calls the link dead. A link that answers in milliseconds and then stays
/// silent for a second and a half is dead; a slow link gets six round trips.
enum ForegroundProbePolicy {
    static let floor: Duration = .milliseconds(1500)
    static let ceiling: Duration = .seconds(5)
    private static let roundTrips = 6

    static func timeout(latency: Duration?) -> Duration {
        guard let latency else { return ceiling }
        return min(max(latency * roundTrips, floor), ceiling)
    }
}
