#if DEBUG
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
                "TIMING swarm.soak n=\(index) publishMs=\(sample.milliseconds) deferredLayoutMs=\(sample.deferredLayoutMilliseconds) posts=\(sample.posts) rows=\(sample.rows) "
                    + "parsed=\(sample.parsed) heights=\(sample.heights) footprintMB=\(sample.footprint / 1_048_576)")
        }
        print("GROWTH swarm.soak publishes=\(samples.count) earlyMs=\(earlyMs) lateMs=\(lateMs) footprintGrowthMB=\(growthMB)")

        let last = try #require(samples.last)
        #expect(last.posts == held, "the list shows \(last.posts) rows for \(held) posts")
        #expect(lateMs <= earlyMs * 1.5 + 5, "a publish costs \(lateMs) ms late against \(earlyMs) ms early")
        #expect(growthMB <= 16, "the process holds \(growthMB) MB more after \(samples.count) publishes")
        #expect(last.rows <= held && last.rows >= 0, "rows memoised: \(last.rows) for \(held) posts")
        #expect(last.parsed <= held && last.parsed >= 0, "parsed posts held: \(last.parsed) for \(held) posts")
        #expect(last.heights <= held && last.heights >= 0, "heights held: \(last.heights) for \(held) posts")
        let worstStep = samples.map { max($0.milliseconds, $0.deferredLayoutMilliseconds) }.max() ?? 0
        #expect(worstStep < 250, "a main-thread step took \(worstStep) ms")
        #if targetEnvironment(simulator)
            #expect(samples.allSatisfy { $0.footprint > 0 }, "the footprint was not read on every publish")
        #endif
    }
}
#endif
