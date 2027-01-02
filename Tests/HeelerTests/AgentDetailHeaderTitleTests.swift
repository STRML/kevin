import SwiftUI
import UIKit
import Vision
import Testing

@testable import Heeler

@MainActor
@Suite("Agent detail header title")
struct AgentDetailHeaderTitleTests {
    private func makeAgent(
        kind: String = "codex", title: String = "Harden webhook retries", name: String? = nil,
        cwd: String = "/Users/bee/workspace/payments-api", hostUsername: String? = "bee"
    ) -> ConsoleAgent {
        let agent = Agent(
            terminalID: "term_w1:p1", kind: kind, title: title, status: .working,
            workspaceID: "w1", tabID: "w1:t1", paneID: "w1:p1", cwd: cwd, revision: 1,
            name: name)
        return ConsoleAgent(
            hostID: Host.fixture(name: "studio").id, hostName: "studio", agent: agent,
            workspaceLabel: nil, repositoryCheckout: nil, hostUsername: hostUsername)
    }


    @Test func theMountedSessionTitleSurvivesCatchUpAndTheRefreshMarkClears() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = .dark
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        let session = AgentDetailHeaderTitle(makeAgent(title: "Canvas"))
        func header(_ state: ChatCatchUp.Presentation, recovery: String? = nil) -> some View {
            AgentDetailHeader(palette: .system, isExpanded: .constant(true), onBack: nil,
                              title: session, connectionStatusTitle: recovery, catchUp: state)
                .frame(width: 390, height: 70)
                .background(Color.black)
                .environment(\.colorScheme, .dark)
        }
        let host = UIHostingController(rootView: header(.none))
        root.addChild(host)
        root.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 120, width: 390, height: 70)
        host.didMove(toParent: root)

        func spokenTitle() -> String? {
            var values: [String] = []
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                let id = (object as? UIAccessibilityIdentification)?.accessibilityIdentifier
                if let value = object.accessibilityValue,
                   id == "agent-header-model" || object.accessibilityLabel == "Agent details" {
                    values.append(value)
                }
                if let elements = object.accessibilityElements {
                    for case let child as NSObject in elements { visit(child) }
                } else {
                    let count = object.accessibilityElementCount()
                    if count > 0, count != NSNotFound {
                        for index in 0..<count {
                            if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                        }
                    }
                }
                (object as? UIView)?.subviews.forEach(visit)
            }
            visit(window)
            return values.first
        }

        func read(_ state: ChatCatchUp.Presentation, recovery: String? = nil) async throws -> [(String, CGFloat)] {
            host.rootView = header(state, recovery: recovery)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let spoken = try #require(spokenTitle())
            #expect(spoken.contains(recovery ?? "Canvas"))
            #expect(spoken.contains("Updating") == (state == .updating && recovery == nil))
            #expect(spoken.contains("Up to date") == (state == .upToDate && recovery == nil))
            print("CHAT_HEADER_SPOKEN state=\(state) value=\(spoken)")
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let pixels = try #require(image.cgImage)
            try VNImageRequestHandler(cgImage: pixels).perform([request])
            let labels = (request.results ?? []).compactMap { result -> (String, CGFloat)? in
                guard let word = result.topCandidates(1).first else { return nil }
                guard let range = word.string.range(of: "Canvas"),
                      let box = try? word.boundingBox(for: range) else {
                    return (word.string, 0)
                }
                return (word.string, box.boundingBox.midX * host.view.bounds.width)
            }
            print("CHAT_HEADER_TITLE state=\(state) recovery=\(recovery ?? "-") glyphs=\(labels)")
            return labels
        }

        let now = Date()
        var catchUp = ChatCatchUp()
        let idle = try await read(catchUp.presentation(at: now))
        catchUp.shown(hasSavedCopy: true, at: now)
        let updating = try await read(catchUp.presentation(at: now))
        catchUp.readSucceeded(at: now)
        let settled = try await read(catchUp.presentation(at: now))
        let done = try await read(catchUp.presentation(at: now.addingTimeInterval(ChatCatchUp.upToDateDuration + 1)))
        for labels in [idle, updating, settled, done] {
            #expect(labels.contains { $0.0.contains("Canvas") })
        }
        let original = try #require(idle.first { $0.0.contains("Canvas") }?.1)
        let busy = try #require(updating.first { $0.0.contains("Canvas") }?.1)
        let final = try #require(done.first { $0.0.contains("Canvas") }?.1)
        // Adding a mini progress indicator beside the centered glyphs shifts them
        // sideways. When the refresh finishes, the glyphs regain their original position.
        #expect(abs(busy - original) >= 4)
        #expect(abs(final - original) < 2)
        let recovery = try await read(.reconnecting(seconds: 2), recovery: "Reconnecting")
        #expect(recovery.contains { $0.0.contains("Reconnecting") })
    }

    @Test func namesTheTaskHarnessAndLaunchFolder() {
        let title = AgentDetailHeaderTitle(makeAgent())
        #expect(title == AgentDetailHeaderTitle(
            title: "Harden webhook retries", kind: "codex",
            directory: "/Users/bee/workspace/payments-api"))
        #expect(title.folder == "payments-api")
    }

    @Test(arguments: [
        ("/Users/bee", "bee"), ("/home/dev/payments-api/", "payments-api"),
        ("C:\\Users\\dev\\payments-api\\", "payments-api"), ("/", "/"),
    ])
    func folderUsesTheHostsLastPathComponent(path: String, name: String) {
        #expect(AgentDetailHeaderTitle(makeAgent(cwd: path)).folder == name)
    }

    /// A custom Agent name stands in for an empty task title but never for
    /// the harness kind, which still identifies its mark.
    @Test func customNameFillsAnEmptyTitleButNotTheHarness() {
        let title = AgentDetailHeaderTitle(makeAgent(kind: "grok", title: "", name: "grokcapa"))
        #expect(title.title == "grokcapa")
        #expect(title.kind == "grok")
    }

    @Test func unknownKindIsPreservedAndEmptyDirectoryIsLeftOut() {
        let title = AgentDetailHeaderTitle(makeAgent(kind: "mystery", cwd: ""))
        #expect(title.kind == "mystery")
        #expect(title.directory == nil)
        #expect(title.folder == nil)
    }
}

@Suite("Agent detail header controls")
struct AgentDetailHeaderControlPlacementTests {
    @Test func followsTheResolvedSystemBar() {
        #expect(AgentDetailHeaderControlPlacement(
            headerSharesBar: false, usesVerticalToolbar: false) == .floating)
        #expect(AgentDetailHeaderControlPlacement(
            headerSharesBar: true, usesVerticalToolbar: false) == .horizontalToolbar)
        #expect(AgentDetailHeaderControlPlacement(
            headerSharesBar: false, usesVerticalToolbar: true) == .verticalToolbar)
        #expect(AgentDetailHeaderControlPlacement(
            headerSharesBar: true, usesVerticalToolbar: true) == .verticalToolbar)
        #expect(AgentDetailHeaderControlPlacement.floating.reservesHorizontalControlWidth)
        #expect(AgentDetailHeaderControlPlacement.horizontalToolbar.reservesHorizontalControlWidth)
        #expect(!AgentDetailHeaderControlPlacement.verticalToolbar.reservesHorizontalControlWidth)
    }
}

/// Where the title capsule may stand, and what hides the text scrolling under it.
@Suite("Agent detail header layout")
struct AgentDetailHeaderLayoutTests {
    private static let frame = CGRect(x: 12, y: 59, width: 645, height: 44)

    @MainActor @Test func theCoverGivesTheTitleTheSpaceBesideBackBeforeFoldingDetailActions() {
        func contents(at width: CGFloat) -> AgentDetailHeader.CoverContents {
            AgentDetailHeader.coverContents(width: width, backWidth: 68, hasSwitch: true)
        }
        #expect(contents(at: 255) == .title)
        #expect(contents(at: 210) == .title)
        #expect(contents(at: 185) == .controls)
        #expect(contents(at: 160) == .controls)
        // Live Activity narrows the Duo cover bar: drop the Back badge first,
        // then fold only the surface switch into More, keeping Back visible.
        #expect(contents(at: 140) == .compactControls)
        #expect(contents(at: 130) == .compactControls)
        #expect(contents(at: 100) == .backAndMenu)
        #expect(contents(at: 92) == .backAndMenu)
        #expect(contents(at: 80) == .navigationMenu)
        #expect(contents(at: 44) == .navigationMenu)
    }

    @MainActor @Test func typingPromptPauseDefersPromptUntilQuietWindowElapses() async throws {
        let pause = TypingPromptPause(quietDuration: .milliseconds(80))
        #expect(!pause.isDeferringPrompt)

        pause.noteTyping()
        #expect(pause.isDeferringPrompt)

        // Another keystroke inside the quiet window extends deferral.
        try await Task.sleep(for: .milliseconds(45))
        pause.noteTyping()
        try await Task.sleep(for: .milliseconds(45))
        #expect(pause.isDeferringPrompt)

        // Quiet past the window lifts deferral.
        try await Task.sleep(for: .milliseconds(70))
        #expect(!pause.isDeferringPrompt)

        // Explicit cancel lifts deferral immediately (e.g. draft sent/cleared).
        pause.noteTyping()
        #expect(pause.isDeferringPrompt)
        pause.cancel()
        #expect(!pause.isDeferringPrompt)
    }

    @MainActor @Test func titleCapsuleHasGenerousBreathingRoomWithoutOverlappingControlsAtTargetWidths() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = .dark
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        func makeAgent(title: String) -> AgentDetailHeaderTitle {
            let agent = Agent(
                terminalID: "term_w1:p1", kind: "claude", title: title, status: .working,
                workspaceID: "w1", tabID: "w1:t1", paneID: "w1:p1", cwd: "/Users/bee/workspace/heeler",
                revision: 1, name: nil)
            return AgentDetailHeaderTitle(ConsoleAgent(
                hostID: Host.fixture(name: "studio").id, hostName: "studio", agent: agent,
                workspaceLabel: nil, repositoryCheckout: nil, hostUsername: "bee"))
        }

        func accessibilityFrames(in root: UIView) -> [String: CGRect] {
            var frames: [String: CGRect] = [:]
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                let rect = window.convert(object.accessibilityFrame, from: window.screen.coordinateSpace)
                if object.isAccessibilityElement, let label = object.accessibilityLabel, !label.isEmpty {
                    frames[label] = rect
                }
                if let id = (object as? UIAccessibilityIdentification)?.accessibilityIdentifier, !id.isEmpty {
                    frames[id] = rect
                }
                if let elements = object.accessibilityElements {
                    for case let child as NSObject in elements { visit(child) }
                } else {
                    let count = object.accessibilityElementCount()
                    if count > 0, count != NSNotFound {
                        for index in 0..<count {
                            if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                        }
                    }
                }
                (object as? UIView)?.subviews.forEach(visit)
            }
            visit(root)
            return frames
        }

        func measure(
            width: CGFloat, title: String, coverFrame: CGRect?, attentionCount: Int = 0
        ) async throws -> (back: CGRect, pill: CGRect, trailingMinX: CGFloat) {
            let header = AgentDetailHeader(
                palette: .system,
                isExpanded: .constant(true),
                onBack: {},
                surfaceSwitch: AgentDetailSurfaceSwitch(current: .terminal) { _ in },
                title: makeAgent(title: title),
                attentionCount: attentionCount
            )
            .padding(.horizontal, coverFrame == nil ? 12 : 0)
            .environment(\.portraitCoverHeaderFrame, coverFrame)
            .environment(\.colorScheme, .dark)
            .frame(width: width, height: 70)
            .background(Color.black)

            let host = UIHostingController(rootView: header)
            root.addChild(host)
            root.view.addSubview(host.view)
            host.view.frame = CGRect(x: 0, y: 80, width: width, height: 70)
            host.didMove(toParent: root)
            defer {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            var frames: [String: CGRect] = [:]
            let deadline = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                window.layoutIfNeeded()
                frames = accessibilityFrames(in: host.view)
                if frames["Back"] != nil,
                   frames["agent-header-model"] != nil || frames["Agent details"] != nil,
                   frames["agent.header.surface"] != nil || frames["Show Chat"] != nil,
                   frames["agent.header.more"] != nil || frames["More"] != nil
                {
                    break
                }
            }

            let keys = frames.keys.sorted()
            let back = try #require(frames["Back"], "missing Back in \(keys)")
            let pill = try #require(
                frames["agent-header-model"] ?? frames["Agent details"],
                "missing agent-header-model/Agent details in \(keys)")
            let surface = try #require(
                frames["agent.header.surface"] ?? frames["Show Chat"],
                "missing surface in \(keys)")
            let more = try #require(
                frames["agent.header.more"] ?? frames["More"],
                "missing more in \(keys)")
            let trailingMinX = min(surface.minX, more.minX) - AgentDetailHeader.capsuleInset
            return (back, pill, trailingMinX)
        }

        let kevinWidth = ("Kevin" as NSString).size(
            withAttributes: [.font: UIFont.systemFont(ofSize: 17, weight: .semibold)]).width

        // 466x678 (Duo cover): short title gets generous pill proportions; long title fills cleanly.
        let coverFrame = CGRect(x: 12, y: 80, width: 260, height: 44)
        let coverShort = try await measure(width: 466, title: "Kevin", coverFrame: coverFrame)
        #expect(coverShort.pill.width >= kevinWidth + 2 * AgentDetailHeader.coverTitlePillHorizontalPadding)
        #expect(coverShort.pill.width >= AgentDetailHeader.minimumTitlePillWidth)
        #expect(coverShort.back.maxX <= coverShort.pill.minX - 3.5)
        #expect(coverShort.pill.maxX <= coverShort.trailingMinX - 3.5)

        let coverLong = try await measure(
            width: 466, title: "Harden webhook retries across flaky networks", coverFrame: coverFrame)
        #expect(coverLong.back.maxX <= coverLong.pill.minX - 3.5)
        #expect(coverLong.pill.maxX <= coverLong.trailingMinX - 3.5)
        #expect(coverLong.pill.height <= AgentDetailHeader.controlSize + 0.5)

        // Narrow cover with badged Back button: capsule shrinks smoothly rather than colliding.
        let narrowCover = try await measure(
            width: 466, title: "Kevin", coverFrame: CGRect(x: 12, y: 80, width: 210, height: 44), attentionCount: 3)
        #expect(narrowCover.back.maxX <= narrowCover.pill.minX - 3.5)
        #expect(narrowCover.pill.maxX <= narrowCover.trailingMinX - 3.5)

        // 390x844 (iPhone): short title keeps balanced pill width; long title uses available room without overlap.
        let phoneShort = try await measure(width: 390, title: "Kevin", coverFrame: nil)
        #expect(phoneShort.pill.width >= kevinWidth + 2 * AgentDetailHeader.titlePillHorizontalPadding)
        #expect(phoneShort.pill.width >= AgentDetailHeader.minimumTitlePillWidth)
        #expect(phoneShort.back.maxX <= phoneShort.pill.minX - 7)
        #expect(phoneShort.pill.maxX <= phoneShort.trailingMinX - 7)

        let phoneLong = try await measure(
            width: 390, title: "Harden webhook retries across flaky networks", coverFrame: nil)
        #expect(phoneLong.back.maxX <= phoneLong.pill.minX - 7)
        #expect(phoneLong.pill.maxX <= phoneLong.trailingMinX - 7)
        #expect(phoneLong.pill.height <= AgentDetailHeader.controlSize + 0.5)
    }

    @Test func theTitleFitsBetweenTheBarsLeadingAndTrailingControls() {
        let band = NavigationBarBand(top: 59, bottom: 103, leadingMaxX: 68, trailingMinX: 445)

        let slots = AgentDetailHeader.barSlots(frame: Self.frame, band: band, fallback: 80)

        // The room each end keeps, with a gap, from the header's own edges.
        #expect(slots == AgentDetailHeader.Slots(leading: 64, trailing: 220))
        let titleLeft = Self.frame.minX + slots.leading
        let titleRight = Self.frame.maxX - slots.trailing
        #expect(titleLeft >= 68 + 8)
        #expect(titleRight <= 445 - 8)
        #expect(titleRight > titleLeft)
    }

    @Test func aBarThatHasNotBeenMeasuredKeepsTheSymmetricRoom() {
        #expect(
            AgentDetailHeader.barSlots(frame: Self.frame, band: nil, fallback: 80)
                == AgentDetailHeader.Slots(leading: 80, trailing: 80))
        #expect(
            AgentDetailHeader.barSlots(
                frame: Self.frame, band: NavigationBarBand(top: 59, bottom: 103), fallback: 80)
                == AgentDetailHeader.Slots(leading: 80, trailing: 80))
        #expect(
            AgentDetailHeader.barSlots(
                frame: .zero, band: NavigationBarBand(top: 59, bottom: 103, leadingMaxX: 68, trailingMinX: 445),
                fallback: 80) == AgentDetailHeader.Slots(leading: 80, trailing: 80))
    }

    @Test func aControlInboardOfTheHeadersEdgeKeepsTheTitleOffItWhateverItsWidth() {
        // A 400 pt header with a trailing control at x 220 to 280: the title ends
        // a gap before the control, not 40% of the header in.
        let frame = CGRect(x: 0, y: 59, width: 400, height: 44)
        let band = NavigationBarBand(top: 59, bottom: 103, leadingMaxX: 50, trailingMinX: 220)

        let slots = AgentDetailHeader.barSlots(frame: frame, band: band, fallback: 80)

        #expect(slots == AgentDetailHeader.Slots(leading: 58, trailing: 188))
        #expect(frame.maxX - slots.trailing <= 220 - 8)
        #expect(frame.minX + slots.leading >= 50 + 8)
        #expect(AgentDetailHeader.titleFits(frame: frame, slots: slots))
    }

    @Test func aTitleThatCannotFitBetweenTheControlsLeavesTheRow() {
        let squeezed = AgentDetailHeader.Slots(leading: 300, trailing: 300)
        #expect(!AgentDetailHeader.titleFits(frame: Self.frame, slots: squeezed))
        // Just wide enough fits, and a header not measured yet is never hidden.
        let room = Self.frame.width - AgentDetailHeader.minimumTitleWidth
        #expect(AgentDetailHeader.titleFits(frame: Self.frame, slots: .init(leading: room / 2, trailing: room / 2)))
        #expect(AgentDetailHeader.titleFits(frame: .zero, slots: squeezed))
    }

    @Test func aMeasuredEdgeBeyondTheHeaderTakesNoRoom() {
        let band = NavigationBarBand(top: 59, bottom: 103, leadingMaxX: 0, trailingMinX: 900)
        let slots = AgentDetailHeader.barSlots(frame: Self.frame, band: band, fallback: 80)
        #expect(slots == AgentDetailHeader.Slots(leading: 0, trailing: 0))
    }

    @Test func aBandThatMovesItsControlsIsAChange() {
        let before = NavigationBarBand(top: 59, bottom: 103, leadingMaxX: 68, trailingMinX: 445)
        var after = before
        after.trailingMinX = 400
        #expect(before != after)
        #expect(NavigationBarBand(top: 1, bottom: 2).trailingMinX == nil)
    }

    @Test func duoPortraitTrailingControlsCrossingMidXStillLeaveTitleRoom() {
        // Duo portrait bar (669 pt wide): Show Sidebar at [20..64], Chat/Terminal + More
        // glass pill pushed inboard to [308..404] by the right-side status cluster (~450..669).
        // Chat/Terminal's midX (330) is left of barFrame.midX (334.5), so a midX split used
        // to misclassify it as leading and hide the title completely.
        let barFrame = CGRect(x: 0, y: 12, width: 669, height: 44)
        let controls = [
            CGRect(x: 20, y: 12, width: 44, height: 44),   // Show Sidebar
            CGRect(x: 308, y: 12, width: 44, height: 44),  // Chat/Terminal (midX = 330 < 334.5!)
            CGRect(x: 360, y: 12, width: 44, height: 44),  // More (...)
        ]
        let edges = NavigationBarBand.controlEdges(barFrame: barFrame, usableMaxX: 450, controlFrames: controls)
        #expect(edges.leadingMaxX == 64)
        #expect(edges.trailingMinX == 308)

        // Same result even when usableMaxX is unavailable (cluster gap still separates leading vs trailing).
        let edgesNoRegion = NavigationBarBand.controlEdges(barFrame: barFrame, usableMaxX: nil, controlFrames: controls)
        #expect(edgesNoRegion.leadingMaxX == 64)
        #expect(edgesNoRegion.trailingMinX == 308)

        let headerFrame = CGRect(x: 12, y: 12, width: 645, height: 44)
        let band = NavigationBarBand(
            top: 12, bottom: 56, leadingMaxX: edges.leadingMaxX, trailingMinX: edges.trailingMinX)
        let slots = AgentDetailHeader.barSlots(frame: headerFrame, band: band, fallback: 80)
        #expect(AgentDetailHeader.titleFits(frame: headerFrame, slots: slots))
        #expect(headerFrame.minX + slots.leading >= 64 + AgentDetailHeader.barGap)
        #expect(headerFrame.maxX - slots.trailing <= 308 - AgentDetailHeader.barGap)
    }

    @Test func duoPortraitWithNextPillAndSingleClusterLayoutsResolveCleanly() {
        let barFrame = CGRect(x: 0, y: 12, width: 669, height: 44)

        // Leading Show Sidebar + Next (3) pill beside inboard trailing Chat + More
        let withNext = NavigationBarBand.controlEdges(
            barFrame: barFrame,
            usableMaxX: 450,
            controlFrames: [
                CGRect(x: 20, y: 12, width: 44, height: 44),
                CGRect(x: 72, y: 12, width: 68, height: 44),
                CGRect(x: 308, y: 12, width: 44, height: 44),
                CGRect(x: 360, y: 12, width: 44, height: 44),
            ])
        #expect(withNext.leadingMaxX == 140)
        #expect(withNext.trailingMinX == 308)

        // Sidebar open: only trailing cluster present inboard of Duo status cluster
        let trailingOnly = NavigationBarBand.controlEdges(
            barFrame: barFrame,
            usableMaxX: 450,
            controlFrames: [
                CGRect(x: 308, y: 12, width: 44, height: 44),
                CGRect(x: 360, y: 12, width: 44, height: 44),
            ])
        #expect(trailingOnly.leadingMaxX == nil)
        #expect(trailingOnly.trailingMinX == 308)

        // Leading button only before trailing controls finish laying out: still respects Duo status area
        let leadingOnly = NavigationBarBand.controlEdges(
            barFrame: barFrame,
            usableMaxX: 450,
            controlFrames: [CGRect(x: 20, y: 12, width: 44, height: 44)])
        #expect(leadingOnly.leadingMaxX == 64)
        #expect(leadingOnly.trailingMinX == 450)
    }

    @Test func leadingQueueAlertPillShiftsTitleRightAndAllowsEllipsizing() {
        // Duo portrait bar where NavigationBarTopReader saw only Show Sidebar (64)
        // and the trailing glass pill (420), while the SwiftUI-hosted "Next (2)"
        // alert pill extends to x = 180. `leadingAccessoryMaxX` must shift the
        // title slot past 180 + barGap so the title never collides with "Next (2)".
        let headerFrame = CGRect(x: 12, y: 12, width: 645, height: 44)
        let band = NavigationBarBand(top: 12, bottom: 56, leadingMaxX: 64, trailingMinX: 420)

        let slots = AgentDetailHeader.barSlots(
            frame: headerFrame, band: band, fallback: 80, leadingAccessoryMaxX: 180)
        #expect(headerFrame.minX + slots.leading == 180 + AgentDetailHeader.barGap)
        #expect(headerFrame.maxX - slots.trailing == 420 - AgentDetailHeader.barGap)
        #expect(AgentDetailHeader.titleFits(frame: headerFrame, slots: slots))

        // Even in a tighter bar (e.g. 96 pt remaining between "Next (2)" and trailing pill),
        // the title stays visible and ellipsizes rather than vanishing prematurely.
        let tightBand = NavigationBarBand(top: 12, bottom: 56, leadingMaxX: 64, trailingMinX: 292)
        let tightSlots = AgentDetailHeader.barSlots(
            frame: headerFrame, band: tightBand, fallback: 80, leadingAccessoryMaxX: 180)
        #expect(headerFrame.minX + tightSlots.leading == 188)
        #expect(headerFrame.maxX - tightSlots.trailing == 284)
        #expect(AgentDetailHeader.titleFits(frame: headerFrame, slots: tightSlots))
    }

    @Test(arguments: [0.0, 20.0, 47.0, 59.0, 63.0])
    func contentStartsBelowTheCapsuleWhereverTheHeaderSits(top: Double) {
        let clearance = AgentDetailHeader.contentClearance(top: top)
        #expect(clearance >= top + AgentDetailHeader.controlSize + 4)
    }

    @Test(arguments: [0.0, 20.0, 47.0, 59.0, 63.0])
    func nothingShowsThroughUnderTheCapsule(top: Double) {
        let bottom = top + AgentDetailHeader.controlSize
        for y in stride(from: 0.0, through: bottom, by: 4) {
            #expect(AgentDetailHeaderBackdrop.opacity(at: y, top: top) == 1, "y \(y)")
        }
        #expect(AgentDetailHeaderBackdrop.opacity(at: AgentDetailHeaderBackdrop.height(top: top), top: top) == 0)
    }

    @Test func theBackdropFadesOutBelowTheCapsuleWithoutAHardEdge() {
        let top = 59.0
        let height = AgentDetailHeaderBackdrop.height(top: top)
        var last = 1.0
        for y in stride(from: 0.0, through: height, by: 1) {
            let opacity = AgentDetailHeaderBackdrop.opacity(at: y, top: top)
            #expect(opacity <= last + 1e-9, "y \(y)")
            // No step bigger than a fifth of the strength between points.
            #expect(last - opacity <= 0.2, "y \(y)")
            last = opacity
        }
        #expect(height > AgentDetailHeader.contentClearance(top: top))
    }
}

/// The name-only title pill: what it leaves to the menus, and what the back button counts.
@MainActor
@Suite("Agent detail header pill")
struct AgentDetailHeaderPillTests {
    private func agent(_ pane: String, _ status: AgentStatus, host: Host = Host.fixture(name: "studio")) -> ConsoleAgent {
        let agent = Agent(
            terminalID: "term_w1:\(pane)", kind: "claude", title: "task \(pane)", status: status,
            workspaceID: "w1", tabID: "w1:t1", paneID: pane, cwd: "/Users/bee/git/demo-repo", revision: 1, name: nil)
        return ConsoleAgent(
            hostID: host.id, hostName: "studio", agent: agent, workspaceLabel: nil, repositoryCheckout: nil,
            hostUsername: "bee")
    }

    @Test func theBackButtonCountsTheOtherAgentsInTheStoresAttentionSet() {
        let open = agent("p1", .working)
        let asking: Set<ConsoleAgent.ID> = [agent("p2", .blocked).id, agent("p3", .error).id, agent("p4", .done).id]

        #expect(AgentDetailHeaderAttention.count(ids: asking, excluding: open.id) == 3)
        // The open agent never counts itself, whatever it is doing.
        #expect(AgentDetailHeaderAttention.count(ids: asking.union([open.id]), excluding: open.id) == 3)
        #expect(AgentDetailHeaderAttention.count(ids: [open.id], excluding: open.id) == 0)
        #expect(AgentDetailHeaderAttention.count(ids: [], excluding: open.id) == 0)
    }

    @Test func theCountShowsAsADigitUpToNineAndNineWithAPlusAfter() {
        #expect(AgentDetailHeaderAttention.badge(0) == nil)
        #expect(AgentDetailHeaderAttention.badge(1) == "1")
        #expect(AgentDetailHeaderAttention.badge(9) == "9")
        #expect(AgentDetailHeaderAttention.badge(10) == "9+")
        #expect(AgentDetailHeaderAttention.badge(40) == "9+")
    }

    @Test func theBackButtonSaysHowManyAgentsWantAttention() {
        #expect(AgentDetailHeaderAttention.spokenValue(0) == nil)
        #expect(AgentDetailHeaderAttention.spokenValue(1) == "1 other agent needs attention")
        #expect(AgentDetailHeaderAttention.spokenValue(3) == "3 other agents need attention")
    }

    @Test func theFolderModelAndEffortLeaveThePillForItsMenu() {
        let title = AgentDetailHeaderTitle(title: "kevin", kind: "claude", directory: "/Users/bee/git/demo-repo")
        let settings = AgentSessionSettings(model: "claude-opus-5-5", permissionMode: nil, effort: "medium")

        let lines = AgentDetailHeaderDetails.lines(title: title, settings: settings)

        #expect(lines.map(\.text) == [AgentKindMark(kind: "claude").label, "demo-repo", "Opus 5.5", "medium"])
        #expect(lines.map(\.symbol) == ["terminal", "folder", "cpu", "gauge.with.dots.needle.33percent"])
    }

    @Test func aLineWithNothingToSayIsLeftOut() {
        let title = AgentDetailHeaderTitle(title: "kevin", kind: "claude", directory: nil)
        let lines = AgentDetailHeaderDetails.lines(title: title, settings: nil)
        #expect(lines.map(\.text) == [AgentKindMark(kind: "claude").label])
        let withModelOnly = AgentDetailHeaderDetails.lines(
            title: title, settings: AgentSessionSettings(model: "claude-opus-5-5", permissionMode: nil))
        #expect(withModelOnly.map(\.text) == [AgentKindMark(kind: "claude").label, "Opus 5.5"])
    }

    @Test func aHostsTitleNamesTheConnection() {
        let title = AgentDetailHeaderTitle(hostName: "studio", serverKind: nil)
        let lines = AgentDetailHeaderDetails.lines(title: title, settings: nil)
        #expect(lines.map(\.symbol) == ["desktopcomputer"])
        #expect(lines.count == 1)
    }
}

@Suite("Agent detail header subscription usage")
struct AgentDetailHeaderUsageTests {
    private static let fixedNow = ISO8601DateFormatter().date(from: "2026-12-05T12:00:00Z")!

    private func decodeReport(programsJSON: String) throws -> AgentUsageReport {
        let json = """
        {
          "version": 1,
          "runtime": "recorded",
          "generatedAt": "2026-12-05T12:00:00Z",
          "timeZone": "UTC",
          "refreshing": false,
          "scan": { "state": "ok", "skippedArchives": 0 },
          "programs": \(programsJSON)
        }
        """
        return try AgentUsageReport.decode(Data(json.utf8))
    }

    @Test func extractsMultiAccountClaudeCodexAndAntigravitySummaries() throws {
        let report = try decodeReport(programsJSON: """
        [
          {
            "program": "claude",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "fiveHour", "durationMinutes": 300, "usedPercent": 34.2, "resetsAt": "2026-12-05T15:00:00Z", "expired": false },
                { "id": "sevenDay", "durationMinutes": 10080, "usedPercent": 61.0, "resetsAt": "2026-12-10T00:00:00Z", "expired": false }
              ]
            },
            "accounts": [
              {
                "id": "default",
                "isDefault": true,
                "directory": "/home/dev/.claude",
                "state": "ok",
                "usageLimits": {
                  "state": "ok",
                  "windows": [
                    { "id": "fiveHour", "durationMinutes": 300, "usedPercent": 34.2, "resetsAt": "2026-12-05T15:00:00Z", "expired": false },
                    { "id": "sevenDay", "durationMinutes": 10080, "usedPercent": 61.0, "resetsAt": "2026-12-10T00:00:00Z", "expired": false }
                  ]
                }
              },
              {
                "id": "work",
                "isDefault": false,
                "name": "Work",
                "directory": "/home/dev/.claude-work",
                "state": "ok",
                "usageLimits": {
                  "state": "ok",
                  "windows": [
                    { "id": "fiveHour", "durationMinutes": 300, "usedPercent": 82.0, "resetsAt": "2026-12-05T14:00:00Z", "expired": false }
                  ]
                }
              },
              {
                "id": "gone",
                "isDefault": false,
                "name": "Missing",
                "directory": "/home/dev/.claude-gone",
                "state": "missing",
                "usageLimits": {
                  "state": "ok",
                  "windows": [
                    { "id": "fiveHour", "durationMinutes": 300, "usedPercent": 99.0, "resetsAt": "2026-12-05T14:00:00Z", "expired": false }
                  ]
                }
              }
            ]
          },
          {
            "program": "codex",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "primary", "durationMinutes": 300, "usedPercent": 78.0, "resetsAt": "2026-12-05T16:00:00Z", "expired": false },
                { "id": "secondary", "durationMinutes": 10080, "usedPercent": 45.0, "resetsAt": "2026-12-11T00:00:00Z", "expired": false }
              ]
            }
          },
          {
            "program": "agy",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "gemini", "label": "Gemini", "usedPercent": 28.4, "resetsAt": "2026-12-06T00:00:00Z", "expired": false }
              ]
            }
          }
        ]
        """)

        let claude = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "claude-code", now: Self.fixedNow))
        #expect(claude.rows.map(\.title) == ["Claude · Default", "Claude · Work", "Codex", "Antigravity"])
        #expect(claude.badgeText == "5h 34% · 7d 61%")
        #expect(claude.pressureLevel == .normal)

        let codex = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "codex", now: Self.fixedNow))
        #expect(codex.badgeText == "5h 78% · 7d 45%")
        #expect(codex.pressureLevel == .elevated)

        let agy = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "antigravity", now: Self.fixedNow))
        #expect(agy.badgeText == "Gemini 28%")
        #expect(agy.pressureLevel == .normal)

        let other = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "amp", now: Self.fixedNow))
        #expect(other.badgeText == nil)
        #expect(other.rows.count == 4)
    }

    @Test func filtersExpiredAndUnknownWindowsAndComputesPressureThresholds() throws {
        let report = try decodeReport(programsJSON: """
        [
          {
            "program": "claude",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "expiredFlag", "durationMinutes": 300, "usedPercent": 95.0, "resetsAt": "2026-12-05T15:00:00Z", "expired": true },
                { "id": "pastReset", "durationMinutes": 300, "usedPercent": 92.0, "resetsAt": "2026-12-05T11:59:59Z", "expired": false },
                { "id": "missingPct", "durationMinutes": 300, "resetsAt": "2026-12-05T15:00:00Z", "expired": false },
                { "id": "active", "durationMinutes": 10080, "usedPercent": 74.4, "resetsAt": "2026-12-10T00:00:00Z", "expired": false }
              ]
            }
          },
          {
            "program": "codex",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "primary", "durationMinutes": 300, "usedPercent": 75.0, "resetsAt": "2026-12-05T15:00:00Z", "expired": false }
              ]
            }
          },
          {
            "program": "agy",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "throttled",
              "windows": [
                { "id": "gemini", "label": "Gemini", "usedPercent": 90.0, "resetsAt": "2026-12-05T15:00:00Z", "expired": false }
              ]
            }
          }
        ]
        """)

        let normal = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "claude", now: Self.fixedNow))
        #expect(normal.badgeText == "7d 74%")
        #expect(normal.pressureLevel == .normal)
        #expect(normal.rows.first?.windows.count == 1)

        let elevated = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "codex", now: Self.fixedNow))
        #expect(elevated.pressureLevel == .elevated)

        let high = try #require(AgentHeaderUsageSummary.from(report: report, agentKind: "agy", now: Self.fixedNow))
        #expect(high.pressureLevel == .high)

        let allExpired = try decodeReport(programsJSON: """
        [
          {
            "program": "claude",
            "tokenUsage": { "state": "ok" },
            "usageLimits": {
              "state": "ok",
              "windows": [
                { "id": "past", "durationMinutes": 300, "usedPercent": 50.0, "resetsAt": "2026-12-05T12:00:00Z", "expired": false }
              ]
            }
          }
        ]
        """)
        #expect(AgentHeaderUsageSummary.from(report: allExpired, agentKind: "claude", now: Self.fixedNow) == nil)
        #expect(AgentHeaderUsageSummary.from(report: nil, agentKind: "claude", now: Self.fixedNow) == nil)
    }

    @MainActor @Test func opportunisticUsageBadgeRespectsWidthAndNextActionQueue() {
        let summary = AgentHeaderUsageSummary(
            rows: [
                .init(
                    id: "claude",
                    title: "Claude Code",
                    program: "claude",
                    windows: [
                        .init(id: "fiveHour", shortLabel: "5h", usedPercent: 34, resetsAt: nil, isExpired: false),
                    ],
                    primaryUsedPercent: 34)
            ],
            badgeText: "5h 34%",
            pressureLevel: .normal)
        let noBadgeSummary = AgentHeaderUsageSummary(
            rows: summary.rows, badgeText: nil, pressureLevel: .normal)

        let wideFrame = CGRect(x: 12, y: 12, width: 440, height: 44)
        let wideSlots = AgentDetailHeader.Slots(leading: 80, trailing: 80) // 280 pt clear
        #expect(AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: wideFrame, slots: wideSlots, hasNextActionQueue: false, summary: summary))

        // Hidden when Next (N) queue alert is active, even with plenty of width.
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: wideFrame, slots: wideSlots, hasNextActionQueue: true, summary: summary))

        // Hidden just below the 280 pt clear-room threshold and on narrow phone / Duo portrait bars.
        let tightFrame = CGRect(x: 12, y: 12, width: 439, height: 44)
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: tightFrame, slots: wideSlots, hasNextActionQueue: false, summary: summary))
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: CGRect(x: 12, y: 12, width: 366, height: 44), slots: wideSlots,
            hasNextActionQueue: false, summary: summary))
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: .zero, slots: wideSlots, hasNextActionQueue: false, summary: summary))

        // Hidden without a matching badge text.
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: wideFrame, slots: wideSlots, hasNextActionQueue: false, summary: nil))
        #expect(!AgentDetailHeader.showsOpportunisticUsageBadge(
            frame: wideFrame, slots: wideSlots, hasNextActionQueue: false, summary: noBadgeSummary))
    }

    @MainActor @Test func sharedHeaderHelpersResolveControlPlacementAndTopOffset() {
        let bar = NavigationBarBand(top: 16, bottom: 60)
        #expect(AgentDetailHeader.controlPlacement(barRow: bar, usesVerticalToolbar: false) == .horizontalToolbar)
        #expect(AgentDetailHeader.controlPlacement(barRow: bar, usesVerticalToolbar: true) == .verticalToolbar)
        #expect(AgentDetailHeader.controlPlacement(barRow: nil, usesVerticalToolbar: false) == .floating)

        let cover = CGRect(x: 12, y: 24, width: 260, height: 44)
        #expect(AgentDetailHeader.backHeaderTop(portraitCoverHeaderFrame: cover, outputTop: 59, barRow: bar) == 24)
        #expect(AgentDetailHeader.backHeaderTop(portraitCoverHeaderFrame: nil, outputTop: 59, barRow: bar) == 16)
        #expect(AgentDetailHeader.backHeaderTop(portraitCoverHeaderFrame: nil, outputTop: 59, barRow: nil) == 63)
    }

    @MainActor @Test func bottomControlBarAdaptsUsageDisplayAcrossWidths() {
        let summary = AgentHeaderUsageSummary(
            rows: [
                .init(
                    id: "claude",
                    title: "Claude Code",
                    program: "claude",
                    windows: [
                        .init(id: "fiveHour", shortLabel: "5h", usedPercent: 34, resetsAt: nil, isExpired: false),
                        .init(id: "sevenDay", shortLabel: "7d", usedPercent: 61, resetsAt: nil, isExpired: false),
                    ],
                    primaryUsedPercent: 61)
            ],
            badgeText: "5h 34% · 7d 61%",
            pressureLevel: .normal)

        #expect(AgentBottomControlBar.usageDisplay(for: 360, summary: summary) == .hidden)
        #expect(AgentBottomControlBar.usageDisplay(for: 419, summary: summary) == .hidden)
        #expect(AgentBottomControlBar.usageDisplay(for: 420, summary: summary) == .primaryWindow)
        #expect(AgentBottomControlBar.usageBadgeText(for: summary, mode: .primaryWindow) == "5h 34%")
        #expect(AgentBottomControlBar.usageDisplay(for: 520, summary: summary) == .full)
        #expect(AgentBottomControlBar.usageBadgeText(for: summary, mode: .full) == "5h 34% · 7d 61%")
        #expect(AgentBottomControlBar.usageDisplay(for: 620, summary: nil) == .hidden)
    }

    @MainActor @Test func bottomControlBarInlineModelAndClosedFooterGeometry() {
        let settings = AgentSessionSettings(model: "claude-opus-4-7", permissionMode: "default", effort: "high")
        #expect(AgentBottomControlBar.inlineModelText(for: 319, settings: settings, connectionStatusTitle: nil) == nil)
        #expect(AgentBottomControlBar.inlineModelText(for: 320, settings: settings, connectionStatusTitle: nil) == "Opus 4.7")
        #expect(AgentBottomControlBar.inlineModelText(for: 399, settings: settings, connectionStatusTitle: nil) == "Opus 4.7")
        #expect(AgentBottomControlBar.inlineModelText(for: 400, settings: settings, connectionStatusTitle: nil) == "Opus 4.7 · high")
        #expect(AgentBottomControlBar.inlineModelText(for: 466, settings: settings, connectionStatusTitle: "Reconnecting…") == nil)

        let titleWithRepo = AgentDetailHeaderTitle(
            title: "Fix Session", kind: "agy", directory: "/Users/dev/git/oss/kevin/sub", repoName: "kevin")
        #expect(titleWithRepo.repoOrFolder == "kevin")
        let titleWithoutRepo = AgentDetailHeaderTitle(
            title: "Fix Session", kind: "agy", directory: "/Users/dev/git/oss/kevin", repoName: nil)
        #expect(titleWithoutRepo.repoOrFolder == "kevin")

        let hostID = UUID()
        let targetID = ConsoleAgent.ID(hostID: hostID, paneID: "pane-1")
        let otherID = ConsoleAgent.ID(hostID: hostID, paneID: "pane-2")
        let matching = AgentNotificationCleaner.matchingIdentifiers(
            in: [
                ("n1", AgentNotificationCleaner.threadIdentifier(for: targetID)),
                ("n2", AgentNotificationCleaner.threadIdentifier(for: otherID)),
                ("n3", ""),
            ],
            for: [targetID])
        #expect(matching == ["n1"])

        // Portrait safe area (34 pt): 40 pt bar + 22 pt footer - 18 pt overlap = 44 pt layout height (16 pt clearance).
        #expect(AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: 34) == 18)
        #expect(AgentBottomClosedFooter.horizontalInset(bottomSafeArea: 34) == 22)
        // Landscape safe area (21 pt): 9 pt overlap leaves 12 pt clearance.
        #expect(AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: 21) == 9)
        #expect(AgentBottomClosedFooter.horizontalInset(bottomSafeArea: 21) == 22)
        // Non-inset displays: no overlap and standard 12 pt side inset.
        #expect(AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: 0) == 0)
        #expect(AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: 12) == 0)
        #expect(AgentBottomClosedFooter.horizontalInset(bottomSafeArea: 0) == 12)
        // Floating bottom TabView bar (Duo Large Portrait): distance > 44 pt disables tucking so tab bar never occludes footer.
        #expect(AgentBottomClosedFooter.distanceToWindowBottom(windowHeight: 960, outerMaxY: 870, fallbackBottomSafeArea: 34) == 90)
        #expect(AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: 90) == 0)
        #expect(AgentBottomClosedFooter.horizontalInset(bottomSafeArea: 90) == 12)

        let summary = AgentHeaderUsageSummary(
            rows: [],
            badgeText: "5h 34% · 7d 61%",
            pressureLevel: .normal)
        #expect(AgentBottomClosedFooter.usageText(for: summary, width: 320) == "5h 34%")
        #expect(AgentBottomClosedFooter.usageText(for: summary, width: 360) == "5h 34% · 7d 61%")
        #expect(AgentBottomClosedFooter.usageText(for: summary, width: 0) == "5h 34% · 7d 61%")
    }

    @MainActor @Test func agyUsageSummarySelectsActiveModelGroupAndCompactLabels() throws {
        let json = """
        {
          "version": 1,
          "runtime": "cmux",
          "generatedAt": "2026-12-05T19:00:00Z",
          "timeZone": "UTC",
          "programs": [
            {
              "program": "agy",
              "tokenUsage": { "state": "noData" },
              "usageLimits": {
                "state": "ok",
                "windows": [
                  { "id": "agy:gemini-weekly", "label": "Gemini · Weekly", "durationMinutes": 10080, "usedPercent": 0.62, "expired": false },
                  { "id": "agy:gemini-5h", "label": "Gemini · 5-hour", "durationMinutes": 300, "usedPercent": 2.26, "expired": false },
                  { "id": "agy:3p-weekly", "label": "Claude & GPT · Weekly", "durationMinutes": 10080, "usedPercent": 52.4, "expired": false },
                  { "id": "agy:3p-5h", "label": "Claude & GPT · 5-hour", "durationMinutes": 300, "usedPercent": 0, "expired": false }
                ]
              }
            }
          ]
        }
        """
        let report = try JSONDecoder().decode(AgentUsageReport.self, from: Data(json.utf8))
        let gemini = AgentHeaderUsageSummary.from(report: report, agentKind: "agy", model: "gemini-4-neon")
        #expect(gemini?.badgeText == "5h 2% · 7d 1%")

        let claude = AgentHeaderUsageSummary.from(report: report, agentKind: "agy", model: "claude-opus-5-5")
        #expect(claude?.badgeText == "5h 0% · 7d 52%")
    }

    @MainActor @Test func chatPrefetchPrioritizesActionQueueBacklogThenPinnedThenActive() {
        let hostID = UUID()
        func make(_ pane: String, status: AgentStatus) -> ConsoleAgent {
            let agent = Agent(
                terminalID: pane, kind: "agy", title: pane, status: status,
                workspaceID: "w1", tabID: "t1", paneID: pane, cwd: "/tmp", revision: 1)
            return ConsoleAgent(
                hostID: hostID,
                hostName: "mac",
                agent: agent,
                workspaceLabel: "ws",
                repositoryCheckout: nil)
        }
        let idle = make("p1", status: .idle)
        let working = make("p2", status: .working)
        let pinned = make("p3", status: .idle)
        let queueSecond = make("p4", status: .done)
        let queueFirst = make("p5", status: .blocked)

        let ordered = ConsoleStore.prioritizedChatPrefetchCandidates(
            [idle, working, pinned, queueSecond, queueFirst],
            actionQueueOrder: [queueFirst.id: 0, queueSecond.id: 1],
            pinnedIDs: [pinned.id])
        #expect(ordered.map(\.agent.paneID) == ["p5", "p4", "p3", "p2", "p1"])
    }

    @MainActor @Test func usageForceRefreshPassesForceFlagAndIconsAreDistinct() async throws {
        let normal = HostHelperScript(.usageQuery(timeZone: "UTC", claudeLimits: false, session: "default"), nonce: "n1")
        #expect(!normal.text.contains("--force"))

        let forced = HostHelperScript(.usageQuery(timeZone: "UTC", claudeLimits: false, session: "default", force: true), nonce: "n2")
        #expect(forced.text.contains("--force"))

        var observedForces: [Bool] = []
        let refreshingJSON = """
        {"version":1,"runtime":"cmux","refreshing":true,"programs":[]}
        """
        let settledJSON = """
        {"version":1,"runtime":"cmux","refreshing":false,"programs":[]}
        """
        let refreshingReport = try JSONDecoder().decode(AgentUsageReport.self, from: Data(refreshingJSON.utf8))
        let settledReport = try JSONDecoder().decode(AgentUsageReport.self, from: Data(settledJSON.utf8))
        let store = AgentUsageStore(
            hostID: UUID(),
            reader: .init { _, _, _, _, force in
                observedForces.append(force)
                return .init(state: .available(observedForces.count == 1 ? refreshingReport : settledReport), pluginVersion: nil)
            },
            cache: nil,
            sleep: { _ in })
        await store.forceRefresh(timeZone: "UTC")
        #expect(observedForces == [true, false])
        #expect(AgentDirectInputPresentation.messageBoxSymbol == "character.textbox")
        #expect(AgentDirectInputPresentation.messageBoxSymbol != "text.bubble")
    }

    @MainActor @Test func terminalStatusUsageParsesLiveStatuslineAndOverridesStaleHostUsage() throws {
        let viewport = """
        Some conversation text mentioning 5h 99% earlier in output
        personal | local-llm: deepseek prefill... (main) | auto | Gemini 4 Neon (High) | 3 agents
        ██░░░░░░ 22% | ⌛ 5h 7% (2h24m) 📅 7d 4% (6d8h)
        """
        let parsed = try #require(TerminalStatusUsage.parse(viewportText: viewport))
        #expect(parsed.fiveHourPercent == 7)
        #expect(parsed.fiveHourResetText == "2h24m")
        #expect(parsed.sevenDayPercent == 4)
        #expect(parsed.sevenDayResetText == "6d8h")
        #expect(parsed.contextPercent == 22)
        #expect(TerminalStatusUsage.parseResetDuration("2h24m") == 8640)
        #expect(TerminalStatusUsage.parseResetDuration("6d8h") == 547_200)

        // Narrow statusline without reset durations still parses when both windows are present.
        let narrow = try #require(TerminalStatusUsage.parse(viewportText: "5h 11% 7d 9%"))
        #expect(narrow.fiveHourPercent == 11)
        #expect(narrow.sevenDayPercent == 9)
        #expect(narrow.contextPercent == nil)

        // Plain prose with a lone bare percentage must not false-positive.
        #expect(TerminalStatusUsage.parse(viewportText: "It took 5h 10% longer than expected") == nil)

        // Live terminal statusline overrides stale Host Helper summary while preserving other programs.
        let stale = AgentHeaderUsageSummary(
            rows: [
                .init(id: "agy", title: "Antigravity", program: "agy", windows: [
                    .init(id: "agy:gemini-5h", shortLabel: "Gemini · 5-hour", usedPercent: 2, resetsAt: nil, isExpired: false),
                    .init(id: "agy:gemini-weekly", shortLabel: "Gemini · Weekly", usedPercent: 3, resetsAt: nil, isExpired: false),
                ], primaryUsedPercent: 3),
                .init(id: "codex", title: "Codex", program: "codex", windows: [
                    .init(id: "primary", shortLabel: "7d", usedPercent: 38, resetsAt: nil, isExpired: false),
                ], primaryUsedPercent: 38),
            ],
            badgeText: "5h 2% · 7d 3%",
            pressureLevel: .normal)
        let now = Date(timeIntervalSince1970: 1_796_565_000)
        let merged = stale.applyingTerminalStatus(parsed, observedAt: now, agentKind: "agy", now: now)
        #expect(merged.badgeText == "5h 7% · 7d 4%")
        #expect(merged.rows.count == 2)
        #expect(merged.rows.first?.program == "agy")
        #expect(merged.rows.first?.windows.first?.resetsAt == now.addingTimeInterval(8640))
        #expect(merged.rows.last?.program == "codex")
    }

    @MainActor @Test func duoInnerPortraitReclaimsTopTerminalDeadSpaceWhileKeepingWindowControls() {
        #expect(AgentTerminalTopInset.resolve(statusBarInset: 59, windowControlsHeight: 0, isDuoInnerPortrait: false) == 59)
        #expect(AgentTerminalTopInset.resolve(statusBarInset: 82, windowControlsHeight: 0, isDuoInnerPortrait: true) == 4)
        #expect(AgentTerminalTopInset.resolve(statusBarInset: 82, windowControlsHeight: 38, isDuoInnerPortrait: true) == 38)
        #expect(
            AgentTerminalTopInset.resolve(
                statusBarInset: 64, windowControlsHeight: 0, isDuoInnerPortrait: false, isDuoOuterDisplay: true) == 4)
        #expect(
            AgentTerminalTopInset.resolve(
                statusBarInset: 64, windowControlsHeight: 38, isDuoInnerPortrait: false, isDuoOuterDisplay: true) == 38)
    }

    @MainActor @Test func sessionContextTextPrefersTerminalPercentageOverRawTokenCount() {
        #expect(AgentSessionContextText.resolve(terminalStatusText: "87%", transcriptContextTokens: 454_334) == "87%")
        #expect(AgentSessionContextText.resolve(terminalStatusText: nil, transcriptContextTokens: 454_334) == "454K")
        #expect(AgentSessionContextText.resolve(terminalStatusText: "", transcriptContextTokens: 454_334) == "454K")
        #expect(AgentSessionContextText.resolve(terminalStatusText: nil, transcriptContextTokens: nil) == nil)
    }

    @MainActor @Test func duoInnerPanelMatchesBothPhoneAndPadIdiomsWhileCoverStaysPhoneOnly() {
        let innerPortrait = CGSize(width: 2007, height: 2853)
        let innerLandscape = CGSize(width: 2853, height: 2007)
        let outerCover = CGSize(width: 1398, height: 2034)
        let regularIPad = CGSize(width: 2064, height: 2752)

        #expect(AgentDuoDisplay.isInnerDisplay(nativePixelSize: innerPortrait, idiom: .phone))
        #expect(AgentDuoDisplay.isInnerDisplay(nativePixelSize: innerPortrait, idiom: .pad))
        #expect(AgentDuoDisplay.isInnerDisplay(nativePixelSize: innerLandscape, idiom: .pad))
        #expect(!AgentDuoDisplay.isInnerDisplay(nativePixelSize: regularIPad, idiom: .pad))
        #expect(!AgentDuoDisplay.isInnerDisplay(nativePixelSize: outerCover, idiom: .phone))

        #expect(AgentDuoDisplay.isOuterDisplay(nativePixelSize: outerCover, idiom: .phone))
        #expect(!AgentDuoDisplay.isOuterDisplay(nativePixelSize: innerPortrait, idiom: .phone))
    }

    @MainActor @Test func statusBarScrimStyleAdaptsBetweenRegularPhoneAndDuo() {
        // Regular iPhone / iPad: full-width frosted top band over the status bar.
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 59, isDuoInnerPortrait: false, isDuoOuterDisplay: false)
                == .topBand(height: 59, fadeTail: AgentStatusBarScrimStyle.defaultFadeTail))
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 24, isDuoInnerPortrait: false, isDuoOuterDisplay: false)
                == .topBand(height: 24, fadeTail: AgentStatusBarScrimStyle.defaultFadeTail))

        // iPhone Duo portrait & cover panels: compact top-trailing corner cluster only.
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 82, isDuoInnerPortrait: true, isDuoOuterDisplay: false)
                == .trailingCorner(width: AgentStatusBarScrimStyle.duoCornerWidth, height: 92))
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 36, isDuoInnerPortrait: false, isDuoOuterDisplay: true)
                == .trailingCorner(
                    width: AgentStatusBarScrimStyle.duoCornerWidth,
                    height: AgentStatusBarScrimStyle.duoCornerMinHeight))

        // Duo unfolded landscape or zero top inset: no top scrim.
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 0, isDuoInnerPortrait: false, isDuoOuterDisplay: false) == .none)
        #expect(
            AgentStatusBarScrimStyle.resolve(
                statusBarInset: 0, isDuoInnerPortrait: true, isDuoOuterDisplay: false) == .none)
    }

    @MainActor @Test func statusLocationResolvesRepoNameAndFolderAcrossCheckoutShapes() throws {
        // Repo root: shows repo name once without duplicating folder.
        let atRoot = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/git/oss/kevin",
            repoName: "kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin"))
        #expect(atRoot.repoName == "kevin")
        #expect(atRoot.folder == nil)
        #expect(atRoot.displayText == "kevin")
        #expect(atRoot.fullPath == "/Users/sam/git/oss/kevin")

        // Subdirectory inside primary checkout: shows repo/relative-folder.
        let subdir = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/git/oss/kevin/Sources/Heeler/",
            repoName: "kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin"))
        #expect(subdir.repoName == "kevin")
        #expect(subdir.folder == "Sources/Heeler")
        #expect(subdir.isSubfolderOfRepo == true)
        #expect(subdir.displayText == "kevin/Sources/Heeler")

        // Linked worktree at root: shows repo · worktree-folder.
        let worktreeRoot = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/git/worktrees/kevin-b86",
            repoName: "kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/worktrees/kevin-b86"))
        #expect(worktreeRoot.repoName == "kevin")
        #expect(worktreeRoot.folder == "kevin-b86")
        #expect(worktreeRoot.isSubfolderOfRepo == false)
        #expect(worktreeRoot.displayText == "kevin · kevin-b86")

        // Subdirectory inside a linked worktree: shows repo · worktree-folder/subpath.
        let worktreeSubdir = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/git/worktrees/kevin-b86/plugin/helper",
            repoName: "kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/worktrees/kevin-b86"))
        #expect(worktreeSubdir.repoName == "kevin")
        #expect(worktreeSubdir.folder == "kevin-b86/plugin/helper")
        #expect(worktreeSubdir.isSubfolderOfRepo == false)
        #expect(worktreeSubdir.displayText == "kevin · kevin-b86/plugin/helper")

        // Outside git: shows standalone folder only.
        let nonGit = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/Desktop/scratch",
            repoName: nil))
        #expect(nonGit.repoName == nil)
        #expect(nonGit.folder == "scratch")
        #expect(nonGit.displayText == "scratch")

        // ChangesStore fallback populates repo + subfolder when repositoryCheckout is absent.
        let checkout = CheckoutLocation(
            topLevel: Data("/Users/sam/git/oss/kevin".utf8),
            isLinkedWorktree: false,
            displayPath: "~/git/oss/kevin")
        let loadedChanges = CheckoutChanges(
            checkout: checkout,
            head: CheckoutHead(branch: .named("main"), commit: "abcdef1", latestCommit: nil),
            files: [])
        let fromChanges = try #require(AgentStatusLocation.resolve(
            directory: "/Users/sam/git/oss/kevin/Sources/Heeler",
            repoName: nil,
            changesPhase: .loaded(loadedChanges),
            directoryPrefix: Data("Sources/Heeler/".utf8)))
        #expect(fromChanges.repoName == "kevin")
        #expect(fromChanges.folder == "Sources/Heeler")
        #expect(fromChanges.displayText == "kevin/Sources/Heeler")

        // Explicit .notAGitWorkingTree suppresses stale repoName and shows plain folder.
        let leftRepo = try #require(AgentStatusLocation.resolve(
            directory: "/tmp/scratch",
            repoName: "kevin",
            changesPhase: .notAGitWorkingTree))
        #expect(leftRepo.repoName == nil)
        #expect(leftRepo.folder == "scratch")
        #expect(leftRepo.displayText == "scratch")

        // Empty directory and repo resolves to nil.
        #expect(AgentStatusLocation.resolve(directory: nil, repoName: nil) == nil)

        // AgentDetailHeaderTitle forwards checkout paths from ConsoleAgent.
        let agent = Agent(
            terminalID: "term_w1:p1", kind: "claude", title: "Status fix", status: .idle,
            workspaceID: "w1", tabID: "w1:t1", paneID: "w1:p1",
            cwd: "/Users/sam/git/oss/kevin/Sources/Heeler", revision: 1)
        let consoleAgent = ConsoleAgent(
            hostID: Host.fixture(name: "studio").id, hostName: "studio", agent: agent,
            workspaceLabel: "kevin",
            repositoryCheckout: RepositoryCheckout(
                repoKey: "/Users/sam/git/oss/kevin",
                repoName: "kevin",
                repoRoot: "/Users/sam/git/oss/kevin",
                checkoutPath: "/Users/sam/git/oss/kevin",
                isLinkedWorktree: false),
            hostUsername: "sam")
        let headerTitle = AgentDetailHeaderTitle(consoleAgent)
        #expect(headerTitle.repoName == "kevin")
        #expect(headerTitle.repoRoot == "/Users/sam/git/oss/kevin")
        #expect(headerTitle.checkoutPath == "/Users/sam/git/oss/kevin")
        #expect(AgentStatusLocation.resolve(title: headerTitle, changes: nil)?.displayText == "kevin/Sources/Heeler")
    }

    @MainActor @Test func statusBarsMountRepoAndFolderAccessibilityElements() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = .dark
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        let title = AgentDetailHeaderTitle(
            title: "Status Bar",
            kind: "claude",
            directory: "/Users/sam/git/oss/kevin/Sources/Heeler",
            repoName: "kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin")
        let model = AgentBottomControlBarModel(
            palette: .system,
            status: .idle,
            title: title)

        let combined = VStack(spacing: 8) {
            AgentBottomClosedFooter(model: model, chromeColorScheme: .dark, bottomSafeArea: 34)
                .frame(width: 390, height: AgentBottomClosedFooter.height)
            AgentDetailStatusChrome(
                status: .idle,
                hostTelemetry: nil,
                changes: nil,
                title: title,
                chromeColorScheme: .dark)
                .frame(width: 390, height: 22)
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)

        let host = UIHostingController(rootView: combined)
        root.addChild(host)
        root.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 120, width: 390, height: 60)
        host.didMove(toParent: root)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        var spokenLocations: [String] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            if object.accessibilityLabel == "Repository and folder",
               let value = object.accessibilityValue {
                spokenLocations.append(value)
            }
            if let elements = object.accessibilityElements {
                for case let child as NSObject in elements { visit(child) }
            } else {
                let count = object.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            (object as? UIView)?.subviews.forEach(visit)
        }
        visit(host.view)

        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let pixels = try #require(image.cgImage)
        try VNImageRequestHandler(cgImage: pixels).perform([request])
        let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }

        #expect(spokenLocations == [
            "kevin, /Users/sam/git/oss/kevin/Sources/Heeler",
            "kevin, /Users/sam/git/oss/kevin/Sources/Heeler",
        ])
        #expect(recognized.filter { $0.contains("kevin/Sources/Heeler") }.count == 2)
    }

    @Test func sessionSwitcherOrdersActiveModelFirstAndSelected() {
        let choices = [
            (id: "gemini-4-carbon", title: "Gemini 4 Carbon"),
            (id: "gemini-4-argon", title: "Gemini 4 Argon"),
            (id: "gemini-4-hydrogen", title: "Gemini 4 Hydrogen"),
        ]

        // Active model in catalog moves to index 0 and is selected.
        let matched = AgentSessionSwitcherSheet.orderedModelChoices(
            from: choices,
            activeModel: "Gemini 4 Hydrogen",
            matches: { active, id in
                choices.first(where: { $0.id == id })?.title == active
            })
        #expect(matched.selectedID == "gemini-4-hydrogen")
        #expect(matched.choices.map(\.id) == ["gemini-4-hydrogen", "gemini-4-carbon", "gemini-4-argon"])

        // Active model absent from fallback catalog is prepended first and selected.
        let custom = AgentSessionSwitcherSheet.orderedModelChoices(
            from: choices,
            activeModel: "Gemini 4 Neon",
            matches: { _, _ in false })
        #expect(custom.selectedID == "Gemini 4 Neon")
        #expect(custom.choices.map(\.title) == [
            "Gemini 4 Neon", "Gemini 4 Carbon", "Gemini 4 Argon", "Gemini 4 Hydrogen",
        ])

        // Parenthetical effort suffix still matches multi-effort AgyModelCatalog choices.
        let carbon = AgyModelCatalog.defaultChoices.first { $0.id == "gemini-4-carbon" }
        #expect(carbon?.matches(model: "Gemini 4 Carbon (High)") == true)
    }
}
