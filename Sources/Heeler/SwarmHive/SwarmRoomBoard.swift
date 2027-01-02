import Foundation

/// A CLI room's posts as the native Board shows them: what the tail returned and what the live watch brought, each
/// post once by its Redis stream id, oldest first, and no more than `cap` of the newest. The tail has no cursor, so an
/// overlapping read is the normal case and merging is idempotent.
struct SwarmRoomBoard: Equatable, Sendable {
    static let defaultCap = 500
    static let fullBodyLimit = 64 * 1_024
    static let fullBodyTotalBudget = 4 * 1_024 * 1_024

    let cap: Int
    private(set) var posts: [SwarmPost] = []
    private(set) var knownIDs: Set<SwarmPostID> = []
    /// Bounded full bodies (up to 64 KB each, 4 MB total) for posts whose body
    /// exceeded `SwarmPost.previewLimit`, so the detail reader and Copy Post show full text.
    private(set) var fullBodies: [SwarmPostID: String] = [:]

    var isEmpty: Bool { posts.isEmpty }

    init(cap: Int = SwarmRoomBoard.defaultCap) {
        self.cap = cap
    }

    func fullBody(for post: SwarmPost) -> String {
        fullBodies[post.id] ?? post.text
    }

    mutating func merge(_ messages: [SwarmRoomMessage]) {
        var known = knownIDs
        var merged = posts
        var bodies = fullBodies
        var addedAny = false
        for message in messages {
            let post = SwarmPost(message)
            guard known.insert(post.id).inserted else { continue }
            merged.append(post)
            if message.body.utf8.count > SwarmPost.previewLimit {
                bodies[post.id] = SwarmPost.truncated(message.body, limit: Self.fullBodyLimit)
            }
            addedAny = true
        }
        guard addedAny else { return }
        posts = merged.map { (StreamKey($0.id), $0) }.sorted { $0.0 < $1.0 }.suffix(cap).map(\.1)
        knownIDs = Set(posts.map(\.id))
        var keptBodies: [SwarmPostID: String] = [:]
        var usedBytes = 0
        for post in posts.reversed() {
            guard let body = bodies[post.id] else { continue }
            let size = body.utf8.count
            guard usedBytes + size <= Self.fullBodyTotalBudget else { break }
            keptBodies[post.id] = body
            usedBytes += size
        }
        fullBodies = keptBodies
    }
}

extension SwarmPost {
    /// Maps a CLI room post onto the neutral board model. Time, channel (from `topic`),
    /// brief/done/stall marks (from `kind`) and reply citations (from `reply_to` and stream-id
    /// references) are populated only when the CLI record provides them.
    init(_ message: SwarmRoomMessage) {
        let normalizedKind = message.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isBrief = normalizedKind == "brief"
        let isDone = normalizedKind == "done"
        let isStall = normalizedKind == "stall" || normalizedKind == "blocked"
        let time = message.sentAt.map(Self.formatClock)
        var cited: [SwarmPostID] = []
        var seenCited: Set<SwarmPostID> = []
        if let replyTo = message.replyTo, !replyTo.isEmpty {
            let id = SwarmPostID.stream(replyTo)
            if seenCited.insert(id).inserted { cited.append(id) }
        }
        let previewText = Self.preview(of: message.body)
        for referenced in Self.extractStreamCitations(from: message.body) where referenced != message.id {
            let id = SwarmPostID.stream(referenced)
            if seenCited.insert(id).inserted { cited.append(id) }
        }
        self.init(
            id: .stream(message.id), author: message.sender,
            recipients: message.recipients.isEmpty ? nil : message.recipients,
            text: previewText,
            time: time,
            channel: message.topic,
            isBrief: isBrief,
            isDone: isDone,
            isStall: isStall,
            cited: cited)
    }

    private static func formatClock(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    /// Extracts Redis stream IDs (`<10+-digit-ms>-<seq>`) cited in a post body without regex overhead.
    static func extractStreamCitations(from body: String, limit: Int = 12) -> [String] {
        guard body.utf8.contains(UInt8(ascii: "-")) else { return [] }
        let bytes = Array(body.utf8)
        let count = bytes.count
        var results: [String] = []
        var seen: Set<String> = []
        var i = 0
        while i < count, results.count < limit {
            guard bytes[i] >= 0x30, bytes[i] <= 0x39 else {
                i += 1
                continue
            }
            let start = i
            while i < count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
            let msLen = i - start
            guard msLen >= 10, msLen <= 20, i < count, bytes[i] == 0x2D else { continue }
            let seqStart = i + 1
            i = seqStart
            while i < count, bytes[i] >= 0x30, bytes[i] <= 0x39 { i += 1 }
            let seqLen = i - seqStart
            guard seqLen >= 1, seqLen <= 20 else { continue }
            let prevIsWord = start > 0 && Self.isWordByte(bytes[start - 1])
            let nextIsWord = i < count && Self.isWordByte(bytes[i])
            guard !prevIsWord, !nextIsWord else { continue }
            let candidate = String(decoding: bytes[start..<i], as: UTF8.self)
            if seen.insert(candidate).inserted {
                results.append(candidate)
            }
        }
        return results
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F
            || byte == 0x2D
    }

    /// Returns only the cited ids present in `knownIDs`, preserving order without duplicates.
    func resolvedCitations(in knownIDs: Set<SwarmPostID>) -> [SwarmPostID] {
        var seen: Set<SwarmPostID> = []
        return cited.filter { $0 != id && knownIDs.contains($0) && seen.insert($0).inserted }
    }

    var lineCount: Int {
        guard !text.isEmpty else { return 0 }
        var count = 1
        for byte in text.utf8 where byte == 0x0A { count += 1 }
        return count
    }

    var isLongPost: Bool {
        text.utf8.count > 160 || lineCount > 2
    }

    var singleLinePreview: String {
        AgySwarmSnapshot.BoardMessage.singleLine(text, limit: 240)
    }
}

extension SwarmPost {
    /// The most UTF-8 bytes of a body a CLI post keeps, its ellipsis included. The Board shows a few lines of a post, and
    /// a record can run to a mebibyte, so the rest is dropped when the post is made.
    static let previewLimit = 2_000

    fileprivate static func preview(of body: String) -> String {
        truncated(body, limit: previewLimit)
    }

    fileprivate static func truncated(_ body: String, limit: Int) -> String {
        guard body.utf8.count > limit else { return body }
        let ellipsis: Unicode.Scalar = "…"
        let budget = limit - UTF8.width(ellipsis)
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
