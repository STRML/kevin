import Foundation

/// A pane's predicted echo: the engine, the timer that ends a guess nothing confirmed, and the
/// keys the view accepted that the Host has not yet answered. The pane asks it for what to paint.
@MainActor
final class CmuxPrediction {
    private var engine: PredictionEngine
    private let now: @MainActor () -> ContinuousClock.Instant
    /// Whether the pane's program is one the locator reads, as the Host last listed it.
    private let isReadable: @MainActor () -> Bool
    private let repaint: @MainActor () -> Void
    private var timer: Task<Void, Never>?

    init(locate: @escaping PredictionEngine.Locator, now: @escaping @MainActor () -> ContinuousClock.Instant,
         isReadable: @escaping @MainActor () -> Bool, repaint: @escaping @MainActor () -> Void) {
        engine = PredictionEngine(locate: locate)
        self.now = now
        self.isReadable = isReadable
        self.repaint = repaint
    }

    /// Whether the last paint may hold a guess: a click on it would land on guessed pixels.
    var hasDrawnGuess: Bool { engine.hasDrawnGuess }

    /// The view accepted these bytes, before any write. Each key it reads takes one reply entry.
    /// Bytes that are not the user typing in the box (a snippet, a secret, an insert for a dialog)
    /// are `guessing: false`: they count for the reply and draw nothing.
    func accept(_ bytes: Data, guessing: Bool) {
        let keys = PredictedKey.read(TmuxKeyReader.read(bytes))
        let guessed = guessing && isReadable()
        accept(guessed ? keys : keys.map { $0 == .submit ? .submit : .other })
        PerfTrace.event("predict.key", "keys=\(keys.count) guessing=\(guessed) guesses=\(engine.guesses.count)")
    }

    /// A paste goes as one write and one key the engine does not draw.
    func acceptPaste() {
        accept([.other])
    }

    private func accept(_ keys: [PredictedKey]) {
        guard !keys.isEmpty else { return }
        if engine.accept(keys, at: now()) { repaint() }
        schedule()
    }

    /// The Host answered the write that carried `count` keys, or it failed.
    func fenced(_ count: Int, reply: Result<CmuxReply?, any Error>) {
        guard count > 0 else { return }
        let answer = Self.reply(from: reply)
        let before = engine.guesses.count
        engine.fenced(count, answer, at: now())
        PerfTrace.event("predict.reply", "keys=\(count) \(answer) guesses=\(before)->\(engine.guesses.count)")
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
        let before = engine.guesses.count
        engine.receive(grid, sequence: sequence, at: now())
        if before > 0 { PerfTrace.event("predict.screen", "seq=\(sequence) guesses=\(before)->\(engine.guesses.count)") }
        schedule()
    }

    /// A resize, a scroll, an edit the engine did not see or the pane's end: nothing guessed holds.
    func reset() {
        let drew = engine.hasDrawnGuess
        engine.reset(at: now())
        timer?.cancel()
        if drew { repaint() }
    }

    /// The pane is over: no timer outlives it.
    func end() {
        timer?.cancel()
        timer = nil
    }

    func render(on grid: CmuxGrid) -> CmuxGrid {
        engine.render(on: grid)
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard let deadline = engine.nextDeadline else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            let drew = engine.hasDrawnGuess
            engine.tick(at: now())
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
