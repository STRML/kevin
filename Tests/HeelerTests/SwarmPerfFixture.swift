import Foundation

@testable import Heeler

/// Synthetic swarm rooms shaped like the ones that hung the user's phone: long bodies with paragraphs, code
/// blocks, tables and bullet lists. Never real room text.
enum SwarmPerfFixture {
    struct Generator {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    static let words = [
        "kernel", "tile", "bandwidth", "quant", "decode", "prefill", "router", "cache", "shard", "verify",
        "stall", "metric", "tensor", "round", "track", "merge", "bench", "layout", "sweep", "probe",
    ]

    static func paragraph(_ rng: inout Generator, words count: Int) -> String {
        (0..<count).map { _ in words[rng.next(words.count)] }.joined(separator: " ")
    }

    /// One post's text of at least `bytes` bytes, citing `citing` when given.
    static func body(bytes target: Int, seed: Int, citing: Int?) -> String {
        var rng = Generator(state: UInt64(seed) &* 2_654_435_761 &+ 1)
        var text = citing.map { "See #\($0) first.\n\n" } ?? ""
        while text.utf8.count < target {
            switch rng.next(4) {
            case 0:
                text += paragraph(&rng, words: 90) + "\n\n"
            case 1:
                text += "```swift\n" + (0..<6).map { "let v\($0) = \(paragraph(&rng, words: 3).replacingOccurrences(of: " ", with: "_"))" }
                    .joined(separator: "\n") + "\n```\n\n"
            case 2:
                text += "| track | tok/s | note |\n|---|---|---|\n"
                    + (0..<5).map { "| t\($0) | \(rng.next(900)) | \(paragraph(&rng, words: 4)) |" }.joined(separator: "\n") + "\n\n"
            default:
                text += (0..<5).map { _ in "- " + paragraph(&rng, words: 12) }.joined(separator: "\n") + "\n\n"
            }
        }
        return text
    }

    /// Board posts #1...#count from 60 members over two channels, each citing the one before.
    /// The perf-stack room is `posts(count: 70, bodyBytes: 2_800)`; the swarm sheet that hung is
    /// `posts(count: 285, bodyBytes: 3_000)`; heeler-cmux is `posts(count: 1_354, bodyBytes: 3_000)`.
    static func posts(count: Int, bodyBytes: Int) -> [AgySwarmSnapshot.BoardMessage] {
        (1...count).map { seq in
            AgySwarmSnapshot.BoardMessage(
                seq: seq, agent: "worker-\(seq % 60)",
                text: body(bytes: bodyBytes, seed: seq, citing: seq > 1 ? seq - 1 : nil),
                time: "2026-12-01 18:40:00", timestamp: nil, channel: seq % 7 == 0 ? "perf" : "main",
                isBrief: false, isControl: false, mentions: ["coordinator"], channelMentions: [], mentionsAll: false)
        }
    }
}
