#if DEBUG
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// the user's Duo outer screen (466 by 678 pt) showed the Chat swarm sheet with its tabs ending about 78% across and its
/// board rows about 82%, an empty band on the right. This presents the real sheet in a window of the screen's size
/// and measures what the sheet, its section control and its board list span, on that screen and on a phone.
@MainActor
@Suite("Swarm sheet width", .serialized)
struct SwarmSheetWidthTests {
    private static let margin: CGFloat = 16
    private static let slack: CGFloat = 2

    private struct Presenter: View {
        let chat: AgentChatStore
        @Bindable var presentation: SwarmSheetSoakTests.Presentation

        var body: some View {
            Color.clear
                .sheet(isPresented: $presentation.open) {
                    ChatSwarmSheet(chat: chat, isHostConnected: true, sheetPresentation: .inheritedSheet)
                }
                .transaction { $0.disablesAnimations = true }
        }
    }

    private static func snapshot(_ posts: [AgySwarmSnapshot.BoardMessage]) -> AgySwarmSnapshot {
        let members = (0..<6).map { index in
            AgySwarmSnapshot.Member(
                name: "worker-\(index)", conversationID: "conv-\(index)", role: "worker", model: "", workspaceMode: "share",
                wakeMode: "mentions", status: .working, isKilled: false, isStuck: false, steps: index, posts: 0,
                unread: 0, lastReadSeq: 0, lastPostSeq: 0, activity: "step", failure: nil, channels: ["main"])
        }
        return AgySwarmSnapshot(
            id: "48193a76-cd29-4463-9c08-1cf07508f016", title: "Swarm", head: posts.count, members: members,
            messages: posts, boardRevision: 1, channels: [], systemAlerts: [], overview: nil, isLive: true)
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView, where match: (T) -> Bool = { _ in true }) -> T? {
        if let view = view as? T, match(view) { return view }
        for child in view.subviews {
            if let found = find(type, in: child, where: match) { return found }
        }
        return nil
    }

    private func measure(width: CGFloat, height: CGFloat) async throws {
        let hostID = UUID()
        let agent = Agent(
            terminalID: "swarm", kind: ChatProgram.agy.rawValue, title: "", status: .idle,
            workspaceID: "w1", tabID: "t1", paneID: "p1", cwd: "/home/dev", revision: 1)
        let chat = AgentChatStore(
            agentID: .init(hostID: hostID, paneID: agent.paneID), agent: agent, program: .agy,
            source: .init(
                hostID: hostID, socketLocation: .defaultSession, files: VirtualHostFiles().hostFiles(),
                agentInfo: { agent }, cache: VolatileChatTranscriptCache(), adapter: .agy))
        chat.publishSwarm(Self.snapshot(SwarmPerfFixture.posts(count: 40, bodyBytes: 600)))

        let presentation = SwarmSheetSoakTests.Presentation()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let host = UIHostingController(rootView: Presenter(chat: chat, presentation: presentation))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        presentation.open = true

        var measured: (sheet: CGRect, control: CGRect, list: CGRect)?
        for _ in 0..<400 {
            window.layoutIfNeeded()
            if let sheet = host.presentedViewController?.view,
                let control = Self.find(UISegmentedControl.self, in: sheet),
                let list = Self.find(UICollectionView.self, in: sheet, where: { $0.accessibilityIdentifier == "chat.swarm.board.list" }),
                !list.visibleCells.isEmpty
            {
                measured = (
                    sheet.convert(sheet.bounds, to: window), control.convert(control.bounds, to: window),
                    list.convert(list.bounds, to: window))
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let frames = try #require(measured, "the real sheet never showed its section control and board list at \(Int(width))x\(Int(height))")
        let label = "\(Int(width))x\(Int(height))"
        print(
            "PERF swarm.sheet.width window=\(label) sheetW=\(frames.sheet.width) sheetX=\(frames.sheet.minX) "
                + "controlX=\(frames.control.minX) controlW=\(frames.control.width) listX=\(frames.list.minX) listW=\(frames.list.width)")

        let sheetEnd = frames.sheet.maxX
        #expect(
            frames.control.maxX >= sheetEnd - Self.margin - Self.slack,
            "the section control ends at \(frames.control.maxX) in a sheet ending at \(sheetEnd) (\(label))")
        #expect(
            frames.control.minX <= frames.sheet.minX + Self.margin + Self.slack,
            "the section control starts at \(frames.control.minX) in a sheet starting at \(frames.sheet.minX) (\(label))")
        #expect(
            frames.list.maxX >= sheetEnd - Self.margin - Self.slack,
            "the board list ends at \(frames.list.maxX) in a sheet ending at \(sheetEnd) (\(label))")
        #expect(
            frames.list.width >= frames.sheet.width - 2 * Self.margin - Self.slack,
            "the board list is \(frames.list.width) wide in a sheet \(frames.sheet.width) wide (\(label))")
    }

    @Test func onTheDuoOuterScreenTheSheetsTabsAndBoardSpanTheSheet() async throws {
        try await measure(width: 466, height: 678)
    }

    @Test func onAPhoneTheSheetsTabsAndBoardSpanTheSheet() async throws {
        try await measure(width: 390, height: 844)
    }

    @Test func onAWidePhoneTheSheetsTabsAndBoardSpanTheSheet() async throws {
        try await measure(width: 440, height: 956)
    }
}
#endif
