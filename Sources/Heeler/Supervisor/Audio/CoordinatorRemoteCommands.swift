import Foundation
@preconcurrency import MediaPlayer

enum CoordinatorRemoteCommand: Hashable, Sendable {
    case togglePlayPause
    case play
    case pause
    case nextTrack
    case previousTrack
}

/// Injectable seam over `MPRemoteCommandCenter` and `MPNowPlayingInfoCenter`.
@MainActor
protocol CoordinatorRemoteCommandBackend: AnyObject {
    func setNowPlayingInfo(_ info: [String: Any]?)
    func setHandler(for command: CoordinatorRemoteCommand, handler: (@MainActor (CoordinatorRemoteCommand) -> Void)?)
}

@MainActor
final class SystemCoordinatorRemoteCommandBackend: CoordinatorRemoteCommandBackend {
    private let center = MPRemoteCommandCenter.shared()
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private var targets: [CoordinatorRemoteCommand: (command: MPRemoteCommand, token: Any)] = [:]

    func setNowPlayingInfo(_ info: [String: Any]?) {
        infoCenter.nowPlayingInfo = info
    }

    func setHandler(for command: CoordinatorRemoteCommand, handler: (@MainActor (CoordinatorRemoteCommand) -> Void)?) {
        let remote = remoteCommand(for: command)
        if let existing = targets.removeValue(forKey: command) {
            existing.command.removeTarget(existing.token)
        }
        guard let handler else { return }
        let token = remote.addTarget { _ in
            Task { @MainActor in handler(command) }
            return .success
        }
        targets[command] = (remote, token)
    }

    private func remoteCommand(for command: CoordinatorRemoteCommand) -> MPRemoteCommand {
        switch command {
        case .togglePlayPause:
            return center.togglePlayPauseCommand
        case .play:
            return center.playCommand
        case .pause:
            return center.pauseCommand
        case .nextTrack:
            return center.nextTrackCommand
        case .previousTrack:
            return center.previousTrackCommand
        }
    }
}

/// Holds Coordinator's Now Playing claim and remote transport handlers only
/// while speech is active, then clears only Kevin's own now-playing entry.
@MainActor
final class CoordinatorRemoteCommands {
    private static let commands: [CoordinatorRemoteCommand] = [.togglePlayPause, .play, .pause]

    private let backend: any CoordinatorRemoteCommandBackend
    private var handler: (@MainActor (CoordinatorRemoteCommand) -> Void)?
    private(set) var isHoldingNowPlaying = false

    init(backend: (any CoordinatorRemoteCommandBackend)? = nil) {
        self.backend = backend ?? SystemCoordinatorRemoteCommandBackend()
    }

    func beginHoldingNowPlaying(onCommand: @escaping @MainActor (CoordinatorRemoteCommand) -> Void) {
        handler = onCommand
        isHoldingNowPlaying = true
        for command in Self.commands {
            backend.setHandler(for: command) { [weak self] command in
                self?.handler?(command)
            }
        }
        var info: [String: Any] = [:]
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        backend.setNowPlayingInfo(info)
    }

    func endHoldingNowPlaying() {
        guard isHoldingNowPlaying else { return }
        isHoldingNowPlaying = false
        handler = nil
        for command in Self.commands {
            backend.setHandler(for: command, handler: nil)
        }
        backend.setNowPlayingInfo(nil)
    }
}

/// A track skip in Drive Mode, which moves to another blocked Agent. It only
/// navigates: it never answers, sends or approves.
enum CoordinatorTrackSkip: CaseIterable, Sendable {
    case next
    case previous

    private var command: CoordinatorRemoteCommand {
        switch self {
        case .next: .nextTrack
        case .previous: .previousTrack
        }
    }

    /// The Agent to move to, wrapping around the ends. From an Agent outside
    /// `ids`, next starts at the first and previous at the last.
    func target<ID: Equatable>(from current: ID?, among ids: [ID]) -> ID? {
        let index = current.flatMap(ids.firstIndex(of:))
        switch self {
        case .next: return index.map { ids[($0 + 1) % ids.count] } ?? ids.first
        case .previous: return index.map { ids[($0 - 1 + ids.count) % ids.count] } ?? ids.last
        }
    }

    /// Hands over each press of the skip controls, one at a time and in
    /// order, until the calling task is cancelled.
    @MainActor
    static func receive(
        from backend: any CoordinatorRemoteCommandBackend = SystemCoordinatorRemoteCommandBackend(),
        perform: @MainActor (Self) async -> Void
    ) async {
        let (skips, presses) = AsyncStream.makeStream(of: Self.self)
        for skip in allCases { backend.setHandler(for: skip.command) { _ in presses.yield(skip) } }
        defer { for skip in allCases { backend.setHandler(for: skip.command, handler: nil) } }
        for await skip in skips { await perform(skip) }
    }
}

extension CoordinatorStore {
    /// Shows the next or previous of the blocked Agents and returns it. What
    /// waits for approval is cancelled first, so an "approve" spoken after
    /// the skip cannot answer for the Agent skipped from. `scope` is the
    /// Agent Drive Mode opened on, shown until another is focused.
    func skip(
        _ skip: CoordinatorTrackSkip, from focused: ConsoleAgent.ID?, scope: ConsoleAgent.ID?,
        among blocked: [ConsoleAgent.ID]
    ) async -> ConsoleAgent.ID? {
        await cancelPendingActionForNavigation()
        guard let target = skip.target(from: focused ?? scope, among: blocked) else { return nil }
        issueCarouselCommand(.focusAgent(target))
        return target
    }
}
