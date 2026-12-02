import Foundation

/// The program a Swarms tab runs on a Host: one room in the swarm CLI's hive, cards or board, in a PTY.
enum SwarmBoardCommand {
    /// The whole exec line. The Host runs it under `/bin/sh`, with no login
    /// shell, so it puts the usual user bin directories on `PATH` first, finds
    /// the CLI on it or in `~/.local/bin`, and says so when there is none. The
    /// attach handshake goes out last thing before the board takes over, so
    /// whatever a startup prints before it is held back, as for any attach.
    static func execLine(for launch: SwarmBoardLaunch) -> String {
        "/bin/sh -c '\(HerdrHostPath.pathExport); export COLORTERM=truecolor; "
        + "if command -v swarm >/dev/null 2>&1; then swarm=swarm; "
        + "elif [ -x \"$HOME/.local/bin/swarm\" ]; then swarm=\"$HOME/.local/bin/swarm\"; "
        + "else echo \"swarm is not installed on this Host\"; exit 127; fi; "
        + "printf \"\(AttachBootstrapHandshake.markerPrintfFormat)\"; "
        + "exec \"$swarm\" \(launch.arguments)'"
    }
}
