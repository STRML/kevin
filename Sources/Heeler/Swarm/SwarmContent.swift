import Foundation

/// A post's id in the source that holds it: Antigravity's board numbers its posts, the swarm CLI's room keys them
/// by Redis stream id. Ids from different sources never compare equal.
enum SwarmPostID: Hashable, Sendable {
    case seq(Int)
    case stream(String)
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
