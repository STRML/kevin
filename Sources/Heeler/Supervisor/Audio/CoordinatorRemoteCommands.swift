import Foundation
@preconcurrency import MediaPlayer

enum CoordinatorRemoteCommand: Hashable, Sendable {
    case togglePlayPause
    case play
    case pause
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
