import Foundation

/// A post's id in the source that holds it: Antigravity's board numbers its posts, the swarm CLI's room keys them
/// by Redis stream id. Ids from different sources never compare equal.
enum SwarmPostID: Hashable, Sendable {
    case seq(Int)
    case stream(String)

    var displayLabel: String {
        switch self {
        case .seq(let seq): "#\(seq)"
        case .stream(let id):
            if let dash = id.firstIndex(of: "-") {
                "#\(id[id.index(after: dash)...])"
            } else {
                "#\(id)"
            }
        }
    }

    var accessibilityKey: String {
        switch self {
        case .seq(let seq): String(seq)
        case .stream(let id): id
        }
    }
}

/// Unified filter for board posts across both Antigravity and CLI room sources.
enum SwarmPostFilter: Equatable, Hashable, Sendable {
    case all
    case done
    case stall
    case channel(String)
    case author(String)

    func matches(_ post: SwarmPost) -> Bool {
        switch self {
        case .all:
            true
        case .done:
            post.isDone
        case .stall:
            post.isStall
        case .channel(let name):
            (post.channel ?? "main") == name
        case .author(let name):
            post.author.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    var scopeKey: String {
        switch self {
        case .all: "*"
        case .done: "done"
        case .stall: "stall"
        case .channel(let name): "ch:\(name)"
        case .author(let name): "au:\(name.lowercased())"
        }
    }

    struct Option: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case neutral
            case done
            case stall
            case archivedChannel
        }

        let filter: SwarmPostFilter
        let label: String
        let count: Int?
        let kind: Kind

        var id: SwarmPostFilter { filter }
    }

    static func options(
        posts: [SwarmPost],
        memberOrder: [String] = [],
        channelOrder: [(name: String, isArchived: Bool)] = [],
        includesCountsOnLoaded: Bool = false
    ) -> [Option] {
        var result: [Option] = [
            Option(
                filter: .all,
                label: String(localized: "All"),
                count: includesCountsOnLoaded ? posts.count : nil,
                kind: .neutral)
        ]

        var seenChannels: Set<String> = []
        if !channelOrder.isEmpty {
            for channel in channelOrder where seenChannels.insert(channel.name).inserted {
                result.append(
                    Option(
                        filter: .channel(channel.name),
                        label: "#\(channel.name)",
                        count: nil,
                        kind: channel.isArchived ? .archivedChannel : .neutral))
            }
        } else {
            var postChannels: [String] = []
            for post in posts {
                guard let channel = post.channel, !channel.isEmpty, seenChannels.insert(channel).inserted else { continue }
                postChannels.append(channel)
            }
            if postChannels.count >= 1 {
                for channel in postChannels.sorted() {
                    result.append(
                        Option(filter: .channel(channel), label: "#\(channel)", count: nil, kind: .neutral))
                }
            }
        }

        var doneCount = 0
        var stallCount = 0
        var postAuthors: Set<String> = []
        var authorAppearance: [String] = []
        for post in posts {
            if post.isDone { doneCount += 1 }
            if post.isStall { stallCount += 1 }
            if !post.author.isEmpty, postAuthors.insert(post.author.lowercased()).inserted {
                authorAppearance.append(post.author)
            }
        }
        if doneCount > 0 {
            result.append(Option(filter: .done, label: String(localized: "Done"), count: doneCount, kind: .done))
        }
        if stallCount > 0 {
            result.append(Option(filter: .stall, label: String(localized: "Stall"), count: stallCount, kind: .stall))
        }
        if authorAppearance.count >= 2 {
            var added: Set<String> = []
            for name in memberOrder + authorAppearance {
                let key = name.lowercased()
                if postAuthors.contains(key), added.insert(key).inserted {
                    result.append(Option(filter: .author(name), label: "@\(name)", count: nil, kind: .neutral))
                }
            }
        }

        return result.count > 1 ? result : []
    }
}

/// Neutral source contract shared by the Antigravity swarm sheet and CLI swarm rooms tab.
@MainActor
protocol SwarmSource: AnyObject {
    var id: String { get }
    var content: SwarmContent { get }
    var isOffline: Bool { get }
    var hasSystemAlerts: Bool { get }
    var activeCount: Int { get }
    var waitingCount: Int { get }
    var postCount: Int { get }
    var hasLoadedPosts: Bool { get }
    var loadError: String? { get }
    var canLoadOlderPosts: Bool { get }
    var isLoadingOlderPosts: Bool { get }
    var postAccessibilityPrefix: String { get }
    var availableRecipients: [String] { get }
    func refresh() async
    func loadOlderPosts() async
    func sendMessage(recipients: String, body: String) async throws
}

/// `SwarmSource` adapter over an Antigravity swarm snapshot.
@MainActor
final class AgySwarmSource: SwarmSource {
    let snapshot: AgySwarmSnapshot
    let isHostConnected: Bool
    let content: SwarmContent

    init(snapshot: AgySwarmSnapshot, isHostConnected: Bool) {
        self.snapshot = snapshot
        self.isHostConnected = isHostConnected
        self.content = SwarmContent(agy: snapshot)
    }

    var id: String { snapshot.id }
    var isOffline: Bool { !isHostConnected || !snapshot.isLive }
    var hasSystemAlerts: Bool { snapshot.hasSystemAlerts }
    var activeCount: Int { snapshot.taskWorkers.count { $0.status == .working } }
    var waitingCount: Int { snapshot.taskWorkers.count { $0.status == .waiting } }
    var postCount: Int { snapshot.postCount }
    var hasLoadedPosts: Bool { true }
    var loadError: String? { nil }
    var canLoadOlderPosts: Bool { false }
    var isLoadingOlderPosts: Bool { false }
    var postAccessibilityPrefix: String { "chat.swarm.post" }
    var availableRecipients: [String] { [] }
    func refresh() async {}
    func loadOlderPosts() async {}
    func sendMessage(recipients: String, body: String) async throws {
        throw SwarmRoomsError.invalidPost
    }
}

/// `SwarmSource` adapter over a CLI swarm room (`SwarmHiveStore`), covering both live and archived rooms.
@MainActor
final class RoomsSwarmSource: SwarmSource {
    let store: SwarmHiveStore

    init(store: SwarmHiveStore) {
        self.store = store
    }

    var id: String {
        switch store.source {
        case .live(let room): "live:\(room)"
        case .archived(let archiveID): "archived:\(archiveID)"
        }
    }

    var content: SwarmContent { SwarmContent(roomStore: store) }
    var isOffline: Bool { false }
    var hasSystemAlerts: Bool { (store.hive?.bees ?? []).contains { $0.status == .blocked } }
    var activeCount: Int { (store.hive?.bees ?? []).count { $0.status == .working } }
    var waitingCount: Int { (store.hive?.bees ?? []).count { $0.status == .waiting } }
    var postCount: Int { store.board.posts.count }
    var hasLoadedPosts: Bool { store.hasLoadedPosts }
    var loadError: String? { store.postsError }
    var canLoadOlderPosts: Bool { store.canLoadOlderPosts }
    var isLoadingOlderPosts: Bool { store.isLoadingOlderPosts }
    var postAccessibilityPrefix: String { "swarms.board.post" }
    var availableRecipients: [String] { store.availableRecipients }
    func refresh() async {
        if store.isArchived {
            await store.refreshBoard()
        } else {
            async let roster: Void = store.refresh()
            async let board: Void = store.refreshBoard()
            _ = await (roster, board)
        }
    }
    func loadOlderPosts() async { _ = await store.loadOlderPosts() }
    func sendMessage(recipients: String, body: String) async throws {
        try await store.sendMessage(recipients: recipients, body: body)
    }
}

struct SwarmPost: Identifiable, Equatable, Sendable {
    let id: SwarmPostID
    let author: String
    let recipients: String?
    let text: String
    let time: String?
    let channel: String?
    let isBrief: Bool
    let isDone: Bool
    let isStall: Bool
    let cited: [SwarmPostID]
}

struct SwarmMemberFact: Equatable, Sendable {
    let label: String
    let value: String
}

/// `id` is the member's key in its room's roster, and what the hive carries; it is unique even when a member has no
/// conversation yet. `conversationID` is Antigravity's, for opening the worker's sub-conversation.
struct SwarmMemberCard: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let conversationID: String?
    let status: SwarmHiveStatus
    let isCoordinator: Bool
    let isStuck: Bool
    let role: String?
    let track: String?
    let verified: Bool
    let model: String?
    let task: String?
    let lastPost: String?
    let facts: [SwarmMemberFact]
}

/// What a source can show beyond posts and members. A page or control that needs a capability the source lacks is
/// not offered.
struct SwarmCapabilities: OptionSet, Sendable {
    let rawValue: Int

    static let overview = SwarmCapabilities(rawValue: 1 << 0)
    static let memberPeek = SwarmCapabilities(rawValue: 1 << 1)
    static let citations = SwarmCapabilities(rawValue: 1 << 2)
    static let filters = SwarmCapabilities(rawValue: 1 << 3)
    static let posting = SwarmCapabilities(rawValue: 1 << 4)
    static let olderPosts = SwarmCapabilities(rawValue: 1 << 5)
    static let liveTail = SwarmCapabilities(rawValue: 1 << 6)
    static let terminal = SwarmCapabilities(rawValue: 1 << 7)
}

/// A room as one view draws it, whichever source it came from. A source's own extras stay with the source: the
/// Antigravity narrator overview and system alerts are read from its snapshot by the Overview page.
struct SwarmContent: Equatable, Sendable {
    let title: String
    let posts: [SwarmPost]
    let members: [SwarmMemberCard]
    let capabilities: SwarmCapabilities

    var hive: SwarmHive { SwarmHive(members: members.map(\.roomMember)) }
}

extension SwarmMemberCard {
    fileprivate var roomMember: SwarmRoomMember {
        SwarmRoomMember(
            id: name, present: status != .gone, state: status.roomState, doing: task,
            role: isCoordinator ? "coordinator" : role, track: track, model: model, verified: verified)
    }
}

extension SwarmHiveStatus {
    fileprivate var roomState: String? {
        switch self {
        case .working: "working"
        case .blocked: "blocked"
        case .retired: "retired"
        case .waiting, .gone: nil
        }
    }
}

extension SwarmContent {
    /// An Antigravity swarm's snapshot. Its members have a worker sub-conversation to open, its posts cite each other
    /// by number, and its overview is the narrator's.
    init(agy swarm: AgySwarmSnapshot) {
        let posts = swarm.boardPosts
        let bySeq = Dictionary(posts.map { ($0.seq, $0) }, uniquingKeysWith: { _, latest in latest })
        self.init(
            title: swarm.displayTitle,
            posts: posts.map { post in
                SwarmPost(
                    id: .seq(post.seq), author: post.agent, recipients: post.recipientSummary, text: post.text,
                    time: post.displayTime, channel: post.channel.isEmpty ? nil : post.channel, isBrief: post.isBrief,
                    isDone: post.isMarkedDone,
                    isStall: post.isMarkedStall, cited: post.rawCitedSeqs.map { .seq($0) })
            },
            members: swarm.members.map { member in
                SwarmMemberCard(
                    id: member.id, name: member.name, conversationID: member.conversationID.isEmpty ? nil : member.conversationID,
                    status: member.hiveStatus,
                    isCoordinator: member.isCoordinator, isStuck: member.isStuck,
                    role: member.role.isEmpty ? nil : member.role, track: nil, verified: false,
                    model: member.model.isEmpty ? nil : member.model, task: member.activity,
                    lastPost: bySeq[member.lastPostSeq]?.singleLinePreview,
                    facts: member.facts)
            },
            capabilities: [.overview, .memberPeek, .citations, .filters])
    }

    /// A CLI swarm room's content projected from `SwarmHiveStore` for both live and archived rooms.
    @MainActor
    init(roomStore: SwarmHiveStore) {
        let bees = roomStore.hive?.bees ?? []
        let members = bees.map { bee in
            SwarmMemberCard(
                id: bee.member.id,
                name: bee.member.id,
                conversationID: nil,
                status: bee.status,
                isCoordinator: bee.isQueen,
                isStuck: false,
                role: bee.member.role,
                track: bee.member.track,
                verified: bee.member.verified,
                model: bee.member.model,
                task: bee.member.doing.flatMap { $0.isEmpty ? nil : $0 },
                lastPost: roomStore.latestPosts[bee.member.id].map {
                    AgySwarmSnapshot.BoardMessage.singleLine($0.body, limit: 240)
                },
                facts: bee.member.harness.map { [SwarmMemberFact(label: "Harness", value: $0)] } ?? [])
        }
        let capabilities: SwarmCapabilities =
            roomStore.isArchived
            ? [.citations, .filters, .olderPosts, .terminal]
            : [.citations, .filters, .posting, .olderPosts, .liveTail, .terminal]
        self.init(
            title: roomStore.room,
            posts: roomStore.board.posts,
            members: members,
            capabilities: capabilities)
    }
}

extension AgySwarmSnapshot.Member {
    fileprivate var hiveStatus: SwarmHiveStatus {
        if isKilled { return .gone }
        switch status {
        case .working: return .working
        case .waiting: return .waiting
        case .error: return .blocked
        case .killed: return .gone
        }
    }

    fileprivate var facts: [SwarmMemberFact] {
        var facts = [SwarmMemberFact(label: "Steps", value: String(steps))]
        if unread > 0 { facts.append(SwarmMemberFact(label: "Unread", value: String(unread))) }
        if let failure { facts.append(SwarmMemberFact(label: "Failure", value: failure.detail)) }
        return facts
    }
}
