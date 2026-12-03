import Foundation

/// What a Chat tells the person while it catches up with its Host: a progress mark beside
/// its session title, a short checkmark once the Host answers, or the Host
/// being reconnected with the seconds spent waiting.
struct ChatCatchUp: Equatable {
    enum Presentation: Equatable, Sendable {
        case none
        case updating
        case upToDate
        case reconnecting(seconds: Int)
    }

    struct Header: Equatable, Sendable {
        var recoveryTitle: String?
        var catchUp: Presentation
    }

    static let upToDateDuration: TimeInterval = 1.5

    private enum State: Equatable {
        case idle
        case updating
        case reconnecting(since: Date)
        case upToDate(since: Date)
    }

    private var state = State.idle

    /// Only a Chat with rows already on screen has anything to catch up on;
    /// an empty one keeps its loading placeholder.
    mutating func shown(hasSavedCopy: Bool, at time: Date) {
        state = hasSavedCopy ? .updating : .idle
    }

    /// A Chat the tap just made holds no rows when it is shown: its saved copy lands from disk a
    /// moment later, and from then on it is catching up like one shown over them. A Chat that
    /// already caught up, or is reconnecting, keeps the state it has.
    mutating func savedCopyAppeared() {
        if case .idle = state { state = .updating }
    }

    mutating func hidden() {
        state = .idle
    }

    mutating func linkDown(at time: Date) {
        if case .reconnecting = state { return }
        state = .reconnecting(since: time)
    }

    mutating func linkUp() {
        if case .reconnecting = state { state = .updating }
    }

    mutating func readSucceeded(at time: Date) {
        switch state {
        case .updating, .reconnecting: state = .upToDate(since: time)
        case .idle, .upToDate: break
        }
    }

    func presentation(at time: Date) -> Presentation {
        switch state {
        case .idle: .none
        case .updating: .updating
        case .reconnecting(let since): .reconnecting(seconds: Int(time.timeIntervalSince(since)))
        case .upToDate(let since): time.timeIntervalSince(since) < Self.upToDateDuration ? .upToDate : .none
        }
    }
}
