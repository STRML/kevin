import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Filter popover layout")
struct FilterPopoverLayoutTests {
    private struct FilterChoicesHarness: View {
        let hosts: [HostMachine]
        let presentation: ConsoleListPresentationStore
        @State private var hostFilter: Set<Host.ID> = []
        @State private var order = AgentSwitcherOrder.recentActivity

        var body: some View {
            ConsoleListFilterChoices(
                hosts: hosts,
                hostFilter: $hostFilter,
                agentStatuses: presentation,
                counts: [.blocked: 1, .working: 3, .done: 2, .idle: 4],
                unreadCount: 2,
                onMarkAllRead: {},
                order: $order)
        }
    }

    @Test("Preferred width stays within compact phone and Duo cover bounds")
    func preferredWidthWithinCompactBounds() {
        let compact = ConsoleListFilterChoices.preferredWidth(for: .compact)
        let regular = ConsoleListFilterChoices.preferredWidth(for: .regular)
        let unspecified = ConsoleListFilterChoices.preferredWidth(for: nil)

        #expect(compact <= 260)
        #expect(compact < 390 - 48)
        #expect(compact < 466 - 48)
        #expect(unspecified == compact)
        #expect(regular <= 280)
        #expect(compact >= ConsoleListFilterChoices.minimumWidth)
    }

    @Test(
        "Rendered filter choices fit within narrow compact screen widths with safe horizontal margin",
        arguments: [CGSize(width: 375, height: 667), CGSize(width: 390, height: 844), CGSize(width: 466, height: 678)]
    )
    func renderedChoicesStayWithinNarrowCompactWidths(containerSize: CGSize) throws {
        let suite = "hm-filter-popover-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = Host(name: "Studio One", address: "studio-one.example", username: "dev", serverKind: .herdrTUI)
        let second = Host(name: "MacBook Pro Work", address: "macbook.example", username: "dev", serverKind: .herdrTUI)
        let hosts = [
            HostMachine(id: HostMachine.Connection(first), members: [first]),
            HostMachine(id: HostMachine.Connection(second), members: [second]),
        ]
        let presentation = ConsoleListPresentationStore(defaults: defaults)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: containerSize)
        let controller = UIHostingController(rootView: FilterChoicesHarness(hosts: hosts, presentation: presentation))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        controller.view.layoutIfNeeded()
        let measured = controller.sizeThatFits(in: containerSize)

        #expect(measured.width >= ConsoleListFilterChoices.minimumWidth)
        #expect(measured.width <= 280)
        #expect(measured.width <= containerSize.width - 48)
    }
}
