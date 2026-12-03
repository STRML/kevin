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
        posts = merged.map { (StreamKey($0.id), $0) }.sorted { $0.0 < $1.0 }.suffix(cap).map(\.1)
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
            recipients: message.recipients.isEmpty ? nil : message.recipients, text: Self.preview(of: message.body),
            time: nil,
            channel: nil, isBrief: false, isDone: false, isStall: false, cited: [])
    }
}

extension SwarmPost {
    /// The most UTF-8 bytes of a body a CLI post keeps, its ellipsis included. The Board shows a few lines of a post, and
    /// a record can run to a mebibyte, so the rest is dropped when the post is made.
    static let previewLimit = 2_000

    fileprivate static func preview(of body: String) -> String {
        guard body.utf8.count > previewLimit else { return body }
        let ellipsis: Unicode.Scalar = "…"
        let budget = previewLimit - UTF8.width(ellipsis)
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in body.unicodeScalars {
            let width = UTF8.width(scalar)
            guard used + width <= budget else { break }
            kept.append(scalar)
            used += width
        }
        kept.append(ellipsis)
        return String(kept)
    }
}

/// A stream id `<ms>-<seq>` ordered by its two numbers; an id that is not that shape sorts first, by its text.
private struct StreamKey: Comparable {
    let isNumbered: Bool
    let milliseconds: UInt64
    let sequence: UInt64
    let text: String

    init(_ id: SwarmPostID) {
        var text = ""
        if case .stream(let value) = id { text = value }
        let parts = text.split(separator: "-", maxSplits: 1)
        if parts.count == 2, let milliseconds = UInt64(parts[0]), let sequence = UInt64(parts[1]) {
            self.init(isNumbered: true, milliseconds: milliseconds, sequence: sequence, text: text)
        } else {
            self.init(isNumbered: false, milliseconds: 0, sequence: 0, text: text)
        }
    }

    private init(isNumbered: Bool, milliseconds: UInt64, sequence: UInt64, text: String) {
        self.isNumbered = isNumbered
        self.milliseconds = milliseconds
        self.sequence = sequence
        self.text = text
    }

    static func < (lhs: StreamKey, rhs: StreamKey) -> Bool {
        (lhs.isNumbered ? 1 : 0, lhs.milliseconds, lhs.sequence, lhs.text)
            < (rhs.isNumbered ? 1 : 0, rhs.milliseconds, rhs.sequence, rhs.text)
    }
}
