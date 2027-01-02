enum SwarmRoomsCommand {
    static let execSeconds: Int64 = 8

    static func rooms() -> String {
        // The CLI's default listing also archives idle rooms.
        execute("/usr/bin/env SWARM_ARCHIVE_IDLE_HOURS=0 swarm --json rooms")
    }

    static func archivedRooms() -> String {
        execute("swarm --json rooms --archived")
    }

    /// Whether the CLI is on the Host: on `PATH`, else in `~/.local/bin`. Exits 0 or 1
    /// and starts no swarm, so it reaches no Redis.
    static func installed() -> String {
        execute(#"/bin/sh -c 'command -v swarm >/dev/null 2>&1 || [ -x "$HOME/.local/bin/swarm" ]'"#)
    }

    static func roster(room: String) -> String {
        execute("\(inRoom(room)) --json roster")
    }

    /// The latest posts, one JSON record a line.
    static func tail(room: String, count: Int) -> String {
        execute("\(inRoom(room)) --json tail -n \(count)")
    }

    /// An archived room's latest posts, one JSON record a line.
    static func tailArchive(archiveID: String, count: Int) -> String {
        execute("swarm --json tail -n \(count) --archive=\(HostHelperScript.quote(archiveID))")
    }

    static func stats(room: String, hours: Int = 24) -> String {
        execute("\(inRoom(room)) --json stats --hours \(hours)")
    }

    static func logs(room: String, agent: String, lines: Int = 50) -> String {
        execute("\(inRoom(room)) logs -n \(lines) \(HostHelperScript.quote(agent))")
    }

    static func post(room: String, recipients: String) -> String {
        execute("\(inRoom(room)) send --from phone --to=\(HostHelperScript.quote(recipients)) -")
    }

    static func watch(room: String, count: Int) -> String {
        supervised(
            "\(inRoom(room)) --json watch -n \(count)",
            commandInput: "/dev/null", supervisorInput: "&3",
            termination: "while IFS= read -r line; do :; done")
    }

    private static func inRoom(_ room: String) -> String {
        "swarm --room=\(HostHelperScript.quote(room))"
    }

    private static func execute(_ arguments: String) -> String {
        supervised(
            arguments, commandInput: "&3", supervisorInput: "/dev/null",
            termination: "sleep \(execSeconds) & timer=$! ; trap 'kill \"$timer\" 2>/dev/null; exit' HUP INT TERM; wait \"$timer\" || exit")
    }

    // One line, because a csh-family login shell cannot read a quoted newline,
    // and a space after each `$!`, because csh reads `!` as history even inside quotes.
    private static func supervised(
        _ arguments: String, commandInput: String, supervisorInput: String, termination: String
    ) -> String {
        let kill = #"kill -s KILL -- "-$child" 2>/dev/null; kill -s KILL "$child" 2>/dev/null"#
        let script = [
            #"export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin""#,
            "set -m 2>/dev/null || :",
            "exec 3<&0",
            #""$@" <\#(commandInput) 3<&- & child=$! "#,
            "( \(termination); \(kill) ) <\(supervisorInput) 3<&- >/dev/null 2>&1 & supervisor=$! ",
            "exec 3<&-",
            "trap '\(kill); kill \"$supervisor\" 2>/dev/null; wait 2>/dev/null; exit 1' HUP INT TERM",
            #"wait "$child" 2>/dev/null; status=$?"#,
            #"kill "$supervisor" 2>/dev/null; wait "$supervisor" 2>/dev/null"#,
            #"exit "$status""#,
        ].joined(separator: "; ")
        return "/bin/sh -c \(HostHelperScript.quote(script)) sh \(arguments)"
    }
}
