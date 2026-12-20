import CryptoKit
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
            for c in \(others.isEmpty ? "''" : others); do
            if [ -x "$c" ]; then p=$c; break; fi
            done
            if [ -z "$p" ] && /usr/bin/xcode-select -p >/dev/null 2>&1 && [ -x \(quoted(systemPython)) ]; then
            p=\(quoted(systemPython))
            fi
            if [ -z "$p" ]; then
            printf '%s\\n' '{"t":"unavailable","reason":"python_missing"}'
            exit 0
            fi
            exec "$p" -I -u -c \(quoted(compressedLauncher)) \(mode.rawValue) \(quoted(client))
            }

            """
    }

    /// 16-hex-character SHA-256 content tag of `program`, used to cache the host
    /// loop script and its compiled `.pyc` bytecode on the Mac so reconnects ship
    /// ~1 KB instead of 43 KB and skip decompression + 128 KB AST compilation.
    static let programHash: String = {
        let digest = SHA256.hash(data: Data(program.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    /// Single-line raw-deflate + base64 payload sent only on a host cache miss
    /// (first connect or after an app update changes `programHash`).
    static let compressedPayloadLine: Data = Data((compressedBase64 + "\n").utf8)

    /// Compact (~1 KB) `/bin/sh -s` launcher that executes the content-hashed cached
    /// `.py` (and Python's automatic `__pycache__/*.pyc`) on hit, or emits
    /// `{"t":"need_script"}` and reads `compressedPayloadLine` from stdin once on miss.
    static func cachedScript(
        _ mode: Mode = .loop,
        client: String,
        systemPython: String = systemPython,
        otherPythons: [String] = otherPythons
    ) -> String {
        let others = otherPythons.map(quoted).joined(separator: " ")
        let mod = "cmux_loop_\(programHash)"
        let hitRunner = "import sys;sys.path.insert(0,sys.argv[1]);import \(mod) as m;raise SystemExit(m.main(sys.argv[2:]))"
        let missRunner = """
            import base64,os,py_compile,sys,zlib
            d,f=sys.argv[1],sys.argv[2]
            sys.stdout.write('{"t":"need_script","hash":"\(programHash)"}\\n');sys.stdout.flush()
            b=sys.stdin.buffer.readline()
            if not b: raise SystemExit(0)
            raw=zlib.decompress(base64.b64decode(b),-15)
            try:
             os.makedirs(d,mode=0o700,exist_ok=True)
             t=f+'.tmp.'+str(os.getpid())
             fd=os.open(t,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600)
             try: os.write(fd,raw)
             finally: os.close(fd)
             os.replace(t,f)
             py_compile.compile(f,doraise=False)
             for n in os.listdir(d):
              if n.startswith('cmux_loop_') and n.endswith('.py') and n!='\(mod).py':
               try: os.unlink(os.path.join(d,n))
               except OSError: pass
            except OSError: pass
            ns={'__name__':'\(mod)'}
            exec(compile(raw,f,'exec'),ns)
            raise SystemExit(ns['main'](sys.argv[3:]))
            """
        return """
            {
            p=
            for c in \(others.isEmpty ? "''" : others); do
            if [ -x "$c" ]; then p=$c; break; fi
            done
            if [ -z "$p" ] && /usr/bin/xcode-select -p >/dev/null 2>&1 && [ -x \(quoted(systemPython)) ]; then
            p=\(quoted(systemPython))
            fi
            if [ -z "$p" ]; then
            printf '%s\\n' '{"t":"unavailable","reason":"python_missing"}'
            exit 0
            fi
            d="${XDG_STATE_HOME:-$HOME/.local/state}/kevin/loop-cache"
            f="$d/\(mod).py"
            if [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ]; then
            exec "$p" -I -u -c \(quoted(hitRunner)) "$d" \(mode.rawValue) \(quoted(client))
            fi
            exec "$p" -I -u -c \(quoted(missRunner)) "$d" "$f" \(mode.rawValue) \(quoted(client))
            }

            """
    }

    private static let compressedBase64: String = {
        let raw = Data(program.utf8)
        guard let compressed = try? (raw as NSData).compressed(using: .zlib) as Data else {
            return ""
        }
        return compressed.base64EncodedString()
    }()

    /// Raw-deflate + base64 launcher built once from `program` so SSH connect/reconnect
    /// ships a compact payload while `program` remains readable in-process for tests.
    private static let compressedLauncher: String = {
        guard !compressedBase64.isEmpty else { return program }
        return "import base64,zlib;exec(zlib.decompress(base64.b64decode(\"\(compressedBase64)\"),-15))"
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
        private var needsScriptPayload = false
        private var lastInventory: CmuxInventory?
        private var lastGridByAttachment: [CmuxAttachment: any Sendable] = [:]
        private var gridResyncAttachments: [CmuxAttachment] = []
        private let gridDecoder: GridDecoder?

        init(gridDecoder: GridDecoder? = nil) {
            self.gridDecoder = gridDecoder
        }

        private struct Clock: Decodable {
            let now: Double
        }

        private struct ControlTag: Decodable {
            let t: String
        }

        /// The Host's clock as the lines read since the last call last gave it.
        mutating func takeHostTime() -> Double? {
            defer { hostTime = nil }
            return hostTime
        }

        /// True once when the cached launcher requested the script payload on a cache miss.
        mutating func takeNeedsScriptPayload() -> Bool {
            defer { needsScriptPayload = false }
            return needsScriptPayload
        }

        /// Attachments whose grid decode failed since the last call and need a full-frame resync.
        mutating func takeGridResyncAttachments() -> [CmuxAttachment] {
            defer { gridResyncAttachments.removeAll() }
            return gridResyncAttachments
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
                            gridResyncAttachments.removeAll()
                        case .inventory(_, let inventory):
                            lastInventory = inventory
                        case .grid(let frame):
                            if let decoded = frame.decodedGrid {
                                lastGridByAttachment[frame.attachment] = decoded
                                gridResyncAttachments.removeAll { $0 == frame.attachment }
                            } else if decoder != nil {
                                lastGridByAttachment.removeValue(forKey: frame.attachment)
                                if !gridResyncAttachments.contains(frame.attachment) {
                                    gridResyncAttachments.append(frame.attachment)
                                }
                            }
                        case .detached(_, let attachment, _):
                            lastGridByAttachment.removeValue(forKey: attachment)
                            gridResyncAttachments.removeAll { $0 == attachment }
                        default:
                            break
                        }
                        events.append(event)
                        // A screen carries no time, and is the one line worth not decoding again.
                        if case .grid = event {} else if let clock = try? JSONDecoder().decode(Clock.self, from: line) {
                            hostTime = clock.now
                        }
                    } else if let tag = try? JSONDecoder().decode(ControlTag.self, from: line),
                              tag.t == "need_script" {
                        needsScriptPayload = true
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
