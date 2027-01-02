import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Console list presentation store")
struct ConsoleListPresentationStoreTests {
    @Test func switcherPreferenceDefaultsToRecentActivityAndSurvivesRelaunch() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let console = ConsoleStore(switcherDefaults: defaults)
        #expect(console.switcherOrder == .recentActivity)
        for order in AgentSwitcherOrder.allCases {
            console.setSwitcherOrder(order)
            #expect(ConsoleStore(switcherDefaults: defaults).switcherOrder == order)
        }
    }

    @Test func switcherGroupsMatchTheListAndGlobalPinsAlwaysLead() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let list = ConsoleListPresentationStore(defaults: defaults)
        let pins = PinnedAgentsStore(defaults: defaults)
        let one = Host.fixture(name: "One", address: "one.example")
        let two = Host.fixture(name: "Two", address: "two.example")
        let a = consoleAgent(host: one, paneID: "a", status: .idle, workspaceID: "w1")
        let b = consoleAgent(host: one, paneID: "b", status: .working, workspaceID: "w2")
        let c = consoleAgent(host: one, paneID: "c", status: .blocked, workspaceID: "w1")
        let d = consoleAgent(host: two, paneID: "d", status: .error, workspaceID: "w1")
        let desktop = [a, b, c, d]
        let priority = [d, c, b, a]
        let hosts = [one, two]
        var activity = [a.id: 100, b.id: 200]
        func strip(_ order: AgentSwitcherOrder) -> [ConsoleAgent.ID] {
            ConsoleListPresentationStore.switcherRows(order, priority: priority, desktop: desktop,
                hosts: hosts, saved: [:], pins: pins, activity: activity).map(\.id)
        }
        #expect(strip(.host) == list.sections(hosts: hosts, agents: priority).flatMap(\.agents).map(\.id))
        #expect(strip(.workspace) == list.workspaceSections(hosts: hosts, agents: priority).flatMap(\.agents).map(\.id))
        #expect(strip(.recentActivity) == [b.id, a.id, c.id, d.id])
        pins.togglePin(hostID: two.id, paneID: d.id.paneID)
        pins.togglePin(hostID: one.id, paneID: c.id.paneID)
        #expect(strip(.recentActivity) == [c.id, d.id, b.id, a.id])
        activity[a.id] = 300
        #expect(strip(.recentActivity) == [c.id, d.id, a.id, b.id])
        for order in AgentSwitcherOrder.allCases {
            #expect(Array(strip(order).prefix(2)) == [c.id, d.id])
        }
        #expect(list.orderedAgents(priority).map(\.id) == priority.map(\.id))
    }

    @Test func workspacePresentationIsAvailableAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let mode = try #require(ConsoleListPresentationMode(rawValue: "byWorkspace"))
        #expect(mode.title == "By Workspace")
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.select(mode)
        #expect(ConsoleListPresentationStore(defaults: defaults).mode == mode)
    }

    @Test func statusFilterNarrowsBothGroupingsUnfoldsAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let quiet = Host.fixture(name: "Quiet", address: "quiet.example")
        let agents = [
            consoleAgent(host: host, paneID: "p1", status: .working),
            consoleAgent(host: host, paneID: "p2", status: .error, workspaceID: "w2"),
            consoleAgent(host: host, paneID: "p3", status: .idle, workspaceID: "w2"),
            consoleAgent(host: quiet, paneID: "p1", status: .idle),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.setCollapsed(true, for: host.id)
        store.toggleStatusFilter(.blocked)
        store.toggleStatusFilter(.working)
        // Error rides with Blocked; a Host with no match leaves the list.
        let sections = store.sections(hosts: [host, quiet], agents: agents)
        #expect(sections.map(\.hostID) == [host.id])
        #expect(sections.first?.agents.map(\.id) == [agents[0].id, agents[1].id])
        #expect(sections.first?.isCollapsed == false)
        #expect(store.workspaceSections(hosts: [host, quiet], agents: agents)
            .flatMap { $0.agents.map(\.id) } == [agents[0].id, agents[1].id])
        #expect(ConsoleListPresentationStore(defaults: defaults).statusFilter == [.blocked, .working])
        store.toggleStatusFilter(.working)
        #expect(store.statusFilter == [.blocked])
        store.clearStatusFilter()
        #expect(ConsoleListPresentationStore(defaults: defaults).statusFilter.isEmpty)
        #expect(store.sections(hosts: [host, quiet], agents: agents).count == 2)
        #expect(ConsoleAgentsSurface(
            hostCount: 1, filteredHostName: nil, filteredAgentCount: 0, visibleIssueCount: 0,
            isStatusFiltered: true) == .noSearchResults)
    }

    @Test func recentActivityWindowKeepsActiveAndRecentlyCompletedAgentsAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let working = consoleAgent(host: host, paneID: "p1", status: .working)
        let recentDone = consoleAgent(host: host, paneID: "p2", status: .done)
        let staleDone = consoleAgent(host: host, paneID: "p3", status: .done)
        let staleIdle = consoleAgent(host: host, paneID: "p4", status: .idle)
        let agents = [working, recentDone, staleDone, staleIdle]
        let dates: [ConsoleAgent.ID: Date] = [
            recentDone.id: now.addingTimeInterval(-10 * 60),
            staleDone.id: now.addingTimeInterval(-45 * 60),
            staleIdle.id: now.addingTimeInterval(-120 * 60),
        ]

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.setRecentWindow(.minutes15)
        #expect(store.hasAgentFilter)
        #expect(ConsoleListPresentationStore(defaults: defaults).recentWindow == .minutes15)

        let narrow = store.sections(hosts: [host], agents: agents, activityDates: dates, now: now)
            .flatMap { $0.agents.map(\.id) }
        #expect(narrow == [working.id, recentDone.id])

        store.setRecentWindow(.minutes60)
        let wider = store.sections(hosts: [host], agents: agents, activityDates: dates, now: now)
            .flatMap { $0.agents.map(\.id) }
        #expect(wider == [working.id, recentDone.id, staleDone.id])

        store.clearAgentFilters()
        #expect(store.recentWindow == nil)
        #expect(ConsoleListPresentationStore(defaults: defaults).recentWindow == nil)
    }

    @Test func kevFitsWithinFiveTopLevelTabsWithSwarmsInAgentsToolbar() {
        let off = ConsoleTab.shown(ConsoleTabVisibility(
            isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true, isCoordinatorShown: false))
        #expect(off == [.agents, .queue, .terminals, .settings])
        #expect(!off.contains(.coordinator))
        #expect(!off.contains(.swarms))
        #expect(off.count <= 5)

        let on = ConsoleTab.shown(ConsoleTabVisibility(
            isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true, isCoordinatorShown: true))
        #expect(on == [.agents, .coordinator, .queue, .terminals, .settings])
        #expect(on.count == 5)
    }

    @Test func theTabListsKeepFiveSlotsMaxAndMoveHostsUsageGitHubIntoSettings() {
        func shown(github: Bool, usage: Bool, swarms: Bool = false, coordinator: Bool = false) -> [ConsoleTab] {
            ConsoleTab.shown(ConsoleTabVisibility(
                isGitHubEnabled: github, isUsageEnabled: usage, isSwarmsShown: swarms, isCoordinatorShown: coordinator))
        }
        for github in [false, true] {
            for usage in [false, true] {
                let withoutKev = shown(github: github, usage: usage, swarms: true, coordinator: false)
                #expect(withoutKev == [.agents, .queue, .terminals, .settings])
                #expect(withoutKev.count <= 5)

                let withKev = shown(github: github, usage: usage, swarms: true, coordinator: true)
                #expect(withKev == [.agents, .coordinator, .queue, .terminals, .settings])
                #expect(withKev.count <= 5)

                #expect(!withKev.contains(.hosts))
                #expect(!withKev.contains(.usage))
                #expect(!withKev.contains(.github))
                #expect(!withKev.contains(.swarms))
            }
        }
    }

    @Test func swarmsRoutesToAgentsSheetWhenAvailableAndFallsBackOtherwise() {
        let off = ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true)
        #expect(!ConsoleTab.shown(off).contains(.swarms))
        let on = ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true)
        #expect(!ConsoleTab.shown(on).contains(.swarms))
        #expect(ConsoleTab.destination(of: .swarms, visibility: off, fallback: .terminals)
            == ConsoleTabDestination(tab: .terminals, opensHosts: false))
        #expect(ConsoleTab.destination(of: .swarms, visibility: on, fallback: .terminals)
            == ConsoleTabDestination(tab: .agents, opensHosts: false, opensSwarms: true))
    }

    @Test func everyShownTabIsReachableFromTheTabListWhateverTheKeyboardDoes() {
        let visibility = ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true)
        for tab in ConsoleTab.shown(visibility) {
            let destination = ConsoleTab.destination(of: tab, visibility: visibility, fallback: .agents)
            #expect(destination == ConsoleTabDestination(tab: tab, opensHosts: false), "\(tab)")
        }
    }

    @Test func aTabThatIsOffLandsOnTheFallback() {
        let off = ConsoleTabVisibility(isGitHubEnabled: false, isUsageEnabled: false)
        #expect(ConsoleTab.destination(of: .github, visibility: off, fallback: .terminals).tab == .terminals)
        #expect(ConsoleTab.destination(of: .usage, visibility: off, fallback: .agents).tab == .agents)
    }

    @Test func settingsIsTopLevelAndHoldsHostsUsageAndGitHub() {
        let visibility = ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true)
        #expect(ConsoleTab.shown(visibility).contains(.settings))
        #expect(!ConsoleTab.shown(visibility).contains(.hosts))
        #expect(!ConsoleTab.shown(visibility).contains(.usage))
        #expect(!ConsoleTab.shown(visibility).contains(.github))
        #expect(
            ConsoleTab.destination(of: .hosts, visibility: visibility, fallback: .agents)
                == ConsoleTabDestination(tab: .settings, opensHosts: true))
        #expect(
            ConsoleTab.destination(of: .usage, visibility: visibility, fallback: .agents)
                == ConsoleTabDestination(tab: .settings, opensHosts: false, opensUsage: true))
        #expect(
            ConsoleTab.destination(of: .github, visibility: visibility, fallback: .agents)
                == ConsoleTabDestination(tab: .settings, opensHosts: false, opensGitHub: true))
    }

    @Test func aRememberedHostsSelectionOpensSettingsWithHostsOpen() {
        #expect(
            ConsoleTab.restored(from: ["hosts", "terminals"])
                == ConsoleRestoredTab(list: .terminals, opensHosts: true))
        #expect(
            ConsoleTab.restored(from: ["", "hosts"])
                == ConsoleRestoredTab(list: .agents, opensHosts: true))
    }

    @Test func aRememberedListIsNeverATabThatIsNotAList() {
        #expect(ConsoleTab.restored(from: ["terminals", "agents"]) == ConsoleRestoredTab(list: .terminals, opensHosts: false))
        for name in ["settings", "github", "usage", "swarms-from-a-later-build", ""] {
            #expect(
                ConsoleTab.restored(from: [name, "terminals"])
                    == ConsoleRestoredTab(list: .terminals, opensHosts: false), "\(name)")
        }
        #expect(ConsoleTab.restored(from: []) == ConsoleRestoredTab(list: .agents, opensHosts: false))
    }


    @Test func hostFilterPersistsAndPrunesRemovedHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let first = Host.fixture(name: "m3", address: "m3.example")
        let second = Host.fixture(name: "m1 pro", address: "m1.example")
        let removed = Host.fixture(name: "old", address: "old.example")
        let machines = HostMachine.grouped([first, second, removed])

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.hostFilter.isEmpty)

        store.toggleHostFilter(machines[0])
        store.toggleHostFilter(machines[2])
        #expect(store.hostFilter == [first.id, removed.id])
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter == [first.id, removed.id])

        store.pruneHostFilter(keeping: [first, second])
        #expect(store.hostFilter == [first.id])
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter == [first.id])

        store.toggleHostFilter(machines[0])
        #expect(store.hostFilter.isEmpty)
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter.isEmpty)

        store.setHostFilter([second.id])
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter == [second.id])
        store.clearHostFilter()
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter.isEmpty)
    }

    private func twoServerCatalog() -> (tui: Host, tmux: Host, build: Host) {
        (Host(name: "m3", address: "m3.example", username: "dev"),
         Host(name: "m3", address: "m3.example", username: "dev", serverKind: .tmux, sessionName: "default"),
         Host(name: "Build", address: "build.example", username: "dev", serverKind: .herdrCore))
    }

    @Test func aSavedServerSelectsItsHostWithEveryServerItHasOn() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let (tui, tmux, build) = twoServerCatalog()
        let core = Host(name: "m3", address: "m3.example", username: "dev", serverKind: .herdrCore)
        ConsoleListPresentationStore(defaults: defaults).setHostFilter([tui.id])

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.pruneHostFilter(keeping: [tui, tmux, build])
        #expect(store.hostFilter == [tui.id, tmux.id])
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter == [tui.id, tmux.id])

        let agents = [tui, tmux, build].map { consoleAgent(host: $0, paneID: "p1", status: .working) }
        #expect(store.sections(hosts: [tui, tmux, build], agents: agents, filteredHostIDs: store.hostFilter)
            .map(\.hostIDs) == [[tui.id, tmux.id]])
        let terminals = TerminalListProjection(
            hosts: [tui, tmux, build],
            terminals: [tui, tmux, build].map { host in
                ConsoleTerminal(
                    hostID: host.id, hostName: host.hostName, hostUsername: host.username,
                    pane: PaneInfo(
                        agentStatus: .idle, focused: false, paneID: "shell", revision: 1, tabID: "w1:t1",
                        terminalID: "terminal-shell", workspaceID: "w1", cwd: "/project",
                        terminalTitleStripped: "zsh"),
                    workspaceLabel: "api", tabLabel: "Tab 1", workspaceOrder: 0, tabPosition: 1,
                    snapshotOrder: 0, snapshotAgentKind: nil)
            },
            workspacesByHost: [:], agents: [], hostStatuses: [:], hostStandingFailures: [:],
            hostsAwaitingSnapshot: [], hostSyncErrors: [:], collapsedWorkspaces: [], collapsedHosts: [])
        #expect(terminals.workspaces(filteredHostIDs: store.hostFilter).map(\.hostID) == [tui.id, tmux.id])

        store.pruneHostFilter(keeping: [tui, tmux, build, core])
        #expect(store.hostFilter == [tui.id, tmux.id, core.id])
        store.pruneHostFilter(keeping: [core, build])
        #expect(store.hostFilter == [core.id])

        let m3 = try #require(HostMachine.grouped([core, build]).first)
        store.toggleHostFilter(m3)
        #expect(store.hostFilter.isEmpty)
        store.toggleHostFilter(m3)
        store.pruneHostFilter(keeping: [build])
        #expect(store.hostFilter.isEmpty)
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter.isEmpty)
    }

    @Test func aFilterWithOneHostLeftToListShowsAllHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let (tui, tmux, build) = twoServerCatalog()
        ConsoleListPresentationStore(defaults: defaults).setHostFilter([tmux.id])

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.pruneHostFilter(keeping: [tui, tmux])
        #expect(store.hostFilter.isEmpty)
        #expect(ConsoleListPresentationStore(defaults: defaults).hostFilter.isEmpty)
    }

    @Test func theFilterOffersAHostOnceWhenAnyOfItsServersIsOn() throws {
        let (tui, tmux, build) = twoServerCatalog()
        let rex = Host(name: "m3", address: "m3.example", username: "dev", serverKind: .rex)
        let lab = Host(name: "lab", address: "lab.example", username: "dev", serverKind: .rex)
        let held = Host(name: "spare", address: "spare.example", username: "dev", serverKind: .unconfirmed)
        let catalog = HostStore(volatileHosts: [lab, tui, held, build, tmux, rex])
        #expect(catalog.consoleHosts.first { $0.id == tui.id }?.displayName == "m3 · Herdr TUI")

        // A Host with no Server on is not offered; a Rex-only one is, as both
        // lists show its Agents and Terminals (ADR 0054).
        let offered = ConsoleView.hostFilterChoices(in: catalog)
        #expect(offered.map(\.name) == ["lab", "m3", "Build"])
        // Chosen, a Host keeps every Server it has on.
        let m3 = try #require(offered.dropFirst().first)
        #expect(m3.toggled(in: [build.id]) == [build.id, tui.id, tmux.id, rex.id])
        #expect(m3.toggled(in: [rex.id]).isEmpty)
    }

    @Test func newTerminalStartsOnTheFilteredHost() {
        let (tui, tmux, build) = twoServerCatalog()
        let machines = HostMachine.grouped([tui, tmux, build])
        let m3 = machines.filter { $0.contains(tui.id) }

        #expect(ConsoleView.newTerminalHostID(offered: [tui, build], filteredTo: m3) == tui.id)
        #expect(ConsoleView.newTerminalHostID(offered: [tui, tmux, build], filteredTo: m3) == tui.id)
        #expect(ConsoleView.newTerminalHostID(offered: [tui, build], filteredTo: machines) == nil)
        #expect(ConsoleView.newTerminalHostID(offered: [tui, build], filteredTo: []) == nil)
    }

    @Test func rowsAndSectionsOfEachServerNameTheHostAloneAndCarryBackend() throws {
        let (tui, tmux, build) = twoServerCatalog()
        let catalog = HostStore(volatileHosts: [tui, build, tmux])
        let record = try #require(catalog.consoleHosts.first { $0.id == tmux.id })
        #expect(record.displayName == "m3 · Tmux")
        let snapshot = SessionSnapshot(
            agents: [.fixture(paneID: "w1:p1")], layouts: [],
            panes: [
                PaneInfo(
                    agentStatus: .idle, focused: false, paneID: "w1:p2", revision: 1, tabID: "w1:t1",
                    terminalID: "terminal-shell", workspaceID: "w1", cwd: "/project",
                    terminalTitleStripped: "zsh")
            ],
            protocolVersion: 17, tabs: [], version: "test",
            workspaces: [.fixture(workspaceID: "w1", label: "api")])
        let builder = ConsolePaneRowBuilder(host: record, inventory: snapshot)
        let agent = try #require(builder.agentRows { _ in nil }["w1:p1"])
        let shell = try #require(builder.terminalRows(agents: [:]) { _ in nil }["w1:p2"])
        #expect(agent.hostName == "m3")
        #expect(agent.backend == .tmux)
        #expect(shell.hostName == "m3")
        #expect(agent.matchesAgentSearch("M3"))
        #expect(!agent.matchesAgentSearch("tmux"))
        #expect(shell.matchesSearch("m3"))
        #expect(!shell.matchesSearch("tmux"))
        let saved = ChatCachedAgent(agent).consoleAgent(for: record)
        #expect(saved.hostName == "m3")
        #expect(saved.backend == .tmux)

        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let store = ConsoleListPresentationStore(defaults: defaults)
        let records = catalog.consoleHosts
        let serverOrder = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($0.element.id, $0.offset) })
        let agents = [
            consoleAgent(host: record, paneID: "p1", status: .working, label: "api"),
            consoleAgent(host: try #require(records.first { $0.id == build.id }), paneID: "p1", status: .idle, label: "api"),
            consoleAgent(host: try #require(records.first { $0.id == tui.id }), paneID: "p1", status: .done, label: "api"),
        ].consoleSorted(serverOrder: serverOrder)
        let byHost = store.sections(hosts: records, agents: agents)
        #expect(byHost.map(\.hostName) == ["m3", "Build"])
        #expect(byHost.map(\.hostIDs) == [[tui.id, tmux.id], [build.id]])
        #expect(byHost[0].agents.map(\.hostID) == [tui.id, tmux.id])
        #expect(byHost[0].statusCounts == .init(working: 1, done: 1))

        let cards = store.workspaceSections(hosts: records, agents: agents)
        #expect(cards.map(\.hostName) == ["m3", "m3", "Build"])
        #expect(cards.map(\.id.hostID) == [tui.id, tmux.id, build.id])

        // When a later Server of m3 has a higher-priority Agent, both By Host
        // and By Workspace match All Agents filtered to m3 instead of burying
        // the urgent Agent behind the first Server's Idle rows.
        let tuiRecord = try #require(records.first { $0.id == tui.id })
        let mixed = [
            consoleAgent(host: tuiRecord, paneID: "tui-idle", status: .idle, workspaceID: "w-idle", label: "idle-space"),
            consoleAgent(host: tuiRecord, paneID: "tui-working", status: .working, workspaceID: "w-work", label: "tui-work"),
            consoleAgent(host: record, paneID: "tmux-working", status: .working, workspaceID: "$1", label: "tmux-work"),
            consoleAgent(host: record, paneID: "tmux-blocked", status: .blocked, workspaceID: "$2", label: "tmux-blocked"),
        ].consoleSorted(serverOrder: serverOrder)
        let m3Filter: Set<Host.ID> = [tui.id, tmux.id]
        #expect(mixed.filter { m3Filter.contains($0.hostID) }.map(\.agent.paneID)
            == ["tmux-blocked", "tui-working", "tmux-working", "tui-idle"])
        #expect(store.sections(hosts: records, agents: mixed)[0].agents.map(\.agent.paneID)
            == ["tmux-blocked", "tui-working", "tmux-working", "tui-idle"])
        #expect(store.workspaceSections(hosts: records, agents: mixed).map(\.title)
            == ["tmux-blocked", "tui-work", "tmux-work", "idle-space"])
    }

    /// A Host folded while the list showed a section for each Server stays
    /// folded if any of them was; unfolding drops them all, and folding
    /// holds them all, so a build that lists each Server folds both.
    @Test func aHostStaysFoldedIfAnyOfItsServersWas() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let (tui, tmux, build) = twoServerCatalog()
        let hosts = [tui, build, tmux]
        let agents = hosts.map { consoleAgent(host: $0, paneID: "p1", status: .idle) }
        // As a build that listed each Server saved "m3 · tmux" folded.
        ConsoleListPresentationStore(defaults: defaults).setCollapsed(true, for: tmux.id)

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.sections(hosts: hosts, agents: agents).map(\.isCollapsed) == [true, false])
        store.toggleCollapsed([tui.id, tmux.id])
        let reloaded = ConsoleListPresentationStore(defaults: defaults)
        #expect(reloaded.sections(hosts: hosts, agents: agents).map(\.isCollapsed) == [false, false])
        reloaded.toggleCollapsed([tui.id, tmux.id])
        let folded = ConsoleListPresentationStore(defaults: defaults)
        #expect(folded.isCollapsed([tui.id]))
        #expect(folded.isCollapsed([tmux.id]))
        #expect(!folded.isCollapsed([build.id]))
    }

    /// A Host with no Agents keeps its section while it has something to say
    /// or could start an Agent. A connected Rex Host, which starts none,
    /// would be a bare header and has no section; on its own, the list says
    /// No Agents instead (ADR 0054).
    @Test func aHostWithNothingToListOrSayOrOfferHasNoSection() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let (tui, tmux, build) = twoServerCatalog()
        let rex = Host(name: "lab", address: "lab.example", username: "dev", serverKind: .rex)
        let m3Rex = Host(name: "m3", address: "m3.example", username: "dev", serverKind: .rex)
        let store = ConsoleListPresentationStore(defaults: defaults)
        let connected = Dictionary(uniqueKeysWithValues: [tui, tmux, build, rex, m3Rex].map { ($0.id, EventsSessionStatus.connected) })

        let sections = store.sections(hosts: [rex, tui, build, tmux, m3Rex], agents: [], hostStatuses: connected)
        // herdr, tmux and herdr-core could start one; a Host with a Server
        // that could keeps its Rex Server in its section.
        #expect(sections.map(\.hostName) == ["m3", "Build"])
        #expect(sections.first?.hostIDs == [tui.id, tmux.id, m3Rex.id])
        #expect(store.sections(hosts: [rex], agents: [], hostStatuses: connected).isEmpty)

        // Something to say keeps a Rex Host: connecting, loading, or a problem.
        #expect(store.sections(hosts: [rex], agents: []).map(\.hostName) == ["lab"])
        #expect(store.sections(
            hosts: [rex], agents: [], hostStatuses: connected, hostsAwaitingSnapshot: [rex.id]
        ).count == 1)
        #expect(store.sections(
            hosts: [rex], agents: [], hostStatuses: [rex.id: .failed(.authenticationFailed)]
        ).count == 1)
        // So does an Agent.
        let agent = consoleAgent(host: rex, paneID: "codex", status: .working)
        #expect(store.sections(hosts: [rex], agents: [agent], hostStatuses: connected).count == 1)

        #expect(
            ConsoleAgentsSurface(
                hostCount: 1, filteredHostName: nil, filteredAgentCount: 0, visibleIssueCount: 0,
                presentationMode: .grouped, projectedSectionCount: 0) == .noAgents)
    }

    private func makeDefaults() throws -> (UserDefaults, cleanup: () -> Void) {
        let suiteName = "hm-console-list-presentation-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func consoleAgent(
        host: Host,
        paneID: String,
        status: AgentStatus,
        workspaceID: String = "w1",
        label: String? = nil
    ) -> ConsoleAgent {
        ConsoleAgent(
            hostID: host.id,
            hostName: host.hostName,
            agent: Agent(.fixture(paneID: paneID, status: status, workspaceID: workspaceID)),
            workspaceLabel: label,
            repositoryCheckout: nil,
            backend: host.serverKind.agentBackend)
    }

    @Test func workspaceGroupsUseHostAndOpaqueIDAndKeepIncomingOrder() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let first = Host.fixture(name: "Studio", address: "studio.example")
        let second = Host.fixture(name: "Build", address: "build.example")
        let agents = [
            consoleAgent(host: second, paneID: "p1", status: .blocked, label: "Shared"),
            consoleAgent(host: first, paneID: "p2", status: .done, workspaceID: "w2", label: "Shared"),
            consoleAgent(host: first, paneID: "p1", status: .working, label: "Shared"),
            consoleAgent(host: first, paneID: "p3", status: .idle, workspaceID: "w2", label: "Shared"),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        let groups = store.workspaceSections(hosts: [first, second, first], agents: agents)
        #expect(groups.map(\.id) == [
            .init(hostID: first.id, workspaceID: "w2"),
            .init(hostID: first.id, workspaceID: "w1"),
            .init(hostID: second.id, workspaceID: "w1"),
        ])
        #expect(groups.map { $0.agents.map(\.id) } == [
            [agents[1].id, agents[3].id], [agents[2].id], [agents[0].id],
        ])
        #expect(groups.allSatisfy { !$0.isCollapsed && $0.title == "Shared" })
        #expect(ConsoleWorkspaceCard.cards(groups).flatMap(\.visibleAgentIDs).count == agents.count)
        let filtered = store.workspaceSections(
            hosts: [first, second], agents: agents, filteredHostIDs: [second.id])
        #expect(filtered.map(\.id) == [.init(hostID: second.id, workspaceID: "w1")])
    }

    @Test func workspaceCollapsePersistsAcrossRenameAndReconnectButNotOtherHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let first = Host.fixture(name: "Studio", address: "studio.example")
        let second = Host.fixture(name: "Build", address: "build.example")
        let opaqueID = "workspace:/with|separators"
        let id = ConsoleWorkspaceSection.ID(hostID: first.id, workspaceID: opaqueID)
        let agents = [first, second].map {
            consoleAgent(host: $0, paneID: "p1", status: .blocked, workspaceID: opaqueID, label: "Renamed")
        }
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(id)
        #expect(store.workspaceSections(hosts: [], agents: []).isEmpty)
        let reloaded = ConsoleListPresentationStore(defaults: defaults)
        let groups = reloaded.workspaceSections(hosts: [first, second], agents: agents)
        let collapsed = try #require(groups.first)
        #expect(collapsed.title == "Renamed")
        #expect(collapsed.isCollapsed)
        #expect(collapsed.statusCounts == .init(blocked: 1))
        #expect(collapsed.accessibilityValue == "1 Agent, Collapsed, 1 blocked")
        #expect(groups.last?.isCollapsed == false)
        reloaded.toggleWorkspace(id)
        #expect(ConsoleListPresentationStore(defaults: defaults)
            .workspaceSections(hosts: [first], agents: agents).first?.isCollapsed == false)
    }

    @Test func workspaceSearchRevealsOnlyMatchesWithoutChangingCollapsePreference() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            consoleAgent(host: host, paneID: "p1", status: .working, label: "Website"),
            consoleAgent(host: host, paneID: "p2", status: .done, workspaceID: "w2", label: "API"),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(.init(hostID: host.id, workspaceID: "w1"))
        let result = store.workspaceSections(hosts: [host], agents: agents, searchQuery: "  WEBSITE  ")
        #expect(result.count == 1)
        #expect(result.first?.isCollapsed == false)
        #expect(ConsoleWorkspaceCard.cards(result).flatMap(\.visibleAgentIDs) == [agents[0].id])
        #expect(store.workspaceSections(hosts: [host], agents: agents, searchQuery: "does-not-exist").isEmpty)
        #expect(store.workspaceSections(hosts: [host], agents: agents, searchQuery: " \n").first?.isCollapsed == true)
    }

    private func checkoutAgent(
        host: Host, paneID: String, status: AgentStatus, workspaceID: String, label: String,
        repo: String?, linked: Bool = false
    ) -> ConsoleAgent {
        ConsoleAgent(
            hostID: host.id, hostName: host.displayName,
            agent: Agent(.fixture(paneID: paneID, status: status, workspaceID: workspaceID)),
            workspaceLabel: label,
            repositoryCheckout: repo.map {
                RepositoryCheckout(
                    repoKey: "/src/\($0)/.git", repoName: $0, repoRoot: "/src/\($0)",
                    checkoutPath: linked ? "/wt/\(label)" : "/src/\($0)", isLinkedWorktree: linked)
            })
    }

    private func sid(_ host: Host, _ workspaceID: String) -> ConsoleWorkspaceSection.ID {
        .init(hostID: host.id, workspaceID: workspaceID)
    }

    @Test func linkedWorktreesNestUnderTheirMainCheckoutInPriorityOrder() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "w1J", label: "PXD-5", repo: "plexus-Diagram", linked: true),
            checkoutAgent(host: host, paneID: "p2", status: .done, workspaceID: "wY", label: "plexus-Diagram", repo: "plexus-Diagram"),
            checkoutAgent(host: host, paneID: "p3", status: .idle, workspaceID: "wT", label: "Heeler Home", repo: nil),
            checkoutAgent(host: host, paneID: "p4", status: .blocked, workspaceID: "w1N", label: "PXD-7", repo: "plexus-Diagram", linked: true),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        let groups = store.workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.id) == [sid(host, "wY"), sid(host, "w1J"), sid(host, "w1N"), sid(host, "wT")])
        #expect(groups.map(\.parentID) == [nil, sid(host, "wY"), sid(host, "wY"), nil])
    }

    @Test func worktreeJoinsTheFirstMainCheckoutWhenSeveralShareARepoKey() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .done, workspaceID: "w16", label: "roam-burrow", repo: "roam-burrow"),
            checkoutAgent(host: host, paneID: "p2", status: .working, workspaceID: "w10", label: "BRW-10", repo: "roam-burrow", linked: true),
            checkoutAgent(host: host, paneID: "p3", status: .idle, workspaceID: "w13", label: "roam-burrow", repo: "roam-burrow"),
        ]
        let groups = ConsoleListPresentationStore(defaults: defaults)
            .workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.id) == [sid(host, "w16"), sid(host, "w10"), sid(host, "w13")])
        #expect(groups.map(\.parentID) == [nil, sid(host, "w16"), nil])
    }

    @Test func worktreeWithoutAMainCheckoutWorkspaceStaysTopLevel() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "w22", label: "DASH-2", repo: "Food_Safety", linked: true),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "w23", label: "DASH-3", repo: "Food_Safety", linked: true),
        ]
        let groups = ConsoleListPresentationStore(defaults: defaults)
            .workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.id) == [sid(host, "w22"), sid(host, "w23")])
        #expect(groups.allSatisfy { $0.parentID == nil })
    }

    @Test func worktreesNeverNestAcrossHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let first = Host.fixture(name: "Studio", address: "studio.example")
        let second = Host.fixture(name: "Build", address: "build.example")
        let agents = [
            checkoutAgent(host: first, paneID: "p1", status: .done, workspaceID: "wY", label: "plexus-Diagram", repo: "plexus-Diagram"),
            checkoutAgent(host: second, paneID: "p2", status: .working, workspaceID: "w1J", label: "PXD-5", repo: "plexus-Diagram", linked: true),
        ]
        let groups = ConsoleListPresentationStore(defaults: defaults)
            .workspaceSections(hosts: [first, second], agents: agents)
        #expect(groups.map(\.id) == [sid(first, "wY"), sid(second, "w1J")])
        #expect(groups.allSatisfy { $0.parentID == nil })
    }

    @Test func collapsedRepositoryCardCountsItsWorktreesAndHidesThem() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .done, workspaceID: "wY", label: "plexus-Diagram", repo: "plexus-Diagram"),
            checkoutAgent(host: host, paneID: "p2", status: .blocked, workspaceID: "w1J", label: "PXD-5", repo: "plexus-Diagram", linked: true),
            checkoutAgent(host: host, paneID: "p3", status: .working, workspaceID: "w1N", label: "PXD-7", repo: "plexus-Diagram", linked: true),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(sid(host, "wY"))
        let card = try #require(
            ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents)).first)
        #expect(card.isCollapsed)
        #expect(ConsoleHostAgentStatusCounts(agents: card.agents) == .init(blocked: 1, working: 1, done: 1))
        #expect(card.accessibilityValue == "3 Agents, Collapsed, 1 blocked, 1 working, 1 done")
        #expect(rowShape(card) == ["header", "summary"])
        #expect(card.visibleAgentIDs.isEmpty)

        store.toggleWorkspace(sid(host, "wY"))
        let groups = store.workspaceSections(hosts: [host], agents: agents)
        // Each section counts its own Agents; the card adds them up.
        #expect(groups.map(\.statusCounts) == [.init(done: 1), .init(blocked: 1), .init(working: 1)])
        #expect(ConsoleWorkspaceCard.cards(groups).first?.visibleAgentIDs == agents.map(\.id))
    }

    @Test func parentAndChildCollapseStatePersistsIndependently() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .done, workspaceID: "wY", label: "plexus-Diagram", repo: "plexus-Diagram"),
            checkoutAgent(host: host, paneID: "p2", status: .blocked, workspaceID: "w1J", label: "PXD-5", repo: "plexus-Diagram", linked: true),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(sid(host, "w1J"))
        var reloaded = ConsoleListPresentationStore(defaults: defaults)
        var groups = reloaded.workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.isCollapsed) == [false, true])
        reloaded.toggleWorkspace(sid(host, "wY"))
        reloaded = ConsoleListPresentationStore(defaults: defaults)
        groups = reloaded.workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.isCollapsed) == [true, true])
        reloaded.toggleWorkspace(sid(host, "wY"))
        groups = ConsoleListPresentationStore(defaults: defaults).workspaceSections(hosts: [host], agents: agents)
        #expect(groups.map(\.isCollapsed) == [false, true])
    }

    @Test func searchOpensParentAndChildWithoutChangingSavedCollapse() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .done, workspaceID: "wY", label: "plexus-Diagram", repo: "plexus-Diagram"),
            checkoutAgent(host: host, paneID: "p2", status: .blocked, workspaceID: "w1J", label: "PXD-5", repo: "plexus-Diagram", linked: true),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(sid(host, "wY"))
        store.toggleWorkspace(sid(host, "w1J"))
        // A match inside the child keeps its (unmatched) parent as the header.
        let found = store.workspaceSections(hosts: [host], agents: agents, searchQuery: "PXD-5")
        #expect(found.map(\.id) == [sid(host, "wY"), sid(host, "w1J")])
        #expect(found.map(\.parentID) == [nil, sid(host, "wY")])
        #expect(found.map(\.isCollapsed) == [false, false])
        #expect(found.first?.agents.isEmpty == true)
        #expect(ConsoleWorkspaceCard.cards(found).flatMap(\.visibleAgentIDs) == [agents[1].id])
        let cleared = store.workspaceSections(hosts: [host], agents: agents, searchQuery: "")
        #expect(cleared.map(\.isCollapsed) == [true, true])
    }

    private func rowShape(_ card: ConsoleWorkspaceCard) -> [String] {
        card.rows.map { placed in
            let rule = switch placed.rule {
            case .none: ""
            case .full: "—"
            }
            return switch placed.row {
            case .header: "\(rule)header"
            case .summary: "\(rule)summary"
            case .checkout(let section): "\(rule)checkout \(section.title)"
            case .agent(let agent, _, let alone): "\(rule)\(alone ? "alone" : "agent") \(agent.agent.paneID)"
            }
        }
    }

    @Test func repositoryCardTitlesEachCheckoutOnceAndListsSeveralAgentsUnderIt() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "wY", label: "Heeler", repo: "heeler"),
            checkoutAgent(host: host, paneID: "p2", status: .blocked, workspaceID: "w1", label: "fix-inset", repo: "heeler", linked: true),
            checkoutAgent(host: host, paneID: "p3", status: .done, workspaceID: "w2", label: "nest", repo: "heeler", linked: true),
            checkoutAgent(host: host, paneID: "p4", status: .working, workspaceID: "w2", label: "nest", repo: "heeler", linked: true),
            checkoutAgent(host: host, paneID: "p5", status: .idle, workspaceID: "wD", label: "Docs", repo: nil),
            checkoutAgent(host: host, paneID: "p6", status: .idle, workspaceID: "wA", label: "API", repo: nil),
            checkoutAgent(host: host, paneID: "p7", status: .done, workspaceID: "wA", label: "API", repo: nil),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        let cards = ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents))
        #expect(cards.map(\.id) == [sid(host, "wY"), sid(host, "wD"), sid(host, "wA")])
        let repository = try #require(cards.first)
        #expect(repository.isRepository)
        #expect(repository.primary.checkout?.repoName == "heeler")
        #expect(repository.agents.count == 4)
        #expect(rowShape(repository) == [
            "header", "alone p1", "—alone p2", "—checkout nest", "agent p3", "agent p4",
        ])
        #expect(repository.rows.map(\.isFirst) == [true, false, false, false, false, false])
        #expect(repository.rows.map(\.isLast) == [false, false, false, false, false, true])
        #expect(repository.rows.map(\.followsHeader) == [false, true, false, false, true, false])
        // A Workspace with one Agent is that Agent's card; with several, a header leads.
        #expect(rowShape(cards[1]) == ["alone p5"])
        #expect(rowShape(cards[2]) == ["header", "agent p6", "agent p7"])
        #expect(cards.flatMap(\.visibleAgentIDs) == agents.map(\.id))
    }

    @Test func cardsFoldAsTheirSectionsDoButALoneAgentHasNothingToFold() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "wY", label: "Heeler", repo: "heeler"),
            checkoutAgent(host: host, paneID: "p2", status: .done, workspaceID: "w2", label: "nest", repo: "heeler", linked: true),
            checkoutAgent(host: host, paneID: "p3", status: .working, workspaceID: "w2", label: "nest", repo: "heeler", linked: true),
            checkoutAgent(host: host, paneID: "p4", status: .idle, workspaceID: "wD", label: "Docs", repo: nil),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(sid(host, "w2"))
        store.toggleWorkspace(sid(host, "wD"))
        var cards = ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents))
        #expect(rowShape(cards[0]) == ["header", "alone p1", "—checkout nest"])
        #expect(rowShape(cards[1]) == ["alone p4"])
        #expect(cards.flatMap(\.visibleAgentIDs) == [agents[0].id, agents[3].id])

        store.toggleWorkspace(sid(host, "wY"))
        cards = ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents))
        // A fold swaps the rows under the header for its summary, so the
        // header keeps its height.
        #expect(rowShape(cards[0]) == ["header", "summary"])
        #expect(cards[0].rows.map(\.isLast) == [false, true])
        #expect(cards[0].accessibilityValue == "3 Agents, Collapsed, 2 working, 1 done")
        #expect(cards.flatMap(\.visibleAgentIDs) == [agents[3].id])
    }

    @Test func collapsedWorkspaceWithNothingToSummarizeEndsAtItsHeader() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        var agents = [
            checkoutAgent(host: host, paneID: "p1", status: .idle, workspaceID: "wA", label: "API", repo: "api"),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "wA", label: "API", repo: "api"),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.toggleWorkspace(sid(host, "wA"))
        var card = try #require(
            ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents)).first)
        // An empty summary row would be shorter than the card's corners.
        #expect(card.isCollapsed)
        #expect(rowShape(card) == ["header"])
        #expect(card.rows.map(\.isLast) == [true])

        agents[1] = checkoutAgent(
            host: host, paneID: "p2", status: .working, workspaceID: "wA", label: "API", repo: "api")
        card = try #require(
            ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: agents)).first)
        #expect(rowShape(card) == ["header", "summary"])
    }

    @Test func searchKeepsTheRepositoryHeaderButNotItsUnmatchedMainCheckout() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "wY", label: "Heeler", repo: "heeler"),
            checkoutAgent(host: host, paneID: "p2", status: .blocked, workspaceID: "w1", label: "PXD-5", repo: "heeler", linked: true),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        let cards = ConsoleWorkspaceCard.cards(
            store.workspaceSections(hosts: [host], agents: agents, searchQuery: "PXD-5"))
        #expect(cards.count == 1)
        #expect(rowShape(try #require(cards.first)) == ["header", "alone p2"])
    }

    @Test func savedStructureKeepsTheRepositoryCardOfAnEntryWhoseWorktreesAreNotListed() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        // A saved entry reports no checkout; the last snapshot's structure does.
        let saved = consoleAgent(host: host, paneID: "p1", status: .unknown, workspaceID: "wY", label: "Heeler")
        let live = checkoutAgent(host: host, paneID: "p9", status: .working, workspaceID: "w1", label: "nest", repo: "heeler", linked: true)
        let main = checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "wY", label: "Heeler", repo: "heeler")
        let structure = try [main, live].map {
            ChatCachedWorkspace(id: $0.agent.workspaceID, label: $0.workspaceLabel, checkout: try #require($0.repositoryCheckout))
        }
        let store = ConsoleListPresentationStore(defaults: defaults)

        let cards = ConsoleWorkspaceCard.cards(
            store.workspaceSections(hosts: [host], agents: [saved], savedStructures: [host.id: structure]))

        #expect(cards.map(\.id) == [sid(host, "wY")])
        let card = try #require(cards.first)
        #expect(card.isRepository)
        #expect(card.primary.checkout == main.repositoryCheckout)
        #expect(rowShape(card) == ["header", "alone p1"])
        let liveCard = try #require(
            ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: [main, live])).first)
        #expect(liveCard.id == card.id)
        #expect(liveCard.nested.map(\.id) == card.nested.map(\.id))
        // A search lists only matches and so no worktree without one.
        let searched = ConsoleWorkspaceCard.cards(store.workspaceSections(
            hosts: [host], agents: [saved], savedStructures: [host.id: structure], searchQuery: "Heeler"))
        #expect(searched.map(rowShape) == [["alone p1"]])
        // Without a structure the entry is a Workspace of its own.
        let unplaced = ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: [saved]))
        #expect(unplaced.map(rowShape) == [["alone p1"]])
        #expect(unplaced.first?.primary.checkout == nil)
    }

    @Test func rowsInACardLeaveTheWorkspaceHostAndCheckoutDirectoryToIt() {
        let host = Host.fixture()
        let atCheckout = checkoutAgent(
            host: host, paneID: "p1", status: .idle, workspaceID: "w1", label: "nest", repo: "heeler", linked: true)
        #expect(ConsoleWorkspaceCard.hiddenTokens(for: atCheckout, checkoutPath: atCheckout.checkoutPath, showsHost: false) == [.workspace, .host])
        #expect(ConsoleWorkspaceCard.hiddenTokens(for: atCheckout, checkoutPath: atCheckout.checkoutPath, showsHost: true) == [.workspace])
        let inCheckout = ConsoleAgent(
            hostID: host.id, hostName: host.displayName,
            agent: Agent(
                terminalID: "term_p2", kind: "claude", title: "Task", status: .idle,
                workspaceID: "w1", tabID: "w1:t1", paneID: "p2", cwd: "/wt/nest", revision: 1),
            workspaceLabel: "nest", repositoryCheckout: atCheckout.repositoryCheckout)
        #expect(ConsoleWorkspaceCard.hiddenTokens(for: inCheckout, checkoutPath: inCheckout.checkoutPath, showsHost: true) == [.workspace, .directory, .path])

        let layout = AgentRowLayout(rows: [
            [.init(.workspace), .init(.host)], [.init(.agent)], [.init(.directory), .init(.path)],
        ])
        let card = AgentCardPresentation(
            agent: inCheckout, layout: layout,
            hiding: ConsoleWorkspaceCard.hiddenTokens(for: inCheckout, checkoutPath: inCheckout.checkoutPath, showsHost: false))
        #expect(card.headline == inCheckout.agent.displayName)
        #expect(card.additionalRows.isEmpty)
    }

    @Test func checkoutTitlesNameTheMainCheckoutByBranchAndAWorktreeByWorkspace() {
        typealias Title = ConsoleCheckoutTitle
        let main = Title.Role.mainCheckout
        let worktree = Title.Role.worktree
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: .named("release/1.4"))
            == Title(title: "release/1.4", role: main))
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: .detached)
            == Title(title: "Heeler", detail: "detached", role: main))
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: nil)
            == Title(title: "Heeler", isPending: true, role: main))
        #expect(Title(label: "nest", isMainCheckout: false, branch: .named("feat/nest"))
            == Title(title: "nest", detail: "feat/nest", role: worktree))
        #expect(Title(label: "fix-inset", isMainCheckout: false, branch: .named("fix-inset"))
            == Title(title: "fix-inset", role: worktree))
        #expect(Title(label: "ipad", isMainCheckout: false, branch: .detached)
            == Title(title: "ipad", detail: "detached", role: worktree))
        #expect(Title(label: "ipad", isMainCheckout: false, branch: nil) == Title(title: "ipad", role: worktree))
    }

    @Test func checkoutTitlesTellVoiceOverWhatTheIconShows() {
        typealias Title = ConsoleCheckoutTitle
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: .named("main")).accessibilityLabel
            == "Branch main")
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: .detached).accessibilityLabel
            == "Heeler, detached")
        #expect(Title(label: "Heeler", isMainCheckout: true, branch: nil).accessibilityLabel == "Heeler")
        #expect(Title(label: "nest", isMainCheckout: false, branch: .named("feat/nest")).accessibilityLabel
            == "nest, worktree, branch feat/nest")
        #expect(Title(label: "nest", isMainCheckout: false, branch: .named("nest")).accessibilityLabel
            == "nest, worktree")
        #expect(Title(label: "ipad", isMainCheckout: false, branch: .detached).accessibilityLabel
            == "ipad, worktree, detached")
        #expect(Title(title: "Docs").accessibilityLabel == "Docs")
    }

    @Test func aCheckoutTakesTheBranchOnlyFromAReadOfThatCheckout() {
        func read(_ path: String, _ branch: CheckoutHead.Branch) -> CheckoutChanges {
            CheckoutChanges(
                checkout: CheckoutLocation(
                    topLevel: Data(path.utf8), isLinkedWorktree: false, displayPath: path),
                head: CheckoutHead(branch: branch, commit: nil, latestCommit: nil),
                files: [])
        }
        let reads = [read("/src/other", .named("elsewhere")), read("/src/heeler", .named("main"))]
        #expect(ConsoleCheckoutTitle.branch(at: "/src/heeler", in: reads) == .named("main"))
        #expect(ConsoleCheckoutTitle.branch(at: "/src/missing", in: reads) == nil)
        #expect(ConsoleCheckoutTitle.branch(at: nil, in: reads) == nil)
    }

    @Test func workspaceGroupsReprojectNamesStatusesMembershipAndMissingLabels() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let store = ConsoleListPresentationStore(defaults: defaults)
        let original = consoleAgent(host: host, paneID: "p1", status: .working)
        #expect(store.workspaceSections(hosts: [host], agents: [original]).first?.title == "w1")
        let updated = consoleAgent(host: host, paneID: "p1", status: .done, label: "Website")
        let added = consoleAgent(host: host, paneID: "p2", status: .blocked, label: "Website")
        let groups = store.workspaceSections(hosts: [host], agents: [added, updated])
        #expect(groups.first?.title == "Website")
        #expect(groups.first?.statusCounts == .init(blocked: 1, done: 1))
        #expect(groups.first?.agents.map(\.id) == [added.id, updated.id])
        #expect(store.workspaceSections(hosts: [host], agents: []).isEmpty)
        let unnamed = consoleAgent(host: host, paneID: "p3", status: .idle, workspaceID: "", label: " \n")
        #expect(store.workspaceSections(hosts: [host], agents: [unnamed]).first?.title == "Unknown Workspace")
    }

    @Test func presentationModeDefaultsToFlatAndPersists() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.mode == .flat)

        store.select(.grouped)
        #expect(ConsoleListPresentationStore(defaults: defaults).mode == .grouped)

        store.select(.flat)
        #expect(ConsoleListPresentationStore(defaults: defaults).mode == .flat)
    }

    @Test func collapsedStatePersistsAndIsIsolatedPerHost() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let hostA = Host.fixture(name: "alpha", address: "alpha.example")
        let hostB = Host.fixture(name: "beta", address: "beta.example")

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.setCollapsed(true, for: hostA.id)

        let reloaded = ConsoleListPresentationStore(defaults: defaults)
        #expect(reloaded.isCollapsed([hostA.id]))
        #expect(!reloaded.isCollapsed([hostB.id]))

        reloaded.toggleCollapsed([hostB.id])
        reloaded.toggleCollapsed([hostA.id])
        let reloadedAgain = ConsoleListPresentationStore(defaults: defaults)
        #expect(!reloadedAgain.isCollapsed([hostA.id]))
        #expect(reloadedAgain.isCollapsed([hostB.id]))
    }

    @Test func sectionsFollowCatalogOrderAndFilterToSelectedHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let first = Host.fixture(name: "zeta", address: "zeta.example")
        let second = Host.fixture(name: "alpha", address: "alpha.example")
        let third = Host.fixture(name: "beta", address: "beta.example")
        let hosts = [first, second, third]
        let agents = [
            consoleAgent(host: third, paneID: "p3", status: .working),
            consoleAgent(host: second, paneID: "p2", status: .working),
            consoleAgent(host: first, paneID: "p1", status: .done),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)

        let all = store.sections(hosts: hosts, agents: agents)
        #expect(all.map(\.hostID) == [first.id, second.id, third.id])

        let filtered = store.sections(
            hosts: hosts, agents: agents, filteredHostIDs: [second.id])
        #expect(filtered.map(\.hostID) == [second.id])

        let missing = store.sections(
            hosts: hosts, agents: agents, filteredHostIDs: [UUID()])
        #expect(missing.isEmpty)

        let selected: Set<Host.ID> = [third.id, first.id]
        #expect(store.sections(hosts: hosts, agents: agents, filteredHostIDs: selected)
            .map(\.hostID) == [first.id, third.id])
        #expect(store.workspaceSections(hosts: hosts, agents: agents, filteredHostIDs: selected)
            .map(\.id.hostID) == [first.id, third.id])
        store.toggleStatusFilter(.working)
        #expect(store.sections(hosts: hosts, agents: agents, filteredHostIDs: selected)
            .flatMap(\.agents).map(\.id) == [agents[0].id])
        #expect(store.workspaceSections(hosts: hosts, agents: agents, filteredHostIDs: selected)
            .flatMap(\.agents).map(\.id) == [agents[0].id])
    }

    @Test func sectionsPreserveTheSuppliedAgentOrderWithinEachHost() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let hostA = Host.fixture(name: "alpha", address: "alpha.example")
        let hostB = Host.fixture(name: "beta", address: "beta.example")
        let aIdle = consoleAgent(host: hostA, paneID: "opaque-A", status: .idle)
        let bBlocked = consoleAgent(host: hostB, paneID: "%opaque-B", status: .blocked)
        let aDone = consoleAgent(host: hostA, paneID: "opaque-C", status: .done)
        let bWorking = consoleAgent(host: hostB, paneID: "opaque-D", status: .working)
        let store = ConsoleListPresentationStore(defaults: defaults)

        let sections = store.sections(
            hosts: [hostA, hostB],
            agents: [aIdle, bBlocked, aDone, bWorking])

        #expect(sections[0].agents.map(\.agent.paneID) == ["opaque-A", "opaque-C"])
        #expect(sections[1].agents.map(\.agent.paneID) == ["%opaque-B", "opaque-D"])
    }

    @Test func changedInputsReprojectMembershipAndReadiness() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture(name: "studio")
        let working = consoleAgent(host: host, paneID: "pane-1", status: .working)
        let done = consoleAgent(host: host, paneID: "pane-2", status: .done)
        let store = ConsoleListPresentationStore(defaults: defaults)

        let loading = store.sections(
            hosts: [host],
            agents: [working],
            hostStatuses: [host.id: .connected],
            hostsAwaitingSnapshot: [host.id])
        #expect(loading[0].agents.map(\.id) == [working.id])
        #expect(loading[0].servers.first?.isAwaitingSnapshot == true)
        #expect(loading[0].issues.first?.message == "Loading Agents from studio…")

        let refreshed = store.sections(
            hosts: [host],
            agents: [done],
            hostStatuses: [host.id: .connected])
        #expect(refreshed[0].agents.map(\.id) == [done.id])
        #expect(refreshed[0].servers.first?.isAwaitingSnapshot == false)
        #expect(refreshed[0].issues.isEmpty)
    }

    @Test func emptyAndDisconnectedHostsRemainSections() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let empty = Host.fixture(name: "empty", address: "empty.example")
        let disconnected = Host.fixture(name: "offline", address: "offline.example")
        let failure = TransportError.sshUnreachable(detail: "connection refused")
        let store = ConsoleListPresentationStore(defaults: defaults)

        let sections = store.sections(
            hosts: [empty, disconnected],
            agents: [],
            hostStatuses: [
                empty.id: .connected,
                disconnected.id: .failed(failure),
            ])

        #expect(sections.count == 2)
        #expect(sections[0].agents.isEmpty)
        #expect(sections[1].agents.isEmpty)
        #expect(sections[0].servers.first?.connectionStatus == .connected)
        #expect(sections[0].issues.isEmpty)
        #expect(sections[1].servers.first?.connectionStatus == .failed(failure))
        #expect(sections[1].issues.first?.hostID == disconnected.id)
    }

    @Test func statusCountsMatchLiveActivityStatusesEvenWhenCollapsed() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let agents = [
            consoleAgent(host: host, paneID: "blocked", status: .blocked),
            consoleAgent(host: host, paneID: "done", status: .done),
            consoleAgent(host: host, paneID: "working", status: .working),
            consoleAgent(host: host, paneID: "idle", status: .idle),
            consoleAgent(
                host: host, paneID: "unknown", status: AgentStatus(rawValue: "future")),
        ]
        let store = ConsoleListPresentationStore(defaults: defaults)
        store.setCollapsed(true, for: host.id)

        let section = try #require(store.sections(hosts: [host], agents: agents).first)
        #expect(section.isCollapsed)
        #expect(section.statusCounts == .init(blocked: 1, working: 1, done: 1))
        #expect(section.statusCounts.items.map(\.status) == [.blocked, .working, .done])
    }

    @Test func scrollOrderFreezeHoldsRowAndWorkspaceCardPositionsWhileUpdatingStatusesInPlace() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture(name: "Perf Studio")
        let store = ConsoleListPresentationStore(defaults: defaults)

        let initial = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "w1", label: "ws-01", repo: "r1"),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "w2", label: "ws-02", repo: "r2"),
            checkoutAgent(host: host, paneID: "p3", status: .idle, workspaceID: "w3", label: "ws-03", repo: "r3"),
        ].consoleSorted()
        #expect(store.orderedAgents(initial).map(\.agent.paneID) == ["p1", "p2", "p3"])
        #expect(store.workspaceSections(hosts: [host], agents: initial).map(\.id.workspaceID)
            == ["w1", "w2", "w3"])

        // Initial collapsing search-drawer tuck (<= 64pt without user touch) keeps top live.
        store.updateScrollOffsetFromTop(52)
        #expect(!store.isOrderFrozen)

        // User scrolls mid-list and rests (like A.hold at +156pt).
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)

        // Status churn flips p3 -> blocked and p1 -> idle; canonical sort puts p3 first,
        // while a new Agent p4 joins and p2 stays idle.
        let churned = [
            checkoutAgent(host: host, paneID: "p1", status: .idle, workspaceID: "w1", label: "ws-01", repo: "r1"),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "w2", label: "ws-02", repo: "r2"),
            checkoutAgent(host: host, paneID: "p3", status: .blocked, workspaceID: "w3", label: "ws-03", repo: "r3"),
            checkoutAgent(host: host, paneID: "p4", status: .working, workspaceID: "w4", label: "ws-04", repo: "r4"),
        ].consoleSorted()
        #expect(churned.map(\.agent.paneID) == ["p3", "p4", "p1", "p2"])

        // Frozen mid-list: existing rows keep exact visual slots, new p4 appends, and
        // every row's live status updates in place.
        let frozenFlat = store.orderedAgents(churned)
        #expect(frozenFlat.map(\.agent.paneID) == ["p1", "p2", "p3", "p4"])
        #expect(frozenFlat.map(\.agent.status) == [.idle, .idle, .blocked, .working])

        let frozenGrouped = store.sections(hosts: [host], agents: churned)
        #expect(frozenGrouped.first?.agents.map(\.agent.paneID) == ["p1", "p2", "p3", "p4"])
        #expect(frozenGrouped.first?.statusCounts == .init(blocked: 1, working: 1))

        let frozenWorkspaces = store.workspaceSections(hosts: [host], agents: churned)
        #expect(frozenWorkspaces.map(\.id.workspaceID) == ["w1", "w2", "w3", "w4"])
        #expect(frozenWorkspaces[2].statusCounts == .init(blocked: 1))

        // Returning to Row 1 on iPhone with the 52pt search drawer still tucked
        // unfreezes once scrolling settles and flushes canonical priority order.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(52)
        #expect(store.isOrderFrozen)
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
        #expect(store.orderedAgents(churned).map(\.agent.paneID) == ["p3", "p4", "p1", "p2"])
        #expect(store.workspaceSections(hosts: [host], agents: churned).map(\.id.workspaceID)
            == ["w3", "w4", "w1", "w2"])
    }

    @Test func barelyOverflowingListFreezesAtBottomWithoutFreezingLaunchTuckAndUnfreezesAtRowOne() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture(name: "Perf Studio")
        let store = ConsoleListPresentationStore(defaults: defaults)

        let initial = [
            checkoutAgent(host: host, paneID: "p1", status: .working, workspaceID: "w1", label: "ws-01", repo: "r1"),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "w2", label: "ws-02", repo: "r2"),
            checkoutAgent(host: host, paneID: "p3", status: .idle, workspaceID: "w3", label: "ws-03", repo: "r3"),
        ].consoleSorted()
        #expect(store.orderedAgents(initial).map(\.agent.paneID) == ["p1", "p2", "p3"])

        // Programmatic launch search-drawer tuck (~52pt on a 54pt-overflowing 12-row list)
        // must never freeze Row 1 before the user scrolls.
        store.setScrollActive(true, userInitiated: false)
        store.updateScrollPosition(.init(offsetFromTop: 52, maxOffsetFromTop: 54))
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)

        // Non-overflowing list (maxOffset <= 4pt) stays live after rubber-band release.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollPosition(.init(offsetFromTop: 2, maxOffsetFromTop: 2))
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)

        // Barely-overflowing 12-row Flat list (maxOffset ~54pt <= 64pt) scrolled to bottom
        // by the user freezes order at rest.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollPosition(.init(offsetFromTop: 54, maxOffsetFromTop: 54))
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)

        let churned = [
            checkoutAgent(host: host, paneID: "p1", status: .idle, workspaceID: "w1", label: "ws-01", repo: "r1"),
            checkoutAgent(host: host, paneID: "p2", status: .idle, workspaceID: "w2", label: "ws-02", repo: "r2"),
            checkoutAgent(host: host, paneID: "p3", status: .blocked, workspaceID: "w3", label: "ws-03", repo: "r3"),
        ].consoleSorted()
        #expect(store.orderedAgents(churned).map(\.agent.paneID) == ["p1", "p2", "p3"])

        // Spawning rows below a resting frozen viewport (growing maxOffset without scrolling)
        // keeps order frozen until the user scrolls back to Row 1.
        store.updateScrollPosition(.init(offsetFromTop: 54, maxOffsetFromTop: 106))
        #expect(store.isOrderFrozen)

        // Returning to Row 1 (0pt on the 12-row list) unfreezes and flushes canonical priority.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollPosition(.init(offsetFromTop: 0, maxOffsetFromTop: 54))
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
        #expect(store.orderedAgents(churned).map(\.agent.paneID) == ["p3", "p1", "p2"])

        // Even a tiny 14pt overflow freezes at bottom and unfreezes at 52pt when maxOffset grows
        // and the user actively scrolls back to tucked Row 1.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollPosition(.init(offsetFromTop: 14, maxOffsetFromTop: 14))
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollPosition(.init(offsetFromTop: 52, maxOffsetFromTop: 200))
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
    }

    @Test func filteredAgentSlicesAndSwitcherItemsMemoizeRepeatedIntraFrameReadsAndInvalidateOnChanges() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture(name: "iPad WAN Studio")
        let snapshot = SessionSnapshot.fixture(
            agents: [
                .fixture(paneID: "p1", status: .working, workspaceID: "w1"),
                .fixture(paneID: "p2", status: .blocked, workspaceID: "w2"),
                .fixture(paneID: "p3", status: .idle, workspaceID: "w1"),
            ],
            workspaces: [
                .fixture(workspaceID: "w1", label: "repo-alpha"),
                .fixture(workspaceID: "w2", label: "repo-beta"),
            ])
        let transport = ScriptedTransport(snapshot: snapshot)
        let pins = PinnedAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            pins: pins, rowLayouts: AgentRowLayoutStore(defaults: defaults)
        ) { _, subscriptions in
            EventsSession(subscriptions: subscriptions, connect: { transport }, keepalive: nil)
        }
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()
        for _ in 0..<200 where console.chatDisplayAgents.count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(console.chatDisplayAgents.count == 3)

        let presentation = ConsoleListPresentationStore(defaults: defaults)
        let slice1 = presentation.filteredAgentSlice(in: console, searchQuery: "")
        let slice2 = presentation.filteredAgentSlice(in: console, searchQuery: "")
        #expect(slice1 == slice2)
        #expect(slice1.filteredIDs.count == 3)

        let sections1 = presentation.sectionsWithVisibleIDs(hosts: [host], console: console)
        let sections2 = presentation.sectionsWithVisibleIDs(hosts: [host], console: console)
        #expect(sections1.sections == sections2.sections)
        #expect(sections1.visibleAgentIDs == slice1.filteredIDs)

        let cards1 = presentation.workspaceCardsWithVisibleIDs(hosts: [host], console: console)
        let cards2 = presentation.workspaceCardsWithVisibleIDs(hosts: [host], console: console)
        #expect(cards1.cards == cards2.cards)
        #expect(cards1.visibleAgentIDs.count == 3)

        // Status filter invalidates the memoized slice and narrows results immediately.
        presentation.toggleStatusFilter(.blocked)
        let narrowed = presentation.filteredAgentSlice(in: console, searchQuery: "")
        #expect(narrowed.filtered.map(\.agent.paneID) == ["p2"])
        #expect(narrowed.searched.count == 3)

        // Switcher items memoize identical inputs and update chip status/pin in place.
        let agents = console.chatDisplayAgents
        var layoutReads = 0
        let items1 = TerminalAgentSwitcherItem.items(for: agents, pins: pins) { _ in
            layoutReads += 1
            return .heelerDefault
        }
        let readsAfterFirst = layoutReads
        let items2 = TerminalAgentSwitcherItem.items(for: agents, pins: pins) { _ in
            layoutReads += 1
            return .heelerDefault
        }
        #expect(items1 == items2)
        #expect(layoutReads == readsAfterFirst + 1)

        pins.togglePin(hostID: host.id, paneID: "p3")
        let itemsAfterPin = TerminalAgentSwitcherItem.items(for: agents, pins: pins) { _ in .heelerDefault }
        #expect(itemsAfterPin.first(where: { $0.id.paneID == "p3" })?.isPinned == true)

        // Pure switcher update diffing skips identical scheduled updates and isolates
        // status-only / pin-only chip patches without touching title/qualifier layout.
        #expect(
            TerminalAgentSwitcherUpdateDiff.shouldSkipScheduledUpdate(
                hasChips: true,
                hasPendingUpdate: false,
                currentItems: items1,
                currentSelectedID: items1.first?.id,
                nextItems: items1,
                nextSelectedID: items1.first?.id))
        #expect(
            !TerminalAgentSwitcherUpdateDiff.shouldSkipScheduledUpdate(
                hasChips: true,
                hasPendingUpdate: false,
                currentItems: items1,
                currentSelectedID: items1.first?.id,
                nextItems: itemsAfterPin,
                nextSelectedID: itemsAfterPin.first?.id))

        let p3Before = try #require(items1.first(where: { $0.id.paneID == "p3" }))
        let p3Pinned = try #require(itemsAfterPin.first(where: { $0.id.paneID == "p3" }))
        #expect(
            TerminalAgentSwitcherUpdateDiff.chipPatch(
                from: p3Before, previousSelected: false, to: p3Before, selected: false) == nil)
        let pinPatch = try #require(
            TerminalAgentSwitcherUpdateDiff.chipPatch(
                from: p3Before, previousSelected: false, to: p3Pinned, selected: false))
        #expect(pinPatch.updatesPin)
        #expect(!pinPatch.updatesTitle)
        #expect(!pinPatch.updatesQualifier)
        #expect(!pinPatch.updatesStatus)
        #expect(pinPatch.updatesAccessibilityValue)
        #expect(!pinPatch.updatesAccessibilityLabel)
    }

    @Test func workspaceAndAgentRowKeysIsolateSiblingAndWireRevisionChanges() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }
        let host = Host.fixture()
        let store = ConsoleListPresentationStore(defaults: defaults)

        let a1 = ConsoleAgent(
            hostID: host.id, hostName: host.hostName,
            agent: Agent(
                terminalID: "t1", kind: "claude", title: "Audit list", status: .working,
                workspaceID: "w1", tabID: "w1:t1", paneID: "p1", cwd: "/repo", revision: 1),
            workspaceLabel: "Heeler", repositoryCheckout: nil)
        var a1RevisionBump = a1
        a1RevisionBump.agent = Agent(
            terminalID: "t1", kind: "claude", title: "Audit list", status: .working,
            workspaceID: "w1", tabID: "w1:t1", paneID: "p1", cwd: "/repo", revision: 99,
            stateChangeSeq: 42)
        let a2 = ConsoleAgent(
            hostID: host.id, hostName: host.hostName,
            agent: Agent(
                terminalID: "t2", kind: "codex", title: "Fix chat", status: .idle,
                workspaceID: "w1", tabID: "w1:t2", paneID: "p2", cwd: "/repo", revision: 1),
            workspaceLabel: "Heeler", repositoryCheckout: nil)
        var a2Blocked = a2
        a2Blocked.agent = Agent(
            terminalID: "t2", kind: "codex", title: "Fix chat", status: .blocked,
            workspaceID: "w1", tabID: "w1:t2", paneID: "p2", cwd: "/repo", revision: 2)

        // Wire revision / stateChangeSeq bumps alone keep flat/grouped row keys equal.
        #expect(ConsoleAgentRowKey.makeForTesting(a1) == ConsoleAgentRowKey.makeForTesting(a1RevisionBump))
        #expect(ConsoleAgentRowKey.makeForTesting(a2) != ConsoleAgentRowKey.makeForTesting(a2Blocked))

        // Updating sibling a2 inside a multi-agent Workspace card leaves a1's row key equal.
        let cardBefore = try #require(
            ConsoleWorkspaceCard.cards(store.workspaceSections(hosts: [host], agents: [a1, a2])).first)
        let cardAfter = try #require(
            ConsoleWorkspaceCard.cards(
                store.workspaceSections(hosts: [host], agents: [a1RevisionBump, a2Blocked])
            ).first)
        let keysBefore = ConsoleWorkspaceRowKey.makeAgentKeysForTesting(in: cardBefore)
        let keysAfter = ConsoleWorkspaceRowKey.makeAgentKeysForTesting(in: cardAfter)
        #expect(keysBefore[a1.id] == keysAfter[a1.id])
        #expect(keysBefore[a2.id] != keysAfter[a2.id])

        // The unread dot rides on the workspace agent row's key too.
        var unreadKey = try #require(keysBefore[a1.id])
        unreadKey.isUnread = true
        #expect(unreadKey != keysBefore[a1.id])
    }

    private struct RecentActivityTestHarness {
        let host = Host(address: "sort-stability-mac", username: "dev", serverKind: .cmux)
        let link = RecordingCmuxTransport()
        let pins: PinnedAgentsStore
        let console: ConsoleStore
        let w1 = UUID().uuidString
        let w2 = UUID().uuidString
        let w3 = UUID().uuidString
        let w4 = UUID().uuidString
        let p1 = UUID().uuidString
        let p2 = UUID().uuidString
        let p3 = UUID().uuidString
        let p4 = UUID().uuidString
        let now = 1_800_000_000_000

        @MainActor
        init(defaults: UserDefaults) {
            let link = self.link
            let pins = PinnedAgentsStore(defaults: defaults)
            self.pins = pins
            console = ConsoleStore(
                prefetchesProcessBoundChats: false,
                pins: pins,
                rowLayouts: AgentRowLayoutStore(defaults: defaults),
                connectCmux: { _, _ in link },
                switcherDefaults: defaults)
        }

        func emitInventory(
            p1AgeMin: Int = 1, p1State: String = "working", p1Title: String = "Charlie",
            p2AgeMin: Int = 5, p2State: String = "idle", p2Title: String = "Bravo",
            p3AgeMin: Int = 10, p3State: String = "idle", p3Title: String = "Alpha",
            includeP4: Bool = false
        ) throws {
            var workspaces: [[String: Any]] = [
                [
                    "id": w1, "title": "ws-charlie",
                    "terminals": [[
                        "id": p1, "title": p1Title, "agent_source": "claude",
                        "agent_state": p1State, "foreground_pid": 101,
                        "summary": ["k": "said", "at": now - p1AgeMin * 60_000, "text": p1Title],
                    ]],
                ],
                [
                    "id": w2, "title": "ws-bravo",
                    "terminals": [[
                        "id": p2, "title": p2Title, "agent_source": "codex",
                        "agent_state": p2State, "foreground_pid": 102,
                        "summary": ["k": "said", "at": now - p2AgeMin * 60_000, "text": p2Title],
                    ]],
                ],
                [
                    "id": w3, "title": "ws-alpha",
                    "terminals": [[
                        "id": p3, "title": p3Title, "agent_source": "omp",
                        "agent_state": p3State, "foreground_pid": 103,
                        "summary": ["k": "said", "at": now - p3AgeMin * 60_000, "text": p3Title],
                    ]],
                ],
            ]
            if includeP4 {
                workspaces.append([
                    "id": w4, "title": "ws-delta",
                    "terminals": [[
                        "id": p4, "title": "Delta", "agent_source": "claude",
                        "agent_state": "working", "foreground_pid": 104,
                        "summary": ["k": "said", "at": now - 10_000, "text": "Delta"],
                    ]],
                ])
            }
            let data = try JSONSerialization.data(withJSONObject: ["workspaces": workspaces, "groups": []])
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        }

        @MainActor
        func waitUntil(
            _ expectedOrder: [String],
            statusOf paneID: String? = nil,
            expectedStatus: AgentStatus? = nil,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while clock.now < deadline {
                let ids = console.switcherAgents.map(\.id.paneID)
                let statusMatches: Bool =
                    if let paneID, let expectedStatus {
                        console.switcherAgents.first(where: { $0.id.paneID == paneID })?.agent.status == expectedStatus
                    } else {
                        true
                    }
                if ids == expectedOrder && statusMatches { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record(
                "Timed out waiting for switcherAgents=\(expectedOrder), got \(console.switcherAgents.map(\.id.paneID))",
                sourceLocation: sourceLocation)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func recentActivityFreezesMidListUpdatesInPlaceAndFlushesOnReturnToTopAcrossAllModes() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        #expect(console.switcherOrder == .recentActivity)

        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let flatStore = ConsoleListPresentationStore(defaults: defaults)
        let groupedStore = ConsoleListPresentationStore(defaults: defaults)
        let workspaceStore = ConsoleListPresentationStore(defaults: defaults)

        #expect(flatStore.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console).visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console).cards.map(\.id.workspaceID) == [harness.w1, harness.w2, harness.w3])

        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(!store.isScrollActive)
            #expect(store.isScrolledFromTop)
            #expect(store.isOrderFrozen)
        }

        try harness.emitInventory(
            p1AgeMin: 20, p1State: "idle", p1Title: "Charlie Updated",
            p2AgeMin: 30, p2State: "idle", p2Title: "Bravo",
            p3AgeMin: 1, p3State: "blocked", p3Title: "Alpha Needs Input",
            includeP4: true)
        try await harness.waitUntil([harness.p4, harness.p3, harness.p1, harness.p2], statusOf: harness.p3, expectedStatus: .blocked)

        let frozenFlat = flatStore.filteredAgentSlice(in: console).filtered
        #expect(frozenFlat.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3, harness.p4])
        #expect(frozenFlat.map(\.agent.status) == [.idle, .idle, .blocked, .working])
        #expect(frozenFlat[0].agent.title == "Charlie Updated")
        #expect(frozenFlat[2].agent.title == "Alpha Needs Input")

        let frozenGrouped = groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console)
        #expect(frozenGrouped.visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3, harness.p4])
        #expect(frozenGrouped.sections.first?.agents.map(\.agent.status) == [.idle, .idle, .blocked, .working])
        #expect(frozenGrouped.sections.first?.statusCounts == .init(blocked: 1, working: 1))

        let frozenWorkspaces = workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console)
        #expect(frozenWorkspaces.cards.map(\.id.workspaceID) == [harness.w1, harness.w2, harness.w3, harness.w4])
        #expect(frozenWorkspaces.visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3, harness.p4])
        #expect(frozenWorkspaces.cards[2].primary.agents.first?.agent.status == .blocked)
        #expect(frozenWorkspaces.cards[2].primary.agents.first?.agent.title == "Alpha Needs Input")

        var flatFlushInvalidations = 0
        withObservationTracking {
            _ = flatStore.filteredAgentSlice(in: console)
        } onChange: {
            MainActor.assumeIsolated { flatFlushInvalidations += 1 }
        }
        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(0)
            #expect(store.isOrderFrozen)
            store.setScrollActive(false)
            #expect(!store.isOrderFrozen)
        }
        #expect(flatFlushInvalidations == 1)

        #expect(flatStore.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p4, harness.p3, harness.p1, harness.p2])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console).visibleAgentIDs.map(\.paneID) == [harness.p4, harness.p3, harness.p1, harness.p2])
        let flushedWorkspaces = workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console)
        #expect(flushedWorkspaces.cards.map(\.id.workspaceID) == [harness.w4, harness.w3, harness.w1, harness.w2])
        #expect(flushedWorkspaces.visibleAgentIDs.map(\.paneID) == [harness.p4, harness.p3, harness.p1, harness.p2])

        var idleInvalidations = 0
        withObservationTracking {
            _ = flatStore.filteredAgentSlice(in: console)
        } onChange: {
            MainActor.assumeIsolated { idleInvalidations += 1 }
        }
        flatStore.setScrollActive(true, userInitiated: true)
        flatStore.updateScrollOffsetFromTop(156)
        flatStore.setScrollActive(false)
        #expect(flatStore.isOrderFrozen)
        _ = flatStore.filteredAgentSlice(in: console)
        flatStore.setScrollActive(true, userInitiated: true)
        flatStore.updateScrollOffsetFromTop(0)
        flatStore.setScrollActive(false)
        #expect(!flatStore.isOrderFrozen)
        #expect(idleInvalidations == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func explicitSortOrderSwitchAppliesImmediatelyWhileScrolledMidListAcrossAllModes() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        #expect(console.switcherOrder == .recentActivity)

        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let flatStore = ConsoleListPresentationStore(defaults: defaults)
        let groupedStore = ConsoleListPresentationStore(defaults: defaults)
        let workspaceStore = ConsoleListPresentationStore(defaults: defaults)

        #expect(flatStore.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console).visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console).cards.map(\.id.workspaceID) == [harness.w1, harness.w2, harness.w3])

        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(store.isOrderFrozen)
        }

        console.setSwitcherOrder(.name)
        try await harness.waitUntil([harness.p3, harness.p2, harness.p1])

        #expect(flatStore.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p3, harness.p2, harness.p1])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console).visibleAgentIDs.map(\.paneID) == [harness.p3, harness.p2, harness.p1])
        let namedWorkspaces = workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console)
        #expect(namedWorkspaces.cards.map(\.id.workspaceID) == [harness.w3, harness.w2, harness.w1])
        #expect(namedWorkspaces.visibleAgentIDs.map(\.paneID) == [harness.p3, harness.p2, harness.p1])

        try harness.emitInventory(p1Title: "Aardvark", p2Title: "Bravo", p3Title: "Zebra")
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])
        #expect(flatStore.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p3, harness.p2, harness.p1])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console).visibleAgentIDs.map(\.paneID) == [harness.p3, harness.p2, harness.p1])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console).cards.map(\.id.workspaceID) == [harness.w3, harness.w2, harness.w1])
    }

    @Test(.timeLimit(.minutes(1)))
    func secondHostJoiningMidListDoesNotClearFrozenRanksWhileExplicitPinEditDoes() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostA = Host(id: UUID(), name: "Studio A", address: "studio-a.local", username: "dev", serverKind: .cmux)
        let hostB = Host(id: UUID(), name: "Studio B", address: "studio-b.local", username: "dev", serverKind: .cmux)
        let linkA = RecordingCmuxTransport()
        let linkB = RecordingCmuxTransport()
        let pins = PinnedAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            prefetchesProcessBoundChats: false,
            pins: pins,
            rowLayouts: AgentRowLayoutStore(defaults: defaults),
            connectCmux: { host, _ in host.id == hostA.id ? linkA : linkB },
            switcherDefaults: defaults)
        #expect(console.switcherOrder == .recentActivity)

        let wA1 = UUID().uuidString
        let wA2 = UUID().uuidString
        let wA3 = UUID().uuidString
        let wB1 = UUID().uuidString
        let p1 = UUID().uuidString
        let p2 = UUID().uuidString
        let p3 = UUID().uuidString
        let pX = UUID().uuidString
        let now = 1_800_000_000_000

        func emit(_ link: RecordingCmuxTransport, workspaces: [[String: Any]]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["workspaces": workspaces, "groups": []])
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        }

        func emitHostA(p1AgeMin: Int, p2AgeMin: Int, p3AgeMin: Int) throws {
            try emit(linkA, workspaces: [
                ["id": wA1, "title": "ws-a1", "terminals": [[
                    "id": p1, "title": "One", "agent_source": "claude", "agent_state": "working",
                    "foreground_pid": 301, "summary": ["k": "said", "at": now - p1AgeMin * 60_000, "text": "One"],
                ]]],
                ["id": wA2, "title": "ws-a2", "terminals": [[
                    "id": p2, "title": "Two", "agent_source": "codex", "agent_state": "idle",
                    "foreground_pid": 302, "summary": ["k": "said", "at": now - p2AgeMin * 60_000, "text": "Two"],
                ]]],
                ["id": wA3, "title": "ws-a3", "terminals": [[
                    "id": p3, "title": "Three", "agent_source": "omp", "agent_state": "idle",
                    "foreground_pid": 303, "summary": ["k": "said", "at": now - p3AgeMin * 60_000, "text": "Three"],
                ]]],
            ])
        }

        func waitUntil(_ expected: [String]) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while clock.now < deadline {
                if console.switcherAgents.map(\.id.paneID) == expected { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for \(expected), got \(console.switcherAgents.map(\.id.paneID))")
        }

        console.setHosts([hostA, hostB])
        defer { console.setHosts([]) }
        linkA.eventsPipe.continuation.yield(.connected(generation: 1, socket: "a.sock"))
        linkB.eventsPipe.continuation.yield(.connected(generation: 1, socket: "b.sock"))
        try emitHostA(p1AgeMin: 1, p2AgeMin: 5, p3AgeMin: 10)
        try emit(linkB, workspaces: [])
        await console.reactivate()
        try await waitUntil([p1, p2, p3])

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [p1, p2, p3])

        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)

        try emitHostA(p1AgeMin: 20, p2AgeMin: 30, p3AgeMin: 2)
        try await waitUntil([p3, p1, p2])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [p1, p2, p3])

        try emit(linkB, workspaces: [[
            "id": wB1, "title": "ws-b1", "terminals": [[
                "id": pX, "title": "Host B Agent", "agent_source": "claude", "agent_state": "working",
                "foreground_pid": 401, "summary": ["k": "said", "at": now - 10_000, "text": "Host B Agent"],
            ]],
        ]])
        try await waitUntil([pX, p3, p1, p2])
        #expect(store.isOrderFrozen)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [p1, p2, p3, pX])

        var flushCount = 0
        withObservationTracking {
            _ = store.filteredAgentSlice(in: console)
        } onChange: {
            MainActor.assumeIsolated { flushCount += 1 }
        }
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(0)
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
        #expect(flushCount == 1)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [pX, p3, p1, p2])

        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)
        console.togglePin(hostID: hostA.id, paneID: p2)
        try await waitUntil([p2, pX, p3, p1])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [p2, pX, p3, p1])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pinAndUnpinInsidePublicationThrottleWindowPublishAndMoveRowImmediately(
        rendersImmediately: Bool
    ) async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)

        try await Task.sleep(for: .milliseconds(400))
        try harness.emitInventory(p1AgeMin: 20, p2AgeMin: 30, p3AgeMin: 1)
        try await harness.waitUntil([harness.p3, harness.p1, harness.p2])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        console.togglePin(hostID: harness.host.id, paneID: harness.p2)
        #expect(console.switcherAgents.map(\.id.paneID) == [harness.p2, harness.p3, harness.p1])
        if rendersImmediately {
            #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p2, harness.p3, harness.p1])
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p2, harness.p3, harness.p1])

        try await Task.sleep(for: .milliseconds(100))
        try harness.emitInventory(p1AgeMin: 1, p2AgeMin: 30, p3AgeMin: 20)
        try await harness.waitUntil([harness.p2, harness.p1, harness.p3])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p2, harness.p3, harness.p1])

        console.togglePin(hostID: harness.host.id, paneID: harness.p2)
        #expect(console.switcherAgents.map(\.id.paneID) == [harness.p1, harness.p3, harness.p2])
        if rendersImmediately {
            #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p3, harness.p2])
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p3, harness.p2])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func unpinningAlreadyNewestRowDoesNotUnfreezeLaterActivity(unpinsWhileMidList: Bool) async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        console.togglePin(hostID: harness.host.id, paneID: harness.p1)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        if unpinsWhileMidList {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(store.isOrderFrozen)
        }

        let revisionBeforeUnpin = console.switcherAgentsRevision
        console.togglePin(hostID: harness.host.id, paneID: harness.p1)
        #expect(console.switcherAgentsRevision == revisionBeforeUnpin)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        if !unpinsWhileMidList {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(store.isOrderFrozen)
        }

        try harness.emitInventory(p1AgeMin: 20, p2AgeMin: 30, p3AgeMin: 1)
        try await harness.waitUntil([harness.p3, harness.p1, harness.p2])
        #expect(store.isOrderFrozen)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        var flushCount = 0
        withObservationTracking {
            _ = store.filteredAgentSlice(in: console)
        } onChange: {
            MainActor.assumeIsolated { flushCount += 1 }
        }
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(0)
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
        #expect(flushCount == 1)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p3, harness.p1, harness.p2])
    }

    @Test(.timeLimit(.minutes(1)))
    func unrelatedHostPinPruneDoesNotClearFrozenRanksWhileExplicitDisplayedPinEditDoes() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        let hostB = Host(id: UUID(), name: "Tmux B", address: "tmux-b.local", username: "dev", serverKind: .tmux)
        harness.pins.togglePin(hostID: hostB.id, paneID: "%9")
        #expect(console.switcherOrder == .recentActivity)

        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let store = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)

        try harness.emitInventory(p1AgeMin: 20, p2AgeMin: 30, p3AgeMin: 1)
        try await harness.waitUntil([harness.p3, harness.p1, harness.p2])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        // Automatic pin prune on unrelated host B (%9 closed leaving %10) bumps pins.revision
        // without changing any displayed agent's pin state: frozen ranks stay intact.
        let revisionBeforePrune = harness.pins.revision
        harness.pins.retainPins(hostID: hostB.id, paneIDs: ["%10"])
        #expect(harness.pins.revision == revisionBeforePrune + 1)
        #expect(store.isOrderFrozen)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])

        var flushCount = 0
        withObservationTracking {
            _ = store.filteredAgentSlice(in: console)
        } onChange: {
            MainActor.assumeIsolated { flushCount += 1 }
        }
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(0)
        store.setScrollActive(false)
        #expect(!store.isOrderFrozen)
        #expect(flushCount == 1)
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p3, harness.p1, harness.p2])

        // Control: explicit pin edit on a displayed agent while scrolled mid-list applies immediately.
        store.setScrollActive(true, userInitiated: true)
        store.updateScrollOffsetFromTop(156)
        store.setScrollActive(false)
        #expect(store.isOrderFrozen)
        console.togglePin(hostID: harness.host.id, paneID: harness.p2)
        try await harness.waitUntil([harness.p2, harness.p3, harness.p1])
        #expect(store.filteredAgentSlice(in: console).filtered.map(\.id.paneID) == [harness.p2, harness.p3, harness.p1])
    }

    @Test(.timeLimit(.minutes(1)))
    func unchangedSearchQueryStaysFrozenAtRestMidListAndFlushesAtTopWhileQueryChangeResets() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let harness = RecentActivityTestHarness(defaults: defaults)
        let console = harness.console
        #expect(console.switcherOrder == .recentActivity)

        console.setHosts([harness.host])
        defer { console.setHosts([]) }
        harness.link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture.sock"))
        try harness.emitInventory()
        await console.reactivate()
        try await harness.waitUntil([harness.p1, harness.p2, harness.p3])

        let flatStore = ConsoleListPresentationStore(defaults: defaults)
        let groupedStore = ConsoleListPresentationStore(defaults: defaults)
        let workspaceStore = ConsoleListPresentationStore(defaults: defaults)

        let query = "ws-"
        #expect(flatStore.filteredAgentSlice(in: console, searchQuery: query).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).cards.map(\.id.workspaceID) == [harness.w1, harness.w2, harness.w3])

        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(!store.isScrollActive)
            #expect(store.isOrderFrozen)
        }

        // Row p3 gets newest activity while resting mid-list with unchanged searchQuery.
        try harness.emitInventory(p1AgeMin: 20, p2AgeMin: 30, p3AgeMin: 1, p3State: "blocked")
        try await harness.waitUntil([harness.p3, harness.p1, harness.p2], statusOf: harness.p3, expectedStatus: .blocked)

        #expect(flatStore.filteredAgentSlice(in: console, searchQuery: query).filtered.map(\.id.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p2, harness.p3])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).cards.map(\.id.workspaceID) == [harness.w1, harness.w2, harness.w3])

        // Returning to top flushes deferred search order in one shot.
        var flushCount = 0
        withObservationTracking {
            _ = flatStore.filteredAgentSlice(in: console, searchQuery: query)
        } onChange: {
            MainActor.assumeIsolated { flushCount += 1 }
        }
        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(0)
            store.setScrollActive(false)
            #expect(!store.isOrderFrozen)
        }
        #expect(flushCount == 1)
        #expect(flatStore.filteredAgentSlice(in: console, searchQuery: query).filtered.map(\.id.paneID) == [harness.p3, harness.p1, harness.p2])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).visibleAgentIDs.map(\.paneID) == [harness.p3, harness.p1, harness.p2])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: query).cards.map(\.id.workspaceID) == [harness.w3, harness.w1, harness.w2])

        // Changing the search query while scrolled mid-list still resets frozen ranks immediately.
        for store in [flatStore, groupedStore, workspaceStore] {
            store.setScrollActive(true, userInitiated: true)
            store.updateScrollOffsetFromTop(156)
            store.setScrollActive(false)
            #expect(store.isOrderFrozen)
        }
        try harness.emitInventory(p1AgeMin: 1, p2AgeMin: 30, p3AgeMin: 20)
        try await harness.waitUntil([harness.p1, harness.p3, harness.p2])
        #expect(flatStore.filteredAgentSlice(in: console, searchQuery: query).filtered.map(\.id.paneID) == [harness.p3, harness.p1, harness.p2])

        let changedQuery = ""
        #expect(flatStore.filteredAgentSlice(in: console, searchQuery: changedQuery).filtered.map(\.id.paneID) == [harness.p1, harness.p3, harness.p2])
        #expect(groupedStore.sectionsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: changedQuery).visibleAgentIDs.map(\.paneID) == [harness.p1, harness.p3, harness.p2])
        #expect(workspaceStore.workspaceCardsWithVisibleIDs(hosts: [harness.host], console: console, searchQuery: changedQuery).cards.map(\.id.workspaceID) == [harness.w1, harness.w3, harness.w2])
    }
}

@Suite("Agent card presentation")
struct AgentCardPresentationTests {
    @Test func defaultsShowWorkspaceThenAgentWithoutTheOldDirectoryRow() {
        let card = AgentCardPresentation(agent: agent(workspace: "Project"))
        #expect(card.headline == "Project")
        #expect(card.additionalRows == ["reviewer"])
    }

    @Test func configuredTitlesAndPluginTextStayLiteralAndRetainStyles() throws {
        let layout = AgentRowLayout(rows: [
            [.init(.stateIcon), .init(.terminalTitleStripped, fg: HexColor("#abc"), bold: true)],
            [.init(.custom("note")), .init(.agent)],
        ])
        let card = AgentCardPresentation(agent: agent(), layout: layout)
        #expect(card.headline == "Task title")
        #expect(card.additionalRows == ["**literal** [link](url) · reviewer"])
        let first = try #require(card.rows.first?.first)
        #expect(first.fg == HexColor("#abc") && first.bold == true)
    }

    @Test func kindOverridesReplaceAllRowsAndSkipEmptyStatusRows() {
        let layout = AgentRowLayout(rows: [[.init(.workspace)]], rowsByAgent: [
            "claude": [[.init(.stateText)], [.init(.terminalTitle)], [.init(.custom("missing"))]],
        ])
        let card = AgentCardPresentation(agent: agent(), layout: layout)
        #expect(card.headline == "◑ Task title")
        #expect(card.additionalRows.isEmpty)
    }

    @Test func emptyLayoutsAndMissingValuesKeepAnIdentifiableAgent() {
        for layout in [AgentRowLayout(rows: []), AgentRowLayout(rows: [[], [.init(.custom("absent"))]])] {
            let card = AgentCardPresentation(agent: agent(), layout: layout)
            #expect(card.headline == "reviewer")
            #expect(card.additionalRows.isEmpty)
        }
        #expect(AgentCardPresentation(agent: agent()).headline == "reviewer")
    }

    /// A card already names its Agent under the default layout's second row,
    /// so cards sharing Row 1 need a program name only under a layout that
    /// never shows the Agent field.
    @Test func rowsSharingTheirTitleGetTheProgramOnlyWhenTheCardDoesNotNameIt() {
        let agents = [
            programAgent(pane: "p1", kind: "omp"),
            programAgent(pane: "p2", kind: "pi"),
            programAgent(pane: "p3", kind: "pi", workspace: "docs"),
        ]
        func qualifiers(_ layout: AgentRowLayout) -> [String?] {
            let found = AgentTitleQualifier.qualifiers(for: agents) { agent in
                let card = AgentCardPresentation(agent: agent, layout: layout)
                return .init(
                    title: card.headline, namesAgent: card.namesAgent(inFirst: card.rows.count))
            }
            return agents.map { found[$0.id] }
        }
        #expect(qualifiers(AgentRowLayout.heelerDefault.withHeelerRow()) == [nil, nil, nil])
        #expect(qualifiers(.consoleDefault) == ["OMP", "Pi", nil])
        let workspaceOnly = AgentRowLayout(rows: [[.init(.workspace)], [.init(.directory)]])
        #expect(qualifiers(workspaceOnly) == ["OMP", "Pi", nil])
    }

    /// A row that leads with its program's mark is named by it, so only
    /// kinds without a mark get the program after a shared title.
    @Test func aMarkNamesItsProgramSoOnlyUnmarkedKindsGetQualified() {
        let agents = [
            programAgent(pane: "p1", kind: "claude"),
            programAgent(pane: "p2", kind: "codex"),
            programAgent(pane: "p3", kind: "droid"),
        ]
        let workspaceOnly = AgentRowLayout(rows: [[.init(.workspace)], [.init(.directory)]])
        func qualifiers(leadsWithMark: Bool) -> [String?] {
            let found = AgentTitleQualifier.qualifiers(for: agents) { agent in
                let card = AgentCardPresentation(agent: agent, layout: workspaceOnly, leadsWithMark: leadsWithMark)
                return .init(
                    title: card.headline, namesAgent: card.namesAgent(inFirst: card.rows.count))
            }
            return agents.map { found[$0.id] }
        }
        #expect(qualifiers(leadsWithMark: false) == ["Claude", "Codex", "Droid"])
        #expect(qualifiers(leadsWithMark: true) == [nil, nil, "Droid"])
    }

    /// A card that shows every other field elsewhere keeps the kind word as
    /// configured, not the unstyled fallback name.
    @Test func aKindWordLeftAloneByTheCardKeepsItsStyle() {
        let layout = AgentRowLayout(rows: [[.init(.workspace), .init(.agent, dim: true)]])
        let card = AgentCardPresentation(
            agent: programAgent(pane: "p1", kind: "claude"), layout: layout, hiding: [.workspace],
            leadsWithMark: true)
        #expect(card.rows == [[RenderedToken(token: .agent, text: "claude", fg: nil, bold: nil, dim: true)]])
    }

    private func programAgent(pane: String, kind: String, workspace: String = "proj-omp")
        -> ConsoleAgent
    {
        ConsoleAgent(
            hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
            hostName: "devbox",
            agent: Agent(
                terminalID: "term_\(pane)", kind: kind, title: "", status: .idle,
                workspaceID: "w1", tabID: "w1:t1", paneID: pane, cwd: "/work", revision: 1),
            workspaceLabel: workspace, repositoryCheckout: nil)
    }

    private func agent(workspace: String? = nil) -> ConsoleAgent {
        ConsoleAgent(
            hostID: UUID(), hostName: "devbox",
            agent: Agent(
                terminalID: "terminal", kind: "claude", title: "Old title", status: .blocked,
                workspaceID: "w", tabID: "t", paneID: "p", cwd: "/work/project", revision: 1,
                name: "reviewer", terminalTitle: "◑ Task title", terminalTitleStripped: "Task title",
                tokens: ["note": "**literal** [link](url)"]),
            workspaceLabel: workspace, repositoryCheckout: nil)
    }
}

/// Which Agents have finished, blocked or failed since the user last opened them.
@MainActor
@Suite("Agent unread ledger")
struct AgentUnreadLedgerTests {
    private let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")
    private let other = ConsoleAgent.ID(hostID: UUID(), paneID: "p2")

    private func store() throws -> (UnreadAgentsStore, UserDefaults, String) {
        let suite = "hm-unread-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (UnreadAgentsStore(defaults: defaults), defaults, suite)
    }

    @Test func anAgentThatEndsATurnIsUnreadUntilItIsOpened() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done, other: .working])
        #expect(unread.isUnread(agent))
        #expect(!unread.isUnread(other))
        unread.opened(agent)
        #expect(!unread.isUnread(agent))
    }

    @Test func anAgentWorkingOrIdleIsNeverUnread() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .working, other: .idle])
        #expect(!unread.isUnread(agent) && !unread.isUnread(other))
    }

    @Test func aNewStatusThatNeedsAttentionIsUnreadAgainAfterItWasOpened() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .blocked])
        unread.opened(agent)
        unread.observe([agent: .done])
        #expect(unread.isUnread(agent), "done is another entry than blocked")
    }

    @Test func leavingAttentionAndReturningIsUnreadAgain() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.observe([agent: .working])
        unread.observe([agent: .done])
        #expect(unread.isUnread(agent))
    }

    @Test func staysReadWhileTheSameStatusIsObservedAgain() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.observe([agent: .done])
        #expect(!unread.isUnread(agent))
    }

    @Test func anAgentMissingFromAnObservationKeepsItsMark() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.observe([:])
        unread.observe([agent: .done])
        #expect(!unread.isUnread(agent), "a Host that is away does not make its Agents unread again")
    }

    @Test func aReturnToTheOpenedStatusThroughAnotherOneIsUnreadAgain() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.observe([agent: .blocked])
        #expect(unread.isUnread(agent))
        unread.observe([agent: .done])
        #expect(unread.isUnread(agent), "blocked was an entry of its own, so this done is a new one")
    }

    @Test func anAgentThatIsNotLiveShowsNoDotAndKeepsItsRecordUntilItIs() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        #expect(unread.isUnread(agent))
        unread.observe([other: .working])
        #expect(!unread.isUnread(agent), "a saved row for an absent pane shows no dot")
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.observe([other: .working])
        #expect(!unread.isUnread(agent))
        unread.observe([agent: .done])
        #expect(!unread.isUnread(agent), "the record outlived the absence")
    }

    @Test func aRowKeyThatDiffersOnlyInUnreadIsAnotherKey() {
        let agent = ConsoleAgent(
            hostID: UUID(), hostName: "devbox",
            agent: Agent(
                terminalID: "term", kind: "claude", title: "", status: .done, workspaceID: "w", tabID: "w:t",
                paneID: "p", cwd: "/work", revision: 1),
            workspaceLabel: nil, repositoryCheckout: nil)
        let read = ConsoleAgentRowKey.makeForTesting(agent)
        var unread = read
        unread.isUnread = true
        #expect(read != unread)
    }

    @Test func whatWasOpenedSurvivesARelaunch() throws {
        let (unread, defaults, suite) = try store()
        defer { defaults.removePersistentDomain(forName: suite) }
        unread.observe([agent: .done])
        unread.opened(agent)
        unread.flushPendingPersist()
        let relaunched = UnreadAgentsStore(defaults: defaults)
        relaunched.observe([agent: .done])
        #expect(!relaunched.isUnread(agent))
    }
}

/// An Agents row has one line under the title unless its layout asks for more.
@MainActor
@Suite("Agent row secondary lines")
struct AgentRowSecondaryLineTests {
    private func lines(_ layout: AgentRowLayout) -> AgentCardLines {
        let agent = ConsoleAgent(
            hostID: UUID(), hostName: "devbox",
            agent: Agent(
                terminalID: "term", kind: "claude", title: "", status: .idle, workspaceID: "w", tabID: "w:t",
                paneID: "p", cwd: "/work", revision: 1),
            workspaceLabel: "proj", repositoryCheckout: nil)
        let presentation = AgentCardPresentation(agent: agent, layout: layout, hiding: [], leadsWithMark: true)
        return AgentCardLines(
            presentation: presentation, headingTakesTitle: false, showsHost: false, showsTotals: false)
    }

    @Test func theConsoleDefaultHasOneDetailRow() {
        #expect(!lines(.consoleDefault).hasSeveralDetailRows)
    }

    @Test func aLayoutWithTwoFilledDetailRowsKeepsBoth() {
        let layout = AgentRowLayout(rows: [[.init(.agent)], [.init(.workspace)], [.init(.directory)]])
        #expect(lines(layout).hasSeveralDetailRows)
    }
}

@MainActor
@Suite("Cross-host workspace transition safety")
struct CrossHostWorkspaceTransitionTests {
    @Test func crossHostWorkspacesWithSharedIDsDuplicateHostsAndFrozenScrollStayUnique() throws {
        let suite = "cross-host-ws-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostA = Host(id: UUID(), name: "Alpha", address: "alpha.example.invalid", username: "dev")
        let hostB = Host(id: UUID(), name: "Beta", address: "beta.example.invalid", username: "dev")
        let agentA1 = ConsoleAgent(
            hostID: hostA.id, hostName: hostA.name,
            agent: Agent(
                terminalID: "t-a1", kind: "claude", title: "A1", status: .working,
                workspaceID: "shared-ws", tabID: "tab-1", paneID: "p-1", cwd: "/var/empty/a", revision: 1),
            workspaceLabel: "Workspace", repositoryCheckout: nil)
        let agentB1 = ConsoleAgent(
            hostID: hostB.id, hostName: hostB.name,
            agent: Agent(
                terminalID: "t-b1", kind: "claude", title: "B1", status: .idle,
                workspaceID: "shared-ws", tabID: "tab-1", paneID: "p-1", cwd: "/var/empty/b", revision: 1),
            workspaceLabel: "Workspace", repositoryCheckout: nil)

        let store = ConsoleListPresentationStore(defaults: defaults)
        store.select(.byWorkspace)

        // Include duplicate hostA entry and duplicate agentB1 entry to exercise dedup guards.
        let sections = store.workspaceSections(
            hosts: [hostA, hostA, hostB],
            agents: [agentA1, agentB1, agentB1])
        let sectionIDs = sections.map(\.id)
        #expect(Set(sectionIDs).count == sectionIDs.count)
        #expect(sectionIDs.count == 2)

        // Toggle workspace on hostA, freeze scroll, then project hostB first.
        store.toggleWorkspace(ConsoleWorkspaceSection.ID(hostID: hostA.id, workspaceID: "shared-ws"))
        store.setScrollActive(true, userInitiated: true)
        let cards = ConsoleWorkspaceCard.cards(sections)
        #expect(Set(cards.map(\.id)).count == cards.count)
        for card in cards {
            let rowIDs = card.rows.map(\.id)
            #expect(Set(rowIDs).count == rowIDs.count)
            #expect(card.rows.filter(\.isLast).count == 1)
            #expect(card.rows.last?.isLast == true)
        }
        let shifted = store.workspaceSections(hosts: [hostB, hostA], agents: [agentB1, agentA1])
        #expect(Set(shifted.map(\.id)).count == 2)
    }

    @Test func duplicateAgentIDsDeduplicateAtEntryAndRecentWindowDoesNotCrash() throws {
        let suite = "cross-host-dup-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostA = Host(id: UUID(), name: "Alpha", address: "alpha.example.invalid", username: "dev")
        let agent = Agent(
            terminalID: "t-1", kind: "claude", title: "Work", status: .done,
            workspaceID: "ws-1", tabID: "tab-1", paneID: "p-1", cwd: "/var/empty", revision: 1)
        let row = ConsoleAgent(
            hostID: hostA.id, hostName: hostA.name, agent: agent,
            workspaceLabel: "ws", repositoryCheckout: nil)
        let console = ConsoleStore(switcherDefaults: defaults)
        console.setHosts([hostA])
        let store = ConsoleListPresentationStore(defaults: defaults)

        let built = store.workspaceSections(hosts: [hostA, hostA], agents: [row, row])
        let cards = ConsoleWorkspaceCard.cards(built)
        #expect(cards.count == 1)
        if let card = cards.first {
            #expect(card.agents.count == 1)
            #expect(card.rows.count == 1)
            #expect(card.rows.filter(\.isLast).count == 1)
        }
        #expect(store.orderedAgents([row, row]).count == 1)

        store.setRecentWindow(.minutes15)
        let consoleSections = store.workspaceSections(hosts: [hostA, hostA], console: console)
        #expect(Set(consoleSections.map(\.id)).count == consoleSections.count)
    }
}

@MainActor
@Suite("Agent detail header iPad toolbar menu")
struct AgentDetailHeaderIPadToolbarMenuTests {
    @Test func horizontalToolbarMovesTitleMenuIntoNavigationBarSoTapsAreNotSwallowed() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)

        let title = AgentDetailHeaderTitle(
            title: "Chat Session",
            kind: "claude",
            directory: "/var/empty/project")
        let controls = AgentSessionControls(
            isEnabled: true,
            modelChoices: [(id: "sonnet", title: "Sonnet")],
            effortChoices: ["low", "high"],
            setModel: { _ in },
            setEffort: { _ in })
        let settings = AgentSessionSettings(model: "sonnet", effort: "high")

        let root = NavigationStack {
            Color.clear
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .overlay(alignment: .top) {
                    AgentDetailHeader(
                        palette: .system,
                        isExpanded: .constant(true),
                        onBack: nil,
                        title: title,
                        sessionSettings: settings,
                        sessionControls: controls,
                        controlPlacement: .horizontalToolbar)
                }
        }
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func findNavBar(in view: UIView) -> UINavigationBar? {
            if let bar = view as? UINavigationBar { return bar }
            for sub in view.subviews {
                if let bar = findNavBar(in: sub) { return bar }
            }
            return nil
        }

        func findTitleElement(in object: NSObject) -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            func visit(_ node: NSObject) -> NSObject? {
                guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
                if let id = (node as? UIAccessibilityIdentification)?.accessibilityIdentifier,
                   id == "agent-header-model"
                {
                    return node
                }
                if let elements = node.accessibilityElements {
                    for case let child as NSObject in elements {
                        if let hit = visit(child) { return hit }
                    }
                } else {
                    let count = node.accessibilityElementCount()
                    if count > 0, count != NSNotFound {
                        for index in 0..<count {
                            if let child = node.accessibilityElement(at: index) as? NSObject,
                               let hit = visit(child)
                            {
                                return hit
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let hit = visit(sub) { return hit }
                    }
                }
                return nil
            }
            return visit(object)
        }

        var navBar: UINavigationBar?
        var titleView: UIView?
        let deadline = ContinuousClock.now + .seconds(5)
        while (navBar == nil || titleView == nil), ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            navBar = findNavBar(in: window)
            if let bar = navBar {
                titleView = bar.topItem?.titleView
                    ?? findTitleElement(in: bar) as? UIView
            }
            if navBar == nil || titleView == nil {
                try await Task.sleep(for: .milliseconds(40))
            }
        }

        let bar = try #require(navBar, "expected UINavigationBar in horizontalToolbar layout")
        let installedTitle = try #require(
            titleView,
            "expected principal title Menu to be installed in UINavigationBar.topItem.titleView, not obscured beneath it")
        #expect(installedTitle.isDescendant(of: bar))
        let globalRect = installedTitle.convert(installedTitle.bounds, to: window)
        #expect(!globalRect.isEmpty)
        let center = CGPoint(x: globalRect.midX, y: globalRect.midY)
        let hitView = window.hitTest(center, with: nil)
        #expect(hitView != nil)
        #expect(hitView?.isDescendant(of: bar) == true)
    }
}
