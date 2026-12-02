import CoreGraphics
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
        var shown: [(offset: CGFloat, easing: Bool)] = []
        var presented: CGFloat = 0
        var unreadable = false

        var rows: [String] { (0..<rowCount).map { "line \(top + $0) of the document" } }

        func hostScrolls(_ lines: Int) {
            top -= lines
        }

        func present() {
            frame += 1
        }

        func redraw() {
            top += 5_000
        }

        lazy var surface = TerminalScrollSlideDriver.Surface(
            rowTexts: { [unowned self] in unreadable ? nil : rows },
            frameToken: { [unowned self] in "frame \(frame)" },
            rowHeight: { [unowned self] in rowHeight },
            rows: { [unowned self] in rowCount },
            presentedOffset: { [unowned self] in presented },
            show: { [unowned self] offset, easing in
                shown.append((offset, easing))
                presented = offset
            })
    }

    private func make() -> (TerminalScrollSlideDriver, Fake) {
        let fake = Fake()
        return (TerminalScrollSlideDriver(surface: fake.surface), fake)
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
        #expect(fake.shown.last?.offset == 10)
    }

    @Test func aFrameThatNeverShowsIsAppliedAfterItsDeadlineTicks() {
        let (driver, fake) = make()
        driver.begin(at: ms(0))
        driver.drag(by: 70, at: ms(8))
        fake.hostScrolls(3)
        driver.tick(at: ms(16))
        driver.tick(at: ms(24))
        #expect(fake.shown.last?.offset == 70)
        driver.tick(at: ms(32))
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
}
