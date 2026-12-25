import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Agents read/unread and Mark All Read", .serialized)
struct AgentsUnreadTests {
    private func makeDefaults() throws -> (UserDefaults, () -> Void) {
        let suite = "hm-agents-unread-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    private func consoleAgent(
        host: Host,
        paneID: String,
        status: AgentStatus,
        workspaceID: String = "w1",
        workspaceLabel: String = "Heeler"
    ) -> ConsoleAgent {
        ConsoleAgent(
            hostID: host.id,
            hostName: host.hostName,
            agent: Agent(
                terminalID: "term_\(paneID)",
                kind: "claude",
                title: "Task \(paneID)",
                status: status,
                workspaceID: workspaceID,
                tabID: "\(workspaceID):t1",
                paneID: paneID,
                cwd: "/work/\(workspaceID)",
                revision: 1),
            workspaceLabel: workspaceLabel,
            repositoryCheckout: nil)
    }

    // MARK: - UnreadAgentsStore unit tests

    @Test func manualMarkUnreadPersistsAcrossInventoryPollsAndRelaunch() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let working = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")
        let doneRead = ConsoleAgent.ID(hostID: UUID(), paneID: "p2")

        unread.observe([working: .working, doneRead: .done])
        unread.opened(doneRead)
        #expect(!unread.isUnread(working))
        #expect(!unread.isUnread(doneRead))

        // Manually mark both unread (including a non-attention .working agent).
        unread.markUnread(working)
        unread.markUnread(doneRead)
        #expect(unread.isUnread(working))
        #expect(unread.isUnread(doneRead))

        // Subsequent inventory polls must NOT auto-clear manual unread.
        unread.observe([working: .working, doneRead: .done])
        #expect(unread.isUnread(working))
        #expect(unread.isUnread(doneRead))

        unread.observe([working: .idle, doneRead: .working])
        #expect(unread.isUnread(working))
        #expect(unread.isUnread(doneRead))

        // Absent from a poll (host away) keeps manual unread intact.
        unread.observe([:])
        #expect(unread.isUnread(working))
        #expect(unread.isUnread(doneRead))

        // Relaunch restores manual unread flags.
        unread.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults)
        relaunched.observe([working: .working, doneRead: .working])
        #expect(relaunched.isUnread(working))
        #expect(relaunched.isUnread(doneRead))
    }

    @Test func manualMarkReadClearsImmediatelyAndAdvancesWatermark() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let doneAgent = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")
        let manualWorking = ConsoleAgent.ID(hostID: UUID(), paneID: "p2")

        unread.observe([doneAgent: .done, manualWorking: .working])
        #expect(unread.isUnread(doneAgent))

        unread.markUnread(manualWorking)
        #expect(unread.isUnread(manualWorking))

        let revisionBefore = unread.revision
        unread.markRead(doneAgent)
        #expect(!unread.isUnread(doneAgent))
        #expect(unread.revision > revisionBefore)

        // Same activity on subsequent polls must stay read.
        unread.observe([doneAgent: .done, manualWorking: .working])
        #expect(!unread.isUnread(doneAgent))
        #expect(unread.isUnread(manualWorking))

        unread.markRead(manualWorking)
        #expect(!unread.isUnread(manualWorking))

        // Survives relaunch.
        unread.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults)
        relaunched.observe([doneAgent: .done, manualWorking: .working])
        #expect(!relaunched.isUnread(doneAgent))
        #expect(!relaunched.isUnread(manualWorking))
    }

    @Test func newActivityAfterMarkReadMarksUnreadAgain() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")

        unread.observe([agent: .done])
        unread.markRead(agent)
        #expect(!unread.isUnread(agent))

        // Returning to working then finishing a new turn marks unread again.
        unread.observe([agent: .working])
        #expect(!unread.isUnread(agent))
        unread.observe([agent: .done])
        #expect(unread.isUnread(agent))

        // Direct transition from an acknowledged attention state to another attention state marks unread.
        unread.markRead(agent)
        #expect(!unread.isUnread(agent))
        unread.observe([agent: .blocked])
        #expect(unread.isUnread(agent))

        unread.markRead(agent)
        #expect(!unread.isUnread(agent))
        unread.observe([agent: .error])
        #expect(unread.isUnread(agent))
    }

    @Test func markAllReadClearsAttentionAndManualUnreadAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let done = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")
        let blocked = ConsoleAgent.ID(hostID: UUID(), paneID: "p2")
        let manualWorking = ConsoleAgent.ID(hostID: UUID(), paneID: "p3")
        let idle = ConsoleAgent.ID(hostID: UUID(), paneID: "p4")

        unread.observe([done: .done, blocked: .blocked, manualWorking: .working, idle: .idle])
        unread.markUnread(manualWorking)

        #expect(unread.isUnread(done))
        #expect(unread.isUnread(blocked))
        #expect(unread.isUnread(manualWorking))
        #expect(!unread.isUnread(idle))

        unread.markAllRead()
        #expect(!unread.isUnread(done))
        #expect(!unread.isUnread(blocked))
        #expect(!unread.isUnread(manualWorking))
        #expect(!unread.isUnread(idle))

        // Subsequent poll at same statuses stays read.
        unread.observe([done: .done, blocked: .blocked, manualWorking: .working, idle: .idle])
        #expect(!unread.isUnread(done))
        #expect(!unread.isUnread(blocked))
        #expect(!unread.isUnread(manualWorking))

        // Relaunch stays read.
        unread.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults)
        relaunched.observe([done: .done, blocked: .blocked, manualWorking: .working, idle: .idle])
        #expect(!relaunched.isUnread(done))
        #expect(!relaunched.isUnread(blocked))
        #expect(!relaunched.isUnread(manualWorking))

        // New activity after markAllRead becomes unread again.
        relaunched.observe([done: .working, blocked: .blocked, manualWorking: .done, idle: .idle])
        relaunched.observe([done: .done, blocked: .blocked, manualWorking: .done, idle: .idle])
        #expect(relaunched.isUnread(done))
        #expect(!relaunched.isUnread(blocked))
        #expect(relaunched.isUnread(manualWorking))
    }

    @Test func openViewerAcknowledgeDoesNotClearManualUnreadWhileOpeningDoes() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")

        unread.observe([agent: .done])
        unread.opened(agent)
        #expect(!unread.isUnread(agent))

        // User marks unread while detail viewer is open (e.g. iPad split view).
        unread.markUnread(agent)
        #expect(unread.isUnread(agent))

        // Background poll calling acknowledgeObservedViewer must NOT clear manual unread.
        unread.observe([agent: .done])
        unread.acknowledgeObservedViewer(agent)
        #expect(unread.isUnread(agent))

        // Explicitly opening the agent clears manual unread.
        unread.opened(agent)
        #expect(!unread.isUnread(agent))
    }

    // MARK: - ConsoleListPresentationStore Unread filter & projection tests

    @Test func unreadFilterTitleFormatsCountsConsistently() {
        #expect(ConsoleListPresentationStore.unreadFilterTitle(count: 0) == "Unread (0)")
        #expect(ConsoleListPresentationStore.unreadFilterTitle(count: 4) == "Unread (4)")
    }

    @Test func unreadFilterNarrowsAllPresentationsUnfoldsAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = Host.fixture(name: "Primary", address: "primary.example")
        let quiet = Host.fixture(name: "Quiet", address: "quiet.example")
        let a1 = consoleAgent(host: host, paneID: "p1", status: .done, workspaceID: "w1")
        let a2 = consoleAgent(host: host, paneID: "p2", status: .working, workspaceID: "w2")
        let a3 = consoleAgent(host: host, paneID: "p3", status: .done, workspaceID: "w2")
        let a4 = consoleAgent(host: quiet, paneID: "p4", status: .idle, workspaceID: "w3")
        let agents = [a1, a2, a3, a4]

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.setCollapsed(true, for: host.id)
        store.toggleWorkspace(.init(hostID: host.id, workspaceID: "w1"))
        #expect(!store.showsUnreadOnly)
        #expect(!store.hasAgentFilter)

        store.toggleUnreadFilter()
        #expect(store.showsUnreadOnly)
        #expect(store.hasAgentFilter)
        #expect(ConsoleListPresentationStore(defaults: defaults).showsUnreadOnly)

        let unreadIDs: Set<ConsoleAgent.ID> = [a1.id, a2.id]
        // By Host: unfolds matching host and drops hosts with no unread agents.
        let hostSections = store.sections(hosts: [host, quiet], agents: agents, unreadAgentIDs: unreadIDs)
        #expect(hostSections.map(\.hostID) == [host.id])
        #expect(hostSections.first?.agents.map(\.id) == [a1.id, a2.id])
        #expect(hostSections.first?.isCollapsed == false)

        // By Workspace: narrows to unread agents and unfolds collapsed workspaces.
        let workspaceSections = store.workspaceSections(hosts: [host, quiet], agents: agents, unreadAgentIDs: unreadIDs)
        #expect(workspaceSections.flatMap { $0.agents.map(\.id) } == [a1.id, a2.id])
        #expect(workspaceSections.allSatisfy { !$0.isCollapsed })

        // Combining Unread with status filters unions them (OR) so picking
        // Unread + Working or Unread + Done never collapses to zero items.
        store.toggleStatusFilter(.done)
        #expect(store.sections(hosts: [host, quiet], agents: agents, unreadAgentIDs: unreadIDs)
            .flatMap { $0.agents.map(\.id) } == [a1.id, a2.id, a3.id])

        // Empty unread state maps to .noSearchResults so Show All is offered.
        #expect(ConsoleAgentsSurface(
            hostCount: 1, filteredHostName: nil, filteredAgentCount: 0, visibleIssueCount: 0,
            isStatusFiltered: store.hasAgentFilter) == .noSearchResults)

        store.clearAgentFilters()
        #expect(!store.showsUnreadOnly)
        #expect(store.statusFilter.isEmpty)
        #expect(!store.hasAgentFilter)
        #expect(!ConsoleListPresentationStore(defaults: defaults).showsUnreadOnly)
    }

    @Test func consoleStoreFilteredSliceUpdatesLiveOnMarkReadAndMarkAllRead() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = Host.fixture(name: "Studio", address: "studio.example")
        let transport = ScriptedTransport(snapshot: .fixture(
            agents: [
                .fixture(paneID: "p1", status: .done),
                .fixture(paneID: "p2", status: .working),
                .fixture(paneID: "p3", status: .blocked),
            ],
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")]))
        let unread = UnreadAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: unread,
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    reconnectPolicy: ReconnectPolicy(initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()

        for _ in 0..<100 where console.chatDisplayAgents.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(console.chatDisplayAgents.count == 3)

        let p1 = ConsoleAgent.ID(hostID: host.id, paneID: "p1")
        let p2 = ConsoleAgent.ID(hostID: host.id, paneID: "p2")
        let p3 = ConsoleAgent.ID(hostID: host.id, paneID: "p3")

        let presentation = ConsoleListPresentationStore(defaults: defaults)
        presentation.toggleUnreadFilter()

        // Initially p1 (.done) and p3 (.blocked) are unread.
        let initialIDs = Set(presentation.filteredAgentSlice(in: console).filteredIDs)
        #expect(initialIDs == [p1, p3])

        // Mark p2 (.working) unread -> joins unread slice immediately.
        unread.markUnread(p2)
        let afterMarkUnread = Set(presentation.filteredAgentSlice(in: console).filteredIDs)
        #expect(afterMarkUnread == [p1, p2, p3])

        // Mark p1 read -> leaves unread slice immediately.
        unread.markRead(p1)
        let afterMarkRead = Set(presentation.filteredAgentSlice(in: console).filteredIDs)
        #expect(afterMarkRead == [p2, p3])

        // Mark All Read -> unread slice becomes empty.
        unread.markAllRead()
        #expect(presentation.filteredAgentSlice(in: console).filteredIDs.isEmpty)
        #expect(presentation.workspaceCardsWithVisibleIDs(hosts: [host], console: console).visibleAgentIDs.isEmpty)
    }

    // MARK: - View / accessibility / layout tests at 466x678 and 390x844

    @MainActor
    @Observable
    final class FilterHarnessModel {
        var unreadCount = 2
        var markAllReadCount = 0
    }

    struct FilterChoicesHarness: View {
        let presentation: ConsoleListPresentationStore
        let model: FilterHarnessModel
        @State private var hostFilter: Set<Host.ID> = []
        @State private var order = AgentSwitcherOrder.recentActivity

        var body: some View {
            ConsoleListFilterChoices(
                hosts: [],
                hostFilter: $hostFilter,
                agentStatuses: presentation,
                counts: [.blocked: 1, .working: 2, .done: 1, .idle: 1],
                unreadCount: model.unreadCount,
                onMarkAllRead: { model.markAllReadCount += 1 },
                order: $order)
                .transaction { $0.disablesAnimations = true }
        }
    }

    @Test(arguments: [CGSize(width: 466, height: 678), CGSize(width: 390, height: 844)])
    func filterChoicesExposeUnreadFilterAndMarkAllReadAcrossWidths(size: CGSize) async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)

        let presentation = ConsoleListPresentationStore(defaults: defaults)
        let model = FilterHarnessModel()
        let host = UIHostingController(rootView: FilterChoicesHarness(presentation: presentation, model: model))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func collectAccessibilityElements(in root: NSObject) -> [NSObject] {
            var collected: [NSObject] = []
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                collected.append(object)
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
            return collected
        }

        func findElement(id: String, label: String) -> NSObject? {
            let elements = collectAccessibilityElements(in: window)
            if let byID = elements.first(where: {
                ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == id
            }) {
                return byID
            }
            return elements.first(where: {
                $0.isAccessibilityElement && $0.accessibilityLabel == label
            })
        }

        var unreadElement: NSObject?
        for _ in 0..<100 {
            window.layoutIfNeeded()
            if let found = findElement(id: "agents.status-filter.unread", label: "Unread (2)"),
               findElement(id: "agents.filter.mark-all-read", label: "Mark All Read") != nil
            {
                unreadElement = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let unreadRow = try #require(unreadElement, "Expected Unread filter option at \(size)")
        #expect(unreadRow.accessibilityLabel?.contains("Unread (2)") == true)
        #expect(!unreadRow.accessibilityTraits.contains(.selected))

        let markAllRow = try #require(findElement(id: "agents.filter.mark-all-read", label: "Mark All Read"))
        #expect(!markAllRow.accessibilityTraits.contains(.notEnabled))

        // Activating Unread filter toggles showsUnreadOnly and marks it selected.
        #expect(unreadRow.accessibilityActivate())
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if presentation.showsUnreadOnly { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(presentation.showsUnreadOnly)

        // Updating unreadCount to 0 disables Mark All Read.
        model.unreadCount = 0
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if let updated = findElement(id: "agents.filter.mark-all-read", label: "Mark All Read"),
               updated.accessibilityTraits.contains(.notEnabled)
            {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let disabledMarkAll = try #require(findElement(id: "agents.filter.mark-all-read", label: "Mark All Read"))
        #expect(disabledMarkAll.accessibilityTraits.contains(.notEnabled))

        // Activating Mark All Read when enabled invokes callback.
        model.unreadCount = 2
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if let enabled = findElement(id: "agents.filter.mark-all-read", label: "Mark All Read"),
               !enabled.accessibilityTraits.contains(.notEnabled)
            {
                #expect(enabled.accessibilityActivate())
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<50 {
            window.layoutIfNeeded()
            if model.markAllReadCount == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.markAllReadCount == 1)
    }

    @Test(arguments: [CGSize(width: 466, height: 678), CGSize(width: 390, height: 844)])
    func agentCardViewUnreadAccessibilityAndLayoutAcrossWidths(size: CGSize) async throws {
        let host = Host.fixture(name: "Studio", address: "studio.example")
        let agent = consoleAgent(host: host, paneID: "p1", status: .done)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)

        let rootView = VStack(spacing: 12) {
            AgentCardView(agent: agent, lead: .row, isUnread: true)
            AgentCardView(
                agent: agent,
                heading: AgentCardHeading(
                    title: ConsoleCheckoutTitle(title: "Heeler"),
                    isProminent: true,
                    systemImage: "folder",
                    statusCounts: nil),
                lead: .card,
                isUnread: false)
        }
        .padding(.horizontal, 16)
        .frame(width: size.width, alignment: .leading)

        let controller = UIHostingController(rootView: rootView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        var labels: [String] = []
        for _ in 0..<100 {
            window.layoutIfNeeded()
            var found: [String] = []
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                if let label = object.accessibilityLabel, !label.isEmpty { found.append(label) }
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
            if found.contains(where: { $0.contains("Unread") }) {
                labels = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(labels.contains(where: { $0.contains("Unread") }))
        #expect(controller.view.bounds.width <= size.width + 1)
    }

    @Test(arguments: [
        (CGSize(width: 466, height: 678), ConsoleListPresentationMode.flat),
        (CGSize(width: 466, height: 678), ConsoleListPresentationMode.byWorkspace),
        (CGSize(width: 390, height: 844), ConsoleListPresentationMode.flat),
        (CGSize(width: 390, height: 844), ConsoleListPresentationMode.byWorkspace),
    ])
    func consoleViewAgentsListRendersUnreadControlsAcrossModesAndSizes(
        size: CGSize, mode: ConsoleListPresentationMode
    ) async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = Host.fixture(name: "Studio", address: "studio.example")
        let transport = ScriptedTransport(snapshot: .fixture(
            agents: [
                .fixture(paneID: "p1", status: .done),
                .fixture(paneID: "p2", status: .working),
            ],
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")]))

        let hosts = HostStore(volatileHosts: [host])
        let unread = UnreadAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: unread,
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    reconnectPolicy: ReconnectPolicy(initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()

        for _ in 0..<100 where console.chatDisplayAgents.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(console.chatDisplayAgents.count == 2)

        let presentation = ConsoleListPresentationStore(defaults: defaults)
        presentation.select(mode)

        let notificationRouter = AgentNotificationRouter()
        let keyStore = NotificationKeyStore(secrets: VolatileSecretStore(), mirror: nil)
        let pushRegistration = PushRegistrationStore()
        let notificationPreferences = NotificationPreferencesStore(
            transports: console,
            deviceToken: { nil },
            ceremony: NotificationRegistrationCeremony(keys: keyStore))
        let bannerStore = AgentNotificationBannerStore(
            presentedAgent: { notificationRouter.path.last },
            triggers: { _ in nil },
            playSound: {})
        let liveActivities = HostLiveActivityCoordinator(
            controller: FakeLiveActivityController(),
            preferences: LiveActivityPreferences(defaults: defaults),
            transports: console,
            keys: keyStore,
            deviceToken: { nil },
            knownHostIDs: { Set(hosts.hosts.map(\.id)) },
            hostDisplayName: { id in hosts.hosts.first { $0.id == id }?.displayName ?? "" },
            isAwaitingSnapshot: { _ in false },
            connectionStatus: { _ in .connected })
        let terminal = TerminalSettings(
            themes: TerminalThemeSettings(defaults: defaults),
            zoom: TerminalZoomSettings(defaults: defaults),
            fonts: TerminalFontSettings(defaults: defaults),
            snippets: SnippetStore(defaults: defaults))

        let view = ConsoleView(
            hosts: hosts,
            console: console,
            terminal: terminal,
            inputMode: AgentInputModeSettings(defaults: defaults),
            detailSurface: AgentDetailSurfaceSettings(defaults: defaults),
            appearance: AppAppearanceSettings(defaults: defaults),
            pushRegistration: pushRegistration,
            notificationPreferences: notificationPreferences,
            notificationRouter: notificationRouter,
            bannerStore: bannerStore,
            liveActivities: liveActivities,
            activity: AppActivityCoordinator(),
            listPresentation: presentation)
            .defaultAppStorage(defaults)
            .transaction { $0.disablesAnimations = true }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func collectSnapshot() -> (labels: [String], customActions: [String]) {
            var labels: [String] = []
            var customActions: [String] = []
            var visited = Set<ObjectIdentifier>()
            func visit(_ object: NSObject) {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                if let label = object.accessibilityLabel, !label.isEmpty { labels.append(label) }
                if let actions = object.accessibilityCustomActions {
                    customActions.append(contentsOf: actions.map(\.name))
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
            return (labels, customActions)
        }

        var snapshot: (labels: [String], customActions: [String]) = ([], [])
        for _ in 0..<150 {
            window.layoutIfNeeded()
            let current = collectSnapshot()
            if current.labels.contains(where: { $0.contains("Unread") })
                && current.labels.contains("Filter Agents")
                && current.labels.contains("Agent list presentation")
            {
                snapshot = current
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(snapshot.labels.contains(where: { $0.contains("Unread") }), "Unread dot label missing at \(size) \(mode)")
        #expect(snapshot.labels.contains("Filter Agents"), "Filter button missing at \(size) \(mode)")
        #expect(snapshot.labels.contains("Agent list presentation"), "Presentation menu missing at \(size) \(mode)")
        #expect(controller.view.bounds.width <= size.width + 1)

        // Marking all read removes the Unread accessibility marker from the rendered list.
        unread.markAllRead()
        var cleared = false
        for _ in 0..<100 {
            window.layoutIfNeeded()
            let current = collectSnapshot()
            if !current.labels.contains(where: { $0.contains("Unread") }) {
                cleared = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cleared, "Unread dot did not clear after markAllRead at \(size) \(mode)")
    }

    @Test func workingToIdleWithNewOutputMarksUnreadAndPersistsUntilOpened() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        var now: Int64 = 10_000
        let host = UUID()
        let agent = ConsoleAgent.ID(hostID: host, paneID: "cmux-idle")
        let store = UnreadAgentsStore(defaults: defaults, nowMs: { now })

        store.observe(observations: [
            agent: .init(status: .working, activityAt: 9_000, hasAssistantSummary: false)
        ])
        #expect(!store.isUnread(agent))

        now = 11_000
        store.observe(observations: [
            agent: .init(status: .idle, activityAt: 11_000, hasAssistantSummary: true)
        ])
        #expect(store.isUnread(agent))

        // Survives relaunch while still `.idle`.
        store.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        relaunched.observe(observations: [
            agent: .init(status: .idle, activityAt: 11_000, hasAssistantSummary: true)
        ])
        #expect(relaunched.isUnread(agent))

        // Opening clears unread and advances `lastReadAt` past 11_000.
        now = 12_000
        relaunched.opened(agent)
        #expect(!relaunched.isUnread(agent))

        relaunched.flushPendingPersist()
        let afterOpen = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        afterOpen.observe(observations: [
            agent: .init(status: .idle, activityAt: 11_000, hasAssistantSummary: true)
        ])
        #expect(!afterOpen.isUnread(agent))
    }

    @Test func workingToIdleWhereOutputTimestampUpdatedDuringWorkingStillMarksUnread() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        var now: Int64 = 1_000
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "cmux-output")
        let store = UnreadAgentsStore(defaults: defaults, nowMs: { now })

        store.observe(observations: [agent: .init(status: .idle, activityAt: 900, hasAssistantSummary: false)])
        store.opened(agent)
        #expect(!store.isUnread(agent))

        // Output timestamp climbs while `.working`, then stays at that timestamp when flipping `.idle`.
        now = 2_000
        store.observe(observations: [agent: .init(status: .working, activityAt: 2_000, hasAssistantSummary: false)])
        #expect(!store.isUnread(agent))

        now = 2_500
        store.observe(observations: [agent: .init(status: .idle, activityAt: 2_000, hasAssistantSummary: false)])
        #expect(store.isUnread(agent))
    }

    @Test func promptOnlyIdleAgentWithoutWorkingTransitionDoesNotFalseUnread() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "cmux-prompt")
        let store = UnreadAgentsStore(defaults: defaults, nowMs: { 5_000 })

        store.observe(observations: [agent: .init(status: .idle, activityAt: 4_000, hasAssistantSummary: false)])
        #expect(!store.isUnread(agent))
    }

    @Test func assistantSummaryTimestampAndMarkAllReadWatermarksBehaveCorrectly() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        var now: Int64 = 5_000
        let host = UUID()
        let replied = ConsoleAgent.ID(hostID: host, paneID: "replied")
        let blocked = ConsoleAgent.ID(hostID: host, paneID: "blocked")
        let later = ConsoleAgent.ID(hostID: host, paneID: "later")

        let store = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        store.observe(observations: [
            replied: .init(status: .idle, activityAt: 3_000, hasAssistantSummary: true),
            blocked: .init(status: .blocked, activityAt: 4_000, hasAssistantSummary: true),
        ])
        #expect(store.isUnread(replied))
        #expect(store.isUnread(blocked))

        // Mark All Read clears current unread and records `markAllReadAt = 5_000`.
        store.markAllRead()
        #expect(!store.isUnread(replied))
        #expect(!store.isUnread(blocked))

        // Stale timestamps from before Mark All Read remain read even on newly seen rows.
        now = 6_000
        store.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        relaunched.observe(observations: [
            replied: .init(status: .idle, activityAt: 3_000, hasAssistantSummary: true),
            blocked: .init(status: .blocked, activityAt: 4_000, hasAssistantSummary: true),
            later: .init(status: .idle, activityAt: 4_500, hasAssistantSummary: true),
        ])
        #expect(!relaunched.isUnread(replied))
        #expect(!relaunched.isUnread(blocked))
        #expect(!relaunched.isUnread(later))

        // Newer assistant summary strictly after `markAllReadAt` marks unread again.
        relaunched.observe(observations: [
            replied: .init(status: .idle, activityAt: 6_500, hasAssistantSummary: true),
            blocked: .init(status: .blocked, activityAt: 4_000, hasAssistantSummary: true),
            later: .init(status: .idle, activityAt: 4_500, hasAssistantSummary: true),
        ])
        #expect(relaunched.isUnread(replied))
        #expect(!relaunched.isUnread(blocked))
        #expect(!relaunched.isUnread(later))
    }

    @Test func viewedAgentAbsorbsFinishedTransitionsWithoutClearingManualUnread() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        var now: Int64 = 1_000
        let host = UUID()
        let viewed = ConsoleAgent.ID(hostID: host, paneID: "viewed")
        let manualViewed = ConsoleAgent.ID(hostID: host, paneID: "manual")
        let store = UnreadAgentsStore(defaults: defaults, nowMs: { now })

        store.observe(observations: [
            viewed: .init(status: .working, activityAt: 1_000, hasAssistantSummary: false),
            manualViewed: .init(status: .done, activityAt: 1_000, hasAssistantSummary: true),
        ])
        store.markUnread(manualViewed)

        now = 2_000
        store.observe(
            observations: [
                viewed: .init(status: .idle, activityAt: 2_000, hasAssistantSummary: true),
                manualViewed: .init(status: .idle, activityAt: 2_000, hasAssistantSummary: true),
            ],
            viewed: [viewed, manualViewed])
        #expect(!store.isUnread(viewed))
        #expect(store.isUnread(manualViewed))

        store.opened(manualViewed)
        #expect(!store.isUnread(manualViewed))
    }

    @Test func reconnectAfterBackgroundedTurnMarksDoneAndIdleSummaryUnread() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        var now: Int64 = 1_000
        let host = UUID()
        let doneAgent = ConsoleAgent.ID(hostID: host, paneID: "done-bg")
        let cmuxAgent = ConsoleAgent.ID(hostID: host, paneID: "cmux-bg")
        let blockedInitial = ConsoleAgent.ID(hostID: host, paneID: "blocked-init")

        let initial = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        initial.observe(observations: [
            doneAgent: .init(status: .done, activityAt: 900, hasAssistantSummary: true),
            cmuxAgent: .init(status: .idle, activityAt: 950, hasAssistantSummary: true),
        ])
        initial.opened(doneAgent)
        initial.opened(cmuxAgent)
        #expect(!initial.isUnread(doneAgent))
        #expect(!initial.isUnread(cmuxAgent))

        // App relaunches / reconnects after turns finished at 2_500 while disconnected.
        now = 3_000
        initial.flushPendingPersist()
        let reconnected = UnreadAgentsStore(defaults: defaults, nowMs: { now })
        reconnected.observe(observations: [
            doneAgent: .init(status: .done, activityAt: 2_500, hasAssistantSummary: true),
            cmuxAgent: .init(status: .idle, activityAt: 2_500, hasAssistantSummary: true),
            blockedInitial: .init(status: .blocked, activityAt: nil, hasAssistantSummary: false),
        ])
        #expect(reconnected.isUnread(doneAgent))
        #expect(reconnected.isUnread(cmuxAgent))
        #expect(reconnected.isUnread(blockedInitial))
    }

    @Test func debouncedPersistCoalescesRapidMutationsAndFlushWritesImmediately() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = UUID()
        let a1 = ConsoleAgent.ID(hostID: host, paneID: "p1")
        let a2 = ConsoleAgent.ID(hostID: host, paneID: "p2")
        let a3 = ConsoleAgent.ID(hostID: host, paneID: "p3")

        let store = UnreadAgentsStore(defaults: defaults, persistDebounce: .milliseconds(50))
        store.markUnread(a1)
        store.markUnread(a2)
        store.markUnread(a3)
        store.markRead(a2)
        #expect(store.persistWriteCount == 0)

        try await Task.sleep(for: .milliseconds(120))
        #expect(store.persistWriteCount == 1)

        let relaunched = UnreadAgentsStore(defaults: defaults)
        #expect(relaunched.isUnread(a1))
        #expect(!relaunched.isUnread(a2))
        #expect(relaunched.isUnread(a3))

        store.markRead(a1)
        #expect(store.persistWriteCount == 1)
        store.flushPendingPersist()
        #expect(store.persistWriteCount == 2)

        let afterFlush = UnreadAgentsStore(defaults: defaults)
        #expect(!afterFlush.isUnread(a1))
        #expect(afterFlush.isUnread(a3))
    }
}
