import Foundation
import Testing

@testable import Heeler

@Suite("Chat catch-up signal")
struct ChatCatchUpTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test func savedRowsShowUpdatingUntilTheTransportAnswers() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: true, at: start)
        #expect(catchUp.presentation(at: start) == .updating)
        #expect(catchUp.presentation(at: start.addingTimeInterval(30)) == .updating)
    }

    @Test func aCurrentReadTurnsItIntoUpToDateThenClears() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: true, at: start)
        catchUp.readSucceeded(at: start.addingTimeInterval(0.4))
        #expect(catchUp.presentation(at: start.addingTimeInterval(0.5)) == .upToDate)
        #expect(catchUp.presentation(at: start.addingTimeInterval(0.4 + ChatCatchUp.upToDateDuration + 0.01)) == .none)
    }

    @Test func aLaterReadDoesNotFlashUpToDateAgain() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: true, at: start)
        catchUp.readSucceeded(at: start.addingTimeInterval(0.4))
        catchUp.readSucceeded(at: start.addingTimeInterval(10))
        #expect(catchUp.presentation(at: start.addingTimeInterval(10.1)) == .none)
    }

    @Test func aDownLinkCountsSeconds() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: true, at: start)
        catchUp.linkDown(at: start.addingTimeInterval(1))
        #expect(catchUp.presentation(at: start.addingTimeInterval(1)) == .reconnecting(seconds: 0))
        #expect(catchUp.presentation(at: start.addingTimeInterval(5.5)) == .reconnecting(seconds: 4))
    }

    @Test func aDownLinkKeepsItsOriginalStartWhenReportedAgain() {
        var catchUp = ChatCatchUp()
        catchUp.linkDown(at: start)
        catchUp.linkDown(at: start.addingTimeInterval(3))
        #expect(catchUp.presentation(at: start.addingTimeInterval(4)) == .reconnecting(seconds: 4))
    }

    @Test func aReadAfterReconnectingEndsInUpToDate() {
        var catchUp = ChatCatchUp()
        catchUp.linkDown(at: start)
        catchUp.readSucceeded(at: start.addingTimeInterval(6))
        #expect(catchUp.presentation(at: start.addingTimeInterval(6.1)) == .upToDate)
    }

    @Test func theLinkComingBackReturnsToUpdating() {
        var catchUp = ChatCatchUp()
        catchUp.linkDown(at: start)
        catchUp.linkUp()
        #expect(catchUp.presentation(at: start.addingTimeInterval(9)) == .updating)
    }

    @Test func leavingTheChatClearsTheSignal() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: true, at: start)
        catchUp.hidden()
        #expect(catchUp.presentation(at: start.addingTimeInterval(1)) == .none)
        catchUp.shown(hasSavedCopy: true, at: start.addingTimeInterval(60))
        #expect(catchUp.presentation(at: start.addingTimeInterval(60)) == .updating)
    }

    @Test func savedRowsThatLandAfterTheChatWasShownStartTheCatchUp() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: false, at: start)
        catchUp.savedCopyAppeared()
        #expect(catchUp.presentation(at: start.addingTimeInterval(0.2)) == .updating)
        catchUp.readSucceeded(at: start.addingTimeInterval(0.6))
        #expect(catchUp.presentation(at: start.addingTimeInterval(0.7)) == .upToDate)
    }

    @Test func savedRowsDoNotRestartACatchUpThatAlreadyFinishedOrIsReconnecting() {
        var finished = ChatCatchUp()
        finished.shown(hasSavedCopy: true, at: start)
        finished.readSucceeded(at: start.addingTimeInterval(0.4))
        finished.savedCopyAppeared()
        #expect(finished.presentation(at: start.addingTimeInterval(5)) == .none)

        var down = ChatCatchUp()
        down.linkDown(at: start)
        down.savedCopyAppeared()
        #expect(down.presentation(at: start.addingTimeInterval(3)) == .reconnecting(seconds: 3))
    }

    @Test func noSavedCopyShowsNoBar() {
        var catchUp = ChatCatchUp()
        catchUp.shown(hasSavedCopy: false, at: start)
        #expect(catchUp.presentation(at: start.addingTimeInterval(2)) == .none)
        catchUp.readSucceeded(at: start.addingTimeInterval(3))
        #expect(catchUp.presentation(at: start.addingTimeInterval(3.1)) == .none)
    }
}

@Suite("Foreground probe timeout")
struct ForegroundProbePolicyTests {
    @Test func aFastLinkGetsTheFloor() {
        #expect(ForegroundProbePolicy.timeout(latency: .milliseconds(20)) == ForegroundProbePolicy.floor)
    }

    @Test func aSlowLinkWaitsSixRoundTrips() {
        #expect(ForegroundProbePolicy.timeout(latency: .milliseconds(400)) == .milliseconds(2400))
    }

    @Test func aVerySlowLinkIsCappedAtTheCeiling() {
        #expect(ForegroundProbePolicy.timeout(latency: .seconds(2)) == ForegroundProbePolicy.ceiling)
    }

    @Test func noMeasuredLatencyUsesUnknownLatencyBudget() {
        #expect(ForegroundProbePolicy.timeout(latency: nil) == ForegroundProbePolicy.unknownLatencyTimeout)
        #expect(ForegroundProbePolicy.unknownLatencyTimeout <= ForegroundProbePolicy.ceiling)
    }

    @Test func theFloorIsBelowTheCeiling() {
        #expect(ForegroundProbePolicy.floor < ForegroundProbePolicy.ceiling)
    }

    @Test func hedgeDelayStaysStrictlyBelowTimeout() {
        #expect(ForegroundProbePolicy.hedgeDelay(latency: .milliseconds(20)) == .milliseconds(200))
        #expect(ForegroundProbePolicy.hedgeDelay(latency: .milliseconds(100)) == .milliseconds(300))
        #expect(ForegroundProbePolicy.hedgeDelay(latency: .seconds(1)) == .milliseconds(450))
        #expect(ForegroundProbePolicy.hedgeDelay(latency: nil) < ForegroundProbePolicy.timeout(latency: nil))
    }
}
