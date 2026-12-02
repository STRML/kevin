import CoreGraphics
import Testing

@testable import Heeler

@Suite("Terminal scroll slide")
struct TerminalScrollSlideTests {
    private func slide() -> TerminalScrollSlide {
        TerminalScrollSlide(rowHeight: 20, screenRows: 30)
    }

    @Test func theOffsetFollowsTheFingerOneToOneBetweenGrids() {
        var slide = slide()
        var travel: CGFloat = 0
        for step: CGFloat in [3, 7.5, 0.25, 11, -4, -9.75, 2] {
            slide.drag(by: step)
            travel += step
            #expect(slide.offset == travel)
            #expect(slide.displayed == travel)
        }
    }

    @Test func aGridArrivingMidDragKeepsTheVisibleContentWhereItWas() {
        var slide = slide()
        slide.drag(by: 70)
        let before = slide.displayed
        slide.gridShifted(rows: 3)
        #expect(slide.displayed == before)
        let expectedOffset: CGFloat = 10
        #expect(slide.offset == expectedOffset)
        slide.drag(by: 5)
        #expect(slide.displayed == before + 5)
    }

    @Test func aGridThatMovedMoreThanTheFingerStillLeavesTheContentInPlace() {
        var slide = slide()
        slide.drag(by: 25)
        slide.gridShifted(rows: 3)
        #expect(slide.displayed == 25)
        #expect(slide.offset == -35)
    }

    @Test func reversingMidDragNeverMovesTheContentTheOldWay() {
        var slide = slide()
        slide.drag(by: 50)
        var last = slide.displayed
        func check() {
            #expect(slide.displayed <= last)
            last = slide.displayed
        }
        slide.drag(by: -10)
        check()
        slide.gridShifted(rows: 2)
        check()
        slide.drag(by: -3)
        check()
        slide.gridShifted(rows: 1)
        check()
        slide.drag(by: -20)
        check()
        let expectedDisplayed: CGFloat = 17
        #expect(slide.displayed == expectedDisplayed)
    }

    @Test func aMissedGridNeverLeavesTheOffsetBeyondOneScreen() {
        var slide = slide()
        for _ in 0..<100 { slide.drag(by: 37) }
        #expect(slide.offset == slide.limit)
        #expect(slide.limit == 600)
        for _ in 0..<200 { slide.drag(by: -41) }
        #expect(slide.offset == -slide.limit)
    }

    @Test func aGridFarBehindTheFingerNeverLeavesTheOffsetBeyondOneScreen() {
        var slide = slide()
        slide.gridShifted(rows: 500)
        #expect(slide.limit == 600)
        #expect(slide.offset == -slide.limit)
        slide.gridShifted(rows: -1_000)
        #expect(slide.offset == slide.limit)
    }

    @Test func abandoningTheSlideHandsBackTheOffsetAndZeroesIt() {
        var slide = slide()
        slide.drag(by: 33)
        let held = slide.abandon()
        #expect(held == 33)
        #expect(slide.offset == 0)
        #expect(slide.abandon() == 0)
    }

    @Test func liftingWithVelocityDeceleratesAndStops() throws {
        var momentum = try #require(TerminalTouchMomentum(velocity: 1_800))
        var steps: [CGFloat] = []
        while let step = momentum.advance(elapsed: 1.0 / 60.0) {
            steps.append(step)
            if steps.count > 2_000 { break }
        }
        #expect(steps.count > 10)
        #expect(steps.count <= 2_000)
        #expect(steps.allSatisfy { $0 > 0 })
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 })
        #expect(momentum.advance(elapsed: 1.0 / 60.0) == nil)
    }

    @Test func aSlowLiftStartsNoGlideAndAFastOneIsCapped() throws {
        #expect(TerminalTouchMomentum(velocity: 79) == nil)
        #expect(TerminalTouchMomentum(velocity: -79) == nil)
        let fast = try #require(TerminalTouchMomentum(velocity: -50_000))
        #expect(fast.velocity == -TerminalTouchMomentum.maximumSpeed)
    }

    @Test func aLongFrameMovesNoMoreThanTheLongestFrameAllows() throws {
        var momentum = try #require(TerminalTouchMomentum(velocity: 1_200))
        let step = momentum.advance(elapsed: 5)
        let moved = try #require(step)
        #expect(abs(moved - 40) < 1e-9)
    }
}
