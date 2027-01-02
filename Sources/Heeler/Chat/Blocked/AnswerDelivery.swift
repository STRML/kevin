import Foundation
import Observation

/// Sequence numbers start over on each attachment. The pane issues a new attachment
/// only after releasing its predecessor, so the first frame of a later one is fresh.
struct CmuxAnswerFence: Equatable, Sendable {
    let connection: UUID
    let pane: String
    let attachment: Int
    let sequence: Int

    func follows(_ other: Self) -> Bool {
        connection == other.connection && pane == other.pane
            && (attachment > other.attachment || (attachment == other.attachment && sequence > other.sequence))
    }
}

@MainActor @Observable
final class AnswerDelivery {
    enum Phase { case answering, sent, notDelivered }
    enum Request {
        case question(BlockedCard, DialogAction)
        case form(BlockedCard, [QuestionFormAnswer])
        case headsUp(ClaudeHeadsUp.Shown, String)

        var card: BlockedCard? {
            switch self {
            case .question(let card, _), .form(let card, _): card
            case .headsUp: nil
            }
        }

        var selection: String {
            switch self {
            case .headsUp(let shown, let digit):
                return shown.offer.options.first { $0.digit == digit }?.label ?? digit
            case .form(let card, let answers):
                guard let form = QuestionForm(card: card) else { return "" }
                return zip(answers, form.questions).map { form.text(of: $0.0, for: $0.1) }.joined(separator: ", ")
            case .question(let card, let action):
                switch action {
                case .choose(let ordinal): return card.dialog.option(ordinal)?.label ?? ""
                case .respond(_, let text), .amend(_, let text): return text
                case .submitSelection(let ordinals, let text):
                    return (ordinals.sorted().compactMap { card.dialog.option($0)?.label } + [text].compactMap { $0 })
                        .joined(separator: ", ")
                default: return ""
                }
            }
        }
    }

    let request: Request
    var phase = Phase.answering
    /// A receipt exists while we verify the visible prompt. Only an admitted input,
    /// including a write whose reply was lost, needs delivery confirmation.
    var mayHaveWritten = false
    /// The last page attempted, including Claude’s final review.
    var formPage = 0
    var fingerprint: DialogFingerprint?
    var awaitingReconnect = false
    var holder: CmuxChatHolder?
    var readBarrier = 0
    var transcriptBarrier: UInt64?
    var fence: CmuxAnswerFence?
    var lastWrite: CmuxAnswerFence?
    var deadline: Task<Void, Never>?

    /// The card stays up with what the user filled in until a key may have
    /// reached the Agent.
    var replacesCard: Bool { phase != .answering || mayHaveWritten }

    init(_ request: Request) {
        self.request = request
        fingerprint = request.card?.dialog.fingerprint
    }

    /// A retry may resume on the page whose answer was uncertain or its immediate successor.
    /// On Claude’s review page the Host must show exactly the answers the user submitted.
    func resumePage(on dialog: BlockedDialog) -> Int? {
        guard case .form(let original, let answers) = request, let form = QuestionForm(card: original) else { return nil }
        for page in formPage...min(formPage + 1, form.questions.count) {
            if form.page(dialog, shows: page) || (page == form.questions.count && form.review(dialog, shows: answers)) {
                return page
            }
        }
        return nil
    }

    func disconnect(after read: Int) {
        deadline?.cancel()
        readBarrier = read
        awaitingReconnect = true
        phase = .notDelivered
    }

    /// A disconnected receipt can be inspected on a live pane in the next connection.
    /// It cannot authorize a write there.
    func canInspectReplacement(_ screen: ANSIScreen) -> Bool {
        guard awaitingReconnect, screen.blockedReadNumber > readBarrier,
              let old = holder, let read = screen.cmuxDialogRead, read.showsLiveRows,
              let frame = screen.cmuxFrame else { return false }
        return frame.connection == read.holder.connectionID && frame.connection != old.connectionID
            && frame.pane == old.surfaceID && read.holder.surfaceID == old.surfaceID
    }

    func sameProcess(on screen: ANSIScreen) -> Bool {
        guard let holder, let next = screen.cmuxDialogRead?.holder else { return false }
        return holder.pid == next.pid && holder.start == next.start && holder.program == next.program
    }

    func advanceTranscriptFence(to end: UInt64?) {
        if let end { transcriptBarrier = max(transcriptBarrier ?? end, end) }
    }

    func accepts(_ screen: ANSIScreen) -> Bool {
        guard !awaitingReconnect, screen.blockedReadNumber > readBarrier else { return false }
        if let stamp = screen.cmuxDialogRead, !stamp.showsLiveRows { return false }
        guard let fence else { return true }
        return screen.cmuxFrame?.follows(fence) == true
    }
}
