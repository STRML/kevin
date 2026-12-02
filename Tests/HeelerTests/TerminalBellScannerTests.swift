import Foundation
import Testing

@testable import Heeler

@Suite("Terminal bell scanner")
struct TerminalBellScannerTests {
    private func bells(_ chunks: [String]) -> [Int] {
        var scanner = TerminalBellScanner()
        return chunks.map { scanner.rings(in: Data($0.utf8)) }
    }

    @Test func aBareBellRings() {
        #expect(bells(["a\u{07}b\u{07}"]) == [2])
        #expect(bells(["plain text"]) == [0])
    }

    @Test func theBellThatEndsAnOSCStringIsNoBell() {
        // A title or a hyperlink: ESC ] 0 ; text BEL.
        #expect(bells(["\u{1B}]0;title\u{07}"]) == [0])
        #expect(bells(["\u{1B}]8;;https://example.com\u{07}link\u{1B}]8;;\u{07}"]) == [0])
        #expect(bells(["\u{1B}]0;title\u{07}\u{07}"]) == [1])
    }

    @Test func aStringTerminatorEndsAStringAsWell() {
        #expect(bells(["\u{1B}]0;title\u{1B}\\\u{07}"]) == [1])
        #expect(bells(["\u{1B}Pq data \u{1B}\\\u{07}"]) == [1])
        #expect(bells(["\u{1B}_apc\u{1B}\\\u{07}"]) == [1])
    }

    @Test func aStringSplitAcrossChunksKeepsItsState() {
        #expect(bells(["\u{1B}]0;ti", "tle\u{07}", "\u{07}"]) == [0, 0, 1])
        #expect(bells(["\u{1B}", "]0;t\u{07}\u{07}"]) == [0, 1])
        #expect(bells(["\u{1B}]0;t\u{1B}", "\\", "\u{07}"]) == [0, 0, 1])
    }

    @Test func aStringThatNeverEndsHoldsBackLaterBellsOnlyUntilItIsCut() {
        // CAN, SUB and a new ESC [ (a CSI) abandon the string, as a terminal does.
        #expect(bells(["\u{1B}]0;t\u{18}\u{07}"]) == [1])
        #expect(bells(["\u{1B}]0;t\u{1A}\u{07}"]) == [1])
    }

    @Test func aBellInsideAnOrdinaryEscapeSequenceStillRings() {
        // CSI sequences have no terminator that is a BEL, so one inside is a bell.
        #expect(bells(["\u{1B}[31m\u{07}text"]) == [1])
    }

    @Test func arbitraryBytesNeverCrashAndNeverCountMoreThanTheBellsPresent() {
        var scanner = TerminalBellScanner()
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let data = Data((0..<64).map { _ in UInt8.random(in: 0...255, using: &generator) })
            #expect(scanner.rings(in: data) <= data.filter { $0 == 0x07 }.count)
        }
    }
}
