import Foundation
import SwiftUI
import Testing

@testable import Heeler

/// What the strip and the sheet say about each piece of Background Work.
@Suite("Chat background work presentation")
struct ChatBackgroundWorkPresentationTests {
    /// 2026-10-06T15:20:00Z.
    private static let now = Date(timeIntervalSince1970: 1_791_300_000)
    private static let english = Locale(identifier: "en_US")
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    private static func row(
        _ id: String, kind: ChatBackgroundWorkItem.Kind = .subagent, state: ChatBackgroundWorkItem.State = .running,
        subtitle: String? = nil, launchedAgo: TimeInterval? = 60, endedAgo: TimeInterval? = nil,
        usage: ChatBackgroundWorkItem.Usage? = nil, progress: ChatWorkflowProgress? = nil, isStale: Bool = false,
        lastActivity: Date? = nil
    ) -> ChatBackgroundWork.Row {
        let item = ChatBackgroundWorkItem(
            id: id, kind: kind, title: id, subtitle: subtitle, state: state, launchOffset: 0,
            launchedAt: launchedAgo.map { now.addingTimeInterval(-$0) },
            endedAt: endedAgo.map { now.addingTimeInterval(-$0) }, usage: usage)
        return ChatBackgroundWork.Row(item: item, progress: progress, isStale: isStale, lastActivity: lastActivity)
    }

    private static func present(
        _ rows: [ChatBackgroundWork.Row], isLive: Bool = true, isHostConnected: Bool = true
    ) -> ChatBackgroundWorkPresentation {
        var work = ChatBackgroundWork()
        work.rows = rows
        work.isLive = isLive
        return ChatBackgroundWorkPresentation(
            work: work, isHostConnected: isHostConnected, now: now, locale: english, calendar: utc)
    }

    private static let auditProgress = ChatWorkflowProgress(agents: [
        .init(id: "k1", label: "audit:setup", phase: "Audit", state: .done),
        .init(id: "k2", label: "audit:index", phase: "Audit", state: .done),
        .init(id: "k3", label: nil, phase: "Verify", state: .running),
    ])

    @Test func aLiveReadShowsRunningWorkWithItsTimeAndAWorkflowsFraction() {
        let presentation = Self.present([
            Self.row("Find old steps", subtitle: "Explore", launchedAgo: 138),
            Self.row("docs-audit", kind: .workflow, subtitle: "Check every page", launchedAgo: 3_900, progress: Self.auditProgress),
            Self.row(
                "Check screenshots", state: .completed, launchedAgo: 200, endedAgo: 60,
                usage: .init(tokens: 41_200, toolUses: 14, durationMilliseconds: 124_000)),
        ])
        #expect(presentation.rows.map(\.status) == [.running, .running, .completed])
        #expect(presentation.rows.map(\.time) == ["2m 18s", "1h 5m", "2m 4s"])
        // A Workflow is in the phase of the agent it started last.
        #expect(presentation.rows.map(\.caption) == ["Explore", "Verify", "Subagent"])
        #expect(presentation.rows.map(\.fraction) == [nil, .init(done: 2, total: 3), nil])
        #expect(presentation.rows[1].detail == "Check every page")
        #expect(presentation.rows[2].usage == "41.2K tokens · 14 tool uses")
        #expect(presentation.ticks)
        #expect(
            presentation.rows[1].accessibilityLabel
                == "docs-audit, Workflow, running, 2 of 3 agents done, 1 hour, 5 minutes")
        #expect(presentation.rows[0].accessibilityLabel == "Find old steps, Explore subagent, running, 2 minutes, 18 seconds")
        #expect(
            presentation.rows[1].agents.map(\.label) == ["audit:setup", "audit:index", "Agent 3"])
        #expect(presentation.rows[1].agents.map(\.status) == [.completed, .completed, .running])
    }

    @Test func aHostAwayOrAFailedReadFreezesWhatRuns() {
        let rows = [
            Self.row("docs-audit", kind: .workflow, progress: Self.auditProgress),
            Self.row("Check screenshots", state: .failed, launchedAgo: 90, endedAgo: 30),
        ]
        for presentation in [Self.present(rows, isLive: false), Self.present(rows, isHostConnected: false)] {
            #expect(presentation.rows.map(\.status) == [.unconfirmed, .failed])
            #expect(presentation.rows[0].time == nil)
            #expect(presentation.rows[0].note == "Not updating")
            #expect(presentation.rows[0].shortNote == "Not updating")
            // The last read's count still stands.
            #expect(presentation.rows[0].fraction == .init(done: 2, total: 3))
            #expect(presentation.rows[0].agents.map(\.status) == [.completed, .completed, .unconfirmed])
            #expect(presentation.rows[1].time == "1m")
            #expect(!presentation.ticks)
            #expect(presentation.summary?.text == "1 not updating · 1 failed")
        }
    }

    @Test func workSilentForTooLongSaysWhenItWasLastSeen() {
        let presentation = Self.present([
            Self.row("today", kind: .workflow, isStale: true, lastActivity: Self.now.addingTimeInterval(-7_400)),
            Self.row("yesterday", isStale: true, lastActivity: Self.now.addingTimeInterval(-86_400)),
            Self.row("unknown", isStale: true),
        ])
        #expect(presentation.rows.map(\.status) == [.quiet, .quiet, .quiet])
        #expect(
            presentation.rows.map(\.note) == [
                "No updates since 1:16\u{202F}PM", "No updates since Oct 5, 2026 at 3:20\u{202F}PM",
                "No recent updates",
            ])
        #expect(presentation.rows.map(\.shortNote) == ["Last seen 1:16\u{202F}PM", "Last seen Oct 5", "No recent updates"])
        #expect(presentation.rows[0].accessibilityLabel == "today, Workflow, no updates since 1:16\u{202F}PM")
        #expect(!presentation.ticks)
    }

    @Test func aWorkflowIsInItsLastRunningAgentsPhase() {
        // A retry keeps the agent's place among those started.
        let retried = ChatWorkflowProgress(agents: [
            .init(id: "k1", label: "audit:setup", phase: "Audit", state: .running),
            .init(id: "k2", label: "verify:setup", phase: "Verify", state: .failed),
        ])
        let ended = ChatWorkflowProgress(agents: [
            .init(id: "k1", label: "audit:setup", phase: "Audit", state: .done),
            .init(id: "k2", label: "verify:setup", phase: "Verify", state: .done),
        ])
        let presentation = Self.present([
            Self.row("retried", kind: .workflow, progress: retried),
            Self.row("ended", kind: .workflow, progress: ended),
        ])
        #expect(presentation.rows.map(\.caption) == ["Audit", "Verify"])
    }

    @Test func aHostClockAheadOfThePhoneReadsZero() {
        let presentation = Self.present([Self.row("ahead", launchedAgo: -45)])
        #expect(presentation.rows.first?.time == "0s")
    }

    @Test func finishedWorkTakesItsCountsFromItsNotification() {
        let journal = ChatWorkflowProgress(agents: [
            .init(id: "k1", label: "audit:setup", phase: "Audit", state: .done),
            .init(id: "k2", label: "audit:index", phase: "Audit", state: .running),
        ])
        let presentation = Self.present([
            Self.row(
                "docs-audit", kind: .workflow, state: .stopped, launchedAgo: 600, endedAgo: 300,
                usage: .init(agents: 4, agentsDone: 3, agentsFailed: 0), progress: journal),
            Self.row("unread", kind: .workflow, state: .completed, launchedAgo: nil, endedAgo: 30),
        ])
        #expect(presentation.rows[0].fraction == .init(done: 3, total: 4))
        // With no duration in the notification, the records' times say.
        #expect(presentation.rows[0].time == "5m")
        // Work that ended took its running agents with it.
        #expect(presentation.rows[0].agents.map(\.status) == [.completed, .stopped])
        #expect(presentation.rows[1].fraction == nil)
        #expect(presentation.rows[1].time == nil)
        #expect(presentation.rows.map(\.caption) == ["Audit", "Workflow"])
    }

    @Test func theSummaryCountsTheRowsByState() {
        let running = Self.present([
            Self.row("Find old steps", subtitle: "Explore"),
            Self.row("docs-audit", kind: .workflow, progress: Self.auditProgress),
            Self.row("Check screenshots", state: .completed, endedAgo: 10),
        ])
        #expect(running.summary?.status == .running)
        #expect(running.summary?.text == "2 running · 1 done")
        #expect(running.summary?.accessibilityValue == "2 running, 1 done")

        // What wants a look comes before what ended well.
        let mixed = Self.present([
            Self.row("Find old steps"), Self.row("quiet", isStale: true),
            Self.row("a", state: .completed), Self.row("b", state: .failed),
        ])
        #expect(mixed.summary?.counts.map(\.status) == [.running, .unconfirmed, .failed, .completed])
        #expect(mixed.summary?.text == "1 running · 1 not updating · 1 failed · 1 done")

        let finished = Self.present([
            Self.row("a", state: .completed), Self.row("b", state: .completed), Self.row("c", state: .stopped),
        ])
        #expect(finished.summary?.status == .completed)
        #expect(finished.summary?.text == "2 done · 1 stopped")
        #expect(finished.summary?.accessibilityValue == "2 done, 1 stopped")
        #expect(Self.present([Self.row("a", state: .completed), Self.row("b", state: .failed)]).summary?.status == .failed)
        #expect(Self.present([]).summary == nil)
    }

    @Test func theStripShowsThreeRowsAndCountsTheRest() {
        let five = Self.present((1...5).map { Self.row("work \($0)") })
        #expect(five.stripRows.map(\.id) == ["work 1", "work 2", "work 3"])
        #expect(five.overflow == 2)
        #expect(Self.present((1...3).map { Self.row("work \($0)") }).overflow == 0)
    }

    @Test func aCommandRowShowsItsKindAndSummary() {
        let presentation = Self.present([
            Self.row("python3 -c '\nimport os'", kind: .command, subtitle: "Run Python tests", launchedAgo: 42),
            Self.row("make lint", kind: .command, state: .stopped, launchedAgo: 90, endedAgo: 30),
        ])
        #expect(presentation.rows.map(\.caption) == ["Command", "Command"])
        #expect(presentation.rows.map(\.kindBadge) == ["Command", "Command"])
        #expect(presentation.rows.map(\.detail) == ["Run Python tests", nil])
        #expect(presentation.rows.map(\.stripHeadline) == ["Run Python tests", "make lint"])
        #expect(presentation.rows.map(\.cardHeadline) == ["Run Python tests", nil])
        #expect(presentation.rows.map(\.terminalPreview) == ["$ python3 -c ' import os'", "$ make lint"])
        #expect(presentation.rows.map(\.fullTerminalText) == ["$ python3 -c '\nimport os'", "$ make lint"])
        #expect(presentation.rows[0].accessibilityLabel == "python3 -c '\nimport os', Command, running, 42 seconds")
        #expect(presentation.rows[1].accessibilityLabel == "make lint, Command, stopped, 1 minute")
        #expect(presentation.summary?.text == "1 running · 1 stopped")
    }

    @Test(arguments: [(0.0, "0s"), (38.9, "38s"), (138, "2m 18s"), (3_900, "1h 5m"), (-5, "0s")])
    func durationsReadAsThoughtForDoes(seconds: TimeInterval, text: String) {
        #expect(ChatBackgroundWorkPresentation.duration(seconds, width: .narrow, locale: Self.english) == text)
    }

    @Test func runningAndNotUpdatingSplitUnfinishedRowsCoherently() {
        let mixed = Self.present([
            Self.row("active-cmd", kind: .command, launchedAgo: 14_100),
            Self.row("quiet-subagent", isStale: true, lastActivity: Self.now.addingTimeInterval(-12_000)),
            Self.row("done-subagent", state: .completed, launchedAgo: 120, endedAgo: 60),
        ])
        #expect(mixed.running.map(\.id) == ["active-cmd"])
        #expect(mixed.running.first?.time == "3h 55m")
        #expect(mixed.notUpdating.map(\.id) == ["quiet-subagent"])
        #expect(mixed.unfinished.map(\.id) == ["active-cmd", "quiet-subagent"])
        #expect(mixed.finished.map(\.id) == ["done-subagent"])

        let offline = Self.present([
            Self.row("active-cmd", kind: .command, launchedAgo: 14_100),
            Self.row("done-subagent", state: .completed, launchedAgo: 120, endedAgo: 60),
        ], isHostConnected: false)
        #expect(offline.running.isEmpty)
        #expect(offline.notUpdating.map(\.id) == ["active-cmd"])
        #expect(offline.notUpdating.first?.status == .unconfirmed)
    }

    @Test func intrinsicExpandableContentRequiresAgentsOrMultiLineCommand() {
        let singleLineCmd = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "cmd-1", kind: .command, title: "pytest -q", subtitle: "Run unit tests",
                state: .completed, launchOffset: 1))
        let multiLineCmd = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "cmd-2", kind: .command, title: "cd /tmp\npytest -q", subtitle: "Run unit tests",
                state: .completed, launchOffset: 2))
        let emptyWorkflow = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "wf-1", kind: .workflow, title: "audit.py", subtitle: "Audit docs",
                state: .running, launchOffset: 3))
        let populatedWorkflow = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "wf-2", kind: .workflow, title: "audit.py", subtitle: "Audit docs",
                state: .running, launchOffset: 4),
            progress: ChatWorkflowProgress(agents: [
                .init(id: "a1", label: "reader", phase: "Scan", state: .running)
            ]))
        let subagent = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "sub-1", kind: .subagent, title: "Codebase Researcher", subtitle: "research",
                state: .running, launchOffset: 5))
        let timer = ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: "timer-1", kind: .timer, title: "Check build status", subtitle: "4m",
                state: .running, launchOffset: 6))

        let rows = Self.present([singleLineCmd, multiLineCmd, emptyWorkflow, populatedWorkflow, subagent, timer]).rows
        #expect(rows.map(\.hasIntrinsicExpandableContent) == [false, true, false, true, false, false])
    }

    @Test func timerRowShowsPromptTitleAndDurationBadgeWithoutTerminalBox() {
        let timerWithDuration = Self.row(
            "Check DockerManager status", kind: .timer, subtitle: "4m", launchedAgo: 72)
        let bareTimer = Self.row("4m", kind: .timer, subtitle: nil, launchedAgo: 10)
        let cronTimer = Self.row("Poll CI", kind: .timer, subtitle: "*/5 * * * *", launchedAgo: 30)

        let rows = Self.present([timerWithDuration, bareTimer, cronTimer]).rows
        #expect(rows[0].stripHeadline == "Check DockerManager status")
        #expect(rows[0].cardHeadline == "Check DockerManager status")
        #expect(rows[0].stripKind == "Timer · 4m")
        #expect(rows[0].kindBadge == "Timer · 4m")
        #expect(rows[0].terminalPreview == nil)
        #expect(rows[0].fullTerminalText == nil)
        #expect(rows[0].detail == nil)
        #expect(rows[0].accessibilityLabel == "Check DockerManager status, Timer 4m, running, 1 minute, 12 seconds")

        #expect(rows[1].stripKind == "Timer")
        #expect(rows[1].kindBadge == "Timer")
        #expect(rows[1].accessibilityLabel == "4m, Timer, running, 10 seconds")

        #expect(rows[2].stripKind == "Timer · */5 * * * *")
        #expect(rows[2].kindBadge == "Timer · */5 * * * *")
    }
}

/// What the strip over the Composer keeps of the work it lists: a swipe takes a
/// row off it for good, and a finished row leaves by itself. The sheet lists
/// everything either way, and nothing here stops work on the Host.
@Suite("Chat background work dismissals")
struct ChatBackgroundWorkDismissalsTests {
    private static let start = Date(timeIntervalSince1970: 1_791_300_000)

    private static func row(_ id: String, _ state: ChatBackgroundWorkItem.State = .running) -> ChatBackgroundWork.Row {
        ChatBackgroundWork.Row(
            item: ChatBackgroundWorkItem(
                id: id, kind: .subagent, title: id, subtitle: nil, state: state, launchOffset: 0, launchedAt: start,
                endedAt: state == .running ? nil : start, usage: nil))
    }

    private static func work(_ rows: [ChatBackgroundWork.Row]) -> ChatBackgroundWork {
        var work = ChatBackgroundWork()
        work.rows = rows
        work.isLive = true
        return work
    }

    private static func ids(_ work: ChatBackgroundWork) -> [String] { work.rows.map(\.id) }

    @Test func aSwipeTakesThatTasksRowOffTheStripAndNoOtherRow() {
        var dismissals = ChatBackgroundWorkDismissals()
        let all = Self.work([Self.row("waiter"), Self.row("audit")])
        dismissals.note(all, at: Self.start)

        dismissals.dismiss("waiter")

        #expect(Self.ids(dismissals.visible(all, at: Self.start)) == ["audit"])
    }

    @Test func aDismissedTaskStaysGoneWhateverItDoesNextAndANewTaskShows() {
        var dismissals = ChatBackgroundWorkDismissals()
        dismissals.dismiss("waiter")

        let later = Self.work([Self.row("waiter", .completed), Self.row("review")])
        dismissals.note(later, at: Self.start.addingTimeInterval(60))

        #expect(Self.ids(dismissals.visible(later, at: Self.start.addingTimeInterval(61))) == ["review"])
        let running = Self.work([Self.row("waiter"), Self.row("review")])
        #expect(Self.ids(dismissals.visible(running, at: Self.start.addingTimeInterval(62))) == ["review"])
    }

    @Test func aFinishedRowLeavesFiveSecondsAfterTheStripFirstSawItFinished() {
        var dismissals = ChatBackgroundWorkDismissals()
        let done = Self.work([Self.row("waiter", .completed)])
        dismissals.note(done, at: Self.start)

        #expect(Self.ids(dismissals.visible(done, at: Self.start.addingTimeInterval(4.9))) == ["waiter"])
        #expect(Self.ids(dismissals.visible(done, at: Self.start.addingTimeInterval(5))).isEmpty)
        // Noting it again later does not start the five seconds over.
        dismissals.note(done, at: Self.start.addingTimeInterval(30))
        #expect(Self.ids(dismissals.visible(done, at: Self.start.addingTimeInterval(31))).isEmpty)
    }

    @Test func aRowThatFinishedLongBeforeTheChatOpenedStillGetsItsFiveSeconds() {
        var dismissals = ChatBackgroundWorkDismissals()
        let done = Self.work([Self.row("waiter", .completed)])
        let opened = Self.start.addingTimeInterval(3_600)
        dismissals.note(done, at: opened)

        #expect(Self.ids(dismissals.visible(done, at: opened.addingTimeInterval(1))) == ["waiter"])
        #expect(Self.ids(dismissals.visible(done, at: opened.addingTimeInterval(6))).isEmpty)
    }

    @Test func runningWorkNeverLeavesAndFailuresAutoRetireAfterSixtySeconds() {
        var dismissals = ChatBackgroundWorkDismissals()
        let mixed = Self.work([Self.row("run"), Self.row("broke", .failed), Self.row("done", .completed)])
        dismissals.note(mixed, at: Self.start)

        // Completed retires at 5s; failed stays through 59s and retires at 60s; running never retires.
        #expect(Self.ids(dismissals.visible(mixed, at: Self.start.addingTimeInterval(5))) == ["run", "broke"])
        #expect(Self.ids(dismissals.visible(mixed, at: Self.start.addingTimeInterval(59.9))) == ["run", "broke"])
        #expect(Self.ids(dismissals.visible(mixed, at: Self.start.addingTimeInterval(60))) == ["run"])
        #expect(dismissals.expiries(in: mixed, at: Self.start.addingTimeInterval(1)) == [
            Self.start.addingTimeInterval(5),
            Self.start.addingTimeInterval(60),
        ])

        let hour = Self.start.addingTimeInterval(3_600)
        #expect(Self.ids(dismissals.visible(mixed, at: hour)) == ["run"])
    }

    @Test func aRowThatRunsAgainStartsItsFiveSecondsOverWhenItFinishesAgain() {
        var dismissals = ChatBackgroundWorkDismissals()
        dismissals.note(Self.work([Self.row("mate", .completed)]), at: Self.start)
        dismissals.note(Self.work([Self.row("mate")]), at: Self.start.addingTimeInterval(10))
        let again = Self.work([Self.row("mate", .completed)])
        dismissals.note(again, at: Self.start.addingTimeInterval(20))

        #expect(Self.ids(dismissals.visible(again, at: Self.start.addingTimeInterval(24))) == ["mate"])
        #expect(Self.ids(dismissals.visible(again, at: Self.start.addingTimeInterval(25))).isEmpty)
    }

    @Test func theNextExpiryIsTheEarliestFinishedRowStillShownAndNilWithNone() {
        var dismissals = ChatBackgroundWorkDismissals()
        let first = Self.work([Self.row("a", .completed)])
        dismissals.note(first, at: Self.start)
        let both = Self.work([Self.row("a", .completed), Self.row("b", .stopped)])
        dismissals.note(both, at: Self.start.addingTimeInterval(2))

        #expect(dismissals.nextExpiry(in: both, at: Self.start.addingTimeInterval(3)) == Self.start.addingTimeInterval(5))
        dismissals.dismiss("a")
        #expect(dismissals.nextExpiry(in: both, at: Self.start.addingTimeInterval(3)) == Self.start.addingTimeInterval(7))
        #expect(dismissals.nextExpiry(in: both, at: Self.start.addingTimeInterval(8)) == nil)
        #expect(dismissals.nextExpiry(in: Self.work([Self.row("run")]), at: Self.start) == nil)
    }

    @Test func everyFinishedRowStillShownHasItsOwnExpiryInOrder() {
        var dismissals = ChatBackgroundWorkDismissals()
        dismissals.note(Self.work([Self.row("a", .completed)]), at: Self.start)
        let rows = Self.work([Self.row("a", .completed), Self.row("b", .stopped), Self.row("run")])
        dismissals.note(rows, at: Self.start.addingTimeInterval(2))

        #expect(
            dismissals.expiries(in: rows, at: Self.start.addingTimeInterval(1)) == [
                Self.start.addingTimeInterval(5), Self.start.addingTimeInterval(7),
            ])
        #expect(dismissals.expiries(in: rows, at: Self.start.addingTimeInterval(6)) == [Self.start.addingTimeInterval(7)])
    }

    @Test func theCountLineAlwaysAllowsFoldingWhenNotCondensed() {
        func role(
            condensed: Bool = false, foldable: Bool = true, folded: Bool = false, overflow: Int = 0
        ) -> ChatBackgroundWorkSummaryRole? {
            ChatBackgroundWorkSummaryRole.resolve(
                isCondensed: condensed, isFoldable: foldable, isFolded: folded, overflow: overflow)
        }

        // Unfolded rows can always be minimized, even when overflow > 0 (sheet is opened via the +N pill).
        #expect(role() == .folds)
        #expect(role(overflow: 2) == .folds)
        #expect(role(folded: true, overflow: 2) == .unfolds)
        #expect(role(folded: true, overflow: 0) == .unfolds)
        #expect(role(condensed: true, overflow: 2) == .opensSheet)
        #expect(role(condensed: true) == .opensSheet)
        #expect(role(foldable: false) == nil)
        #expect(role(foldable: false, overflow: 0) == nil)
        #expect(ChatBackgroundWorkSummaryRole.folds.showsRows)
        #expect(!ChatBackgroundWorkSummaryRole.unfolds.showsRows)
        #expect(!ChatBackgroundWorkSummaryRole.opensSheet.showsRows)
        #expect(ChatBackgroundWorkSummaryRole.opensSheet.opensSheet)
        #expect(!ChatBackgroundWorkSummaryRole.folds.opensSheet)
        #expect(!ChatBackgroundWorkSummaryRole.unfolds.opensSheet)
    }

    @Test func theCountLineStandsForOneTaskOnlyWhenOneRowIsShown() {
        var work = ChatBackgroundWork()
        work.isLive = true
        func presentation(_ rows: [ChatBackgroundWork.Row]) -> ChatBackgroundWorkPresentation {
            work.rows = rows
            return ChatBackgroundWorkPresentation(work: work, isHostConnected: true, now: Self.start)
        }

        #expect(presentation([Self.row("waiter")]).soleRowID == "waiter")
        #expect(presentation([Self.row("waiter"), Self.row("audit")]).soleRowID == nil)
        #expect(presentation([]).soleRowID == nil)
        // Once the others are swiped away, the line that is left stands for the one.
        var dismissals = ChatBackgroundWorkDismissals()
        dismissals.dismiss("audit")
        let both = Self.work([Self.row("waiter"), Self.row("audit")])
        let left = ChatBackgroundWorkPresentation(
            work: dismissals.visible(both, at: Self.start), isHostConnected: true, now: Self.start)
        #expect(left.soleRowID == "waiter")
    }

    @Test func dismissingTouchesNothingButTheStripsOwnList() {
        var dismissals = ChatBackgroundWorkDismissals()
        let all = Self.work([Self.row("waiter"), Self.row("audit")])
        dismissals.dismiss("waiter")

        // The work itself, which the sheet lists, is the same value as before.
        #expect(Self.ids(all) == ["waiter", "audit"])
        #expect(all.hasUnfinished)
        #expect(Self.ids(dismissals.visible(all, at: Self.start)) == ["audit"])
    }
}
