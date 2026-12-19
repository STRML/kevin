import Foundation

/// A pane's predicted echo: the engine, the timer that ends a guess nothing confirmed, and the
/// keys the view accepted that the Host has not yet answered. The pane asks it for what to paint.
@MainActor
final class CmuxPrediction {
    private var engine: PredictionEngine
    private let now: @MainActor () -> ContinuousClock.Instant
    /// Whether the pane's program is one the locator reads, as the Host last listed it.
    private let isReadable: @MainActor () -> Bool
    /// Optional dynamic program resolver when one pane can switch between predictable programs.
    private let program: (@MainActor () -> ChatProgram?)?
    private var activeProgram: ChatProgram?
    /// The last program the pane listed that the locator reads.
    private var lastPredictedProgram: ChatProgram?
    /// When the Host last sent anything, for the engine's freshness rule.
    private let heardAt: @MainActor () -> ContinuousClock.Instant
    private let repaint: @MainActor () -> Void
    /// Names this pane's marks in a trace, so two panes' guess numbers never meet. Random, and
    /// nothing about the pane or its Host.
    let traceID = String(UUID().uuidString.prefix(8))
    private var timer: Task<Void, Never>?
    private var operations = 0
    private var encodedThrough = 0
    private(set) var renderedIDs: [Int] = []

    private nonisolated static let noLocator: PredictionEngine.Locator = { _ in nil }

    init(locate: @escaping PredictionEngine.Locator, now: @escaping @MainActor () -> ContinuousClock.Instant,
         isReadable: @escaping @MainActor () -> Bool,
         program: (@MainActor () -> ChatProgram?)? = nil,
         heardAt: @escaping @MainActor () -> ContinuousClock.Instant,
         staleAfter: Duration, expiryFloor: Duration = PredictionEngine.expiryFloor,
         repaint: @escaping @MainActor () -> Void) {
        let initialProgram = program?()
        let initialLocator: PredictionEngine.Locator =
            if program != nil {
                initialProgram.flatMap(CmuxEditorLocator.locator(for:)) ?? Self.noLocator
            } else {
                locate
            }
        engine = PredictionEngine(locate: initialLocator)
        engine.staleAfter = staleAfter
        engine.expiryFloor = expiryFloor
        self.now = now
        self.isReadable = isReadable
        self.program = program
        self.activeProgram = initialProgram
        self.lastPredictedProgram = initialProgram.flatMap { CmuxEditorLocator.locator(for: $0) == nil ? nil : $0 }
        self.heardAt = heardAt
        self.repaint = repaint
    }

    /// Follows the pane's program. Returns whether a drawn guess was cleared, so the caller repaints.
    @discardableResult
    private func syncLocatorIfNeeded() -> Bool {
        guard let program else { return false }
        let current = program()
        guard current != activeProgram else { return false }
        activeProgram = current
        let drew = engine.hasDrawnGuess
        guard let current, let locator = CmuxEditorLocator.locator(for: current) else {
            engine.setLocator(Self.noLocator, freshProgram: false, at: now())
            return drew
        }
        let freshProgram = lastPredictedProgram.map { $0 != current } ?? false
        lastPredictedProgram = current
        engine.setLocator(locator, freshProgram: freshProgram, at: now())
        return drew
    }

    /// Whether the last paint may hold a guess: a click on it would land on guessed pixels.
    var hasDrawnGuess: Bool { engine.hasDrawnGuess }

    /// The view accepted these bytes, before any write. Each key it reads takes one reply entry.
    /// Bytes that are not the user typing in the box (a snippet, a secret, an insert for a dialog)
    /// are `guessing: false`: they count for the reply and draw nothing.
    func accept(_ bytes: Data, guessing: Bool) {
        if syncLocatorIfNeeded() { repaint() }
        let keys = PredictedKey.read(TmuxKeyReader.read(bytes))
        let guessed = guessing && isReadable()
        accept(guessed ? keys : keys.map { $0 == .submit ? .submit : .other }, guessed: guessed)
    }

    /// A paste goes as one write and one key the engine does not draw.
    func acceptPaste() {
        accept([.other], guessed: false)
    }

    /// `op` numbers the operations the view accepted; the guesses an operation made are named in its
    /// key mark, and the marks that follow name guesses, so every one joins back to its key.
    private func accept(_ keys: [PredictedKey], guessed: Bool) {
        guard !keys.isEmpty else { return }
        operations += 1
        engine.heard(at: heardAt())
        let firstNew = engine.nextGuessID
        let changed = engine.accept(keys, at: now())
        // Before the repaint, so the key's mark always precedes the paint that carries it.
        PerfTrace.event(
            "predict.key",
            "pane=\(traceID) op=\(operations) keys=\(keys.count) guessing=\(guessed) "
                + "made=\(Self.list((firstNew..<engine.nextGuessID).filter { id in engine.guesses.contains { $0.id == id } }))")
        traceOutcome("predict.accepted")
        if changed { repaint() }
        schedule()
    }

    /// The Host answered the write that carried `count` keys, or it failed.
    func fenced(_ count: Int, reply: Result<CmuxReply?, any Error>) {
        guard count > 0 else { return }
        let answer = Self.reply(from: reply)
        engine.heard(at: heardAt())
        engine.fenced(count, answer, at: now())
        traceOutcome("predict.reply", "keys=\(count) \(answer)")
        repaint()
        schedule()
    }

    private static func reply(from result: Result<CmuxReply?, any Error>) -> PredictionEngine.Reply {
        guard case .success(let reply) = result else { return .failed }
        if reply?.queued == true { return .queued }
        guard let afterSeq = reply?.afterSeq else { return .unfenced }
        return .sent(afterSeq: afterSeq)
    }

    /// A newer screen from the Host.
    func received(_ grid: CmuxGrid, sequence: Int) {
        syncLocatorIfNeeded()
        engine.heard(at: heardAt())
        engine.receive(grid, sequence: sequence, at: now())
        traceOutcome("predict.screen", "seq=\(sequence)")
        schedule()
    }

    /// A resize, a scroll, an edit the engine did not see or the pane's end: nothing guessed holds.
    func reset() {
        let drew = engine.hasDrawnGuess
        engine.reset(at: now())
        traceOutcome("predict.reset")
        timer?.cancel()
        if drew { repaint() }
    }

    /// The pane is over: no timer outlives it.
    func end() {
        timer?.cancel()
        timer = nil
    }

    /// The grid to paint. What the result draws is what the trace and the click guard see: a
    /// guess the render refused to draw is not on screen.
    func render(on grid: CmuxGrid) -> CmuxGrid {
        syncLocatorIfNeeded()
        let result = engine.rendering(on: grid)
        renderedIDs = result.drawn
        return result.grid
    }

    /// Confirmed and killed are named apart, by guess: a screen that empties the guesses may be a
    /// rollback, and only `confirmed` says an echo was seen.
    private func traceOutcome(_ name: StaticString, _ detail: String = "") {
        let outcome = engine.takeOutcome()
        guard PerfTrace.isEnabled, name.description != "predict.accepted" || !outcome.killed.isEmpty else { return }
        PerfTrace.event(
            name,
            "pane=\(traceID) \(detail) confirmed=\(Self.list(outcome.confirmed)) killed=\(Self.list(outcome.killed)) "
                + "left=\(engine.guesses.count)")
    }

    private static func list(_ ids: [Int]) -> String {
        ids.isEmpty ? "none" : ids.map(String.init).joined(separator: ",")
    }

    /// The mark of a paint, for the trace: the guesses it draws for the first time, and how many it draws.
    /// A paint that read several accepted keys at once names every guess they made.
    func paintMark(number: Int, drawn: [Int]) -> String {
        let new = drawn.filter { $0 > encodedThrough }
        encodedThrough = max(encodedThrough, drawn.max() ?? 0)
        return "pane=\(traceID) paint=\(number) new=\(Self.list(new)) drawn=\(drawn.count)"
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        engine.heard(at: heardAt())
        guard let deadline = engine.nextDeadline else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            let drew = engine.hasDrawnGuess
            engine.heard(at: heardAt())
            engine.tick(at: now())
            traceOutcome("predict.timer")
            if drew { repaint() }
            schedule()
        }
    }
}

extension PredictedKey {
    /// The keys `items` press, in order. Mouse reports press none.
    static func read(_ items: [TmuxInput]) -> [PredictedKey] {
        items.flatMap { item -> [PredictedKey] in
            switch item {
            case .text(let text): text.map { PredictedKey(typed: $0) }
            case .key(let key): [Self(tmuxKey: key.name)]
            case .paste: [.other]
            case .reports: []
            }
        }
    }

    private init(tmuxKey name: String) {
        switch name {
        case "BSpace": self = .backspace
        case "Left": self = .left
        case "Right": self = .right
        case "Enter": self = .submit
        default: self = .other
        }
    }
}
