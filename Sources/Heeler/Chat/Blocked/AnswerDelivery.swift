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
    /// A form's last write can be on the review page. Retry only that final action there.
    var retry: Request
    var fingerprint: DialogFingerprint?
    var readBarrier = 0
    var transcriptBarrier: UInt64?
    var fence: CmuxAnswerFence?
    var lastWrite: CmuxAnswerFence?
    var deadline: Task<Void, Never>?

    init(_ request: Request) {
        self.request = request
        retry = request
        fingerprint = request.card?.dialog.fingerprint
    }

    func accepts(_ screen: ANSIScreen) -> Bool {
        guard screen.blockedReadNumber > readBarrier else { return false }
        if let stamp = screen.cmuxDialogRead, !stamp.showsLiveRows { return false }
        guard let fence else { return true }
        return screen.cmuxFrame?.follows(fence) == true
    }
}
