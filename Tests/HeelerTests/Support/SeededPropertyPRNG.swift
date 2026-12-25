import Foundation
import Testing

/// SeededSplitMix64: the same seed gives the same sequence on every platform and
/// toolchain, unlike `Int.random(in:using:)`, whose mapping may change.
struct SeededSplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }

    mutating func nextBool(probability: Double = 0.5) -> Bool {
        Double(next() >> 11) / Double(1 << 53) < probability
    }

    mutating func pick<Element>(from elements: [Element]) -> Element {
        elements[nextInt(in: 0...(elements.count - 1))]
    }

    mutating func string(from alphabet: [String], count: ClosedRange<Int>) -> String {
        (0..<nextInt(in: count)).map { _ in pick(from: alphabet) }.joined()
    }

    mutating func words(_ count: ClosedRange<Int>) -> String {
        (0..<nextInt(in: count)).map { _ in pick(from: PropertyAlphabet.words) }.joined(separator: " ")
    }
}

enum PropertyAlphabet {
    static let words = [
        "alpha", "bravo", "cedar", "delta", "ember", "fjord", "grove", "harbor", "island", "juniper", "kelp", "lagoon",
    ]
    static let unicode = ["a", "Z", "7", " ", "é", "e\u{301}", "漢", "字", "🙂", "👩‍💻", "\u{200B}", "\u{A0}", "ß", "ﷺ"]
    static let boxDrawing = ["╭", "─", "╮", "│", "├", "┤", "╰", "╯", "━", "┌", "┐", "└", "┘", "…"]
    static let markers = ["> ", "❯ ", "› ", "☐ ", "☑ ", "[ ] ", "[x] ", "1. ", "2. ", "? ", "● ", "⎿ ", "!"]
    static let controls = ["\u{0}", "\u{7}", "\u{8}", "\t", "\u{B}", "\u{1B}", "\u{7F}", "\u{85}", "\u{9B}"]
    static let sgr = ["", "1", "2", "3", "7", "31", "38;5;8", "38;5;12", "38;2;15;18;22", "48;5;4", "0"].map {
        "\u{1B}[\($0)m"
    }
    static let terminal = unicode + boxDrawing + markers + controls + sgr
    static let jsonHostile = unicode + ["\"", "\\", "/", "\n", "\t", "{", "}", "\u{1}", "\u{2028}"]
}

/// One seeded run of a property. A failed `require` stops the test and names
/// the seed and step that reproduce it.
struct PropertyRun {
    let seed: UInt64
    var step = 0

    init(seed: UInt64) {
        self.seed = seed
    }

    func require(
        _ condition: @autoclosure () throws -> Bool, _ detail: @autoclosure () -> String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        if try condition() { return }
        try #require(Bool(false), "seed=\(seed) step=\(step): \(detail())", sourceLocation: sourceLocation)
    }
}
