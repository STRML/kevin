import Foundation
import Testing

@testable import Heeler

struct TerminalMouseReportingTests {
    @Test func sgrEncodingSeparatesWheelDirections() {
        #expect(
            TerminalMouseEncoding.sgr.report(button: .wheelUp, column: 20, row: 10)
                == Data("\u{1B}[<64;20;10M".utf8))
        #expect(
            TerminalMouseEncoding.sgr.report(
                button: .wheelDown, column: 20, row: 10)
                == Data("\u{1B}[<65;20;10M".utf8))
    }

    @Test func legacyEncodingBiasesEveryFieldByThirtyTwo() {
        #expect(
            TerminalMouseEncoding.legacy.report(button: .wheelUp, column: 1, row: 1)
                == Data([0x1B, 0x5B, 0x4D, 96, 33, 33]))
        #expect(
            TerminalMouseEncoding.legacy.report(
                button: .wheelDown, column: 1, row: 1)
                == Data([0x1B, 0x5B, 0x4D, 97, 33, 33]))
        // Coordinates beyond the encodable range saturate rather than wrap.
        #expect(
            TerminalMouseEncoding.legacy.report(button: .wheelUp, column: 400, row: 400)
                == Data([0x1B, 0x5B, 0x4D, 96, 255, 255]))
    }

    @Test func aClickIsAPressThenARelease() {
        #expect(
            TerminalMouseEncoding.sgr.click(column: 5, row: 3)
                == Data("\u{1B}[<0;5;3M\u{1B}[<0;5;3m".utf8))
        // Normal tracking releases with button 3, every field biased by 32.
        #expect(
            TerminalMouseEncoding.legacy.click(column: 1, row: 1)
                == Data([0x1B, 0x5B, 0x4D, 32, 33, 33, 0x1B, 0x5B, 0x4D, 35, 33, 33]))
        #expect(
            TerminalMouseEncoding.legacy.click(column: 400, row: 400)
                == Data([0x1B, 0x5B, 0x4D, 32, 255, 255, 0x1B, 0x5B, 0x4D, 35, 255, 255]))
    }

    @Test func aTapClicksOnlyWhereTheProgramReadsTheMouseAndInTheEncodingItAsked() {
        var tracker = TerminalModeTracker()
        #expect(tracker.clickSequence(column: 2, row: 2) == nil)

        tracker.receive(Data("\u{1B}[?1000h".utf8))
        #expect(tracker.clickSequence(column: 2, row: 3) == TerminalMouseEncoding.legacy.click(column: 2, row: 3))

        tracker.receive(Data("\u{1B}[?1006h".utf8))
        #expect(tracker.clickSequence(column: 2, row: 3) == TerminalMouseEncoding.sgr.click(column: 2, row: 3))

        tracker.receive(Data("\u{1B}[?1000l".utf8))
        #expect(tracker.clickSequence(column: 2, row: 3) == nil)
    }

    @Test(arguments: [1000, 1002, 1003])
    func everyTrackingModeTakesAClickAndAnSGRModeAloneDoesNot(mode: Int) {
        var tracker = TerminalModeTracker()
        tracker.receive(Data("\u{1B}[?1006h".utf8))
        #expect(tracker.clickSequence(column: 1, row: 1) == nil)
        tracker.receive(Data("\u{1B}[?\(mode)h".utf8))
        #expect(tracker.clickSequence(column: 1, row: 1) != nil)
    }

    @Test func bracketedPasteFollowsDECSET2004() {
        var tracker = TerminalModeTracker()
        #expect(!tracker.usesBracketedPaste)

        tracker.receive(Data("\u{1B}[?2004h".utf8))
        #expect(tracker.usesBracketedPaste)

        tracker.receive(Data("\u{1B}[?2004l".utf8))
        #expect(!tracker.usesBracketedPaste)
    }

    @Test func bracketedPasteIsPickedOutOfACombinedModeList() {
        var tracker = TerminalModeTracker()
        tracker.receive(Data("\u{1B}[?1049;1006;2004h".utf8))

        #expect(tracker.usesBracketedPaste)
        #expect(tracker.isAlternateScreen)
        #expect(tracker.usesSGRMouseEncoding)
    }

    @Test func gridMapperAnchorsTheGridAtGhosttysFixedPadding() {
        // Ghostty's default padding is floor(2pt · 96/72 · scale) pixels:
        // 5px = 2.5pt at 2x, 8px = 8/3pt at 3x. Leftover space past the last
        // whole cell stays on the right and bottom, so the origin is fixed.
        let at2x = TerminalGridPointMapper(
            viewSize: CGSize(width: 84, height: 90),
            cellSize: CGSize(width: 10, height: 20),
            columns: 8,
            rows: 4,
            scale: 2)

        #expect(at2x.gridOrigin == CGPoint(x: 2.5, y: 2.5))
        #expect(at2x.cell(at: CGPoint(x: 2.5, y: 2.5)).map(Pair.init) == Pair(1, 1))
        #expect(at2x.cell(at: CGPoint(x: 12.4, y: 22.4)).map(Pair.init) == Pair(1, 1))
        #expect(at2x.cell(at: CGPoint(x: 12.5, y: 22.5)).map(Pair.init) == Pair(2, 2))
        // Touches in the padding and past the last cell fall on the edge.
        #expect(at2x.cell(at: CGPoint(x: 0, y: 0)).map(Pair.init) == Pair(1, 1))
        #expect(at2x.cell(at: CGPoint(x: 999, y: 999)).map(Pair.init) == Pair(8, 4))

        let at3x = TerminalGridPointMapper(
            viewSize: CGSize(width: 84, height: 90),
            cellSize: CGSize(width: 10, height: 20),
            columns: 8,
            rows: 4,
            scale: 3)
        #expect(at3x.gridOrigin == CGPoint(x: 8.0 / 3, y: 8.0 / 3))
    }

    @Test func gridMapperRejectsAnUnmeasuredGrid() {
        let mapper = TerminalGridPointMapper(
            viewSize: CGSize(width: 390, height: 720),
            cellSize: .zero,
            columns: 80,
            rows: 24,
            scale: 3)
        #expect(mapper.cell(at: CGPoint(x: 10, y: 10)) == nil)
    }

    /// Tuple results are not `Equatable`; this keeps the expectations readable.
    private struct Pair: Equatable {
        let column: Int
        let row: Int

        init(_ cell: (column: Int, row: Int)) {
            column = cell.column
            row = cell.row
        }

        init(_ column: Int, _ row: Int) {
            self.column = column
            self.row = row
        }
    }
}

/// How the phone reads a grid pair: which whole-row shift, if any, the rows
/// prove. Declining is the safe answer; a wrong shift moves the picture.
@Suite("Row shift matcher")
struct RowShiftMatcherTests {
    private static func screen(_ range: Range<Int>) -> [String] {
        range.map { "line \($0): the quick brown fox \($0)" }
    }

    private let matcher = RowShiftMatcher(maximumShift: 12)

    @Test func anUnchangedScreenIsShiftZero() {
        let rows = Self.screen(0..<30)
        #expect(matcher.match(old: rows, new: rows) == .shift(0))
    }

    @Test func olderRowsArrivingAtTheTopIsAPositiveShift() {
        let old = Self.screen(10..<40)
        let new = Self.screen(7..<37)
        #expect(matcher.match(old: old, new: new) == .shift(3))
    }

    @Test func newerRowsArrivingAtTheBottomIsANegativeShift() {
        let old = Self.screen(10..<40)
        let new = Self.screen(12..<42)
        #expect(matcher.match(old: old, new: new) == .shift(-2))
    }

    @Test func repeatedRowsNeverVoteButTheUniqueOnesStillAlign() {
        let rule = String(repeating: "-", count: 40)
        var old = Self.screen(0..<8) + Array(repeating: rule, count: 12) + Self.screen(8..<18)
        var new = Self.screen(0..<9) + Array(repeating: rule, count: 12) + Self.screen(9..<18)
        old = Array(old.prefix(30))
        new = Array(new.prefix(30))
        #expect(matcher.match(old: old, new: new) == .shift(0))
        let moved = Array(Self.screen(100..<101) + old.dropLast())
        #expect(matcher.match(old: old, new: moved) == .shift(1))
    }

    @Test func aScreenOfIdenticalRowsProvesNothing() {
        let rows = Array(repeating: "same", count: 30)
        #expect(matcher.match(old: rows, new: rows) == .unmatched)
    }

    @Test func aFullRedrawProvesNothing() {
        #expect(matcher.match(old: Self.screen(0..<30), new: Self.screen(500..<530)) == .unmatched)
    }

    @Test func oneSharedRowIsNotEnough() {
        let old = Self.screen(0..<30)
        var new = Self.screen(100..<130)
        new[9] = old[7]
        #expect(matcher.match(old: old, new: new) == .unmatched)
    }

    @Test func twoShiftsWithTheSameVoteAreAmbiguous() {
        let old = ["a1", "b2", "c3", "d4", "e5", "f6", "g7", "h8"]
        let new = ["x", "a1", "b2", "e5", "f6", "y", "z", "w"]
        #expect(matcher.match(old: old, new: new) == .ambiguous)
    }

    @Test func aShiftBeyondTheSearchRangeIsNotProposed() {
        let old = Self.screen(20..<50)
        let new = Self.screen(0..<30)
        #expect(matcher.match(old: old, new: new) == .unmatched)
    }

    @Test func aWinningShiftBeyondTheRangeIsNotReplacedByAWeakerNearOne() {
        let narrow = RowShiftMatcher(maximumShift: 3)
        let old = Self.screen(0..<30)
        var new = (0..<30).map { "other \($0)" }
        for index in 0..<5 { new[index + 4] = old[index] }
        for index in 10..<12 { new[index + 1] = old[index] }
        #expect(narrow.match(old: old, new: new) == .unmatched)
    }

    @Test func blankRowsNeverVote() {
        let old = [""] + Self.screen(0..<5) + ["", ""]
        let new = ["", ""] + Self.screen(0..<5) + [""]
        #expect(matcher.match(old: old, new: new) == .shift(1))
    }
}

/// What the phone may still ask of the Host while earlier commands are
/// unanswered or unseen. Replies say what was dispatched; only grids show
/// movement.
@Suite("Scroll intent ledger")
struct ScrollIntentLedgerTests {
    private func ms(_ value: Int) -> Duration { .milliseconds(value) }

    @Test func oneRPCIsInFlightAtATime() {
        var ledger = ScrollIntentLedger()
        #expect(ledger.canDispatch(target: 1, at: ms(0)))
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        #expect(!ledger.canDispatch(target: 2, at: ms(5)))
        ledger.reply(id, .sent, afterSeq: 4, at: ms(30))
        #expect(!ledger.canDispatch(target: 2, at: ms(40)))
        #expect(ledger.canDispatch(target: 2, at: ms(46)))
    }

    @Test func twoUnobservedCommandsHoldBackAThird() {
        var ledger = ScrollIntentLedger()
        for step in 0..<2 {
            let id = ledger.dispatch(direction: .older, target: step + 1, at: ms(step * 100))
            ledger.reply(id, .sent, afterSeq: 1, at: ms(step * 100 + 20))
        }
        #expect(ledger.unresolved == 2)
        #expect(!ledger.canDispatch(target: 3, at: ms(300)))
    }

    @Test func aMatchedShiftCreditsTheOldestCommandOnlyWhenItIsCompatible() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.reply(id, .sent, afterSeq: 4, at: ms(20))
        let observed1 = ledger.observe(shift: 3, seq: 4, at: ms(60))
        #expect(!observed1)
        let observed2 = ledger.observe(shift: -3, seq: 5, at: ms(60))
        #expect(!observed2)
        let observed3 = ledger.observe(shift: 7, seq: 5, at: ms(60))
        #expect(!observed3)
        let observed4 = ledger.observe(shift: 0, seq: 5, at: ms(60))
        #expect(!observed4)
        #expect(ledger.unresolved == 1)
        let observed5 = ledger.observe(shift: 3, seq: 5, at: ms(80))
        #expect(observed5)
        #expect(ledger.unresolved == 0)
    }

    @Test func aFirstCommandIsWrittenOffAfter800msFromDispatchOr300msAfterItsAck() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.reply(id, .sent, afterSeq: 1, at: ms(600))
        ledger.expire(at: ms(899))
        #expect(ledger.unresolved == 1)
        ledger.expire(at: ms(900))
        #expect(ledger.unresolved == 0)
    }

    @Test func expiryNamesTheCommandsItWroteOffAndTheOldestIsKnown() {
        var ledger = ScrollIntentLedger()
        ledger.gridArrived()
        let first = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.reply(first, .sent, afterSeq: 1, at: ms(10))
        let second = ledger.dispatch(direction: .older, target: 2, at: ms(100))
        ledger.reply(second, .sent, afterSeq: 1, at: ms(110))
        #expect(ledger.oldestID == first)
        #expect(ledger.expire(at: ms(320)) == [first])
        #expect(ledger.oldestID == second)
        #expect(ledger.expire(at: ms(320)).isEmpty)
    }

    @Test func onlyAGridNewerThanACommandsFenceMovesTheWriteOffTo300ms() {
        var ledger = ScrollIntentLedger()
        let first = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.reply(first, .sent, afterSeq: 5, at: ms(20))
        ledger.gridArrived(seq: 5)
        let second = ledger.dispatch(direction: .older, target: 2, at: ms(100))
        ledger.reply(second, .sent, afterSeq: 5, at: ms(120))
        ledger.expire(at: ms(420))
        #expect(ledger.unresolved == 2, "the grid at the fence cannot show either command")

        var seen = ScrollIntentLedger()
        let early = seen.dispatch(direction: .older, target: 1, at: ms(0))
        seen.reply(early, .sent, afterSeq: 5, at: ms(20))
        seen.gridArrived(seq: 6)
        let later = seen.dispatch(direction: .older, target: 2, at: ms(100))
        seen.reply(later, .sent, afterSeq: 6, at: ms(120))
        seen.expire(at: ms(420))
        #expect(seen.unresolved == 1, "a newer grid has been seen, so the second is written off at 300 ms")
    }

    @Test func afterAGridTheWriteOffIs300ms() {
        var ledger = ScrollIntentLedger()
        ledger.gridArrived()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.reply(id, .sent, afterSeq: 1, at: ms(20))
        ledger.expire(at: ms(319))
        #expect(ledger.unresolved == 1)
        ledger.expire(at: ms(320))
        #expect(ledger.unresolved == 0)
    }

    @Test func aLateQueuedReplyStopsTheRestOfTheGestureEvenAfterAReversal() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        #expect(!ledger.canDispatch(target: -1, at: ms(10)))
        ledger.reply(id, .queued, afterSeq: 1, at: ms(200))
        #expect(!ledger.canDispatch(target: -1, at: ms(300)))
        ledger.beginGesture()
        #expect(ledger.canDispatch(target: 1, at: ms(400)))
    }

    @Test func anUnknownDeliveryStopsTheGestureToo() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .newer, target: -1, at: ms(0))
        ledger.reply(id, .unknown, afterSeq: nil, at: ms(100))
        #expect(!ledger.canDispatch(target: -2, at: ms(500)))
    }

    @Test func aCommandWithoutItsReplyKeepsTheSlotThroughTheWriteOffTime() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.expire(at: ms(800))
        #expect(ledger.unresolved == 1)
        #expect(!ledger.canDispatch(target: -1, at: ms(900)))
        ledger.reply(id, .queued, afterSeq: 1, at: ms(1000))
        #expect(!ledger.canDispatch(target: -1, at: ms(1100)))
    }

    @Test func aGridThatBeatsItsReplyCreditsNothing() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        let observed6 = ledger.observe(shift: 3, seq: 9, at: ms(50))
        #expect(!observed6)
        ledger.reply(id, .sent, afterSeq: 4, at: ms(60))
        #expect(ledger.unresolved == 1)
    }

    @Test func aRefusedCommandCostsNoAttemptAndMovesNothing() {
        var ledger = ScrollIntentLedger()
        let id = ledger.dispatch(direction: .older, target: 1, at: ms(0))
        ledger.refused(id, at: ms(10))
        #expect(ledger.unresolved == 0)
        #expect(ledger.canDispatch(target: 1, at: ms(40)))
    }

    @Test func aTargetGetsTwoAttemptsAndAPauseDoesNotRefreshThem() {
        var ledger = ScrollIntentLedger()
        for round in 0..<2 {
            let base = round * 1000
            #expect(ledger.canDispatch(target: 4, at: ms(base)))
            let id = ledger.dispatch(direction: .older, target: 4, at: ms(base))
            ledger.reply(id, .sent, afterSeq: 1, at: ms(base + 20))
            ledger.expire(at: ms(base + 900))
        }
        #expect(!ledger.canDispatch(target: 4, at: ms(1950)))
        #expect(!ledger.canDispatch(target: 5, at: ms(1950)))
        #expect(!ledger.canDispatch(target: 4, at: ms(3500)))
        #expect(ledger.canDispatch(target: 5, at: ms(3500)))
    }
}
