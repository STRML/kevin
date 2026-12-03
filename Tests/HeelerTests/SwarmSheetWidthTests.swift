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
    static let margin: CGFloat = 16
    static let slack: CGFloat = 2

    private struct Presenter: View {
        let chat: AgentChatStore
        @Bindable var presentation: SwarmSheetSoakTests.Presentation
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass

        var body: some View {
            Color.clear
                .sheet(isPresented: $presentation.open) {
                    ConsoleSheetContent(ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)) {
                        ChatSwarmSheet(chat: chat, isHostConnected: true, sheetPresentation: $0)
                    }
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

    /// Accessibility frames are in screen space; these are in the window's.
    static func elements(in window: UIWindow) -> [(label: String, frame: CGRect)] {
        var found: [(String, CGRect)] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if element.isAccessibilityElement, let label = element.accessibilityLabel, !label.isEmpty {
                found.append((label, window.convert(element.accessibilityFrame, from: window.screen.coordinateSpace)))
            }
            if let children = element.accessibilityElements {
                for case let child as NSObject in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            (element as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    struct Frames: Equatable {
        var window: CGRect
        var outer: CGRect
        var sheet: CGRect
        var control: CGRect
        var list: CGRect
        var row: CGRect
        var navigationBar: CGRect?
        var close: CGRect?
        var more: CGRect?
        var safeArea: UIEdgeInsets
        /// The widest element naming a member, when a section with members was opened.
        var memberRow: CGRect?
        /// The sheet's frame and the selected section when the member row was read.
        var sectionSheet: CGRect?
        var selectedSection: Int?
    }

    private static func environment(of window: UIWindow) -> String {
        let native = window.windowScene?.screen.nativeBounds.size ?? .zero
        return "native=\(Int(native.width))x\(Int(native.height)) idiom=\(window.traitCollection.userInterfaceIdiom.rawValue) "
            + "horizontalSizeClass=\(window.traitCollection.horizontalSizeClass.rawValue)"
    }

    private static func describe(_ frames: Frames) -> String {
        let bar = frames.navigationBar.map { "barX=\($0.minX) barY=\($0.minY) barW=\($0.width) barH=\($0.height)" } ?? "bar=none"
        let header = "closeX=\(frames.close?.minX ?? -1) moreMaxX=\(frames.more?.maxX ?? -1)"
        return "windowW=\(frames.window.width) outerX=\(frames.outer.minX) outerW=\(frames.outer.width) "
            + "hostedX=\(frames.sheet.minX) hostedW=\(frames.sheet.width) \(bar) \(header) "
            + "safeL=\(frames.safeArea.left) safeR=\(frames.safeArea.right) controlX=\(frames.control.minX) "
            + "controlW=\(frames.control.width) listX=\(frames.list.minX) listW=\(frames.list.width) "
            + "rowX=\(frames.row.minX) rowW=\(frames.row.width)"
    }

    @discardableResult
    func measure(
        width: CGFloat, height: CGFloat, thenResizeTo resized: CGSize? = nil, thenOpenSection section: Int? = nil
    ) async throws -> Frames {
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

        func read() -> Frames? {
            window.layoutIfNeeded()
            guard let controller = host.presentedViewController, let hosted = controller.view,
                let control = Self.find(UISegmentedControl.self, in: hosted),
                let list = Self.find(UICollectionView.self, in: hosted, where: { $0.accessibilityIdentifier == "chat.swarm.board.list" }),
                let row = list.visibleCells.first
            else { return nil }
            let outer = controller.presentationController?.presentedView ?? hosted
            let header = Self.elements(in: window)
            return Frames(
                window: window.bounds, outer: outer.convert(outer.bounds, to: window),
                sheet: hosted.convert(hosted.bounds, to: window), control: control.convert(control.bounds, to: window),
                list: list.convert(list.bounds, to: window), row: row.convert(row.bounds, to: window),
                navigationBar: Self.find(UINavigationBar.self, in: hosted).flatMap { $0.isHidden ? nil : $0.convert($0.bounds, to: window) },
                close: header.first { $0.label == "Close" }?.frame, more: header.first { $0.label == "More" }?.frame,
                safeArea: hosted.safeAreaInsets)
        }

        var measured: Frames?
        var previous: Frames?
        for _ in 0..<400 {
            let now = read()
            if let now, now == previous {
                measured = now
                break
            }
            previous = now
            try await Task.sleep(for: .milliseconds(30))
        }
        var label = "\(Int(width))x\(Int(height))"
        var memberRow: CGRect?
        var sectionSheet: CGRect?
        var selectedSection: Int?
        if let section, let hosted = host.presentedViewController?.view,
            let control = Self.find(UISegmentedControl.self, in: hosted)
        {
            control.selectedSegmentIndex = section
            control.sendActions(for: .valueChanged)
            var previousRead: (CGRect?, CGRect)?
            for _ in 0..<200 {
                window.layoutIfNeeded()
                selectedSection = control.selectedSegmentIndex
                let sheet = hosted.convert(hosted.bounds, to: window)
                memberRow = Self.elements(in: window)
                    .filter { $0.label.contains("worker-0") && sheet.contains($0.frame.insetBy(dx: 0.5, dy: 0.5)) }
                    .map(\.frame).max { $0.width < $1.width }
                if let previousRead, previousRead.0 == memberRow, previousRead.1 == sheet, memberRow != nil {
                    sectionSheet = sheet
                    break
                }
                previousRead = (memberRow, sheet)
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        var frames = try #require(measured, "the real sheet never showed its section control and board list at \(label)")
        print("PERF swarm.sheet.width.before window=\(label) \(Self.environment(of: window)) \(Self.describe(frames))")
        if let resized {
            let opened = frames.sheet.width
            let controller = host.presentedViewController
            window.frame = CGRect(origin: .zero, size: resized)
            window.layoutIfNeeded()
            label += " then \(Int(resized.width))x\(Int(resized.height))"
            var widthChanged = false
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(20))
                if let now = read() { frames = now }
                if window.bounds.size == resized, abs(frames.sheet.width - opened) > 1 {
                    widthChanged = true
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            frames = try #require(read(), "the sheet disappeared after the window resized (\(label))")
            #expect(window.bounds.size == resized, "the window is \(window.bounds.size), not \(resized) (\(label))")
            #expect(host.presentedViewController === controller, "the sheet was dismissed or recreated by the resize (\(label))")
            #expect(
                widthChanged && (resized.width > width ? frames.sheet.width - opened > 1 : frames.sheet.width - opened < -1),
                "the sheet went from \(opened) to \(frames.sheet.width) wide for a window going from \(Int(width)) to \(Int(resized.width)) (\(label))")
            let outer = host.presentedViewController?.presentationController?.presentedView?.convert(
                host.presentedViewController?.presentationController?.presentedView?.bounds ?? .zero, to: window) ?? .zero
            print("PERF swarm.sheet.width.resize \(label) openedW=\(opened) nowW=\(frames.sheet.width) outerPresentedViewW=\(outer.width)")
        }
        print("PERF swarm.sheet.width window=\(label) \(Self.environment(of: window)) \(Self.describe(frames))")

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
            frames.row.maxX >= sheetEnd - Self.margin - Self.slack,
            "the first visible row ends at \(frames.row.maxX) in a sheet ending at \(sheetEnd) (\(label))")
        #expect(
            frames.sheet.width >= frames.outer.width - Self.slack,
            "the hosted content is \(frames.sheet.width) wide in a presented view \(frames.outer.width) wide (\(label))")
        #expect(
            frames.list.width >= frames.sheet.width - 2 * Self.margin - Self.slack,
            "the board list is \(frames.list.width) wide in a sheet \(frames.sheet.width) wide (\(label))")
        frames.memberRow = memberRow
        frames.sectionSheet = sectionSheet
        frames.selectedSection = selectedSection
        return frames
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

    /// The theory the screenshot fits: the sheet's frame follows a window that changed size, its hosted content does not.
    @Test func aSheetOpenedNarrowThenInAWiderWindowStillSpansTheSheet() async throws {
        try await measure(width: 374, height: 678, thenResizeTo: CGSize(width: 466, height: 678))
    }

    @Test func aSheetOpenedWideThenInANarrowerWindowStillSpansTheSheet() async throws {
        try await measure(width: 466, height: 678, thenResizeTo: CGSize(width: 390, height: 844))
    }

    /// Members is the second section. Its rows are what Sam would see short of the right edge if the sheet's width were
    /// lost there as it was on the Board.
    @Test(arguments: [CGSize(width: 466, height: 678), CGSize(width: 390, height: 844)])
    func theMembersSectionsRowsSpanTheSheet(size: CGSize) async throws {
        let frames = try await measure(width: size.width, height: size.height, thenOpenSection: 1)
        let label = "\(Int(size.width))x\(Int(size.height))"
        #expect(frames.selectedSection == 1, "the Members section was not selected (\(label))")
        let row = try #require(frames.memberRow, "no stable element named worker-0 inside the sheet on the Members section (\(label))")
        let sheet = try #require(frames.sectionSheet, "the sheet frame was not read with the member row (\(label))")
        print("PERF swarm.sheet.members window=\(label) sheetX=\(sheet.minX) sheetW=\(sheet.width) rowX=\(row.minX) rowW=\(row.width)")

        #expect(
            row.maxX >= sheet.maxX - Self.margin - Self.slack,
            "the first member row ends at \(row.maxX) in a sheet ending at \(sheet.maxX) (\(label))")
        #expect(row.minX <= sheet.minX + Self.margin + Self.slack, "the member row starts at \(row.minX) (\(label))")
    }
}
#endif
