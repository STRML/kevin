import Foundation

/// A CLI room's posts as the native Board shows them: what the tail returned and what the live watch brought, each
/// post once by its Redis stream id, oldest first, and no more than `cap` of the newest. The tail has no cursor, so an
/// overlapping read is the normal case and merging is idempotent.
struct SwarmRoomBoard: Equatable, Sendable {
    static let defaultCap = 500

    let cap: Int
    private(set) var posts: [SwarmPost] = []

    var isEmpty: Bool { posts.isEmpty }

    init(cap: Int = SwarmRoomBoard.defaultCap) {
        self.cap = cap
    }

    mutating func merge(_ messages: [SwarmRoomMessage]) {
        var known = Set(posts.map(\.id))
        var merged = posts
        for message in messages {
            let post = SwarmPost(message)
            guard known.insert(post.id).inserted else { continue }
            merged.append(post)
        }
        merged.sort { StreamKey($0.id) < StreamKey($1.id) }
        posts = Array(merged.suffix(cap))
    }

    mutating func reset() {
        posts = []
    }
}

extension SwarmPost {
    /// The CLI's post carries only a sender, recipients and body; time, channel, marks and citations stay empty until
    /// the adapter has fields it can trust for them.
    init(_ message: SwarmRoomMessage) {
        self.init(
            id: .stream(message.id), author: message.sender,
            recipients: message.recipients.isEmpty ? nil : message.recipients, text: message.body, time: nil,
            channel: nil, isBrief: false, isDone: false, isStall: false, cited: [])
    }
}

/// A stream id `<ms>-<seq>` ordered by its two numbers; an id that is not that shape sorts first, by its text.
private struct StreamKey: Comparable {
    let milliseconds: Int
    let sequence: Int
    let text: String

    init(_ id: SwarmPostID) {
        guard case .stream(let text) = id else {
            self.init(milliseconds: -1, sequence: 0, text: "")
            return
        }
        let parts = text.split(separator: "-", maxSplits: 1)
        if parts.count == 2, let milliseconds = Int(parts[0]), let sequence = Int(parts[1]) {
            self.init(milliseconds: milliseconds, sequence: sequence, text: text)
        } else {
            self.init(milliseconds: -1, sequence: 0, text: text)
        }
    }

    private init(milliseconds: Int, sequence: Int, text: String) {
        self.milliseconds = milliseconds
        self.sequence = sequence
        self.text = text
    }

    static func < (lhs: StreamKey, rhs: StreamKey) -> Bool {
        (lhs.milliseconds, lhs.sequence, lhs.text) < (rhs.milliseconds, rhs.sequence, rhs.text)
    }
}
