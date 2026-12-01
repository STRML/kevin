import CoreGraphics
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

    @Test func theBackButtonCountsTheOtherAgentsThatAskForTheUser() {
        let open = agent("p1", .working)
        let others = [
            open, agent("p2", .blocked), agent("p3", .error), agent("p4", .done), agent("p5", .working),
            agent("p6", .idle),
        ]

        #expect(AgentDetailHeaderAttention.count(in: others, excluding: open.id) == 3)
        // The open agent never counts itself, whatever it is doing.
        let blocked = agent("p9", .blocked)
        #expect(AgentDetailHeaderAttention.count(in: [blocked], excluding: blocked.id) == 0)
        #expect(AgentDetailHeaderAttention.count(in: [], excluding: open.id) == 0)
    }

    @Test func anAgentThePresentationCallsBlockedCountsWhateverTheHostReports() {
        let open = agent("p1", .working)
        let quiet = agent("p2", .idle)
        let asking = agent("p3", .idle)
        // The same effective status as the strip: a question seen only in Chat
        // makes an Agent the Host calls idle read as blocked.
        let effective: (ConsoleAgent) -> AgentStatus = { $0.id == asking.id ? .blocked : $0.agent.status }

        #expect(AgentDetailHeaderAttention.count(in: [open, quiet, asking], excluding: open.id) == 0)
        #expect(
            AgentDetailHeaderAttention.count(in: [open, quiet, asking], excluding: open.id, status: effective) == 1)
    }

    @Test func theRailsBackGlyphGrowsWithItsCountAndIsATemplate() {
        let plain = AgentDetailHeaderBackGlyph.image(count: 0)
        let one = AgentDetailHeaderBackGlyph.image(count: 3)
        let many = AgentDetailHeaderBackGlyph.image(count: 12)

        #expect(plain.size.width > 0)
        #expect(one.size.width > plain.size.width)
        #expect(many.size.width > one.size.width)
        #expect(one.size.height >= plain.size.height)
        for image in [plain, one, many] {
            #expect(image.renderingMode == .alwaysTemplate)
        }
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
