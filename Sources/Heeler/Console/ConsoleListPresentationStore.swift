import Foundation
import Observation

enum AgentSwitcherOrder: String, CaseIterable, Identifiable {
    case recentActivity, workspace, host, name
    var id: Self { self }

    var title: String {
        switch self {
        case .recentActivity: String(localized: "Recent Activity")
        case .workspace: String(localized: "Workspace")
        case .host: String(localized: "Host")
        case .name: String(localized: "Name")
        }
    }
}

/// The Console Agent-list presentations. Flat remains the default so
/// introducing grouped-list support does not change the existing surface
/// until the UI explicitly selects it.
enum ConsoleListPresentationMode: String, CaseIterable, Identifiable, Sendable {
    case flat
    case grouped
    case byWorkspace

    var id: Self { self }

    /// Toolbar / picker label for the presentation switcher.
    var title: String {
        switch self {
        case .flat: String(localized: "All Agents")
        case .grouped: String(localized: "By Host")
        case .byWorkspace: String(localized: "By Workspace")
        }
    }

    /// Beside the title in the picker, and alone on the toolbar button so
    /// it shows the current choice.
    var systemImage: String {
        switch self {
        case .flat: "list.bullet"
        case .grouped: "list.bullet.indent"
        case .byWorkspace: "rectangle.3.group"
        }
    }
}

/// Workspace identity includes the Host: pane and Workspace ids are local
/// to one herdr session, and labels can be shared or renamed.
struct ConsoleWorkspaceSection: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Codable, Sendable {
        let hostID: Host.ID
        let workspaceID: String
    }

    let id: ID
    let title: String
    let hostName: String
    let agents: [ConsoleAgent]
    let isCollapsed: Bool
    /// The main-checkout section this linked-worktree section nests under;
    /// nil for a top-level section.
    var parentID: ID?
    /// The git checkout the Workspace reported, if any.
    var checkout: RepositoryCheckout?
    /// The checkout's path as rows print directories, with `~` for home.
    var pathText: String?

    var isNested: Bool { parentID != nil }
    var statusCounts: ConsoleHostAgentStatusCounts { .init(agents: agents) }
    var accessibilityValue: String {
        let count = agents.count == 1 ? String(localized: "1 Agent") : String(localized: "\(agents.count) Agents")
        return [count, isCollapsed ? String(localized: "Collapsed") : String(localized: "Expanded"),
                ConsoleHostSectionHeaderPresentation.statusText(items: statusCounts.items)]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// One By Workspace card: a top-level Workspace and the linked worktrees
/// nested under it, which make it its repository's card. A card titles each
/// checkout once, so its rows drop what the card already says.
struct ConsoleWorkspaceCard: Identifiable, Equatable, Sendable {
    enum Row: Equatable, Sendable {
        /// A repository's header, or the header of a Workspace with several
        /// Agents.
        case header
        /// A collapsed card's summary under its header: a row of its own,
        /// so a fold adds or removes rows and never resizes the header.
        /// With nothing to summarize the header ends the card instead, as
        /// an empty row would be too short for the card's corners.
        case summary
        /// A checkout with several Agents inside a repository's card.
        case checkout(ConsoleWorkspaceSection)
        /// `standsAlone`: the only Agent of its checkout or Workspace, so
        /// its row carries that checkout's title.
        case agent(ConsoleAgent, of: ConsoleWorkspaceSection, standsAlone: Bool)
    }

    /// The rule a row draws above itself. Agents of one checkout have none
    /// between them, as in the other presentations.
    enum Rule: Equatable, Sendable {
        case none
        /// Between checkouts: across the card.
        case full
    }

    struct Placed: Identifiable, Equatable, Sendable {
        enum ID: Hashable, Sendable {
            case header(ConsoleWorkspaceSection.ID)
            case summary(ConsoleWorkspaceSection.ID)
            case checkout(ConsoleWorkspaceSection.ID)
            case agent(ConsoleAgent.ID)
        }

        let id: ID
        let row: Row
        let rule: Rule
        let isFirst: Bool
        let isLast: Bool
        /// Right under a card's or checkout's header.
        let followsHeader: Bool
    }

    let primary: ConsoleWorkspaceSection
    let nested: [ConsoleWorkspaceSection]

    var id: ConsoleWorkspaceSection.ID { primary.id }
    var isRepository: Bool { !nested.isEmpty }
    var isCollapsed: Bool { primary.isCollapsed }
    /// The checkouts that have Agents to list, the main checkout first. A
    /// search can keep a main checkout none of whose Agents match.
    var checkouts: [ConsoleWorkspaceSection] { ([primary] + nested).filter { !$0.agents.isEmpty } }
    var agents: [ConsoleAgent] { primary.agents + nested.flatMap(\.agents) }
    /// Whether a collapsed card has anything to say under its header: who
    /// needs the user and, for a repository, its checkouts.
    var hasSummary: Bool {
        !ConsoleHostAgentStatusCounts(agents: agents).items.isEmpty || (isRepository && !checkouts.isEmpty)
    }

    var rows: [Placed] {
        var items: [(Row, Rule)] = []
        func list(_ section: ConsoleWorkspaceSection) {
            for agent in section.agents {
                items.append((.agent(agent, of: section, standsAlone: false), .none))
            }
        }
        if isRepository {
            items.append((.header, .none))
            if isCollapsed {
                if hasSummary { items.append((.summary, .none)) }
            } else {
                for (index, checkout) in checkouts.enumerated() {
                    let rule: Rule = index == 0 ? .none : .full
                    if checkout.agents.count == 1 {
                        items.append((.agent(checkout.agents[0], of: checkout, standsAlone: true), rule))
                    } else {
                        items.append((.checkout(checkout), rule))
                        // The main checkout folds with its card.
                        if !(checkout.isNested && checkout.isCollapsed) { list(checkout) }
                    }
                }
            }
        } else if primary.agents.count == 1 {
            items.append((.agent(primary.agents[0], of: primary, standsAlone: true), .none))
        } else {
            items.append((.header, .none))
            if !isCollapsed {
                list(primary)
            } else if hasSummary {
                items.append((.summary, .none))
            }
        }
        var seenIDs: Set<Placed.ID> = []
        return items.enumerated().compactMap { index, item in
            let id: Placed.ID =
                switch item.0 {
                case .header: .header(primary.id)
                case .summary: .summary(primary.id)
                case .checkout(let section): .checkout(section.id)
                case .agent(let agent, _, _): .agent(agent.id)
                }
            guard seenIDs.insert(id).inserted else { return nil }
            let followsHeader: Bool =
                switch index > 0 ? items[index - 1].0 : nil {
                case .header?, .checkout?: true
                default: false
                }
            return Placed(
                id: id, row: item.0, rule: item.1,
                isFirst: index == 0, isLast: index == items.count - 1, followsHeader: followsHeader)
        }
    }

    var visibleAgentIDs: [ConsoleAgent.ID] {
        rows.compactMap { if case .agent(let agent, _, _) = $0.row { agent.id } else { nil } }
    }

    var accessibilityValue: String {
        let count = agents.count == 1 ? String(localized: "1 Agent") : String(localized: "\(agents.count) Agents")
        return [count, isCollapsed ? String(localized: "Collapsed") : String(localized: "Expanded"),
                ConsoleHostSectionHeaderPresentation.statusText(
                    items: ConsoleHostAgentStatusCounts(agents: agents).items)]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// Sections in `workspaceSections` order: each top-level section, then
    /// the sections nested under it. Duplicate primary IDs are merged rather
    /// than emitted twice so SwiftUI `List`/`ForEach` never crash on duplicate IDs.
    static func cards(_ sections: [ConsoleWorkspaceSection]) -> [Self] {
        var cards: [Self] = []
        var primaryIndices: [ConsoleWorkspaceSection.ID: Int] = [:]
        for section in sections {
            if let parentID = section.parentID,
                let index = cards.lastIndex(where: { $0.id == parentID })
            {
                if !cards[index].nested.contains(where: { $0.id == section.id }) {
                    cards[index] = Self(primary: cards[index].primary, nested: cards[index].nested + [section])
                }
            } else if let existingIndex = primaryIndices[section.id] {
                let existing = cards[existingIndex].primary
                var seenAgents = Set(existing.agents.map(\.id))
                let mergedAgents = existing.agents + section.agents.filter { seenAgents.insert($0.id).inserted }
                let merged = ConsoleWorkspaceSection(
                    id: existing.id,
                    title: existing.title,
                    hostName: existing.hostName,
                    agents: mergedAgents,
                    isCollapsed: existing.isCollapsed,
                    parentID: existing.parentID,
                    checkout: existing.checkout ?? section.checkout,
                    pathText: existing.pathText ?? section.pathText)
                cards[existingIndex] = Self(primary: merged, nested: cards[existingIndex].nested)
            } else {
                primaryIndices[section.id] = cards.count
                cards.append(Self(primary: section, nested: []))
            }
        }
        return cards
    }

    /// The fields a row in a card leaves to the card: the Workspace, the
    /// Host where a header names it, and a directory or path that is the
    /// checkout at `checkoutPath`, its section's.
    static func hiddenTokens(
        for agent: ConsoleAgent, checkoutPath: String?, showsHost: Bool
    ) -> Set<AgentRowToken> {
        var hidden: Set<AgentRowToken> = [.workspace]
        if !showsHost { hidden.insert(.host) }
        if let checkoutPath, agent.agent.cwd == checkoutPath {
            hidden.insert(.directory)
            hidden.insert(.path)
        }
        return hidden
    }
}

/// How a repository's card titles a checkout: the main checkout by its
/// branch, a worktree by its Workspace with the branch after it when that
/// says something more.
struct ConsoleCheckoutTitle: Equatable, Sendable {
    /// What the title names, which VoiceOver says where the icon shows it.
    enum Role: Equatable, Sendable {
        /// A Workspace on its own card.
        case workspace
        case mainCheckout
        case worktree
    }

    let title: String
    let detail: String?
    /// The main checkout's branch is not read yet: its Workspace stands in,
    /// quieter.
    let isPending: Bool
    let role: Role

    static let detachedText = "detached"

    init(title: String, detail: String? = nil, isPending: Bool = false, role: Role = .workspace) {
        self.title = title
        self.detail = detail
        self.isPending = isPending
        self.role = role
    }

    /// `branch` is nil until a read of the checkout has named it.
    init(label: String, isMainCheckout: Bool, branch: CheckoutHead.Branch?) {
        let role: Role = isMainCheckout ? .mainCheckout : .worktree
        switch (isMainCheckout, branch) {
        case (true, .named(let name)?): self.init(title: name, role: role)
        case (true, nil): self.init(title: label, isPending: true, role: role)
        case (_, .detached?): self.init(title: label, detail: Self.detachedText, role: role)
        case (false, .named(let name)?):
            self.init(title: label, detail: name == label ? nil : name, role: role)
        case (false, nil): self.init(title: label, role: role)
        }
    }

    /// The branch an Agent's Changes read found, when that read is of the
    /// checkout at `path`: an Agent can work in another checkout than its
    /// Workspace's.
    static func branch(at path: String?, in reads: [CheckoutChanges]) -> CheckoutHead.Branch? {
        guard let path else { return nil }
        return reads.first { String(decoding: $0.checkout.topLevel, as: UTF8.self) == path }?.head.branch
    }

    /// Each shape is one whole phrase; git's "detached" stays git's word.
    var accessibilityLabel: String {
        switch role {
        case .workspace:
            return title
        case .mainCheckout:
            if detail != nil { return String(localized: "\(title), detached") }
            return isPending ? title : String(localized: "Branch \(title)")
        case .worktree:
            guard let detail else { return String(localized: "\(title), worktree") }
            if detail == Self.detachedText { return String(localized: "\(title), worktree, detached") }
            return String(localized: "\(title), worktree, branch \(detail)")
        }
    }
}

/// One Host section projected from the Host catalog and the Console's
/// already-sorted Agent sequence: a Host as the Hosts tab shows it, holding
/// the Agents of every Server it has on (ADR 0047). The section carries the
/// inputs a header needs to present connection and Agent Inventory
/// readiness honestly.
struct ConsoleHostSection: Identifiable, Equatable {
    /// The first Server's record, which stands for the Host where one id
    /// is asked for: the Hosts tab opens the Host from any of them.
    let hostID: Host.ID
    /// The Host's name alone, whichever of its Servers are listed.
    let hostName: String
    /// The Servers listed, in catalog order, `hostID`'s first.
    let servers: [ConsoleHostServerState]
    /// The Host's Agents across its Servers, in the Console's order.
    let agents: [ConsoleAgent]
    let isCollapsed: Bool
    let statusCounts: ConsoleHostAgentStatusCounts

    var hostIDs: [Host.ID] { servers.map(\.hostID) }
    var id: Host.ID { hostID }
    /// The Servers' conditions, in their order. Under a header that names
    /// only the Host, a row of a Host with several Servers says which.
    var issues: [ConsoleHostStatusPresentation] { servers.compactMap(\.issue) }
}

/// Active and attention statuses shown in a collapsed Host section. Core
/// errors retain their own wording rather than being counted as Blocked.
struct ConsoleHostAgentStatusCounts: Equatable {
    let blocked: Int
    let error: Int
    let working: Int
    let done: Int

    init(blocked: Int = 0, error: Int = 0, working: Int = 0, done: Int = 0) {
        self.blocked = blocked
        self.error = error
        self.working = working
        self.done = done
    }

    init(agents: [ConsoleAgent]) {
        blocked = agents.count { $0.agent.status == .blocked }
        error = agents.count { $0.agent.status == .error }
        working = agents.count { $0.agent.status == .working }
        done = agents.count { $0.agent.status == .done }
    }

    var items: [ConsoleHostAgentStatusCount] {
        var items: [ConsoleHostAgentStatusCount] = []
        if blocked > 0 { items.append(.init(status: .blocked, count: blocked)) }
        if error > 0 { items.append(.init(status: .error, count: error)) }
        if working > 0 { items.append(.init(status: .working, count: working)) }
        if done > 0 { items.append(.init(status: .done, count: done)) }
        return items
    }
}

/// One choice of the Agents list's status filter. Blocked carries Error:
/// both ask for the user, and the list already sorts them together. An Agent
/// with no status anyone could read has no live signal, so it is Idle: every
/// Agent is under exactly one choice, and the counts add up to the list.
enum ConsoleAgentStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case blocked, working, done, idle

    var id: String { rawValue }

    init(_ status: AgentStatus) {
        switch status {
        case .blocked, .error: self = .blocked
        case .working: self = .working
        case .done: self = .done
        default: self = .idle
        }
    }

    /// The choice as the filter lists it, with how many Agents it admits.
    /// The raw value is the saved token, never shown.
    func title(count: Int) -> String {
        switch self {
        case .blocked: String(localized: "Blocked (\(count))")
        case .working: String(localized: "Working (\(count))")
        case .done: String(localized: "Done (\(count))")
        case .idle: String(localized: "Idle (\(count))")
        }
    }
}

extension Set<ConsoleAgentStatusFilter> {
    /// Empty admits everything.
    func admits(_ agent: ConsoleAgent) -> Bool {
        isEmpty || contains(ConsoleAgentStatusFilter(agent.agent.status))
    }
}

/// Optional recency window for the Agents list filter: keeps every active
/// session (`working`, `blocked`, `error`) plus any session that was active or
/// completed within the chosen lookback window.
enum ConsoleRecentActivityWindow: Int, CaseIterable, Identifiable, Sendable {
    case minutes5 = 5
    case minutes15 = 15
    case minutes30 = 30
    case minutes60 = 60

    var id: Int { rawValue }

    var timeInterval: TimeInterval { TimeInterval(rawValue * 60) }

    var title: String {
        switch self {
        case .minutes5: String(localized: "Last 5 min")
        case .minutes15: String(localized: "Last 15 min")
        case .minutes30: String(localized: "Last 30 min")
        case .minutes60: String(localized: "Last 60 min")
        }
    }

    func admits(_ agent: ConsoleAgent, lastActivity: Date?, now: Date = Date()) -> Bool {
        switch agent.agent.status {
        case .working, .blocked, .error:
            return true
        default:
            guard let lastActivity else { return false }
            return now.timeIntervalSince(lastActivity) <= timeInterval
        }
    }
}

struct ConsoleHostAgentStatusCount: Identifiable, Equatable {
    let status: AgentStatus
    let count: Int

    var id: String { status.rawValue }

    /// "2 working", as a count pill says it. The statuses
    /// `ConsoleHostAgentStatusCounts` counts each have a whole phrase, the
    /// same ones VoiceOver hears from the Host header.
    var text: String {
        switch status {
        case .blocked: String(localized: "\(count) blocked")
        case .error: count == 1 ? String(localized: "1 error") : String(localized: "\(count) errors")
        case .working: String(localized: "\(count) working")
        case .done: String(localized: "\(count) done")
        default: "\(count) \(status.displayTitle ?? status.rawValue)"
        }
    }
}

/// Coarse scroll-zone classification for the Console Agent list so
/// `.onScrollGeometryChange` fires only across zone boundaries rather than on
/// every scroll frame.
struct ConsoleListScrollPosition: Equatable, Sendable {
    let isPastTopThreshold: Bool
    let isPinnedAtOverflowBottom: Bool
    let isAtTopEdge: Bool

    init(offsetFromTop: CGFloat, maxOffsetFromTop: CGFloat = .infinity) {
        isPastTopThreshold = offsetFromTop > ConsoleListPresentationStore.topScrollThreshold
        let minOverflow = ConsoleListPresentationStore.bottomFreezeThreshold
        let tolerance = ConsoleListPresentationStore.bottomPinTolerance
        isPinnedAtOverflowBottom =
            maxOffsetFromTop.isFinite
            && maxOffsetFromTop > minOverflow
            && offsetFromTop > minOverflow
            && offsetFromTop >= maxOffsetFromTop - tolerance
        isAtTopEdge = offsetFromTop <= minOverflow
    }
}

/// Persists the Console presentation choice and Host/Workspace collapse state,
/// and projects grouped sections without taking ownership of Agent sorting.
/// Collapsed Host ids are deliberately retained when a Host disconnects or
/// leaves the catalog so a reconnect or later return restores the choice.
@MainActor
@Observable
final class ConsoleListPresentationStore {
    /// Offset past the top content inset at which resting in the list freezes
    /// automatic priority reordering until the user scrolls back to Row 1.
    /// Clears the 52-point collapsing search drawer so both launch tucking and
    /// returning to Row 1 without pulling the search field open stay un-frozen.
    nonisolated static let topScrollThreshold: CGFloat = 64
    /// Minimum scrollable overflow and top-edge clearance required for a
    /// barely-overflowing list (`maxOffset <= topScrollThreshold`) to freeze
    /// when the user scrolls to its bottom.
    nonisolated static let bottomFreezeThreshold: CGFloat = 4
    /// Distance from `maxOffsetFromTop` within which a scrolled list counts as
    /// resting at its bottom edge.
    nonisolated static let bottomPinTolerance: CGFloat = 4

    private var orderFreezeGeneration: UInt64 = 0
    @ObservationIgnored private(set) var isScrollActive = false
    @ObservationIgnored private(set) var isScrolledFromTop = false
    @ObservationIgnored private var hasUserScrolledSinceTop = false
    @ObservationIgnored private var lastScrollPosition = ConsoleListScrollPosition(offsetFromTop: 0)
    @ObservationIgnored private var frozenAgentRanks: [ConsoleAgent.ID: Int] = [:]
    @ObservationIgnored private var nextFrozenAgentRank = 0
    @ObservationIgnored private var lastDisplayedAgentIDs: [ConsoleAgent.ID] = []
    @ObservationIgnored private var frozenWorkspaceRanks: [ConsoleWorkspaceSection.ID: Int] = [:]
    @ObservationIgnored private var nextFrozenWorkspaceRank = 0
    @ObservationIgnored private var lastDisplayedWorkspaceIDs: [ConsoleWorkspaceSection.ID] = []
    @ObservationIgnored private var lastPinsState: (id: ObjectIdentifier, revision: UInt64, displayedPins: [ConsoleAgent.ID])?
    @ObservationIgnored private var lastOrderSearchQuery = ""
    @ObservationIgnored private var hadDeferredReorder = false
    @ObservationIgnored private var cachedQualifierByAgent: [ConsoleAgent.ID: QualifierAgentKey] = [:]
    @ObservationIgnored private var cachedQualifierShownByAgent: [ConsoleAgent.ID: AgentTitleQualifier.Shown] = [:]
    @ObservationIgnored private var cachedQualifierResolved: [QualifierResolvedEntry] = []
    @ObservationIgnored private var cachedQualifiers: [ConsoleAgent.ID: String] = [:]
    @ObservationIgnored private var cachedFilteredSlice: (key: FilteredAgentSliceKey, value: FilteredAgentSlice)?
    @ObservationIgnored private var cachedConsoleSections:
        (key: ConsoleSectionsCacheKey, sections: [ConsoleHostSection], visibleAgentIDs: [ConsoleAgent.ID])?
    @ObservationIgnored private var cachedConsoleWorkspaceCards:
        (key: ConsoleWorkspaceCardsCacheKey, cards: [ConsoleWorkspaceCard], visibleAgentIDs: [ConsoleAgent.ID])?

    struct FilteredAgentSlice: Equatable {
        let hostFiltered: [ConsoleAgent]
        let searched: [ConsoleAgent]
        let filtered: [ConsoleAgent]
        let filteredIDs: [ConsoleAgent.ID]
    }

    /// O(1) equality fast path for `[Host]` values sharing the same Swift COW
    /// backing buffer, falling back to element-wise equality only when buffers
    /// differ. Retaining `hosts` inside the key guarantees any subsequent
    /// mutation by a caller copies to a new buffer before mutating.
    private struct HostsCacheKey: Equatable {
        let baseAddress: UInt
        let count: Int
        let hosts: [Host]

        init(_ hosts: [Host]) {
            self.hosts = hosts
            self.count = hosts.count
            self.baseAddress = hosts.withUnsafeBufferPointer { buffer in
                buffer.baseAddress.map { UInt(bitPattern: $0) } ?? 0
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            if lhs.count != rhs.count { return false }
            if lhs.count == 0 { return true }
            if lhs.baseAddress != 0, lhs.baseAddress == rhs.baseAddress { return true }
            return lhs.hosts == rhs.hosts
        }
    }

    private struct FilteredAgentSliceKey: Equatable {
        let consoleID: ObjectIdentifier
        let pinsID: ObjectIdentifier
        let pinsRevision: UInt64
        let unreadID: ObjectIdentifier
        let unreadRevision: UInt64
        let orderFreezeGeneration: UInt64
        let isOrderFrozen: Bool
        let switcherOrder: AgentSwitcherOrder
        let switcherAgentsRevision: UInt64
        let filteredHostIDs: Set<Host.ID>
        let trimmedSearch: String
        let statusFilter: Set<ConsoleAgentStatusFilter>
        let showsUnreadOnly: Bool
        let recentWindow: ConsoleRecentActivityWindow?
        let recentBucket: Int
    }

    private struct ConsoleSectionsCacheKey: Equatable {
        let consoleID: ObjectIdentifier
        let pinsID: ObjectIdentifier
        let pinsRevision: UInt64
        let unreadID: ObjectIdentifier
        let unreadRevision: UInt64
        let orderFreezeGeneration: UInt64
        let isOrderFrozen: Bool
        let switcherOrder: AgentSwitcherOrder
        let switcherAgentsRevision: UInt64
        let hostListStateRevision: UInt64
        let hosts: HostsCacheKey
        let filteredHostIDs: Set<Host.ID>
        let trimmedSearch: String
        let statusFilter: Set<ConsoleAgentStatusFilter>
        let showsUnreadOnly: Bool
        let recentWindow: ConsoleRecentActivityWindow?
        let recentBucket: Int
        let collapsedHostsRevision: UInt64
    }

    private struct ConsoleWorkspaceCardsCacheKey: Equatable {
        let consoleID: ObjectIdentifier
        let pinsID: ObjectIdentifier
        let pinsRevision: UInt64
        let unreadID: ObjectIdentifier
        let unreadRevision: UInt64
        let orderFreezeGeneration: UInt64
        let isOrderFrozen: Bool
        let switcherOrder: AgentSwitcherOrder
        let switcherAgentsRevision: UInt64
        let savedWorkspaceStructuresRevision: UInt64
        let hosts: HostsCacheKey
        let filteredHostIDs: Set<Host.ID>
        let trimmedSearch: String
        let statusFilter: Set<ConsoleAgentStatusFilter>
        let showsUnreadOnly: Bool
        let recentWindow: ConsoleRecentActivityWindow?
        let recentBucket: Int
        let collapsedWorkspacesRevision: UInt64
    }

    private struct QualifierAgentKey: Equatable {
        let isByWorkspace: Bool
        let checkoutPath: String?
        let layout: AgentRowLayout
        let hostName: String
        let backend: AgentBackend?
        let hostUsername: String?
        let workspaceLabel: String?
        let tabLabel: String?
        let paneLabel: String?
        let tabPosition: Int?
        let workspaceTabCount: Int
        let repoName: String?
        let kind: String
        let name: String?
        let title: String
        let paneTitle: String?
        let terminalTitle: String?
        let terminalTitleStripped: String?
        let cwd: String
        let tokens: [String: String]?
        let status: AgentStatus?
    }

    private struct QualifierResolvedEntry: Equatable {
        let id: ConsoleAgent.ID
        let title: String
        let namesAgent: Bool
        let program: String
    }

    @ObservationIgnored private var listOrder: AgentSwitcherOrder?
    /// Holds row and Workspace card order while scrolling or resting mid-list.
    var isOrderFrozen: Bool { isScrollActive || isScrolledFromTop }

    private func syncListOrder(with console: ConsoleStore) -> AgentSwitcherOrder {
        let order = console.switcherOrder
        if listOrder != order {
            listOrder = order
            clearFrozenRanks()
        }
        return order
    }

    private func rows(in console: ConsoleStore) -> [ConsoleAgent] {
        _ = syncListOrder(with: console)
        return console.switcherAgents
    }

    func setScrollActive(_ active: Bool, userInitiated: Bool = false) {
        let becameUserScrolled = active && userInitiated && !hasUserScrolledSinceTop
        if becameUserScrolled {
            hasUserScrolledSinceTop = true
        }
        guard isScrollActive != active || becameUserScrolled else { return }
        let wasFrozen = isOrderFrozen
        isScrollActive = active
        if becameUserScrolled {
            isScrolledFromTop = resolvedScrolledFromTop(for: lastScrollPosition)
        }
        if !isOrderFrozen {
            hasUserScrolledSinceTop = false
        }
        transitionOrderFreeze(from: wasFrozen, to: isOrderFrozen)
    }

    func updateScrollPosition(_ position: ConsoleListScrollPosition) {
        lastScrollPosition = position
        if position.isAtTopEdge, !isScrollActive {
            hasUserScrolledSinceTop = false
        }
        let next: Bool
        if isScrolledFromTop, !isScrollActive, !position.isAtTopEdge {
            next = true
        } else {
            next = resolvedScrolledFromTop(for: position)
        }
        setScrolledFromTop(next)
    }

    func updateScrollOffsetFromTop(_ offset: CGFloat, maxOffset: CGFloat = .infinity) {
        let position = ConsoleListScrollPosition(offsetFromTop: offset, maxOffsetFromTop: maxOffset)
        lastScrollPosition = position
        if position.isAtTopEdge, !isScrollActive {
            hasUserScrolledSinceTop = false
        }
        setScrolledFromTop(resolvedScrolledFromTop(for: position))
    }

    func setScrolledFromTop(_ scrolled: Bool) {
        guard isScrolledFromTop != scrolled else { return }
        let wasFrozen = isOrderFrozen
        isScrolledFromTop = scrolled
        if !isOrderFrozen {
            hasUserScrolledSinceTop = false
        }
        transitionOrderFreeze(from: wasFrozen, to: isOrderFrozen)
    }

    func resetScrollTracking() {
        isScrollActive = false
        isScrolledFromTop = false
        hasUserScrolledSinceTop = false
        lastScrollPosition = ConsoleListScrollPosition(offsetFromTop: 0)
        clearFrozenRanks()
    }

    private func resolvedScrolledFromTop(for position: ConsoleListScrollPosition) -> Bool {
        if position.isPastTopThreshold {
            return true
        }
        if position.isAtTopEdge {
            return false
        }
        return position.isPinnedAtOverflowBottom && hasUserScrolledSinceTop
    }

    private func transitionOrderFreeze(from wasFrozen: Bool, to nowFrozen: Bool) {
        if !wasFrozen, nowFrozen {
            if !lastDisplayedAgentIDs.isEmpty {
                frozenAgentRanks = Dictionary(
                    lastDisplayedAgentIDs.enumerated().map { ($0.element, $0.offset) },
                    uniquingKeysWith: { first, _ in first })
                nextFrozenAgentRank = lastDisplayedAgentIDs.count
            }
            if !lastDisplayedWorkspaceIDs.isEmpty {
                frozenWorkspaceRanks = Dictionary(
                    lastDisplayedWorkspaceIDs.enumerated().map { ($0.element, $0.offset) },
                    uniquingKeysWith: { first, _ in first })
                nextFrozenWorkspaceRank = lastDisplayedWorkspaceIDs.count
            }
        } else if wasFrozen, !nowFrozen {
            let shouldFlush = hadDeferredReorder
            clearFrozenRanks(preservingLastDisplayed: !shouldFlush)
            if shouldFlush {
                orderFreezeGeneration &+= 1
            }
        }
    }

    private func clearFrozenRanks(preservingLastDisplayed: Bool = false) {
        frozenAgentRanks.removeAll(keepingCapacity: true)
        nextFrozenAgentRank = 0
        frozenWorkspaceRanks.removeAll(keepingCapacity: true)
        nextFrozenWorkspaceRank = 0
        if !preservingLastDisplayed {
            lastDisplayedAgentIDs.removeAll(keepingCapacity: true)
            lastDisplayedWorkspaceIDs.removeAll(keepingCapacity: true)
        }
        hadDeferredReorder = false
        cachedFilteredSlice = nil
        cachedConsoleSections = nil
        cachedConsoleWorkspaceCards = nil
    }

    /// Returns `agents` in canonical priority order when at the top of the list,
    /// or preserves each live Agent's visual rank while updating its fields in
    /// place while scrolling or viewing mid-list.
    func orderedAgents(
        _ agents: [ConsoleAgent],
        searchQuery: String = ""
    ) -> [ConsoleAgent] {
        _ = orderFreezeGeneration
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSearch != lastOrderSearchQuery {
            lastOrderSearchQuery = trimmedSearch
            clearFrozenRanks()
        }
        guard isOrderFrozen else {
            lastDisplayedAgentIDs = agents.map(\.id)
            frozenAgentRanks.removeAll(keepingCapacity: true)
            nextFrozenAgentRank = 0
            hadDeferredReorder = false
            return agents
        }
        if frozenAgentRanks.isEmpty {
            let seed = lastDisplayedAgentIDs.isEmpty ? agents.map(\.id) : lastDisplayedAgentIDs
            frozenAgentRanks = Dictionary(
                seed.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first })
            nextFrozenAgentRank = seed.count
        }
        for agent in agents where frozenAgentRanks[agent.id] == nil {
            frozenAgentRanks[agent.id] = nextFrozenAgentRank
            nextFrozenAgentRank += 1
        }
        let ordered = agents.sorted {
            (frozenAgentRanks[$0.id] ?? Int.max) < (frozenAgentRanks[$1.id] ?? Int.max)
        }
        if !hadDeferredReorder, ordered.map(\.id) != agents.map(\.id) {
            hadDeferredReorder = true
        }
        lastDisplayedAgentIDs = ordered.map(\.id)
        return ordered
    }

    func orderedAgents(in console: ConsoleStore, searchQuery: String = "") -> [ConsoleAgent] {
        let agents = rows(in: console)
        let pinsID = ObjectIdentifier(console.pins)
        let pinsRevision = console.pins.revision
        let displayedPins = Self.displayedPinOrder(in: agents, pins: console.pins)
        if let last = lastPinsState {
            if last.id != pinsID {
                clearFrozenRanks()
            } else if last.revision != pinsRevision {
                let trackedIDs = frozenAgentRanks.isEmpty ? Set(lastDisplayedAgentIDs) : Set(frozenAgentRanks.keys)
                let sharedIDs = Set(agents.lazy.map(\.id)).intersection(trackedIDs)
                let previousSharedPins = last.displayedPins.filter { sharedIDs.contains($0) }
                let currentSharedPins = displayedPins.filter { sharedIDs.contains($0) }
                if previousSharedPins != currentSharedPins {
                    clearFrozenRanks()
                }
            }
        }
        lastPinsState = (pinsID, pinsRevision, displayedPins)
        return orderedAgents(agents, searchQuery: searchQuery)
    }

    private static func displayedPinOrder(
        in agents: [ConsoleAgent],
        pins: PinnedAgentsStore
    ) -> [ConsoleAgent.ID] {
        var pinned: [(rank: Int, id: ConsoleAgent.ID)] = []
        for agent in agents {
            if let rank = pins.pinRank(hostID: agent.hostID, paneID: agent.id.paneID) {
                pinned.append((rank, agent.id))
            }
        }
        pinned.sort { $0.rank < $1.rank }
        return pinned.map(\.id)
    }

    /// Memoizes Host-filtered, searched, and status-filtered Agent lists across
    /// repeated intra-frame reads (such as iPadOS key-command menu validation).
    func filteredAgentSlice(
        in console: ConsoleStore,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = ""
    ) -> FilteredAgentSlice {
        let freezeGen = orderFreezeGeneration
        let statusFilter = self.statusFilter
        let showsUnreadOnly = self.showsUnreadOnly
        let recentWindow = self.recentWindow
        let now = Date()
        let recentBucket = recentWindow == nil ? 0 : Int(now.timeIntervalSinceReferenceDate / 30)
        let switcherOrder = syncListOrder(with: console)
        let agentsRevision = console.switcherAgentsRevision
        let unreadRevision: UInt64 = showsUnreadOnly ? console.unread.revision : 0
        let pinsRevision = console.pins.revision
        let trimmedSearch = searchQuery.isEmpty ? "" : searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = FilteredAgentSliceKey(
            consoleID: ObjectIdentifier(console),
            pinsID: ObjectIdentifier(console.pins),
            pinsRevision: pinsRevision,
            unreadID: ObjectIdentifier(console.unread),
            unreadRevision: unreadRevision,
            orderFreezeGeneration: freezeGen,
            isOrderFrozen: isOrderFrozen,
            switcherOrder: switcherOrder,
            switcherAgentsRevision: agentsRevision,
            filteredHostIDs: filteredHostIDs,
            trimmedSearch: trimmedSearch,
            statusFilter: statusFilter,
            showsUnreadOnly: showsUnreadOnly,
            recentWindow: recentWindow,
            recentBucket: recentBucket)
        if let cached = cachedFilteredSlice, cached.key == key {
            return cached.value
        }
        return PerfTrace.span("console.list.filtered-agents") {
            let ordered = orderedAgents(in: console, searchQuery: trimmedSearch)
            let unreadAgentIDs: Set<ConsoleAgent.ID> = showsUnreadOnly
                ? Set(ordered.lazy.map(\.id).filter { console.unread.isUnread($0) })
                : []
            let activityDates: [ConsoleAgent.ID: Date] = recentWindow == nil
                ? [:]
                : Dictionary(
                    ordered.compactMap { row in
                        console.recentActivityDate(for: row).map { (row.id, $0) }
                    },
                    uniquingKeysWith: { max($0, $1) })
            let hostFiltered =
                filteredHostIDs.isEmpty
                ? ordered
                : ordered.filter { filteredHostIDs.contains($0.hostID) }
            let searched =
                trimmedSearch.isEmpty
                ? hostFiltered
                : ordered.filter { $0.matchesAgentSearch(trimmedSearch) }
            let filtered =
                (!trimmedSearch.isEmpty || !hasAgentFilter)
                ? searched
                : searched.filter {
                    admitsAgent($0, unreadAgentIDs: unreadAgentIDs, activityDates: activityDates, now: now)
                }
            let slice = FilteredAgentSlice(
                hostFiltered: hostFiltered,
                searched: searched,
                filtered: filtered,
                filteredIDs: filtered.map(\.id))
            cachedFilteredSlice = (key, slice)
            return slice
        }
    }

    /// Memoized program qualifiers for rows sharing a headline. Status flips
    /// skip `AgentCardPresentation` completely unless the layout renders status
    /// text in its fields.
    func titleQualifiers(
        for agents: [ConsoleAgent],
        isByWorkspace: Bool,
        savedStructures: [Host.ID: [ChatCachedWorkspace]] = [:],
        rowLayout: (Host.ID) -> AgentRowLayout
    ) -> [ConsoleAgent.ID: String] {
        var layouts: [Host.ID: AgentRowLayout] = [:]
        var layoutReadsStatus: [Host.ID: Bool] = [:]
        var checkoutPathsByHost: [Host.ID: [String: String]] = [:]
        if isByWorkspace, !savedStructures.isEmpty {
            checkoutPathsByHost.reserveCapacity(savedStructures.count)
            for (hostID, workspaces) in savedStructures {
                var byWorkspaceID: [String: String] = [:]
                byWorkspaceID.reserveCapacity(workspaces.count)
                for workspace in workspaces where byWorkspaceID[workspace.id] == nil {
                    byWorkspaceID[workspace.id] = workspace.checkout.checkoutPath
                }
                checkoutPathsByHost[hostID] = byWorkspaceID
            }
        }
        var resolved: [QualifierResolvedEntry] = []
        resolved.reserveCapacity(agents.count)

        for agent in agents {
            let layout = layouts[agent.hostID] ?? {
                let value = rowLayout(agent.hostID)
                layouts[agent.hostID] = value
                return value
            }()
            let readsStatus = layoutReadsStatus[agent.hostID] ?? {
                let value = Self.layoutRendersStatus(layout)
                layoutReadsStatus[agent.hostID] = value
                return value
            }()
            let checkoutPath = isByWorkspace
                ? (agent.checkoutPath
                    ?? checkoutPathsByHost[agent.hostID]?[agent.agent.workspaceID])
                : nil
            let key = QualifierAgentKey(
                isByWorkspace: isByWorkspace,
                checkoutPath: checkoutPath,
                layout: layout,
                hostName: agent.hostName,
                backend: agent.backend,
                hostUsername: agent.hostUsername,
                workspaceLabel: agent.workspaceLabel,
                tabLabel: agent.tabLabel,
                paneLabel: agent.paneLabel,
                tabPosition: agent.tabPosition,
                workspaceTabCount: agent.workspaceTabCount,
                repoName: agent.repoName,
                kind: agent.agent.kind,
                name: agent.agent.name,
                title: agent.agent.title,
                paneTitle: agent.agent.paneTitle,
                terminalTitle: agent.agent.terminalTitle,
                terminalTitleStripped: agent.agent.terminalTitleStripped,
                cwd: agent.agent.cwd,
                tokens: agent.agent.tokens,
                status: readsStatus ? agent.agent.status : nil)

            let shown: AgentTitleQualifier.Shown
            if cachedQualifierByAgent[agent.id] == key,
                let cached = cachedQualifierShownByAgent[agent.id]
            {
                shown = cached
            } else {
                let card = AgentCardPresentation(
                    agent: agent, layout: layout,
                    hiding: isByWorkspace
                        ? ConsoleWorkspaceCard.hiddenTokens(
                            for: agent, checkoutPath: checkoutPath, showsHost: false)
                        : [],
                    leadsWithMark: true)
                shown = .init(title: card.headline, namesAgent: card.cardNamesAgent)
                cachedQualifierByAgent[agent.id] = key
                cachedQualifierShownByAgent[agent.id] = shown
            }
            resolved.append(QualifierResolvedEntry(
                id: agent.id,
                title: shown.title,
                namesAgent: shown.namesAgent,
                program: AgentNotificationIdentity.kindLabel(agent.agent.kind)))
        }

        if resolved == cachedQualifierResolved {
            return cachedQualifiers
        }
        if cachedQualifierByAgent.count > agents.count * 2 + 16 {
            let live = Set(agents.map(\.id))
            cachedQualifierByAgent = cachedQualifierByAgent.filter { live.contains($0.key) }
            cachedQualifierShownByAgent = cachedQualifierShownByAgent.filter { live.contains($0.key) }
        }
        let programsByTitle = Dictionary(grouping: resolved, by: \.title)
            .mapValues { Set($0.map(\.program)) }
        var qualifiers: [ConsoleAgent.ID: String] = [:]
        for entry in resolved where !entry.namesAgent {
            guard let programs = programsByTitle[entry.title], programs.count > 1 else { continue }
            qualifiers[entry.id] = entry.program
        }
        cachedQualifierResolved = resolved
        cachedQualifiers = qualifiers
        return qualifiers
    }

    private static func layoutRendersStatus(_ layout: AgentRowLayout) -> Bool {
        let allRows = layout.rows + layout.rowsByAgent.values.flatMap { $0 } + (layout.trailing ?? [])
        return allRows.contains { row in
            row.contains { field in
                switch field.token {
                case .status, .stateText, .stateIcon, .statusBadge: true
                default: false
                }
            }
        }
    }

    /// Hosts follow the Hosts tab's order; within each Host, Workspaces across
    /// its Servers follow their first Agent in the supplied priority order. A
    /// Workspace is one Server's, so two of the same name on two Servers of a
    /// Host are two sections, both under the Host's name. Grouping never
    /// re-sorts Agents or pins.
    /// `savedStructures` holds the Workspace structure of each Host whose
    /// rows may be saved Chat entries, which report no checkout: its
    /// Workspaces had Agents at the last snapshot and count as Workspaces
    /// with Agents, so the cards keep the shape the live Agents gave them.
    func workspaceSections(
        hosts: [Host], agents: [ConsoleAgent],
        savedStructures: [Host.ID: [ChatCachedWorkspace]] = [:],
        filteredHostIDs: Set<Host.ID> = [], searchQuery: String = "",
        unreadAgentIDs: Set<ConsoleAgent.ID> = [],
        activityDates: [ConsoleAgent.ID: Date] = [:],
        now: Date = Date()
    ) -> [ConsoleWorkspaceSection] {
        let hasSearchQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isSearching = hasSearchQuery || hasAgentFilter
        let effectiveAgents = orderedAgents(agents, searchQuery: searchQuery)
        let collapsedIDs = collapsedWorkspaceIDs
        let searched = searchedAgents(
            effectiveAgents,
            searchQuery: searchQuery,
            unreadAgentIDs: unreadAgentIDs,
            activityDates: activityDates,
            now: now)
        let groups = ConsoleHostSectionGroup.grouping(
            hasSearchQuery
                ? hosts
                : hosts.filter { filteredHostIDs.isEmpty || filteredHostIDs.contains($0.id) })
        let freezeSections = isOrderFrozen
        if freezeSections, frozenWorkspaceRanks.isEmpty, !lastDisplayedWorkspaceIDs.isEmpty {
            frozenWorkspaceRanks = Dictionary(
                lastDisplayedWorkspaceIDs.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first })
            nextFrozenWorkspaceRank = lastDisplayedWorkspaceIDs.count
        }

        let projected = Self.projectWorkspaceSections(groups: groups, effectiveAgents: effectiveAgents,
            searched: searched, savedStructures: savedStructures, collapsedIDs: collapsedIDs,
            isSearching: isSearching, frozen: freezeSections ? self : nil)
        lastDisplayedWorkspaceIDs = projected.map(\.id)
        if !freezeSections {
            frozenWorkspaceRanks.removeAll(keepingCapacity: true)
            nextFrozenWorkspaceRank = 0
        }
        return projected
    }

    private static func projectWorkspaceSections(
        groups: [ConsoleHostSectionGroup], effectiveAgents: [ConsoleAgent], searched: [ConsoleAgent],
        savedStructures: [Host.ID: [ChatCachedWorkspace]], collapsedIDs: Set<ConsoleWorkspaceSection.ID>,
        isSearching: Bool, frozen: ConsoleListPresentationStore?
    ) -> [ConsoleWorkspaceSection] {
        let agentsByHost = Dictionary(grouping: searched, by: \.hostID)
        let agentPositions = Dictionary(searched.enumerated().map { ($0.element.id, $0.offset) },
                                        uniquingKeysWith: { first, _ in first })
        var seenHostIDs: Set<Host.ID> = []
        return groups.flatMap { group -> [ConsoleWorkspaceSection] in
            let serverTrees = group.servers.enumerated().flatMap { serverOffset, host
                -> [(rank: Int, serverOffset: Int, treeOffset: Int, sections: [ConsoleWorkspaceSection])] in
                guard seenHostIDs.insert(host.id).inserted else { return [] }
                let hostAgents = agentsByHost[host.id] ?? []
                let buckets = Dictionary(grouping: hostAgents, by: \.agent.workspaceID)
                var order: [String] = []
                var seenOrder: Set<String> = []
                for agent in hostAgents where seenOrder.insert(agent.agent.workspaceID).inserted {
                    order.append(agent.agent.workspaceID)
                }

                // Nesting is decided on every Agent of the Host, so a search
                // that matches only a worktree still finds its main checkout.
                // Workspaces exist here only through their Agents, or through
                // the saved structure, whose Workspaces had Agents at the last
                // snapshot: a main checkout with neither is not projected and
                // cannot be a parent.
                let everyAgent = effectiveAgents.filter { $0.hostID == host.id }
                let allBuckets = Dictionary(grouping: everyAgent, by: \.agent.workspaceID)
                let saved = savedStructures[host.id] ?? []
                let savedByID = Dictionary(saved.map { ($0.id, $0) }) { first, _ in first }
                var allOrder: [String] = []
                var seenAllOrder: Set<String> = []
                for agent in everyAgent where seenAllOrder.insert(agent.agent.workspaceID).inserted {
                    allOrder.append(agent.agent.workspaceID)
                }
                for workspace in saved where seenAllOrder.insert(workspace.id).inserted {
                    allOrder.append(workspace.id)
                }
                var checkoutCache: [String: RepositoryCheckout] = [:]
                checkoutCache.reserveCapacity(allOrder.count)
                for wsID in allOrder {
                    if let info = allBuckets[wsID]?.compactMap(\.repositoryCheckout).first ?? savedByID[wsID]?.checkout {
                        checkoutCache[wsID] = info
                    }
                }
                func checkout(_ workspaceID: String) -> RepositoryCheckout? {
                    checkoutCache[workspaceID]
                }
                var firstMainInOrder: [String: String] = [:]
                for wsID in order {
                    if let info = checkoutCache[wsID], !info.isLinkedWorktree, firstMainInOrder[info.repoKey] == nil {
                        firstMainInOrder[info.repoKey] = wsID
                    }
                }
                var firstMainInAllOrder: [String: String] = [:]
                for wsID in allOrder {
                    if let info = checkoutCache[wsID], !info.isLinkedWorktree, firstMainInAllOrder[info.repoKey] == nil {
                        firstMainInAllOrder[info.repoKey] = wsID
                    }
                }
                func parent(of workspaceID: String) -> String? {
                    guard let info = checkout(workspaceID), info.isLinkedWorktree else { return nil }
                    return firstMainInOrder[info.repoKey] ?? firstMainInAllOrder[info.repoKey]
                }
                var parentOf: [String: String] = [:]
                for workspaceID in order {
                    if let parent = parent(of: workspaceID) { parentOf[workspaceID] = parent }
                }
                var childrenOf: [String: [String]] = [:]
                for workspaceID in order {
                    if let parent = parentOf[workspaceID] { childrenOf[parent, default: []].append(workspaceID) }
                }
                // A saved worktree none of whose Agents is listed yet still makes
                // its main checkout's card a repository's. It has no rows; a
                // search, which lists only matches, leaves it out.
                if !isSearching {
                    for workspace in saved where buckets[workspace.id] == nil {
                        guard let parent = parent(of: workspace.id) else { continue }
                        parentOf[workspace.id] = parent
                        childrenOf[parent, default: []].append(workspace.id)
                    }
                }

                func members(_ workspaceID: String) -> [ConsoleAgent] { buckets[workspaceID] ?? [] }
                func section(_ workspaceID: String) -> ConsoleWorkspaceSection {
                    let label = ((allBuckets[workspaceID] ?? []).map(\.workspaceLabel) + [savedByID[workspaceID]?.label])
                        .compactMap { $0 }
                        .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    let id = ConsoleWorkspaceSection.ID(hostID: host.id, workspaceID: workspaceID)
                    let parentID = parentOf[workspaceID].map {
                        ConsoleWorkspaceSection.ID(hostID: host.id, workspaceID: $0)
                    }
                    var section = ConsoleWorkspaceSection(
                        id: id, title: label ?? (workspaceID.isEmpty ? String(localized: "Unknown Workspace") : workspaceID),
                        hostName: host.hostName, agents: members(workspaceID),
                        isCollapsed: !isSearching && collapsedIDs.contains(id),
                        parentID: parentID)
                    if let info = checkout(workspaceID) {
                        section.checkout = info
                        // Every Agent of a Host shortens its paths alike.
                        section.pathText = (allBuckets[workspaceID]?.first ?? everyAgent.first)?
                            .displayPath(info.checkoutPath)
                    }
                    return section
                }

                var emitted: Set<String> = []
                var trees: [[ConsoleWorkspaceSection]] = []
                for workspaceID in order {
                    let top = parentOf[workspaceID] ?? workspaceID
                    guard emitted.insert(top).inserted else { continue }
                    var tree = [section(top)]
                    var children = [ConsoleWorkspaceSection]()
                    for child in childrenOf[top] ?? [] where emitted.insert(child).inserted {
                        children.append(section(child))
                    }
                    if let frozen {
                        for item in [tree[0]] + children where frozen.frozenWorkspaceRanks[item.id] == nil {
                            frozen.frozenWorkspaceRanks[item.id] = frozen.nextFrozenWorkspaceRank
                            frozen.nextFrozenWorkspaceRank += 1
                        }
                        let canonicalChildren = children.map(\.id)
                        children.sort {
                            (frozen.frozenWorkspaceRanks[$0.id] ?? Int.max) < (frozen.frozenWorkspaceRanks[$1.id] ?? Int.max)
                        }
                        if !frozen.hadDeferredReorder, children.map(\.id) != canonicalChildren {
                            frozen.hadDeferredReorder = true
                        }
                    }
                    tree.append(contentsOf: children)
                    trees.append(tree)
                }
                return trees.enumerated().map { treeOffset, tree in
                    let rank: Int
                    if let frozen, let first = tree.first {
                        rank = frozen.frozenWorkspaceRanks[first.id] ?? Int.max
                    } else {
                        rank = tree.lazy.flatMap(\.agents).compactMap { agentPositions[$0.id] }.min() ?? Int.max
                    }
                    return (rank, serverOffset, treeOffset, tree)
                }
            }
            if group.servers.count <= 1 && frozen == nil {
                return serverTrees.flatMap(\.sections)
            }
            let sortedTrees = serverTrees
                .sorted { ($0.rank, $0.serverOffset, $0.treeOffset) < ($1.rank, $1.serverOffset, $1.treeOffset) }
            if let frozen, !frozen.hadDeferredReorder,
                sortedTrees.map({ $0.sections.first?.id }) != serverTrees.map({ $0.sections.first?.id })
            {
                frozen.hadDeferredReorder = true
            }
            return sortedTrees.flatMap(\.sections)
        }
    }

    func toggleWorkspace(_ id: ConsoleWorkspaceSection.ID) {
        if !collapsedWorkspaceIDs.insert(id).inserted {
            collapsedWorkspaceIDs.remove(id)
        }
        collapsedWorkspacesRevision &+= 1
        let sorted = collapsedWorkspaceIDs.sorted {
            ($0.hostID.uuidString, $0.workspaceID) < ($1.hostID.uuidString, $1.workspaceID)
        }
        defaults.set(try? JSONEncoder().encode(sorted), forKey: Self.collapsedWorkspacesDefaultsKey)
    }

    static func switcherRows(
        _ order: AgentSwitcherOrder, priority: [ConsoleAgent], desktop: [ConsoleAgent], hosts: [Host],
        saved: [Host.ID: [ChatCachedWorkspace]], pins: PinnedAgentsStore, activity: [ConsoleAgent.ID: Int]
    ) -> [ConsoleAgent] {
        let ordered: [ConsoleAgent]
        switch order {
        case .recentActivity:
            // Swift's stable sort retains desktop order on equal or missing timestamps.
            ordered = desktop.sorted { (activity[$0.id] ?? -1) > (activity[$1.id] ?? -1) }
        case .name:
            let names = desktop.map { row in
                let title = row.agent.terminalTitleStripped?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (row, title.isEmpty ? row.agent.displayName : title)
            }
            ordered = names.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map(\.0)
        case .workspace:
            ordered = projectWorkspaceSections(groups: ConsoleHostSectionGroup.grouping(hosts),
                effectiveAgents: priority, searched: priority, savedStructures: saved,
                collapsedIDs: [], isSearching: false, frozen: nil).flatMap(\.agents)
        case .host:
            ordered = ConsoleHostSectionGroup.grouping(hosts).flatMap { group in
                let ids = Set(group.servers.map(\.id))
                return priority.filter { ids.contains($0.hostID) }
            }
        }
        var pinned: [(rank: Int, row: ConsoleAgent)] = []
        var unpinned: [ConsoleAgent] = []
        for row in ordered {
            if let rank = pins.pinRank(hostID: row.hostID, paneID: row.id.paneID) {
                pinned.append((rank, row))
            } else {
                unpinned.append(row)
            }
        }
        return pinned.sorted { $0.rank < $1.rank }.map { $0.row } + unpinned
    }

    private static let switcherOrderKey = "console-list.switcher-order"

    static func switcherOrder(in defaults: UserDefaults) -> AgentSwitcherOrder {
        defaults.string(forKey: switcherOrderKey).flatMap(AgentSwitcherOrder.init(rawValue:)) ?? .recentActivity
    }

    static func saveSwitcherOrder(_ order: AgentSwitcherOrder, in defaults: UserDefaults) {
        defaults.set(order.rawValue, forKey: switcherOrderKey)
    }

    private static let modeDefaultsKey = "console-list.presentation-mode"
    private static let collapsedHostsDefaultsKey = "console-list.collapsed-hosts"
    private static let collapsedWorkspacesDefaultsKey = "console-list.collapsed-workspaces"
    private static let hostFilterDefaultsKey = "console-list.host-filter"
    private static let statusFilterDefaultsKey = "console-list.status-filter"
    private static let unreadFilterDefaultsKey = "console-list.unread-filter"
    private static let recentWindowDefaultsKey = "console-list.recent-window-minutes"

    /// The Hosts both lists show, held as the records of their Servers: a
    /// record's id outlasts an edit of its Host, and any one of them selects
    /// the whole Host (ADR 0047). Empty shows every Host.
    private(set) var hostFilter: Set<Host.ID>

    func setHostFilter(_ hostIDs: Set<Host.ID>) {
        guard hostFilter != hostIDs else { return }
        clearFrozenRanks()
        hostFilter = hostIDs
        persistHostFilter()
    }

    /// Selects `host` with every Server it has on, or drops it.
    func toggleHostFilter(_ host: HostMachine) {
        setHostFilter(host.toggled(in: hostFilter))
    }

    func clearHostFilter() {
        guard !hostFilter.isEmpty else { return }
        clearFrozenRanks()
        hostFilter = []
        defaults.removeObject(forKey: Self.hostFilterDefaultsKey)
    }

    /// Settles the filter on `hosts`, the records of the Servers that are on.
    /// A selected Host holds every one of its Servers, so a Server turned on
    /// later shows too, and a selection saved when the filter listed each
    /// Server selects that Server's Host. A Host with no Server left drops
    /// out; the last one falls back to All Hosts. So does a filter with one
    /// Host left to list, which the filter no longer offers: it would show
    /// what All Hosts shows while reading as filtered, with nothing to clear
    /// it, and would hide a Host added later.
    func pruneHostFilter(keeping hosts: [Host]) {
        let machines = HostMachine.grouped(hosts)
        guard machines.count > 1 else {
            clearHostFilter()
            return
        }
        let filter = hostFilter
        setHostFilter(Set(machines.filter { $0.isSelected(by: filter) }.flatMap(\.servers).map(\.id)))
    }

    private func persistHostFilter() {
        if hostFilter.isEmpty {
            defaults.removeObject(forKey: Self.hostFilterDefaultsKey)
        } else {
            defaults.set(hostFilter.map(\.uuidString).sorted(), forKey: Self.hostFilterDefaultsKey)
        }
    }

    /// The statuses the Agents list shows; empty shows every Agent.
    private(set) var statusFilter: Set<ConsoleAgentStatusFilter>
    /// Whether the Agents list includes unread Agents alongside any selected statuses (OR).
    private(set) var showsUnreadOnly: Bool
    /// Optional lookback window for keeping active or recently active/completed sessions.
    private(set) var recentWindow: ConsoleRecentActivityWindow?

    var hasAgentFilter: Bool { !statusFilter.isEmpty || showsUnreadOnly || recentWindow != nil }

    static func unreadFilterTitle(count: Int) -> String {
        String(localized: "Unread (\(count))")
    }

    func toggleStatusFilter(_ filter: ConsoleAgentStatusFilter) {
        clearFrozenRanks()
        if !statusFilter.insert(filter).inserted { statusFilter.remove(filter) }
        if statusFilter.isEmpty {
            defaults.removeObject(forKey: Self.statusFilterDefaultsKey)
        } else {
            defaults.set(statusFilter.map(\.rawValue).sorted(), forKey: Self.statusFilterDefaultsKey)
        }
    }

    func toggleUnreadFilter() {
        setUnreadFilter(!showsUnreadOnly)
    }

    func setUnreadFilter(_ enabled: Bool) {
        guard showsUnreadOnly != enabled else { return }
        clearFrozenRanks()
        showsUnreadOnly = enabled
        if enabled {
            defaults.set(true, forKey: Self.unreadFilterDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.unreadFilterDefaultsKey)
        }
    }

    func setRecentWindow(_ window: ConsoleRecentActivityWindow?) {
        guard recentWindow != window else { return }
        clearFrozenRanks()
        recentWindow = window
        if let window {
            defaults.set(window.rawValue, forKey: Self.recentWindowDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.recentWindowDefaultsKey)
        }
    }

    func clearStatusFilter() {
        clearFrozenRanks()
        statusFilter = []
        defaults.removeObject(forKey: Self.statusFilterDefaultsKey)
    }

    func clearAgentFilters() {
        clearStatusFilter()
        setUnreadFilter(false)
        setRecentWindow(nil)
    }

    /// Applies the Agent Status choices as a union (OR) across any selected
    /// statuses and Unread, then intersects with the optional Recent activity
    /// window when enabled.
    func admitsAgent(
        _ agent: ConsoleAgent,
        unreadAgentIDs: Set<ConsoleAgent.ID>,
        activityDates: [ConsoleAgent.ID: Date] = [:],
        now: Date = Date()
    ) -> Bool {
        if !statusFilter.isEmpty || showsUnreadOnly {
            let matchesStatus = !statusFilter.isEmpty
                && statusFilter.contains(ConsoleAgentStatusFilter(agent.agent.status))
            let matchesUnread = showsUnreadOnly && unreadAgentIDs.contains(agent.id)
            guard matchesStatus || matchesUnread else { return false }
        }
        if let recentWindow {
            return recentWindow.admits(agent, lastActivity: activityDates[agent.id], now: now)
        }
        return true
    }

    private(set) var mode: ConsoleListPresentationMode
    private var collapsedHostIDs: Set<Host.ID>
    private var collapsedHostsRevision: UInt64 = 0
    private var collapsedWorkspaceIDs: Set<ConsoleWorkspaceSection.ID>
    private var collapsedWorkspacesRevision: UInt64 = 0
    // UserDefaults is documented thread-safe; Sendable modulo that promise.
    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode =
            defaults.string(forKey: Self.modeDefaultsKey)
            .flatMap(ConsoleListPresentationMode.init(rawValue:)) ?? .flat
        collapsedHostIDs = Set(
            (defaults.stringArray(forKey: Self.collapsedHostsDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:)))
        collapsedWorkspaceIDs = Set(
            defaults.data(forKey: Self.collapsedWorkspacesDefaultsKey)
                .flatMap { try? JSONDecoder().decode([ConsoleWorkspaceSection.ID].self, from: $0) } ?? [])
        hostFilter = Set(
            (defaults.stringArray(forKey: Self.hostFilterDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:)))
        statusFilter = Set(
            (defaults.stringArray(forKey: Self.statusFilterDefaultsKey) ?? [])
                .compactMap(ConsoleAgentStatusFilter.init(rawValue:)))
        showsUnreadOnly = defaults.bool(forKey: Self.unreadFilterDefaultsKey)
        let savedMinutes = defaults.integer(forKey: Self.recentWindowDefaultsKey)
        recentWindow = savedMinutes > 0 ? ConsoleRecentActivityWindow(rawValue: savedMinutes) : nil
    }

    func select(_ mode: ConsoleListPresentationMode) {
        guard mode != self.mode else { return }
        resetScrollTracking()
        self.mode = mode
        defaults.set(mode.rawValue, forKey: Self.modeDefaultsKey)
    }

    /// Whether the Host whose Servers have the records `hostIDs` is folded:
    /// any of them is, as the Host filter reads a Host (ADR 0047). A Host
    /// folded while the list showed a section for each Server stays folded
    /// if any of them was.
    func isCollapsed(_ hostIDs: [Host.ID]) -> Bool {
        hostIDs.contains(where: collapsedHostIDs.contains)
    }

    /// Folds one record's section, as a build that listed a section for
    /// each Server saved it.
    func setCollapsed(_ collapsed: Bool, for hostID: Host.ID) {
        let changed: Bool
        if collapsed {
            changed = collapsedHostIDs.insert(hostID).inserted
        } else {
            changed = collapsedHostIDs.remove(hostID) != nil
        }
        guard changed else { return }
        collapsedHostsRevision &+= 1
        persistCollapsedHostIDs()
    }

    /// Unfolds the Host of `hostIDs` by dropping every one of them, or folds
    /// it by holding them all, so it stays folded while any Server is on and
    /// a build that lists each Server folds them all.
    func toggleCollapsed(_ hostIDs: [Host.ID]) {
        if isCollapsed(hostIDs) {
            collapsedHostIDs.subtract(hostIDs)
        } else {
            collapsedHostIDs.formUnion(hostIDs)
        }
        collapsedHostsRevision &+= 1
        persistCollapsedHostIDs()
    }

    /// Convenience contract for the Console UI. Reading these observable
    /// inputs on each render makes status, inventory, and membership changes
    /// re-project without a second cache to reconcile.
    func sections(
        hosts: [Host],
        console: ConsoleStore,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = ""
    ) -> [ConsoleHostSection] {
        sectionsWithVisibleIDs(
            hosts: hosts,
            console: console,
            filteredHostIDs: filteredHostIDs,
            searchQuery: searchQuery
        ).sections
    }

    func sectionsWithVisibleIDs(
        hosts: [Host],
        console: ConsoleStore,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = ""
    ) -> (sections: [ConsoleHostSection], visibleAgentIDs: [ConsoleAgent.ID]) {
        let freezeGen = orderFreezeGeneration
        let statusFilter = self.statusFilter
        let showsUnreadOnly = self.showsUnreadOnly
        let recentWindow = self.recentWindow
        let now = Date()
        let recentBucket = recentWindow == nil ? 0 : Int(now.timeIntervalSinceReferenceDate / 30)
        let collapsedHostsRev = self.collapsedHostsRevision
        let switcherOrder = syncListOrder(with: console)
        let agentsRevision = console.switcherAgentsRevision
        let hostListStateRev = console.hostListStateRevision
        let unreadRevision: UInt64 = showsUnreadOnly ? console.unread.revision : 0
        let pinsRevision = console.pins.revision
        let trimmedSearch = searchQuery.isEmpty ? "" : searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ConsoleSectionsCacheKey(
            consoleID: ObjectIdentifier(console),
            pinsID: ObjectIdentifier(console.pins),
            pinsRevision: pinsRevision,
            unreadID: ObjectIdentifier(console.unread),
            unreadRevision: unreadRevision,
            orderFreezeGeneration: freezeGen,
            isOrderFrozen: isOrderFrozen,
            switcherOrder: switcherOrder,
            switcherAgentsRevision: agentsRevision,
            hostListStateRevision: hostListStateRev,
            hosts: HostsCacheKey(hosts),
            filteredHostIDs: filteredHostIDs,
            trimmedSearch: trimmedSearch,
            statusFilter: statusFilter,
            showsUnreadOnly: showsUnreadOnly,
            recentWindow: recentWindow,
            recentBucket: recentBucket,
            collapsedHostsRevision: collapsedHostsRev)
        if let cached = cachedConsoleSections, cached.key == key {
            return (cached.sections, cached.visibleAgentIDs)
        }
        return PerfTrace.span("console.list.host-sections") {
            let hostStatuses = console.hostStatuses
            let awaitingSnapshot = console.hostsAwaitingSnapshot
            let issues = console.hostIssues(for: hosts)
            let ordered = orderedAgents(in: console, searchQuery: trimmedSearch)
            let unreadAgentIDs: Set<ConsoleAgent.ID> = showsUnreadOnly
                ? Set(ordered.lazy.map(\.id).filter { console.unread.isUnread($0) })
                : []
            let activityDates: [ConsoleAgent.ID: Date] = recentWindow == nil
                ? [:]
                : Dictionary(
                    ordered.compactMap { row in
                        console.recentActivityDate(for: row).map { (row.id, $0) }
                    },
                    uniquingKeysWith: { max($0, $1) })
            let issuesByHost = Dictionary(
                issues.map { ($0.hostID, $0) },
                uniquingKeysWith: { first, _ in first })
            let built = sections(
                hosts: hosts,
                agents: ordered,
                hostStatuses: hostStatuses,
                hostsAwaitingSnapshot: awaitingSnapshot,
                statusPresentations: issuesByHost,
                filteredHostIDs: filteredHostIDs,
                searchQuery: trimmedSearch,
                unreadAgentIDs: unreadAgentIDs,
                activityDates: activityDates,
                now: now)
            let visibleIDs = built.filter { !$0.isCollapsed }.flatMap { $0.agents.map(\.id) }
            cachedConsoleSections = (key, built, visibleIDs)
            return (built, visibleIDs)
        }
    }

    /// Reads the same inventory as `sections(hosts:console:)`, so saved Chat
    /// entry points of an unproven Host appear By Workspace too.
    func workspaceSections(
        hosts: [Host],
        console: ConsoleStore,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = ""
    ) -> [ConsoleWorkspaceSection] {
        let now = Date()
        let agents = orderedAgents(in: console, searchQuery: searchQuery)
        let unreadAgentIDs: Set<ConsoleAgent.ID> = showsUnreadOnly
            ? Set(agents.lazy.map(\.id).filter { console.unread.isUnread($0) })
            : []
        let activityDates: [ConsoleAgent.ID: Date] = recentWindow == nil
            ? [:]
            : Dictionary(
                agents.compactMap { row in
                    console.recentActivityDate(for: row).map { (row.id, $0) }
                },
                uniquingKeysWith: { max($0, $1) })
        return workspaceSections(
            hosts: hosts,
            agents: agents,
            savedStructures: console.savedWorkspaceStructures,
            filteredHostIDs: filteredHostIDs, searchQuery: searchQuery,
            unreadAgentIDs: unreadAgentIDs,
            activityDates: activityDates,
            now: now)
    }

    func workspaceCardsWithVisibleIDs(
        hosts: [Host],
        console: ConsoleStore,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = ""
    ) -> (cards: [ConsoleWorkspaceCard], visibleAgentIDs: [ConsoleAgent.ID]) {
        let freezeGen = orderFreezeGeneration
        let statusFilter = self.statusFilter
        let showsUnreadOnly = self.showsUnreadOnly
        let recentWindow = self.recentWindow
        let now = Date()
        let recentBucket = recentWindow == nil ? 0 : Int(now.timeIntervalSinceReferenceDate / 30)
        let collapsedWorkspacesRev = self.collapsedWorkspacesRevision
        let switcherOrder = syncListOrder(with: console)
        let agentsRevision = console.switcherAgentsRevision
        let savedStructuresRev = console.savedWorkspaceStructuresRevision
        let unreadRevision: UInt64 = showsUnreadOnly ? console.unread.revision : 0
        let pinsRevision = console.pins.revision
        let trimmedSearch = searchQuery.isEmpty ? "" : searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ConsoleWorkspaceCardsCacheKey(
            consoleID: ObjectIdentifier(console),
            pinsID: ObjectIdentifier(console.pins),
            pinsRevision: pinsRevision,
            unreadID: ObjectIdentifier(console.unread),
            unreadRevision: unreadRevision,
            orderFreezeGeneration: freezeGen,
            isOrderFrozen: isOrderFrozen,
            switcherOrder: switcherOrder,
            switcherAgentsRevision: agentsRevision,
            savedWorkspaceStructuresRevision: savedStructuresRev,
            hosts: HostsCacheKey(hosts),
            filteredHostIDs: filteredHostIDs,
            trimmedSearch: trimmedSearch,
            statusFilter: statusFilter,
            showsUnreadOnly: showsUnreadOnly,
            recentWindow: recentWindow,
            recentBucket: recentBucket,
            collapsedWorkspacesRevision: collapsedWorkspacesRev)
        if let cached = cachedConsoleWorkspaceCards, cached.key == key {
            return (cached.cards, cached.visibleAgentIDs)
        }
        return PerfTrace.span("console.list.workspace-cards") {
            let savedStructures = console.savedWorkspaceStructures
            let ordered = orderedAgents(in: console, searchQuery: trimmedSearch)
            let unreadAgentIDs: Set<ConsoleAgent.ID> = showsUnreadOnly
                ? Set(ordered.lazy.map(\.id).filter { console.unread.isUnread($0) })
                : []
            let activityDates: [ConsoleAgent.ID: Date] = recentWindow == nil
                ? [:]
                : Dictionary(
                    ordered.compactMap { row in
                        console.recentActivityDate(for: row).map { (row.id, $0) }
                    },
                    uniquingKeysWith: { max($0, $1) })
            let cards = ConsoleWorkspaceCard.cards(
                workspaceSections(
                    hosts: hosts,
                    agents: ordered,
                    savedStructures: savedStructures,
                    filteredHostIDs: filteredHostIDs,
                    searchQuery: trimmedSearch,
                    unreadAgentIDs: unreadAgentIDs,
                    activityDates: activityDates,
                    now: now))
            let visibleIDs = cards.flatMap(\.visibleAgentIDs)
            cachedConsoleWorkspaceCards = (key, cards, visibleIDs)
            return (cards, visibleIDs)
        }
    }

    /// Projects one section per Host, by its name, in the Hosts tab's order,
    /// holding the Servers it has on that `hosts` lists (ADR 0047). `agents`
    /// is already sorted by ConsoleStore; filtering it in-place keeps that
    /// exact relative order across every Server of the Host.
    func sections(
        hosts: [Host],
        agents: [ConsoleAgent],
        hostStatuses: [Host.ID: EventsSessionStatus] = [:],
        hostStandingFailures: [Host.ID: TransportError] = [:],
        hostsAwaitingSnapshot: Set<Host.ID> = [],
        hostSyncErrors: [Host.ID: String] = [:],
        statusPresentations: [Host.ID: ConsoleHostStatusPresentation]? = nil,
        filteredHostIDs: Set<Host.ID> = [],
        searchQuery: String = "",
        unreadAgentIDs: Set<ConsoleAgent.ID> = [],
        activityDates: [ConsoleAgent.ID: Date] = [:],
        now: Date = Date()
    ) -> [ConsoleHostSection] {
        // A status filter narrows like a query: only matches, never folded away.
        let hasSearchQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isNarrowed = hasSearchQuery || hasAgentFilter
        let effectiveAgents = orderedAgents(agents, searchQuery: searchQuery)
        let searched = searchedAgents(
            effectiveAgents,
            searchQuery: searchQuery,
            unreadAgentIDs: unreadAgentIDs,
            activityDates: activityDates,
            now: now)
        let agentsByHost = Dictionary(grouping: searched, by: \.hostID)
        let visible = hasSearchQuery
            ? hosts
            : hosts.filter { filteredHostIDs.isEmpty || filteredHostIDs.contains($0.id) }

        return ConsoleHostSectionGroup.grouping(visible).compactMap { group in
            guard let first = group.servers.first else { return nil }
            let servers = group.servers.map { host in
                let isAwaitingSnapshot = hostsAwaitingSnapshot.contains(host.id)
                let issue: ConsoleHostStatusPresentation? =
                    if let statusPresentations {
                        statusPresentations[host.id]
                    } else {
                        ConsoleHostStatusPresentation(
                            host: host,
                            status: hostStatuses[host.id],
                            standingFailure: hostStandingFailures[host.id],
                            isAwaitingSnapshot: isAwaitingSnapshot,
                            syncError: hostSyncErrors[host.id])
                    }
                return ConsoleHostServerState(
                    hostID: host.id, connectionStatus: hostStatuses[host.id],
                    isAwaitingSnapshot: isAwaitingSnapshot, issue: issue)
            }
            let hostAgents: [ConsoleAgent]
            if group.servers.count == 1 {
                hostAgents = agentsByHost[first.id] ?? []
            } else {
                let serverIDs = Set(group.servers.map(\.id))
                hostAgents = searched.filter { serverIDs.contains($0.hostID) }
            }
            // While searching, a section without a match leaves the list
            // whatever its Host's state (#292, #316): a query asks for Agents,
            // and Hosts that cannot answer only bury the matches. Without a
            // query a Host with no Agents stays visible while it has
            // something to say or could start one, and otherwise would be a
            // bare header.
            if hostAgents.isEmpty
                && (isNarrowed || !group.keepsEmptySection(servers, listsTerminals: false))
            {
                return nil
            }
            return ConsoleHostSection(
                hostID: first.id,
                hostName: group.name,
                servers: servers,
                agents: hostAgents,
                // A match is never hidden behind a collapsed Host.
                isCollapsed: !isNarrowed && isCollapsed(group.servers.map(\.id)),
                statusCounts: ConsoleHostAgentStatusCounts(agents: hostAgents))
        }
    }

    /// When a search query is typed, matches across all Agents regardless of
    /// active status, unread, or recent-window filters. Without a query,
    /// applies those filters in order.
    private func searchedAgents(
        _ agents: [ConsoleAgent],
        searchQuery: String,
        unreadAgentIDs: Set<ConsoleAgent.ID>,
        activityDates: [ConsoleAgent.ID: Date] = [:],
        now: Date = Date()
    ) -> [ConsoleAgent] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            return agents.filter { $0.matchesAgentSearch(trimmedQuery) }
        }
        return agents.filter {
            admitsAgent($0, unreadAgentIDs: unreadAgentIDs, activityDates: activityDates, now: now)
        }
    }

    private func persistCollapsedHostIDs() {
        defaults.set(
            collapsedHostIDs.map(\.uuidString).sorted(),
            forKey: Self.collapsedHostsDefaultsKey)
    }
}

/// How the Console's Host filter, a set of record ids, reads a Host: by the
/// Host, never by one of its Servers (ADR 0047).
extension HostMachine {
    /// Whether `filter` holds a record of any of this Host's Servers.
    func isSelected(by filter: Set<Host.ID>) -> Bool {
        servers.contains { filter.contains($0.id) }
    }

    /// `filter` with this Host dropped when it is selected, or else added with
    /// every Server it has on.
    func toggled(in filter: Set<Host.ID>) -> Set<Host.ID> {
        isSelected(by: filter)
            ? filter.subtracting(members.map(\.id))
            : filter.union(servers.map(\.id))
    }
}
