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

    /// Runs only once the developer tools are installed: without them it is a
    /// stub that raises an install dialog on the Mac.
    static let systemPython = "/usr/bin/python3"
    static let otherPythons = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]

    /// A script for `/bin/sh -s`: one group that ends in `exec`, after which
    /// Python takes the input. Write nothing more until the program's first
    /// line, because dash reads past the group it is parsing.
    ///
    /// `client` names this install's loop for one Host. Starting a loop retires
    /// every earlier one under the same name, and the sizes it sets are named
    /// after it. Letters, digits and hyphens only.
    static func script(
        _ mode: Mode,
        client: String,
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
            exec "$p" -I -u -c \(quoted(compressedLauncher)) \(mode.rawValue) \(quoted(client))
            }

            """
    }

    /// Raw-deflate + base64 launcher built once from `program` so SSH connect/reconnect
    /// ships a compact payload while `program` remains readable in-process for tests.
    private static let compressedLauncher: String = {
        let raw = Data(program.utf8)
        guard let compressed = try? (raw as NSData).compressed(using: .zlib) as Data else {
            return program
        }
        let b64 = compressed.base64EncodedString()
        return "import base64,zlib;exec(zlib.decompress(base64.b64decode(\"\(b64)\"),-15))"
    }()

    private static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Splits the loop's output into events as it arrives, in whatever pieces.
    /// A line that is not an event, such as a shell startup message, is skipped.
    struct Reader: Sendable {
        /// A grid of a large terminal is under 1 MB. A line past this is not one.
        static let lineLimit = 16 << 20

        typealias GridDecoder = @Sendable (_ line: Data, _ previous: (any Sendable)?) -> (any Sendable)?

        private var buffer = Data()
        private var discarding = false
        private var hostTime: Double?
        private var lastInventory: CmuxInventory?
        private var lastGridByAttachment: [CmuxAttachment: any Sendable] = [:]
        private let gridDecoder: GridDecoder?

        init(gridDecoder: GridDecoder? = nil) {
            self.gridDecoder = gridDecoder
        }

        private struct Clock: Decodable {
            let now: Double
        }

        /// The Host's clock as the lines read since the last call last gave it.
        mutating func takeHostTime() -> Double? {
            defer { hostTime = nil }
            return hostTime
        }

        mutating func read(_ bytes: Data) -> [CmuxEvent] {
            buffer.append(bytes)
            var events: [CmuxEvent] = []
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) {
                if !discarding {
                    let line = Data(buffer[start..<newline])
                    let previousGrids = lastGridByAttachment
                    let decoder = gridDecoder
                    let event: CmuxEvent?
                    if let decoder {
                        event = CmuxEvent(
                            line: line,
                            previousInventory: lastInventory,
                            decodeGrid: { attachment, rawLine in
                                decoder(rawLine, previousGrids[attachment])
                            })
                    } else {
                        event = CmuxEvent(
                            line: line,
                            previousInventory: lastInventory,
                            decodeGrid: nil)
                    }
                    if let event {
                        switch event {
                        case .connected:
                            lastInventory = nil
                            lastGridByAttachment.removeAll()
                        case .inventory(_, let inventory):
                            lastInventory = inventory
                        case .grid(let frame):
                            if let decoded = frame.decodedGrid {
                                lastGridByAttachment[frame.attachment] = decoded
                            }
                        case .detached(_, let attachment, _):
                            lastGridByAttachment.removeValue(forKey: attachment)
                        default:
                            break
                        }
                        events.append(event)
                        // A screen carries no time, and is the one line worth not decoding again.
                        if case .grid = event {} else if let clock = try? JSONDecoder().decode(Clock.self, from: line) {
                            hostTime = clock.now
                        }
                    }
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
