#if DEBUG
import Darwin
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// the user's phone got slow and was then killed with the Chat swarm board sheet open. This mounts the real sheet
/// in a window over a 285-post room and publishes 300 snapshots into the Chat the way its poll does (a worker
/// step changes every time, a post arrives every tenth), reading what one publish costs the main thread and what
/// the process and the board's caches hold as it goes. It fails when a late publish costs more than an early
/// one, the process holds more, or a cache outgrows the board.
@MainActor
@Suite("Swarm sheet soak", .serialized)
struct SwarmSheetSoakTests {
    private static let publishes = 300
    private static let window = 30
    private static let postEvery = 10
    private static let startingPosts = 285

    private struct Sample {
        var milliseconds: Double
        var deferredLayoutMilliseconds: Double
        var footprint: UInt64
        var rows: Int
        var parsed: Int
        var heights: Int
        var posts: Int
        var stepWallMilliseconds = 0.0
        var mainStallMilliseconds = 0.0
    }

    @MainActor @Observable final class Presentation {
        var open = false
    }

    private struct Presenter: View {
        let chat: AgentChatStore
        @Bindable var presentation: Presentation

        var body: some View {
            Color.clear
                .sheet(isPresented: $presentation.open) {
                    ChatSwarmSheet(chat: chat, isHostConnected: true, sheetPresentation: .inheritedSheet)
                }
                .transaction { $0.disablesAnimations = true }
        }
    }

    /// A 1 ms ticker on the main actor: the longest gap between its ticks while a step runs is the longest the
    /// main actor was held without a suspension point. `stop` also counts the gap since the last tick, so a step
    /// that never yields, or one that blocks after its last suspension, is still seen.
    @MainActor private final class StallProbe {
        private var worst = 0.0
        private var lastTick = ContinuousClock.now
        private var generation = 0
        private var task: Task<Void, Never>?

        private static func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
        }

        func start() {
            generation += 1
            let mine = generation
            worst = 0
            lastTick = ContinuousClock.now
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1))
                    guard let self, self.generation == mine else { return }
                    let now = ContinuousClock.now
                    self.worst = max(self.worst, Self.milliseconds(now - self.lastTick))
                    self.lastTick = now
                }
            }
        }

        func stop() -> Double {
            generation += 1
            task?.cancel()
            task = nil
            return max(worst, Self.milliseconds(ContinuousClock.now - lastTick))
        }
    }

    private static func block(milliseconds: Int) {
        let end = ContinuousClock.now + .milliseconds(milliseconds)
        while ContinuousClock.now < end {}
    }

    @Test func theStallProbeSeesAStepThatNeverYields() {
        let probe = StallProbe()
        probe.start()
        Self.block(milliseconds: 60)
        #expect(probe.stop() >= 55)
    }

    @Test func theStallProbeSeesABlockAfterTheLastSuspension() async throws {
        let probe = StallProbe()
        probe.start()
        try await Task.sleep(for: .milliseconds(5))
        Self.block(milliseconds: 60)
        #expect(probe.stop() >= 55)
    }

    @Test func theStallProbeStaysQuietWhileTheMainActorIsFree() async throws {
        let probe = StallProbe()
        probe.start()
        try await Task.sleep(for: .milliseconds(40))
        #expect(probe.stop() < 25)
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    private static func footprint() -> UInt64 {
        #if targetEnvironment(simulator)
            do { return try ProcessMemorySample.current().footprintBytes } catch {
                Issue.record("the process footprint could not be read: \(error)")
                return 0
            }
        #else
            return 0
        #endif
    }

    /// The footprint after the allocator hands back what it has freed, so growth read from it is memory still in use.
    private static func relievedFootprint() -> Double {
        malloc_zone_pressure_relief(nil, 0)
        return Double(footprint()) / 1_048_576
    }

    private static func members(step: Int) -> [AgySwarmSnapshot.Member] {
        (0..<6).map { index in
            AgySwarmSnapshot.Member(
                name: "worker-\(index)", conversationID: "conv-\(index)", role: "worker", model: "", workspaceMode: "share",
                wakeMode: "mentions", status: .working, isKilled: false, isStuck: false, steps: step + index, posts: 0,
                unread: 0, lastReadSeq: 0, lastPostSeq: 0, activity: "step \(step)", failure: nil, channels: ["main"])
        }
    }

    private static func snapshot(
        _ posts: [AgySwarmSnapshot.BoardMessage], step: Int, revision: Int
    ) -> AgySwarmSnapshot {
        AgySwarmSnapshot(
            id: "48193a76-cd29-4463-9c08-1cf07508f016", title: "Swarm", head: posts.count, members: members(step: step),
            messages: posts, boardRevision: revision, channels: [], systemAlerts: [], overview: nil, isLive: true)
    }

    private static func boardCollection(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.accessibilityIdentifier == "chat.swarm.board.list" { return list }
        for child in view.subviews {
            if let list = boardCollection(in: child) { return list }
        }
        return nil
    }

    private static func mean(_ values: ArraySlice<Double>) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private static func report(_ samples: [Sample], held: Int, label: String) throws {
        let early = samples.prefix(Self.window)
        let late = samples.suffix(Self.window)
        let earlyMs = Self.mean(early.map(\.milliseconds)[...])
        let lateMs = Self.mean(late.map(\.milliseconds)[...])
        let growthMB =
            (Self.mean(late.map { Double($0.footprint) }[...]) - Self.mean(early.map { Double($0.footprint) }[...]))
            / 1_048_576
        for index in stride(from: 0, to: samples.count, by: 50) {
            let sample = samples[index]
            print(
                "TIMING \(label) n=\(index) layoutMs=\(sample.milliseconds) stepWallMs=\(sample.stepWallMilliseconds) mainStallMs=\(sample.mainStallMilliseconds) deferredLayoutMs=\(sample.deferredLayoutMilliseconds) posts=\(sample.posts) rows=\(sample.rows) "
                    + "parsed=\(sample.parsed) heights=\(sample.heights) footprintMB=\(sample.footprint / 1_048_576)")
        }
        let earlyWall = Self.mean(early.map(\.stepWallMilliseconds)[...])
        let lateWall = Self.mean(late.map(\.stepWallMilliseconds)[...])
        print(
            "GROWTH \(label) cycles=\(samples.count) earlyMs=\(earlyMs) lateMs=\(lateMs) earlyStepWallMs=\(earlyWall) "
                + "lateStepWallMs=\(lateWall) footprintGrowthMB=\(growthMB)")
        #expect(lateWall <= earlyWall * 1.5 + 25, "a poll step takes \(lateWall) ms late against \(earlyWall) ms early")

        let last = try #require(samples.last)
        #expect(last.posts == held, "the list shows \(last.posts) rows for \(held) posts")
        #expect(lateMs <= earlyMs * 1.5 + 5, "a publish costs \(lateMs) ms late against \(earlyMs) ms early")
        #expect(growthMB <= 16, "the process holds \(growthMB) MB more after \(samples.count) cycles")
        #expect(last.rows <= held && last.rows >= 0, "rows memoised: \(last.rows) for \(held) posts")
        #expect(last.parsed <= held && last.parsed >= 0, "parsed posts held: \(last.parsed) for \(held) posts")
        #expect(last.heights <= held && last.heights >= 0, "heights held: \(last.heights) for \(held) posts")
        let worstStep = samples.map { max($0.milliseconds, $0.deferredLayoutMilliseconds) }.max() ?? 0
        let worstStall = samples.map(\.mainStallMilliseconds).max() ?? 0
        let lateStall = Self.mean(late.map(\.mainStallMilliseconds)[...])
        let earlyStall = Self.mean(early.map(\.mainStallMilliseconds)[...])
        print("GROWTH \(label).stall earlyMeanStallMs=\(earlyStall) lateMeanStallMs=\(lateStall) worstStallMs=\(worstStall)")
        #expect(worstStall < 250, "the main actor was held \(worstStall) ms without a suspension")
        #expect(worstStep < 250, "a main-thread step took \(worstStep) ms")
        #if targetEnvironment(simulator)
            #expect(samples.allSatisfy { $0.footprint > 0 }, "the footprint was not read on every publish")
        #endif
    }

    @Test func theRealSheetKeptOpenThroughManyPublishedSnapshotsStaysFlat() async throws {
        let all = SwarmPerfFixture.posts(count: Self.startingPosts + Self.publishes / Self.postEvery + 1, bodyBytes: 3_000)
        let hostID = UUID()
        let files = VirtualHostFiles()
        let agent = Agent(
            terminalID: "swarm", kind: ChatProgram.agy.rawValue, title: "", status: .idle,
            workspaceID: "w1", tabID: "t1", paneID: "p1", cwd: "/home/dev", revision: 1)
        let chat = AgentChatStore(
            agentID: .init(hostID: hostID, paneID: agent.paneID), agent: agent, program: .agy,
            source: .init(
                hostID: hostID, socketLocation: .defaultSession, files: files.hostFiles(),
                agentInfo: { agent }, cache: VolatileChatTranscriptCache(), adapter: .agy))
        var held = Self.startingPosts
        chat.publishSwarm(Self.snapshot(Array(all.prefix(held)), step: 0, revision: 1))

        let presentation = Presentation()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Presenter(chat: chat, presentation: presentation))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        presentation.open = true

        var list: UICollectionView?
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            window.layoutIfNeeded()
            if let sheet = host.presentedViewController, let found = Self.boardCollection(in: sheet.view),
                found.numberOfItems(inSection: 0) == held, !found.visibleCells.isEmpty
            {
                list = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        let mounted = try #require(list, "the real sheet never showed \(held) rows")

        var samples: [Sample] = []
        var revision = 1
        for publish in 1...Self.publishes {
            if publish % Self.postEvery == 0, held < all.count {
                held += 1
                revision += 1
            }
            let next = Self.snapshot(Array(all.prefix(held)), step: publish, revision: revision)
            let start = ContinuousClock.now
            chat.publishSwarm(next)
            window.layoutIfNeeded()
            let milliseconds = Self.milliseconds(since: start)
            try await Task.sleep(for: .milliseconds(16))
            let deferredStart = ContinuousClock.now
            window.layoutIfNeeded()
            let deferredLayoutMilliseconds = Self.milliseconds(since: deferredStart)
            let counts = chat.swarmBoard?.cacheCounts ?? (parsed: -1, rows: -1, heights: -1)
            samples.append(
                Sample(
                    milliseconds: milliseconds, deferredLayoutMilliseconds: deferredLayoutMilliseconds,
                    footprint: Self.footprint(), rows: counts.rows,
                    parsed: counts.parsed, heights: counts.heights, posts: mounted.numberOfItems(inSection: 0)))
        }

        try Self.report(samples, held: held, label: "swarm.soak")
    }
    private final class SoakClock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_780_000_020)
    }

    private static func boardLine(_ post: AgySwarmSnapshot.BoardMessage) -> String {
        let object: [String: Any] = [
            "seq": post.seq, "agent": post.agent, "text": post.text, "time": post.time, "channel": post.channel,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private static func workerStep(_ index: Int) -> String {
        #"{"step_index":\#(index),"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\"/repo/F\#(index).swift\""}}]}"# + "\n"
    }

    @Test func theRealSheetOverTheRealChatPollWithSixtyMembersStaysFlat() async throws {
        try await pollSoak(postEvery: Self.postEvery, workersAdvance: true, label: "swarm.soak.poll")
    }

    /// Posts arrive and the workers stay still: the footprint that grows here is the posts.
    @Test func theRealSheetOverTheRealChatPollWithOnlyPostsArrivingStaysFlat() async throws {
        try await pollSoak(postEvery: Self.postEvery, workersAdvance: false, label: "swarm.soak.poll.boardOnly")
    }

    /// A post on every poll, 300 of them: growth that stays linear here is retained per post, growth that levels off is a cache filling.
    @Test func theRealSheetOverTheRealChatPollWithAPostOnEveryPollStaysFlat() async throws {
        try await pollSoak(postEvery: 1, workersAdvance: false, label: "swarm.soak.poll.dense")
    }

    /// Workers advance and no post ever arrives: the footprint that grows here is the refresh, not the posts.
    @Test func theRealSheetOverTheRealChatPollOnAnUnchangedBoardStaysFlat() async throws {
        try await pollSoak(postEvery: Self.publishes + 1, workersAdvance: true, label: "swarm.soak.poll.still")
    }

    private func pollSoak(postEvery: Int, workersAdvance: Bool, label: String) async throws {
        let polls = Self.publishes
        let all = SwarmPerfFixture.posts(count: Self.startingPosts + polls / postEvery + 1, bodyBytes: 3_000)
        let coordinator = "48193a76-cd29-4463-9c08-1cf07508f016"
        let root = "/home/dev/.gemini/antigravity-cli"
        let swarmDirectory = "\(root)/brain/\(coordinator)/.system_generated/swarm"
        let files = VirtualHostFiles()
        await files.write(
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\n/swarm audit\n</USER_REQUEST>"}"#
                + "\n"
                + #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"swarm_wait","args":{"wake_on":"anything"}}]}"#
                + "\n",
            at: "\(root)/brain/\(coordinator)/.system_generated/logs/transcript_full.jsonl")
        let workerIDs = (1...60).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        var entries = [
            #""coordinator":{"conversation_id":"\#(coordinator)","role":"coordinator","phase":"WAITING","wake_mode":"anything","killed":false}"#
        ]
        var transcripts: [String] = []
        for (index, id) in workerIDs.enumerated() {
            entries.append(
                #""worker-\#(index)":{"conversation_id":"\#(id)","role":"worker","model":"gemini-3-flash-preview","workspace_mode":"share","phase":"WORKING","wake_mode":"mentions","killed":false}"#
            )
            transcripts.append(Self.workerStep(1))
            await files.write(
                transcripts[index], at: "\(root)/brain/\(id)/.system_generated/logs/transcript.jsonl")
        }
        await files.write(
            #"{"title":"Soak Swarm","members":{"# + entries.joined(separator: ",") + "}}",
            at: "\(swarmDirectory)/members.json")
        var held = Self.startingPosts
        var board = all.prefix(held).map(Self.boardLine).joined()
        await files.write(board, at: "\(swarmDirectory)/board.jsonl")

        let agent = Agent(
            terminalID: "term-agy", kind: ChatProgram.agy.rawValue, title: "", status: .idle,
            workspaceID: "w1", tabID: "t1", paneID: "w1:p1", cwd: "/home/dev/proj", revision: 1,
            agentSession: AgentSessionInfo(
                agent: ChatProgram.agy.sessionNaming.agent, kind: .id,
                source: ChatProgram.agy.sessionNaming.source, value: coordinator))
        let hostID = UUID()
        let clock = SoakClock()
        let chat = AgentChatStore(
            agentID: .init(hostID: hostID, paneID: agent.paneID), agent: agent, program: .agy,
            source: .init(
                hostID: hostID, socketLocation: .defaultSession, files: files.hostFiles(),
                agentInfo: { agent }, cache: VolatileChatTranscriptCache(), adapter: .agy),
            now: { clock.date })

        var warmups = 0
        while chat.agySwarm?.boardPosts.count != held, warmups < 40 {
            clock.date += 1
            await chat.step()
            warmups += 1
        }
        let swarm = try #require(chat.agySwarm, "the poll never read the swarm")
        #expect(swarm.boardPosts.count == held, "the poll read \(swarm.boardPosts.count) of \(held) posts")
        #expect(swarm.members.count >= 60, "the poll read \(swarm.members.count) members")

        let presentation = Presentation()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Presenter(chat: chat, presentation: presentation))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        let relievedUnmounted = Self.relievedFootprint()
        presentation.open = true
        var list: UICollectionView?
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            window.layoutIfNeeded()
            if let sheet = host.presentedViewController, let found = Self.boardCollection(in: sheet.view),
                found.numberOfItems(inSection: 0) == held, !found.visibleCells.isEmpty
            {
                list = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        var mounted: UICollectionView? = try #require(list, "the real sheet never showed \(held) rows")
        weak var weakList = mounted
        try await Task.sleep(for: .milliseconds(300))
        let relievedStart = Self.relievedFootprint()

        var samples: [Sample] = []
        let probe = StallProbe()
        for poll in 1...polls {
            if poll % postEvery == 0, held < all.count {
                board += Self.boardLine(all[held])
                held += 1
                await files.write(board, at: "\(swarmDirectory)/board.jsonl")
            }
            for offset in 0..<(workersAdvance ? 6 : 0) {
                let worker = (poll * 6 + offset) % workerIDs.count
                transcripts[worker] += Self.workerStep(poll + 2)
                await files.write(
                    transcripts[worker],
                    at: "\(root)/brain/\(workerIDs[worker])/.system_generated/logs/transcript.jsonl")
            }
            clock.date += 1
            let stepStart = ContinuousClock.now
            probe.start()
            await chat.step()
            let mainStallMilliseconds = probe.stop()
            let stepWallMilliseconds = Self.milliseconds(since: stepStart)
            let start = ContinuousClock.now
            window.layoutIfNeeded()
            let milliseconds = Self.milliseconds(since: start)
            try await Task.sleep(for: .milliseconds(16))
            let deferredStart = ContinuousClock.now
            window.layoutIfNeeded()
            let deferredLayoutMilliseconds = Self.milliseconds(since: deferredStart)
            let counts = chat.swarmBoard?.cacheCounts ?? (parsed: -1, rows: -1, heights: -1)
            samples.append(
                Sample(
                    milliseconds: milliseconds, deferredLayoutMilliseconds: deferredLayoutMilliseconds,
                    footprint: Self.footprint(), rows: counts.rows, parsed: counts.parsed,
                    heights: counts.heights, posts: mounted?.numberOfItems(inSection: 0) ?? -1,
                    stepWallMilliseconds: stepWallMilliseconds, mainStallMilliseconds: mainStallMilliseconds))
        }
        let relievedEnd = Self.relievedFootprint()
        mounted = nil
        list = nil
        presentation.open = false
        let dismissDeadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        } while ContinuousClock.now < dismissDeadline && (weakList != nil || host.presentedViewController != nil)
        let listReleased = weakList == nil
        let relievedAfterDismiss = Self.relievedFootprint()
        print(
            "GROWTH \(label).relieved posts=\(held) unmountedMB=\(relievedUnmounted) startMB=\(relievedStart) "
                + "endMB=\(relievedEnd) afterDismissMB=\(relievedAfterDismiss) heldMB=\(relievedEnd - relievedStart) "
                + "endToDismissMB=\(relievedAfterDismiss - relievedEnd) startToDismissMB=\(relievedAfterDismiss - relievedStart) "
                + "dismissVsUnmountedMB=\(relievedAfterDismiss - relievedUnmounted) listReleased=\(listReleased)")
        #expect(listReleased, "the board's collection view was alive 5 s after the sheet was dismissed")
        try Self.report(samples, held: held, label: label)
        let steps = chat.agySwarm?.members.map(\.steps).max() ?? 0
        if workersAdvance { #expect(steps >= 10, "the worker transcripts advanced to \(steps) steps") }
    }
}
#endif
