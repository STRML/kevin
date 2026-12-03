import CoreGraphics
import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Terminal scroll slide driver")
struct TerminalScrollSlideDriverTests {
    /// A document the Host scrolls through, a viewport of it, and the
    /// picture's offset as the driver last set it.
    private final class Fake {
        let rowCount = 12
        let rowHeight: CGFloat = 20
        var top = 100
        var frame = 0
        /// Whether the frame token can be read at all.
        var tokenless = false
        var shown: [(offset: CGFloat, easing: Bool)] = []
        var presented: CGFloat = 0
        var unreadable = false
        /// Rows the screen is shorter by, as after a resize.
        var drop = 0
        /// Rows at the top left empty, as a screen with a blank margin.
        var blankTop = 0
        var eligible = true
        var canPin = true
        var pinned: [TerminalPinnedBands] = []
        /// Rows kept still at the top and bottom, as a chat TUI keeps a header and its input box.
        var header = 0
        var footer = 0
        /// Whether the picture's pixels can be read, and the rows asked about.
        var pixelsEnabled = false
        var painted = 0
        var paintedRows: [Int: Int] = [:]
        var probed: [Int] = []
        /// Whether output arrived lately, and how often the rows were read.
        var outputFresh = true
        var textReads = 0

        var rows: [String] {
            (0..<(rowCount - drop)).map { index in
                if index < blankTop { return "" }
                if index < header { return "header \(index)" }
                if index >= rowCount - footer { return "input \(index)" }
                return "line \(top + index) of the document"
            }
        }

        func hostScrolls(_ lines: Int) {
            top -= lines
        }

        func present() {
            frame += 1
        }

        /// The new frame's pixels reach the screen, a frame after its token.
        func paint() {
            painted += 1
        }

        /// Only one row's pixels change, as when a frame has reached some rows first.
        func paint(row: Int) {
            paintedRows[row, default: 0] += 1
        }

        func redraw() {
            top += 5_000
        }

        lazy var surface = TerminalScrollSlideDriver.Surface(
            rowTexts: { [unowned self] in
                textReads += 1
                return unreadable ? nil : rows
            },
            frameToken: { [unowned self] in tokenless ? nil : "frame \(frame)" },
            rowHeight: { [unowned self] in rowHeight },
            rows: { [unowned self] in rowCount },
            presentedOffset: { [unowned self] in presented },
            show: { [unowned self] offset, easing in
                shown.append((offset, easing))
                presented = offset
            },
            isEligible: { [unowned self] in eligible },
            pin: { [unowned self] bands in
                pinned.append(bands)
                return canPin || bands.isEmpty
            },
            rowPixels: { [unowned self] row in
                probed.append(row)
                return pixelsEnabled ? painted * 1000 + (paintedRows[row] ?? 0) : nil
            },
            outputIsFresh: { [unowned self] in outputFresh })
    }

    private func make(known: Bool = true) -> (TerminalScrollSlideDriver, Fake) {
        let fake = Fake()
        return (TerminalScrollSlideDriver(surface: fake.surface, bandsKnown: known), fake)
    }

    private func ms(_ value: Int) -> Duration { .milliseconds(value) }

    @Test func thePictureFollowsTheFingerBeforeAnyFrameComes() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 6, at: ms(8))
        driver.drag(by: 11, at: ms(16))
        #expect(fake.shown.map(\.offset) == [6, 17])
        #expect(fake.shown.allSatisfy { !$0.easing })
    }

    @Test func aFrameThatMovedRowsTakesThemOffOnceItIsOnScreen() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        #expect(fake.shown.last?.offset == 70)
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aFrameThatNeverShowsIsAppliedAfterItsDeadlineTicks() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        driver.tick(at: ms(24))
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aFrameIsTakenOffTheOffsetOneDisplayFrameAfterItsTokenChanges() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func theOffsetWaitsForTheChangedRowsPixelsNotForTheToken() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == 70)
        fake.paint()
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func pixelsAlreadyShownWhenTheNewRowsAreFirstReadTakeTheRowsOffOnThatTick() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        fake.present()
        fake.paint()
        driver.tick(at: ms(16))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aTokenThatMovesBeforeThePixelsLeavesTheOffsetUntilThePixelTick() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        fake.present()
        driver.tick(at: ms(16))
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == 70)
        fake.paint()
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func pixelsThatNeverChangeLeaveTheOffsetUntilTheDeadline() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func theProbedRowIsOnTheSideTheOffsetKeepsInView() {
        let (down, downFake) = make()
        downFake.pixelsEnabled = true
        down.begin(at: ms(0))
        down.drag(by: 70, at: ms(8))
        downFake.hostScrolls(3)
        down.tick(at: ms(16))
        downFake.paint(row: downFake.rowCount - 1)
        down.tick(at: ms(24))
        #expect(downFake.shown.last?.offset == 70)
        downFake.paint(row: 0)
        down.tick(at: ms(32))
        #expect(downFake.shown.last?.offset == 10)
        let (up, upFake) = make()
        upFake.pixelsEnabled = true
        up.begin(at: ms(0))
        up.drag(by: -70, at: ms(8))
        up.tick(at: ms(12))
        upFake.hostScrolls(-3)
        up.tick(at: ms(16))
        upFake.paint(row: 0)
        up.tick(at: ms(24))
        #expect(upFake.shown.last?.offset == -70)
        upFake.paint(row: upFake.rowCount - 1)
        up.tick(at: ms(32))
        #expect(upFake.shown.last?.offset == -10)
    }

    @Test func aFrameThatLeavesTheVisibleEndRowUnchangedHasNoProbeAndWaitsOnTheToken() {
        let (down, downFake) = make()
        downFake.pixelsEnabled = true
        downFake.header = 1
        down.begin(at: ms(0))
        down.drag(by: 70, at: ms(8))
        downFake.hostScrolls(3)
        down.tick(at: ms(16))
        downFake.paint(row: downFake.rowCount - 1)
        down.tick(at: ms(24))
        down.tick(at: ms(32))
        #expect(downFake.shown.last?.offset == 70)
        down.tick(at: ms(40))
        #expect(downFake.shown.last?.offset == 10)
        let (up, upFake) = make()
        upFake.pixelsEnabled = true
        upFake.footer = 1
        up.begin(at: ms(0))
        up.drag(by: -70, at: ms(8))
        up.tick(at: ms(12))
        upFake.hostScrolls(-3)
        up.tick(at: ms(16))
        upFake.paint(row: 0)
        up.tick(at: ms(24))
        up.tick(at: ms(32))
        #expect(upFake.shown.last?.offset == -70)
        up.tick(at: ms(40))
        #expect(upFake.shown.last?.offset == -10)
    }

    @Test func aSecondDragWithNoReadableTokenNeverTakesItsBaselineFromTheFirst() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        fake.paint()
        driver.lift(gliding: false, at: ms(16))
        _ = driver.tick(at: ms(16) + TerminalScrollSlideDriver.settleAfter)
        #expect(!driver.needsTicks)
        fake.tokenless = true
        driver.begin(at: ms(600))
        driver.drag(by: 70, at: ms(608))
        fake.hostScrolls(3)
        driver.tick(at: ms(616))
        #expect(fake.shown.last?.offset == 70)
        fake.paint()
        driver.tick(at: ms(624))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func reversingTheDragForgetsTheBaselineSoAFrameWaitsOnTheTokenInsteadOfAMovedMask() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        driver.drag(by: -120, at: ms(16))
        fake.hostScrolls(-3)
        fake.paint(row: 0)
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == -50)
        fake.present()
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == -50)
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func reversingWhileAFrameWaitsOnItsProbeDoesNotTakeAMovedMaskForNewPixels() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        #expect(fake.shown.last?.offset == 70)
        driver.drag(by: -120, at: ms(18))
        fake.paint(row: 0)
        fake.paint(row: fake.rowCount - 1)
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == -50)
        fake.present()
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == -50)
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == -110)
    }

    @Test func ticksWithNoOutputBeforeThemDoNotReadTheRows() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        fake.outputFresh = false
        let afterBegin = fake.textReads
        for step in 0..<20 { driver.tick(at: ms(16 + 4 * step)) }
        #expect(fake.textReads == afterBegin)
        fake.outputFresh = true
        fake.hostScrolls(3)
        driver.tick(at: ms(100))
        #expect(fake.textReads == afterBegin + 1)
        fake.present()
        driver.tick(at: ms(108))
        driver.tick(at: ms(116))
        #expect(fake.shown.last?.offset == -30)
    }

    @Test func rowsThatBecomeReadableAfterTheOutputWindowAreReadWhenTheirFrameIsDrawn() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.outputFresh = false
        for step in 0..<10 { driver.tick(at: ms(16 + 4 * step)) }
        fake.hostScrolls(3)
        let reads = fake.textReads
        driver.tick(at: ms(60))
        #expect(fake.textReads == reads)
        fake.present()
        driver.tick(at: ms(64))
        #expect(fake.textReads == reads + 1)
        driver.tick(at: ms(72))
        driver.tick(at: ms(80))
        driver.tick(at: ms(88))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func rowsThatBecomeReadableAfterTheTokenMovedAreReadOnTheNextTicks() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.outputFresh = false
        for step in 0..<10 { driver.tick(at: ms(16 + 4 * step)) }
        fake.present()
        driver.tick(at: ms(60))
        fake.hostScrolls(3)
        let reads = fake.textReads
        driver.tick(at: ms(64))
        #expect(fake.textReads == reads + 1)
        fake.present()
        driver.tick(at: ms(72))
        driver.tick(at: ms(80))
        driver.tick(at: ms(88))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func pixelsThatMoveBeforeTheirRowsAreReadAreStillComparedWithThePixelsBeforeTheToken() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.outputFresh = false
        for step in 0..<10 { driver.tick(at: ms(16 + 4 * step)) }
        fake.present()
        fake.paint()
        driver.tick(at: ms(60))
        fake.hostScrolls(3)
        driver.tick(at: ms(64))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aNewTouchClearsTheRowReadAllowanceOfTheLastOne() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.outputFresh = false
        for step in 0..<10 { driver.tick(at: ms(16 + 4 * step)) }
        fake.present()
        driver.tick(at: ms(60))
        driver.begin(at: ms(70))
        let reads = fake.textReads
        driver.tick(at: ms(78))
        driver.tick(at: ms(86))
        #expect(fake.textReads == reads)
    }

    @Test func theRowReadAllowanceAfterAMovedTokenRunsOut() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.outputFresh = false
        for step in 0..<10 { driver.tick(at: ms(16 + 4 * step)) }
        fake.present()
        driver.tick(at: ms(60))
        for step in 0..<2 { driver.tick(at: ms(64 + 4 * step)) }
        let reads = fake.textReads
        for step in 0..<10 { driver.tick(at: ms(80 + 4 * step)) }
        #expect(fake.textReads == reads)
    }

    @Test func aPaneThatKeepsUpdatingKeepsTheContentWhereTheFingerPutIt() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        var clock = 16
        for _ in 0..<10 {
            fake.hostScrolls(1)
            fake.present()
            fake.paint()
            driver.tick(at: ms(clock))
            clock += 8
        }
        let expected: CGFloat = -130
        #expect(fake.shown.last?.offset == expected)
    }

    @Test func aQuietScreenCostsNoPixelReadsAndAMovedTokenCostsTwoTicksOfThem() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        let afterBegin = fake.probed.count
        for step in 0..<20 { driver.tick(at: ms(16 + 4 * step)) }
        #expect(fake.probed.count == afterBegin + 1)
        fake.present()
        for step in 20..<40 { driver.tick(at: ms(16 + 4 * step)) }
        #expect(fake.probed.count == afterBegin + 1 + 2)
    }

    @Test func aCompensationReadsTheProbedRowOnceAndKeepsThatReadAsTheNewBaseline() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        fake.paint()
        let before = fake.probed.count
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == 10)
        #expect(fake.probed.count == before + 1)
        fake.hostScrolls(3)
        fake.present()
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 10)
        fake.paint()
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == -50)
    }

    @Test func aCompensationThatMovesThePinnedBandsReadsTheRowAgainUnderTheNewMask() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        fake.footer = 2
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        fake.paint()
        let before = fake.probed.count
        driver.tick(at: ms(24))
        #expect(fake.pinned.last == TerminalPinnedBands(top: 0, bottom: 2))
        #expect(fake.probed.count == before + 2)
    }

    @Test func aFrameWhoseOnlyEligibleRowIsTheHiddenEndHasNoProbeAndWaitsOnTheToken() {
        let (driver, fake) = make()
        fake.pixelsEnabled = true
        fake.blankTop = 2
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.paint(row: fake.rowCount - 1)
        driver.tick(at: ms(24))
        driver.tick(at: ms(32))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aTokenThatFirstChangesOnTheLastWaitingTickStillWaitsOneMoreFrame() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        driver.tick(at: ms(24))
        driver.tick(at: ms(32))
        fake.present()
        driver.tick(at: ms(40))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(48))
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func theContentDoesNotMoveWhenAGridArrivesMidDrag() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        var travel: CGFloat = 0
        var landed = 0
        var clock = 0
        for step in 0..<40 {
            clock += 8
            driver.drag(by: 4, at: ms(clock))
            travel += 4
            if step % 9 == 8 {
                fake.hostScrolls(2)
                clock += 8
                driver.tick(at: ms(clock))
                fake.present()
                clock += 8
                driver.tick(at: ms(clock))
                clock += 8
                driver.tick(at: ms(clock))
                landed += 2
            }
            let displayed = CGFloat(landed) * fake.rowHeight + driver.offset
            let expected = travel
            #expect(displayed == expected)
        }
    }

    @Test func aFrameThatCannotBeMatchedEasesThePictureToTheGrid() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        fake.redraw()
        driver.tick(at: ms(16))
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == true)
        #expect(driver.offset == 0)
    }

    @Test func aGridThatNeverComesLeavesThePictureEasedBackAfterTheSettleTime() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 55, at: ms(8))
        driver.lift(gliding: false, at: ms(16))
        #expect(driver.tick(at: ms(100)))
        #expect(fake.shown.last?.offset == 55)
        #expect(!driver.tick(at: ms(16) + TerminalScrollSlideDriver.settleAfter))
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == true)
        #expect(!driver.needsTicks)
    }

    @Test func aGlideKeepsTheSlideAliveUntilItEnds() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        driver.lift(gliding: true, at: ms(16))
        #expect(driver.tick(at: ms(2_000)))
        #expect(fake.shown.last?.offset == 30)
        driver.glideEnded(at: ms(2_000))
        #expect(driver.tick(at: ms(2_100)))
        #expect(!driver.tick(at: ms(2_000) + TerminalScrollSlideDriver.settleAfter))
    }

    @Test func reversingNeverMovesTheContentTheOldWayEvenWhenAnOldGridLands() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 60, at: ms(8))
        var displayed: [CGFloat] = []
        func record(landed: Int) { displayed.append(CGFloat(landed) * fake.rowHeight + driver.offset) }
        var landed = 0
        record(landed: landed)
        driver.drag(by: -15, at: ms(16))
        record(landed: landed)
        fake.hostScrolls(3)
        driver.tick(at: ms(24))
        fake.present()
        driver.tick(at: ms(32))
        driver.tick(at: ms(36))
        landed += 3
        record(landed: landed)
        driver.drag(by: -9, at: ms(40))
        record(landed: landed)
        #expect(zip(displayed, displayed.dropFirst()).allSatisfy { $0 >= $1 })
    }

    @Test func aFarBehindGridNeverLeavesThePictureBeyondOneScreen() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 10, at: ms(8))
        fake.hostScrolls(9)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        let screen: CGFloat = 240
        #expect(abs(driver.offset) <= screen)
        for index in 0..<400 { driver.drag(by: 33, at: ms(30 + index)) }
        #expect(driver.offset == screen)
    }

    @Test func aNewTouchCatchesThePictureWhereItIsMidEase() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 40, at: ms(8))
        driver.lift(gliding: false, at: ms(16))
        _ = driver.tick(at: ms(16) + TerminalScrollSlideDriver.settleAfter)
        fake.presented = 18
        driver.begin(at: ms(400))
        #expect(driver.offset == 18)
        driver.drag(by: 2, at: ms(408))
        #expect(fake.shown.last?.offset == 20)
    }

    @Test func anUnreadableScreenLeavesTheOffsetWhereTheFingerPutIt() {
        let (driver, fake) = make()
        fake.unreadable = true
        driver.begin(at: ms(0))
        driver.drag(by: 25, at: ms(8))
        driver.tick(at: ms(16))
        #expect(fake.shown.last?.offset == 25)
    }

    @Test func cancellingPutsThePictureBackOnTheGridAtOnce() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 25, at: ms(8))
        driver.cancel()
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == false)
        #expect(!driver.needsTicks)
    }

    @Test func rowsThatStayWhereTheyAreArePinnedOnceAFrameShowsThem() {
        let (driver, fake) = make()
        fake.header = 2
        fake.footer = 3
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        #expect(fake.pinned.last == TerminalPinnedBands(top: 2, bottom: 3))
    }

    @Test func aSecondTouchPinsTheKnownBandsBeforeAnyFrameComes() {
        let (driver, fake) = make()
        fake.footer = 3
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        driver.lift(gliding: false, at: ms(30))
        fake.pinned = []
        driver.begin(at: ms(100))
        #expect(fake.pinned == [TerminalPinnedBands(top: 0, bottom: 3)])
    }

    @Test func theContentBetweenPinnedRowsDoesNotMoveWhenAGridArrives() {
        let (driver, fake) = make()
        fake.header = 1
        fake.footer = 2
        driver.begin(at: ms(0))
        driver.drag(by: 50, at: ms(8))
        let before = fake.shown.last?.offset
        fake.hostScrolls(2)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        let after = fake.shown.last?.offset
        #expect(before == 50)
        #expect(after == 10)
        #expect(fake.pinned.last == TerminalPinnedBands(top: 1, bottom: 2))
    }

    @Test func anIneligibleSurfaceEndsTheSlideAndPutsThePictureBack() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 25, at: ms(8))
        fake.eligible = false
        #expect(!driver.tick(at: ms(16)))
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == false)
        #expect(fake.pinned.last == TerminalPinnedBands())
        #expect(!driver.needsTicks)
    }

    @Test func aFingerThatNeverReportsLeavingIsTakenAsLiftedAfterTheStaleTime() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 25, at: ms(8))
        #expect(driver.tick(at: ms(8) + TerminalScrollSlideDriver.settleAfter))
        #expect(!driver.tick(at: ms(8) + TerminalScrollSlideDriver.fingerStale))
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == true)
    }

    @Test func aDelayedFrameFromTheOldDirectionAfterAReversalKeepsTheContentStill() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 60, at: ms(8))
        driver.drag(by: -40, at: ms(16))
        let rowHeight: CGFloat = 20
        let before = fake.shown.last?.offset ?? .nan
        fake.hostScrolls(3)
        driver.tick(at: ms(24))
        fake.present()
        driver.tick(at: ms(32))
        driver.tick(at: ms(36))
        let after = fake.shown.last?.offset ?? .nan
        let landedRows: CGFloat = 3
        #expect(before == 20)
        #expect(after == -40)
        #expect(landedRows * rowHeight + after == before)
    }

    @Test func noSnapshotToPinWithEndsTheSlideSoNoPinnedRowTravels() {
        let (driver, fake) = make()
        fake.footer = 3
        fake.canPin = false
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        #expect(!driver.needsTicks)
        #expect(fake.shown.last?.offset == 0)
        #expect(fake.shown.last?.easing == false)
    }

    @Test func rowsLeftInPlaceByScrollingOutputAreLearnedBeforeAnyTouch() {
        let (driver, fake) = make(known: false)
        fake.header = 1
        fake.footer = 2
        driver.learn()
        fake.hostScrolls(2)
        driver.learn()
        driver.begin(at: ms(0))
        #expect(fake.pinned == [TerminalPinnedBands(top: 1, bottom: 2)])
        driver.drag(by: 9, at: ms(8))
        #expect(fake.shown.last?.offset == 9)
    }

    @Test func aRedrawForgetsTheBandsSoTheNextTouchOnlyWatches() {
        let (driver, fake) = make(known: false)
        fake.footer = 2
        driver.learn()
        fake.hostScrolls(2)
        driver.learn()
        fake.redraw()
        driver.learn()
        driver.begin(at: ms(0))
        driver.drag(by: 9, at: ms(8))
        #expect(fake.pinned.isEmpty)
        #expect(fake.shown.isEmpty)
    }

    @Test func aRedrawMidDragLeavesTheRestOfTheDragOnTheGridAndTeachesTheNextTouch() {
        let (driver, fake) = make()
        fake.footer = 2
        driver.begin(at: ms(0))
        driver.drag(by: 30, at: ms(8))
        fake.redraw()
        driver.tick(at: ms(16))
        let shownAfterRedraw = fake.shown.count
        #expect(fake.shown.last?.offset == 0)
        driver.drag(by: 25, at: ms(24))
        fake.hostScrolls(3)
        driver.tick(at: ms(32))
        fake.present()
        driver.tick(at: ms(40))
        driver.tick(at: ms(44))
        driver.drag(by: 25, at: ms(48))
        #expect(fake.shown.count == shownAfterRedraw)
        #expect(driver.offset == 0)
        driver.lift(gliding: false, at: ms(50))
        #expect(!driver.tick(at: ms(50) + TerminalScrollSlideDriver.settleAfter))
        driver.begin(at: ms(600))
        #expect(fake.pinned.last == TerminalPinnedBands(top: 0, bottom: 2))
        driver.drag(by: 11, at: ms(608))
        #expect(fake.shown.last?.offset == 11)
    }

    @Test func aChangeOfScreenHeightForgetsTheBands() {
        let (driver, fake) = make(known: false)
        fake.footer = 2
        driver.learn()
        fake.hostScrolls(2)
        driver.learn()
        fake.drop = 1
        driver.learn()
        driver.begin(at: ms(0))
        driver.drag(by: 9, at: ms(8))
        #expect(fake.shown.isEmpty)
    }

    @Test func aScreenThatChangedOnlyAtItsEndLearnsNoBands() {
        let (driver, fake) = make(known: false)
        driver.learn()
        fake.footer = 1
        driver.learn()
        driver.begin(at: ms(0))
        driver.drag(by: 9, at: ms(8))
        #expect(fake.pinned.isEmpty)
        #expect(fake.shown.isEmpty)
    }

    @Test func aFirstTouchOnAScreenWithUnknownBandsOnlyWatchesAndTeachesTheNext() {
        let (driver, fake) = make(known: false)
        fake.header = 1
        fake.footer = 2
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        fake.present()
        driver.tick(at: ms(24))
        driver.tick(at: ms(28))
        #expect(fake.shown.isEmpty)
        #expect(fake.pinned.isEmpty)
        driver.lift(gliding: false, at: ms(30))
        #expect(!driver.tick(at: ms(30) + TerminalScrollSlideDriver.settleAfter))
        #expect(fake.shown.isEmpty)
        driver.begin(at: ms(500))
        #expect(fake.pinned == [TerminalPinnedBands(top: 1, bottom: 2)])
        driver.drag(by: 11, at: ms(508))
        #expect(fake.shown.last?.offset == 11)
    }

    @Test func theSlideIsOnOnAFreshInstallAndCanBeDisabled() throws {
        let suite = "slide-setting-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TerminalScrollSlideDriver.isEnabled(in: defaults))
        defaults.set(false, forKey: TerminalScrollSlideDriver.defaultsKey)
        #expect(!TerminalScrollSlideDriver.isEnabled(in: defaults))
        defaults.set(true, forKey: TerminalScrollSlideDriver.defaultsKey)
        #expect(TerminalScrollSlideDriver.isEnabled(in: defaults))
    }

    @Test func compositingHooksClampOffsetStitchShiftsAndInvalidateOnRedraw() {
        let fake = Fake()
        var bufferedBelow: CGFloat = 0
        var commits: [(shift: Int, rowHeight: CGFloat)] = []
        var begins = 0
        var invalidations = 0
        var surface = fake.surface
        surface.clampOffset = { virtual, rowHeight in
            TerminalScrollCompositeMath.compositedOffset(
                virtualOffset: virtual,
                rowHeight: rowHeight,
                bufferedAbove: 0,
                bufferedBelow: bufferedBelow)
        }
        surface.onSlideDidBegin = { begins += 1 }
        surface.onCommitShift = { shift, rowHeight, _ in
            commits.append((shift, rowHeight))
            if shift > 0 { bufferedBelow += CGFloat(shift) * rowHeight }
        }
        surface.onInvalidateComposite = {
            invalidations += 1
            bufferedBelow = 0
        }

        let driver = TerminalScrollSlideDriver(surface: surface, bandsKnown: true)
        driver.begin(at: ms(0))
        #expect(begins == 1)

        // Sub-row 7 pt drag stays 1:1; 70 pt unseen over-drag clamps <= 0.85 * rowHeight (17 pt).
        driver.drag(by: 7, at: ms(8))
        #expect(fake.shown.last?.offset == 7)
        driver.drag(by: 63, at: ms(16))
        let clamped = fake.shown.last?.offset ?? 0
        #expect(clamped > 11 && clamped <= 0.85 * fake.rowHeight + 1e-6)

        // Host commits +3 rows (60 pt); remaining offset is 10 pt (exact 1:1 <= 0.55 * 20).
        fake.hostScrolls(3)
        driver.tick(at: ms(24))
        fake.present()
        driver.tick(at: ms(32))
        driver.tick(at: ms(40))
        #expect(commits.count == 1 && commits[0].shift == 3)
        #expect(fake.shown.last?.offset == 10)

        // Reverse drag into newly buffered 60 pt below-edge strips stays strict 1:1 (-45 pt).
        driver.drag(by: -55, at: ms(48))
        #expect(fake.shown.last?.offset == -45)

        // Full-screen redraw invalidates cached strips cleanly.
        fake.redraw()
        driver.tick(at: ms(56))
        #expect(invalidations == 1)
    }

    @Test func idleOutputBetweenGesturesAndLearnEditsInvalidateStaleComposite() {
        let fake = Fake()
        var invalidations = 0
        var begins = 0
        var surface = fake.surface
        surface.clampOffset = { virtual, rowHeight in
            TerminalScrollCompositeMath.compositedOffset(
                virtualOffset: virtual, rowHeight: rowHeight, bufferedAbove: 0, bufferedBelow: 0)
        }
        surface.onSlideDidBegin = { begins += 1 }
        surface.onInvalidateComposite = { invalidations += 1 }

        let driver = TerminalScrollSlideDriver(surface: surface, bandsKnown: true)
        driver.learn()
        driver.begin(at: ms(0))
        driver.drag(by: 7, at: ms(8))
        driver.lift(gliding: false, at: ms(16))
        _ = driver.tick(at: ms(16) + TerminalScrollSlideDriver.settleAfter)
        #expect(!driver.needsTicks)
        #expect(invalidations == 0)

        // Case A: back-to-back gesture with unchanged rows preserves cache while refreshing baseline.
        driver.begin(at: ms(500))
        #expect(begins == 2)
        #expect(invalidations == 0)
        driver.lift(gliding: false, at: ms(508))
        _ = driver.tick(at: ms(508) + TerminalScrollSlideDriver.settleAfter)

        // Case B: idle screen change detected directly on next begin(at:) even before learn() runs.
        fake.hostScrolls(1)
        driver.begin(at: ms(1_000))
        #expect(begins == 3)
        #expect(invalidations == 1)
        driver.lift(gliding: false, at: ms(1_008))
        _ = driver.tick(at: ms(1_008) + TerminalScrollSlideDriver.settleAfter)

        // Case C: idle middle-screen change (e.g. footer/header or shift(0) edit) during learn() invalidates.
        driver.learn()
        fake.footer = 1
        driver.learn()
        #expect(invalidations == 2)
    }
}
