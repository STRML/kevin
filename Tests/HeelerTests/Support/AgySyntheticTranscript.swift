import Foundation

@testable import Heeler

/// An Antigravity `transcript_full.jsonl` of the shape of the user's longest one: prompts, calls and results whose
/// records run from a few hundred bytes to about 200 KB. Synthetic text, never his.
struct AgySyntheticTranscript {
    var rng = SwarmPerfFixture.Generator(state: 0xA6)
    var index = 0
    var clock = Date(timeIntervalSince1970: 1_793_000_000)
    private var lorem: String

    init() {
        var seed = SwarmPerfFixture.Generator(state: 5)
        lorem = (0..<4_096).map { _ in SwarmPerfFixture.words[seed.next(SwarmPerfFixture.words.count)] }
            .joined(separator: " ")
    }

    /// JSON-safe text of exactly `bytes` bytes, with `\n` escapes in it, differing by `salt`.
    private func text(bytes: Int, salt: Int) -> String {
        var out = ""
        out.reserveCapacity(bytes + 64)
        var cursor = (salt &* 7_919) % max(1, lorem.utf8.count / 2)
        let characters = Array(lorem.utf8)
        while out.utf8.count < bytes {
            let slice = characters[cursor..<min(characters.count, cursor + 240)]
            out += String(decoding: slice, as: UTF8.self) + "\\n"
            cursor = (cursor + 240) % (characters.count - 240)
        }
        return out
    }

    private mutating func size() -> Int {
        switch rng.next(1_000) {
        case 0..<8: 120_000 + rng.next(76_000)
        case 8..<60: 6_000 + rng.next(14_000)
        default: 200 + rng.next(1_300)
        }
    }

    private mutating func stamp() -> String {
        clock.addTimeInterval(4)
        return clock.formatted(Date.ISO8601FormatStyle())
    }

    private mutating func head(_ type: String, source: String) -> String {
        defer { index += 1 }
        return #"{"step_index":\#(index),"source":"\#(source)","type":"\#(type)","status":"DONE","created_at":"\#(stamp())""#
    }

    mutating func prompt() -> String {
        let body = text(bytes: 120 + rng.next(400), salt: index)
        return head("USER_INPUT", source: "USER_EXPLICIT")
            + #","content":"<USER_REQUEST>\n\#(body)\n</USER_REQUEST>"}"# + "\n"
    }

    mutating func plannerWithCall() -> (line: String, size: Int) {
        let bytes = size()
        let kind = rng.next(4)
        let thinking = text(bytes: 300 + rng.next(900), salt: index)
        let call: String
        switch kind {
        case 0:
            call = #"{"name":"write_to_file","args":{"TargetFile":"/work/proj/src/f\#(index).swift","CodeContent":"\#(text(bytes: bytes, salt: index))","toolSummary":"Write a file"}}"#
        case 1:
            call = #"{"name":"run_command","args":{"CommandLine":"swift test --filter T\#(index)","Cwd":"/work/proj","toolSummary":"Run the tests"}}"#
        case 2:
            call = #"{"name":"grep_search","args":{"Query":"needle\#(index)","SearchPath":"/work/proj","toolSummary":"Search"}}"#
        default:
            call = #"{"name":"view_file","args":{"AbsolutePath":"/work/proj/src/f\#(index).swift","toolSummary":"View a file"}}"#
        }
        let line = head("PLANNER_RESPONSE", source: "MODEL")
            + #","input_tokens":100,"cache_read_tokens":0,"output_tokens":10,"thinking":"\#(thinking)","tool_calls":[\#(call)]}"# + "\n"
        return (line, kind)
    }

    mutating func result() -> String {
        let bytes = size()
        let body = text(bytes: bytes, salt: index)
        return head("GENERIC", source: "MODEL")
            + #","content":"Created At: 2026-11-08T00:20:10+08:00\nCompleted At: 2026-11-08T00:20:12+08:00\n\#(body)"}"# + "\n"
    }

    mutating func reply() -> String {
        head("PLANNER_RESPONSE", source: "MODEL")
            + #","input_tokens":100,"cache_read_tokens":0,"output_tokens":10,"content":"\#(text(bytes: 400 + rng.next(1_200), salt: index))"}"#
            + "\n"
    }

    /// A conversation of `steps` steps: a prompt, a run of call and result pairs, a reply, again.
    mutating func conversation(steps: Int) -> Data {
        var out = Data()
        while index < steps {
            out.append(Data(prompt().utf8))
            for _ in 0..<(2 + rng.next(10)) where index < steps - 2 {
                out.append(Data(plannerWithCall().line.utf8))
                out.append(Data(result().utf8))
            }
            out.append(Data(reply().utf8))
        }
        return out
    }

    /// `count` more steps a turn in progress writes.
    mutating func tail(steps count: Int) -> [Data] {
        (0..<count).map { step in
            step % 2 == 0 ? Data(plannerWithCall().line.utf8) : Data(result().utf8)
        }
    }
}
