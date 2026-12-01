import CryptoKit
import Foundation
import UserNotifications

/// What the Notification Service Extension ends up showing: either decrypted
/// Agent Notification content or the generic fallback banner.
struct AgentNotificationAlert: Sendable, Equatable {
    let title: String
    let body: String
    var subtitle = ""
}

/// The service extension's logic as a pure function (#71): take the push's
/// `userInfo` and the registered Notification Keys, select the key by the
/// envelope's kid, decrypt, and phrase the alert as workspace, Agent kind, and
/// status. Anything undecryptable — missing or non-string envelope, unknown
/// kid, any `NotificationEnvelopeError` — degrades to `fallback`, which the
/// extension applies unconditionally so a forged push can never render
/// attacker-chosen text (spec #68, user story 20).
enum AgentNotificationRenderer {
    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: "kevin.agent-update", actions: [], intentIdentifiers: [], options: [])
    }

    /// Mirrors the relay's generic wrap copy; deliberately unalarming.
    static let fallback = AgentNotificationAlert(title: "Kevin", body: String(localized: "Agent update"))

    static func alert(
        userInfo: [AnyHashable: Any], keys: [NotificationKeyRecord]
    ) -> AgentNotificationAlert {
        guard let (_, payload) = NotificationEnvelope.open(userInfo: userInfo, keys: keys)
        else { return fallback }
        return alert(for: payload)
    }

    /// What the extension hands back to iOS: the push's content with the
    /// alert rewritten and the default sound set. iOS plays nothing for an
    /// alert without a sound (#468); with it, the user can still turn sounds
    /// off under Settings > Notifications > Heeler.
    static func content(
        rewriting content: UNNotificationContent, keys: [NotificationKeyRecord]
    ) -> UNNotificationContent {
        let opened = NotificationEnvelope.open(userInfo: content.userInfo, keys: keys)
        let alert = opened.map { Self.alert(for: $0.payload) } ?? fallback
        guard let rewritten = content.mutableCopy() as? UNMutableNotificationContent else {
            return content
        }
        rewritten.title = alert.title
        rewritten.subtitle = alert.subtitle
        rewritten.categoryIdentifier = opened == nil ? "" : category.identifier
        rewritten.threadIdentifier = opened.map { record, payload in
            let identity = Data((record.hostID.uuidString + "\0" + payload.paneID).utf8)
            return Data(SHA256.hash(data: identity)).base64URLEncodedString()
        } ?? ""
        rewritten.body = alert.body
        rewritten.sound = .default
        return rewritten
    }

    private static func alert(for payload: NotificationPayload) -> AgentNotificationAlert {
        let base = alert(workspace: payload.project, agentKind: payload.agentKind, status: payload.status)
        guard let detail = payload.detail else { return base }
        let choices = detail.options.enumerated().map { index, label in
            String(localized: "\(index + 1). \(label)", comment: "One numbered choice in an Agent notification")
        }
        let lines = [detail.text].compactMap { $0 } + choices
        return AgentNotificationAlert(title: base.title, body: lines.isEmpty ? base.body : lines.joined(separator: "\n"),
                                      subtitle: detail.head ?? "")
    }

    /// The one phrasing of an Agent Notification, shared by the push path
    /// above and the in-app foreground banner (#77) so the wording cannot
    /// drift between them.
    ///
    /// The workspace leads: with several agents running, it is what tells one
    /// notification from another — the agent kind rarely differs. The Host is
    /// deliberately absent: it is the same machine every time and spends the
    /// whole line on an address nobody reads. The encrypted wire still calls
    /// this value `project` for backward compatibility with older plugins.
    static func alert(
        workspace: String?, agentKind: String, status: AgentStatus
    ) -> AgentNotificationAlert {
        return AgentNotificationAlert(
            title: AgentNotificationIdentity.title(workspace: workspace, kind: agentKind),
            body: body(for: status))
    }

    private static func body(for status: AgentStatus) -> String {
        switch status {
        case .blocked: String(localized: "Blocked — waiting for input")
        case .done: String(localized: "Agent status Done", defaultValue: "Done", comment: "Agent status, not the button that closes a sheet")
        // Only a herdr-core Host sends it, under the Blocked trigger. Nothing is
        // waiting for an answer, so it reads as what it is.
        case AgentStatus(rawValue: "error"): String(localized: "Error")
        // The status set is open on the wire; render unrecognized values
        // factually instead of guessing at their meaning.
        default: String(localized: "Status: \(status.rawValue)")
        }
    }
}
