enum SwarmRoomsCommand {
    static let execSeconds: Int64 = 8

    static func rooms() -> String {
        // The CLI's default listing also archives idle rooms.
        execute("/usr/bin/env SWARM_ARCHIVE_IDLE_HOURS=0 swarm --json rooms")
    }

    static func roster(room: String) -> String {
        execute("\(inRoom(room)) --json roster")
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
        supervised(arguments, commandInput: "&3", supervisorInput: "/dev/null", termination: """
            sleep \(execSeconds) &
            timer=$!
            trap 'kill "$timer" 2>/dev/null; exit' HUP INT TERM
            wait "$timer" || exit
            """)
    }

    private static func supervised(
        _ arguments: String, commandInput: String, supervisorInput: String, termination: String
    ) -> String {
        // Noninteractive sh gives background commands /dev/null unless stdin is redirected.
        let script = #"""
            export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
            exec 3<&0
            "$@" <\#(commandInput) 3<&- &
            child=$!
            (
                \#(termination)
                kill -KILL "$child" 2>/dev/null
            ) <\#(supervisorInput) 3<&- >/dev/null 2>&1 &
            supervisor=$!
            exec 3<&-
            trap 'kill -KILL "$child" 2>/dev/null; kill "$supervisor" 2>/dev/null; wait; exit 1' HUP INT TERM
            wait "$child"
            status=$?
            kill "$supervisor" 2>/dev/null
            wait "$supervisor" 2>/dev/null
            exit "$status"
            """#
        return "/bin/sh -c \(HostHelperScript.quote(script)) sh \(arguments)"
    }
}
