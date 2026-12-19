import Foundation

/// Predicted echo for the line editor of a cmux pane: a key shows in the grid the moment it is
/// typed, underlined, and the underline goes when a newer screen from the Host shows the same
/// edit. A guess is a grid transform: `render(on:)` returns the true grid with the guesses applied,
/// so the encoder draws it like any other text and the next paint of the true grid takes it away.
///
/// Guessing is allowed only where the app can positively identify an editor on the last true
/// screen (`locate`), and a screen that no longer shows one ends every guess in the same paint.
/// Nothing here reads a clock or a transport: times come in as arguments.
struct PredictionEngine: Sendable {
    typealias Locator = @Sendable (CmuxGrid) -> PredictionEditor?

    /// What the Host's answer to a typed write says about its guesses.
    enum Reply: Equatable, Sendable {
        /// Screens numbered `afterSeq` or lower cannot show the write; a later one may.
        case sent(afterSeq: Int)
        /// The pane held the write until its terminal started.
        case queued
        /// The write failed or its fate is unknown.
        case failed
        /// An answer with no number, from a script that named `typed_fence`.
        case unfenced
    }

    struct Guess: Equatable, Sendable {
        let id: Int
        let key: PredictedKey
        let epoch: Int
        let keyed: ContinuousClock.Instant
        var fence: Int?
        /// A later key ended this guess's run: the screen is expected to change under it.
        var sealed = false
    }

    private struct Epoch {
        /// A printable or a caret move of this epoch draws at once.
        var shows: Bool
        /// A guess of this epoch has been confirmed, so a Backspace draws too.
        var confirmed: Bool
    }

    static let killsToPause = 3
    static let killWindow = Duration.seconds(30)
    static let expiryFloor = Duration.milliseconds(500)
    private static let framesKept = 4

    private var locate: Locator
    /// Off where the Host does not fence typed input, or after it failed to.
    var isEnabled = true
    private(set) var isPaused = false

    private(set) var guesses: [Guess] = []
    /// The ids of guesses confirmed and of guesses taken away since `takeOutcome()`, for the trace.
    private var confirmedIDs: [Int] = []
    private var killedIDs: [Int] = []
    /// How long the Host may be silent before a key is not known to arrive. Set where the link's
    /// own heartbeat is known.
    var staleAfter = Duration.seconds(7)
    private var lastHeard: ContinuousClock.Instant?
    private var truth: CmuxGrid?
    private var truthSequence = 0
    /// The screen the guesses were made on, with its number.
    private var base: (grid: CmuxGrid, sequence: Int)?
    private var recent: [(grid: CmuxGrid, sequence: Int)] = []
    /// One entry for each key the view accepted and has not yet had a reply for, in order: the
    /// guess it made, if any.
    private var outbox: [Int?] = []
    private var epochs: [Int: Epoch] = [0: Epoch(shows: true, confirmed: false)]
    private var epoch = 0
    private var nextID = 1
    private var longestEcho = Duration.zero
    private var kills: [ContinuousClock.Instant] = []

    init(locate: @escaping Locator) {
        self.locate = locate
    }

    /// A new reader of the pane's editor. Every guess goes. `freshProgram` is a switch to a
    /// different program: its first guesses draw, and the pause and kill streak start over. A
    /// pane that only briefly lists no program keeps both, and the epoch the last kill began.
    mutating func setLocator(_ locator: @escaping Locator, freshProgram: Bool, at now: ContinuousClock.Instant) {
        locate = locator
        killAll(counting: false, at: now)
        guard freshProgram else { return }
        epoch += 1
        epochs = [epoch: Epoch(shows: true, confirmed: false)]
        isPaused = false
        kills.removeAll()
    }

    /// Whether a guess is part of what `render(on:)` draws.
    var hasDrawnGuess: Bool { isEnabled && guesses.first.map { isDrawable($0) } == true }

    /// The id the next guess takes: ids a key made lie between this before and after it.
    var nextGuessID: Int { nextID }

    /// What changed since the last call: the guesses a screen confirmed and the ones taken away.
    mutating func takeOutcome() -> (confirmed: [Int], killed: [Int]) {
        defer {
            confirmedIDs.removeAll()
            killedIDs.removeAll()
        }
        return (confirmedIDs, killedIDs)
    }

    /// The Host spoke: a screen, a list, or the line it sends every few seconds.
    mutating func heard(at time: ContinuousClock.Instant) {
        lastHeard = max(lastHeard ?? time, time)
    }

    private func isStale(at now: ContinuousClock.Instant) -> Bool {
        lastHeard.map { now >= $0 + staleAfter } ?? false
    }

    /// When the next guess must go: the freshness of the link, or the oldest guess's own time.
    var nextDeadline: ContinuousClock.Instant? {
        guard let oldest = guesses.first else { return nil }
        let own = oldest.keyed + expiry
        return lastHeard.map { min(own, $0 + staleAfter) } ?? own
    }

    /// The least time a guess is given to be confirmed.
    var expiryFloor = PredictionEngine.expiryFloor
    private var expiry: Duration { max(expiryFloor, longestEcho * 1.5) }

    // MARK: Keys

    /// Takes in keys the view accepted, in order. Returns whether the picture changed.
    @discardableResult
    mutating func accept(_ keys: [PredictedKey], at now: ContinuousClock.Instant) -> Bool {
        var changed = false
        if isStale(at: now) {
            changed = hasDrawnGuess
            linkWentStale(at: now)
        }
        for key in keys { changed = take(key, at: now) || changed }
        return changed
    }

    private mutating func take(_ key: PredictedKey, at now: ContinuousClock.Instant) -> Bool {
        switch key {
        case .submit:
            // Return empties the box or runs the line: what was typed is the Host's to show now.
            isPaused = false
            kills.removeAll()
            let hadGuess = !guesses.isEmpty
            killAll(counting: false, at: now)
            outbox.append(nil)
            return hadGuess
        case .other:
            return endRun()
        case .character, .backspace, .left, .right:
            return guess(key, at: now)
        }
    }

    /// An unguessed key leaves the screen where nothing can say what it looks like: every guess
    /// before it waits for the Host, and the epoch after it shows nothing until one is confirmed.
    private mutating func endRun() -> Bool {
        for index in guesses.indices { guesses[index].sealed = true }
        beginEpoch()
        outbox.append(nil)
        return false
    }

    private mutating func guess(_ key: PredictedKey, at now: ContinuousClock.Instant) -> Bool {
        guard isEnabled, !isPaused, !isStale(at: now), let truth, let editor = identified(truth) else {
            outbox.append(nil)
            return false
        }
        let origin = base?.grid ?? truth
        guard let originEditor = identified(origin), var line = PredictionLine(origin, originEditor) else {
            outbox.append(nil)
            return false
        }
        for earlier in guesses where line.apply(earlier.key) == .refused {
            outbox.append(nil)
            return false
        }
        if case .character(let character) = key, editor.isEmpty, line.cells.isEmpty, editor.opens.contains(character) {
            beginEpoch()
        }
        switch line.apply(key) {
        case .unchanged:
            outbox.append(nil)
            return false
        case .refused:
            return endRun()
        case .changed:
            break
        }
        if guesses.isEmpty { base = (truth, truthSequence) }
        let entry = Guess(id: nextID, key: key, epoch: epoch, keyed: now)
        nextID += 1
        guesses.append(entry)
        outbox.append(entry.id)
        return isDrawable(entry) && guesses.allSatisfy { isDrawable($0) }
    }

    private func identified(_ grid: CmuxGrid) -> PredictionEditor? {
        guard grid.showsLiveRows, grid.activeScreen == .primary, !grid.tracksMouse else { return nil }
        return locate(grid)
    }

    // MARK: Replies

    /// The Host answered the write that carried the next `count` accepted keys.
    mutating func fenced(_ count: Int, _ reply: Reply, at now: ContinuousClock.Instant) {
        guard count <= outbox.count else {
            outbox.removeAll()
            killAll(counting: false, at: now)
            return
        }
        let ids = outbox.prefix(count).compactMap { $0 }
        outbox.removeFirst(count)
        // A write the Host answers with no fence, whatever it carried, says it cannot fence.
        if reply == .unfenced {
            isEnabled = false
            killAll(counting: false, at: now)
            return
        }
        guard let first = ids.first, let index = guesses.firstIndex(where: { $0.id == first }) else { return }
        switch reply {
        case .sent(let afterSeq):
            for id in ids {
                guard let at = guesses.firstIndex(where: { $0.id == id }) else { continue }
                guesses[at].fence = afterSeq
            }
            reconcileRecent(at: now)
        case .queued, .failed:
            kill(from: index, counting: reply == .failed, at: now)
        case .unfenced:
            break
        }
    }

    // MARK: Screens

    /// A newer screen from the Host: the truth guesses are measured against.
    mutating func receive(_ grid: CmuxGrid, sequence: Int, at now: ContinuousClock.Instant) {
        heard(at: now)
        let before = truth
        truth = grid
        truthSequence = max(truthSequence, sequence)
        recent.append((grid, sequence))
        if recent.count > Self.framesKept { recent.removeFirst() }
        guard !guesses.isEmpty else { return }
        if let before, before.columns != grid.columns || before.rows != grid.rows || before.surfaceID != grid.surfaceID {
            killAll(counting: false, at: now)
            return
        }
        reconcile(grid, sequence: sequence, at: now)
    }

    private mutating func reconcileRecent(at now: ContinuousClock.Instant) {
        for frame in recent where frame.sequence > (base?.sequence ?? Int.max) && !guesses.isEmpty {
            reconcile(frame.grid, sequence: frame.sequence, at: now)
        }
    }

    /// In order: the largest prefix of the guesses a screen after their write shows is confirmed;
    /// a screen whose line text is none the guesses lead through ends them all.
    private mutating func reconcile(_ grid: CmuxGrid, sequence: Int, at now: ContinuousClock.Instant) {
        guard let base, let baseEditor = identified(base.grid), var work = PredictionLine(base.grid, baseEditor),
              let editor = identified(grid), let shown = PredictionLine(grid, editor)
        else {
            killAll(counting: false, at: now)
            return
        }
        var states = [work.state]
        for guess in guesses {
            guard work.apply(guess.key) != .refused else { return killAll(counting: false, at: now) }
            states.append(work.state)
        }
        let eligible = guesses.prefix { ($0.fence ?? Int.max) < sequence }.count
        let actual = shown.state
        if let confirmed = stride(from: eligible, to: 0, by: -1).first(where: { states[$0] == actual }) {
            confirm(confirmed, on: grid, sequence: sequence, at: now)
            return
        }
        // Text that is none of the line's states is a contradiction. A caret that has not yet moved
        // is not: Ink redraws the line before it places the cursor.
        guard eligible > 0, !states.contains(where: { $0.text == actual.text }) else { return }
        kill(from: 0, counting: true, at: now)
    }

    private mutating func confirm(_ count: Int, on grid: CmuxGrid, sequence: Int, at now: ContinuousClock.Instant) {
        for guess in guesses.prefix(count) where guess.key.changesText {
            epochs[guess.epoch]?.shows = true
            epochs[guess.epoch]?.confirmed = true
            longestEcho = min(max(longestEcho, now - guess.keyed), .seconds(5))
        }
        confirmedIDs += guesses.prefix(count).map(\.id)
        guesses.removeFirst(count)
        base = guesses.isEmpty ? nil : (grid, sequence)
    }

    // MARK: Time and ends

    /// Guesses with no confirmation by the deadline are taken away.
    mutating func tick(at now: ContinuousClock.Instant) {
        // The link's silence outranks a guess's own clock: it is not the guess that failed.
        if !guesses.isEmpty, isStale(at: now) { return linkWentStale(at: now) }
        guard let index = guesses.firstIndex(where: { now - $0.keyed >= expiry }) else { return }
        kill(from: index, counting: true, at: now)
    }

    /// A resize, a scroll, a pane or a link that is gone: nothing a guess says holds.
    mutating func reset(at now: ContinuousClock.Instant) {
        // Writes already out still get their replies: each keeps its place in the line, guessing nothing.
        outbox = outbox.map { _ in nil }
        killAll(counting: false, at: now)
    }

    /// The link has been silent too long to say a key arrived: every drawn guess goes, and the epoch
    /// after draws nothing until a guess is confirmed. Not counted against the kill streak.
    mutating func linkWentStale(at now: ContinuousClock.Instant) {
        killAll(counting: false, at: now)
        beginEpoch()
    }

    private mutating func killAll(counting: Bool, at now: ContinuousClock.Instant) {
        kill(from: 0, counting: counting, at: now)
    }

    /// Takes away the guess at `index` and every one after it. The epoch that follows draws nothing
    /// until a guess in it is confirmed. Three kills in a window pause guessing until Return, and a
    /// guess the user's own next key outdated does not count.
    private mutating func kill(from index: Int, counting: Bool, at now: ContinuousClock.Instant) {
        guard index < guesses.count else { return }
        let outdated = guesses[index...].allSatisfy(\.sealed)
        killedIDs += guesses[index...].map(\.id)
        guesses.removeSubrange(index...)
        if guesses.isEmpty { base = nil }
        beginEpoch()
        guard counting, !outdated else { return }
        kills = kills.filter { now - $0 < Self.killWindow } + [now]
        if kills.count >= Self.killsToPause { isPaused = true }
    }

    private mutating func beginEpoch() {
        epoch += 1
        epochs[epoch] = Epoch(shows: false, confirmed: false)
        let oldest = guesses.first?.epoch ?? epoch
        epochs = epochs.filter { $0.key >= oldest }
    }

    // MARK: Drawing

    private func isDrawable(_ guess: Guess) -> Bool {
        guard let state = epochs[guess.epoch], state.shows else { return false }
        return guess.key != .backspace || state.confirmed
    }

    /// `grid`, the newest true screen, with the guesses that may show. The same grid when none do
    /// or the screen no longer shows an editor.
    func render(on grid: CmuxGrid) -> CmuxGrid {
        rendering(on: grid).grid
    }

    /// `render(on:)` and the ids of the guesses its result actually draws: none when a refusal
    /// returned the Host's own grid, however many guesses are eligible.
    func rendering(on grid: CmuxGrid) -> (grid: CmuxGrid, drawn: [Int]) {
        let drawn = guesses.prefix { isDrawable($0) }
        guard isEnabled, !drawn.isEmpty, let editor = identified(grid) else { return (grid, []) }
        // The line is the guesses applied to the screen they were made on, never to a newer one: a
        // screen that already shows a key's echo, with the Host's reply still on its way, would take
        // the key twice.
        let origin = base?.grid ?? grid
        guard let originEditor = identified(origin), var line = PredictionLine(origin, originEditor),
              let shown = PredictionLine(grid, editor)
        else { return (grid, []) }
        // Text the guesses never lead through is the Host's, such as a paste or another viewer's
        // typing: it stays, and nothing is drawn over it.
        var texts = [line.state.text]
        var through = line
        for guess in guesses {
            guard through.apply(guess.key) != .refused else { break }
            texts.append(through.state.text)
        }
        guard texts.contains(shown.state.text) else { return (grid, []) }
        for guess in drawn where line.apply(guess.key) == .refused { return (grid, []) }
        return (line.written(into: grid, editor: editor), drawn.map(\.id))
    }
}

private extension PredictedKey {
    var changesText: Bool {
        switch self {
        case .character, .backspace: true
        case .left, .right, .submit, .other: false
        }
    }
}
