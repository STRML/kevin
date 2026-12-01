import Foundation

/// The loop that mirrors a cmux Host. One script in one long exec: it follows
/// cmux's socket and answers the commands the app writes to its standard input.
///
/// `scripts/cmux-host-loop-test.py` runs the program against a fake cmux, and
/// this script through real shells.
enum CmuxHostLoop {
    enum Mode: String, Sendable {
        /// Follow the inventory and attached terminals until the exec closes.
        case loop
        /// Say whether cmux answers, once.
        case probe
    }

    /// Every phone reports its size under this one name, so cmux holds the size
    /// of whichever was used last.
    static let clientID = "kevin"

    /// Runs only once the developer tools are installed: without them it is a
    /// stub that raises an install dialog on the Mac.
    static let systemPython = "/usr/bin/python3"
    static let otherPythons = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]

    /// A script for `/bin/sh -s`: one group that ends in `exec`, after which
    /// Python takes the input. Write nothing more until the program's first
    /// line, because dash reads past the group it is parsing.
    static func script(
        _ mode: Mode,
        systemPython: String = systemPython,
        otherPythons: [String] = otherPythons
    ) -> String {
        let others = otherPythons.map(quoted).joined(separator: " ")
        return """
            {
            p=
            if /usr/bin/xcode-select -p >/dev/null 2>&1 && [ -x \(quoted(systemPython)) ]; then
            p=\(quoted(systemPython))
            else
            for c in \(others.isEmpty ? "''" : others); do
            if [ -x "$c" ]; then p=$c; break; fi
            done
            fi
            if [ -z "$p" ]; then
            printf '%s\\n' '{"t":"unavailable","reason":"python_missing"}'
            exit 0
            fi
            exec "$p" -I -u -c \(quoted(program)) \(mode.rawValue) \(quoted(clientID))
            }

            """
    }

    private static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Splits the loop's output into events as it arrives, in whatever pieces.
    /// A line that is not an event, such as a shell startup message, is skipped.
    struct Reader: Sendable {
        /// A grid of a large terminal is under 1 MB. A line past this is not one.
        static let lineLimit = 8 << 20

        private var buffer = Data()
        private var discarding = false

        mutating func read(_ bytes: Data) -> [CmuxEvent] {
            buffer.append(bytes)
            var events: [CmuxEvent] = []
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) {
                if !discarding, let event = CmuxEvent(line: Data(buffer[start..<newline])) {
                    events.append(event)
                }
                discarding = false
                start = buffer.index(after: newline)
            }
            buffer.removeSubrange(buffer.startIndex..<start)
            if buffer.count > Self.lineLimit {
                buffer = Data()
                discarding = true
            }
            return events
        }
    }
}
