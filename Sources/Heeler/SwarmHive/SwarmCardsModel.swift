import Foundation

/// One member as a card: its state, task and model, and the last post it sent.
struct SwarmCard: Identifiable, Sendable {
    let bee: SwarmHiveBee
    let lastPost: SwarmRoomMessage?

    var id: String { bee.id }
    var member: SwarmRoomMember { bee.member }
    var status: SwarmHiveStatus { bee.status }
    var isQueen: Bool { bee.isQueen }

    var task: String? {
        guard let doing = bee.member.doing, !doing.isEmpty else { return nil }
        return doing
    }
}

/// A room's members as cards in the hive's order: the coordinator, then each track, then each role.
struct SwarmCards: Sendable {
    let cards: [SwarmCard]

    init(hive: SwarmHive, posts: [String: SwarmRoomMessage]) {
        let bees = (hive.queen.map { [$0] } ?? []) + hive.groups.flatMap(\.bees)
        cards = bees.map { SwarmCard(bee: $0, lastPost: posts[$0.id]) }
    }

    init(hive: SwarmHive, posts: [SwarmRoomMessage]) {
        var latest: [String: SwarmRoomMessage] = [:]
        for post in posts { latest[post.sender] = post }
        self.init(hive: hive, posts: latest)
    }
}
