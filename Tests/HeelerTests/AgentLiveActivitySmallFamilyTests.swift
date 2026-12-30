import Testing
import UIKit

@testable import Heeler

@Suite("Agent activity small family presentation")
struct AgentLiveActivitySmallFamilyTests {
    private func agentDetail(
        paneID: String,
        kind: String = "claude",
        name: String? = nil,
        workspace: String? = "Heeler",
        status: String = "working",
        title: String? = nil,
        rows: [[AgentActivityDetails.Field]]? = nil
    ) -> AgentActivityDetails.AgentDetail {
        AgentActivityDetails.AgentDetail(
            paneID: paneID,
            kind: kind,
            name: name,
            workspace: workspace,
            status: status,
            title: title,
            rows: rows
        )
    }

    @Test func detailedPrioritizesAttentionStatusesAndPreservesTieOrder() {
        let presentation = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(
                hostName: "mbp",
                agents: [
                    agentDetail(paneID: "w1:p1", kind: "codex", workspace: "Docs", status: "working"),
                    agentDetail(paneID: "w1:p2", kind: "droid", workspace: "API", status: "done"),
                    agentDetail(paneID: "w1:p3", kind: "claude", workspace: "Web", status: "blocked"),
                    agentDetail(paneID: "w1:p4", kind: "grok", workspace: "CLI", status: "blocked"),
                ]
            ),
            counts: .init(working: 1, blocked: 2, done: 1)
        )

        let small = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: false)

        #expect(small.hostName == "mbp")
        #expect(!small.showsCountsFallback)
        #expect(small.rows.count == 2)
        #expect(small.rows.map(\.id) == ["w1:p3", "w1:p4"])
        #expect(small.rows.map(\.status) == ["blocked", "blocked"])
        #expect(small.rows.map(\.label) == ["Web · Claude", "CLI · Grok Build"])
        #expect(small.overflowCount == 2)
    }

    @Test func detailedSingleAndDoneBeforeWorking() {
        let single = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(
                hostName: "studio",
                agents: [
                    agentDetail(paneID: "p1", kind: "codex", workspace: "Core", status: "working")
                ]
            ),
            counts: .init(working: 1, blocked: 0, done: 0)
        )
        let smallSingle = AgentActivitySmallPresentation(
            presentation: single, hostID: "h1", isStale: false)
        #expect(smallSingle.rows.count == 1)
        #expect(smallSingle.overflowCount == 0)
        #expect(smallSingle.rows[0].label == "Core · Codex")

        let doneVsWorking = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(
                hostName: "studio",
                agents: [
                    agentDetail(paneID: "p1", kind: "codex", workspace: "W", status: "working"),
                    agentDetail(paneID: "p2", kind: "claude", workspace: "D", status: "done"),
                    agentDetail(paneID: "p3", kind: "grok", workspace: "U", status: "unknown"),
                ]
            ),
            counts: .init(working: 2, blocked: 0, done: 1)
        )
        let smallDone = AgentActivitySmallPresentation(
            presentation: doneVsWorking, hostID: "h1", isStale: false)
        #expect(smallDone.rows.map(\.id) == ["p2", "p1"])
        #expect(smallDone.overflowCount == 1)
    }

    @Test func overflowUsesTotalCountsBeyondEnvelopeLimit() {
        let agents = (1...5).map { index in
            agentDetail(paneID: "p\(index)", status: "working")
        }
        let presentation = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(hostName: "mbp", agents: agents),
            counts: .init(working: 7, blocked: 0, done: 1)
        )

        let small = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: false)
        #expect(small.rows.count == 2)
        #expect(small.overflowCount == 6)
    }

    @Test func rowLabelUsesConfiguredRowsOrWorkspaceKindAndIgnoresUnconfiguredTitle() {
        let configured = agentDetail(
            paneID: "p1",
            kind: "claude",
            name: "secret-name",
            workspace: "Heeler",
            status: "blocked",
            title: "secret title",
            rows: [
                [.init(text: "Heeler"), .init(text: " · "), .init(text: "Claude")],
                [.init(text: "Second line")],
            ]
        )
        #expect(AgentActivitySmallPresentation.rowLabel(for: configured) == "Heeler · Claude")

        let blankConfigured = agentDetail(
            paneID: "p2",
            kind: "codex",
            workspace: "Billing",
            status: "working",
            rows: [[.init(text: "   ")]]
        )
        #expect(AgentActivitySmallPresentation.rowLabel(for: blankConfigured) == "Billing · Codex")

        let legacyWithTitle = agentDetail(
            paneID: "p3",
            kind: "claude",
            name: "custom-name",
            workspace: "Checkout",
            status: "working",
            title: "Should not appear"
        )
        #expect(AgentActivitySmallPresentation.rowLabel(for: legacyWithTitle) == "Checkout · Claude")

        let kindOnly = agentDetail(
            paneID: "p4",
            kind: "codex",
            workspace: nil,
            status: "done",
            title: "Should not appear"
        )
        #expect(AgentActivitySmallPresentation.rowLabel(for: kindOnly) == "Codex")
    }

    @Test func countsOnlyAndEmptyFallBackToCountsSummary() {
        let countsOnly = AgentActivityPresentation.countsOnly(
            counts: .init(working: 2, blocked: 1, done: 0)
        )
        let smallCountsOnly = AgentActivitySmallPresentation(
            presentation: countsOnly, hostID: "h1", isStale: false)
        #expect(smallCountsOnly.showsCountsFallback)
        #expect(smallCountsOnly.rows.isEmpty)
        #expect(smallCountsOnly.overflowCount == 0)
        #expect(smallCountsOnly.countsSummary == "1 needs you · 2 working")
        #expect(smallCountsOnly.accessibilityLabel == "1 needs you · 2 working")

        let empty = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(
                hostName: "mbp",
                agents: [agentDetail(paneID: "p1", status: "working")]
            ),
            counts: .init(working: 0, blocked: 0, done: 0)
        )
        let smallEmpty = AgentActivitySmallPresentation(
            presentation: empty, hostID: "h1", isStale: false)
        #expect(smallEmpty.showsCountsFallback)
        #expect(smallEmpty.rows.isEmpty)
        #expect(smallEmpty.overflowCount == 0)
    }

    @Test func staleFallsBackToCountsAndNotesOutOfDate() {
        let presentation = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(
                hostName: "mbp",
                agents: [
                    agentDetail(paneID: "p1", status: "blocked"),
                    agentDetail(paneID: "p2", status: "working"),
                ]
            ),
            counts: .init(working: 1, blocked: 1, done: 0)
        )

        let small = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: true)
        #expect(small.isStale)
        #expect(small.showsCountsFallback)
        #expect(small.rows.isEmpty)
        #expect(small.overflowCount == 0)
        #expect(small.accessibilityLabel == "mbp, 1 needs you · 1 working, May be out of date")
        #expect(small.accessibilityLabel(isPrivacyRedacted: true) == "1 needs you · 1 working, May be out of date")
    }

    @Test func hostLabelShownOnlyForMultipleHostsAndPrefersSnapshotName() {
        let singleHost = LiveActivityHostSnapshot(v: 1, hosts: [
            .init(id: "h1", name: "Laptop", label: "L"),
        ])
        let multiHost = LiveActivityHostSnapshot(v: 1, hosts: [
            .init(id: "h1", name: "Laptop", label: "L"),
            .init(id: "h2", name: "Studio", label: "S"),
        ])
        let missingLabel = LiveActivityHostSnapshot(v: 1, hosts: [
            .init(id: "h1", name: "Laptop", label: ""),
            .init(id: "h2", name: "Studio", label: "S"),
        ])
        let presentation = AgentActivityPresentation.detailed(
            details: AgentActivityDetails(hostName: "mbp-old", agents: []),
            counts: .init(working: 1, blocked: 0, done: 0)
        )

        let one = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: false, hostSnapshot: singleHost)
        #expect(!one.hasMultipleHosts)
        #expect(one.hostLabel == nil)
        #expect(one.hostName == "Laptop")

        let two = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: false, hostSnapshot: multiHost)
        #expect(two.hasMultipleHosts)
        #expect(two.hostLabel == "L")
        #expect(two.hostName == "Laptop")

        let blank = AgentActivitySmallPresentation(
            presentation: presentation, hostID: "h1", isStale: false, hostSnapshot: missingLabel)
        #expect(blank.hasMultipleHosts)
        #expect(blank.hostLabel == nil)
    }

    @Test func smallChromeUsesDarkMochaTintAndIslandColorsIgnoreLightMode() {
        let lightInk = UIColor(AgentActivityStatusStyle.ink(for: "blocked", on: .island))
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let darkInk = UIColor(AgentActivityStatusStyle.ink(for: "blocked", on: .island))
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        #expect(lightInk == darkInk)

        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        UIColor(AgentActivitySmallChrome.backgroundTint).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        #expect(red < 0.2 && green < 0.2 && blue < 0.25 && alpha == 1)
    }
}
