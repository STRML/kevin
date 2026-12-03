import Foundation
import Observation

/// One Host's wait for its visible Chats to settle: one observation and, when
/// only state the observation cannot see is left, one poll. Whichever fires
/// first ends the other, so a re-arm never leaves a trigger behind.
@MainActor
final class ForegroundChatLoadWatch {
    nonisolated static let pollInterval: Duration = .milliseconds(100)

    private(set) var isArmed = false
    /// How many times it was armed, which a stuck loop shows as growth.
    private(set) var armCount = 0
    private var generation = 0
    private var poll: Task<Void, Never>?
    private var loading: (@MainActor () -> Bool)?
    private var changed: (@MainActor () -> Void)?

    /// Starts watching and returns whether anything is still loading.
    /// `loading` runs under observation; `pollsWhileLoading` says whether
    /// the state it reads can change unseen, which a poll then covers.
    func arm(
        loading: @escaping @MainActor () -> Bool,
        pollsWhileLoading: @MainActor () -> Bool,
        changed: @escaping @MainActor () -> Void
    ) -> Bool {
        disarm()
        isArmed = true
        armCount += 1
        self.loading = loading
        self.changed = changed
        let armed = generation
        let isLoading = withObservationTracking {
            loading()
        } onChange: { [weak self] in
            Task { @MainActor in self?.fire(armed) }
        }
        if isLoading, pollsWhileLoading() {
            poll = Task { @MainActor [weak self] in
                while true {
                    try? await Task.sleep(for: Self.pollInterval)
                    guard let self, !Task.isCancelled, self.generation == armed else { return }
                    if self.loading?() == false {
                        self.fire(armed)
                        return
                    }
                }
            }
        }
        return isLoading
    }

    /// Ends the observation and the poll. A change the observation still
    /// delivers later finds a newer generation and does nothing.
    func disarm() {
        isArmed = false
        generation &+= 1
        poll?.cancel()
        poll = nil
        loading = nil
        changed = nil
    }

    private func fire(_ armed: Int) {
        guard isArmed, generation == armed, let changed else { return }
        disarm()
        changed()
    }
}
