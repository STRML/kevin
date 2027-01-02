import Foundation

/// The code a review comment is about: a line, or a hunk's lines, of one
/// file in a Checkout. Kept as it read when the comment was written, since a
/// later read of the file moves lines and renumbers them.
struct ChangesReviewAnchor: Equatable, Sendable {
    private static let maximumExcerptLines = 12
    private static let maximumLineLength = 400

    let file: Data
    let checkout: CheckoutLocation
    /// The lines are numbered as in HEAD's copy, where removed lines still are.
    let isRemoved: Bool
    let lines: ClosedRange<Int>
    let excerpt: String

    /// nil for a line the patch gave no number.
    init?(line: DiffLine, file: Data, checkout: CheckoutLocation) {
        guard let number = Self.number(of: line) else { return nil }
        self.file = file
        self.checkout = checkout
        isRemoved = line.kind == .removed
        lines = number...number
        excerpt = Self.excerpt(of: line)
    }

    init(hunk: DiffHunk, file: Data, checkout: CheckoutLocation) {
        self.file = file
        self.checkout = checkout
        isRemoved = hunk.newCount == 0
        let start = max(1, isRemoved ? hunk.oldStart : hunk.newStart)
        let count = max(1, isRemoved ? hunk.oldCount : hunk.newCount)
        lines = start...(start + (count - 1))
        let shown = hunk.lines.prefix(Self.maximumExcerptLines).map(Self.excerpt)
        let hidden = hunk.lines.count - shown.count
        excerpt = (shown + (hidden > 0 ? ["... \(hidden) more lines"] : [])).joined(separator: "\n")
    }

    /// Whether this is a comment on `line` itself, not on a hunk holding it.
    func marks(_ line: DiffLine) -> Bool {
        guard let number = Self.number(of: line) else { return false }
        return lines == number...number && isRemoved == (line.kind == .removed)
            && excerpt == Self.excerpt(of: line)
    }

    /// The place as the app shows it.
    var title: String {
        switch (isRemoved, lines.count == 1) {
        case (false, true): String(localized: "Line \(lines.lowerBound)")
        case (false, false): String(localized: "Lines \(lines.lowerBound)–\(lines.upperBound)")
        case (true, true): String(localized: "Removed line \(lines.lowerBound)")
        case (true, false): String(localized: "Removed lines \(lines.lowerBound)–\(lines.upperBound)")
        }
    }

    /// The place as the Agent reads it, in English whatever the app's language.
    var promptTitle: String {
        let noun = lines.count == 1 ? "line \(lines.lowerBound)" : "lines \(lines.lowerBound)-\(lines.upperBound)"
        return isRemoved ? "Removed \(noun)" : noun.prefix(1).uppercased() + noun.dropFirst()
    }

    private static func number(of line: DiffLine) -> Int? {
        line.kind == .removed ? line.oldNumber : line.newNumber
    }

    private static func excerpt(of line: DiffLine) -> String {
        let marker = switch line.kind {
        case .context: " "
        case .removed: "-"
        case .added: "+"
        }
        let text = line.text.last == "\r" ? line.text.dropLast() : line.text[...]
        return marker + text.prefix(maximumLineLength)
    }
}

struct ChangesReviewComment: Identifiable, Equatable, Sendable {
    let id: UUID
    let anchor: ChangesReviewAnchor
    var text: String

    init(anchor: ChangesReviewAnchor, text: String = "") {
        id = UUID()
        self.anchor = anchor
        self.text = text
    }

    /// Nothing is left to read once the prompt drops control characters.
    var isBlank: Bool { ChangesReviewPrompt.sanitized(text).allSatisfy(\.isWhitespace) }
}

/// Review comments gathered across a Checkout's files, in the order written,
/// until they go to the Agent as one prompt. They live in the app alone:
/// writing one never touches the Checkout.
struct ChangesReviewDraft: Equatable, Sendable {
    private(set) var comments: [ChangesReviewComment] = []

    mutating func add(_ comment: ChangesReviewComment) {
        guard !comment.isBlank else { return }
        comments.append(comment)
    }

    mutating func setText(_ text: String, of id: ChangesReviewComment.ID) {
        guard let index = comments.firstIndex(where: { $0.id == id }) else { return }
        comments[index].text = text
    }

    mutating func remove(_ id: ChangesReviewComment.ID) {
        comments.removeAll { $0.id == id }
    }
}

/// The one prompt a review's comments become.
enum ChangesReviewPrompt {
    /// nil when no comment says anything. `path` names a file for the Agent.
    static func text(of draft: ChangesReviewDraft, path: (ChangesReviewAnchor) -> String) -> String? {
        let comments = draft.comments.filter { !$0.isBlank }
        guard !comments.isEmpty else { return nil }
        var order: [String] = []
        var byPath: [String: [ChangesReviewComment]] = [:]
        for comment in comments {
            let path = heading(path(comment.anchor))
            if byPath[path] == nil { order.append(path) }
            byPath[path, default: []].append(comment)
        }
        let files = order.map { path in
            let entries = (byPath[path] ?? [])
                .sorted { $0.anchor.lines.lowerBound < $1.anchor.lines.lowerBound }
                .map(entry)
            return "## \(path)\n\n" + entries.joined(separator: "\n\n")
        }
        return sanitized("Review comments on the uncommitted changes:\n\n" + files.joined(separator: "\n\n"))
    }

    /// The path on one line, whatever the file is called, so its name cannot
    /// add lines of its own to the prompt.
    private static func heading(_ path: String) -> String {
        sanitized(ChangedFile.displayText(Data(path.utf8))).replacing("\n", with: "\u{240A}")
    }

    /// Keeps newlines and tabs and drops every other control character, so
    /// neither code nor a pasted comment can carry a terminal sequence, such
    /// as the one that ends a bracketed paste.
    static func sanitized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var followsReturn = false
        for scalar in text.unicodeScalars {
            defer { followsReturn = scalar == "\r" }
            if scalar == "\n", followsReturn { continue }
            if CharacterSet.newlines.contains(scalar) {
                scalars.append("\n")
            } else if scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func entry(_ comment: ChangesReviewComment) -> String {
        let excerpt = sanitized(comment.anchor.excerpt)
        let fence = fence(around: excerpt)
        return """
            \(comment.anchor.promptTitle):
            \(fence)diff
            \(excerpt)
            \(fence)
            \(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))
            """
    }

    /// Longer than any run of backticks in the code, which would end it.
    private static func fence(around code: String) -> String {
        var longest = 0
        var run = 0
        for scalar in code.unicodeScalars {
            run = scalar == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        return String(repeating: "`", count: max(3, longest + 1))
    }
}
