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
    static let approveActionIdentifier = "kevin.action.approve"
    static let denyActionIdentifier = "kevin.action.deny"
    static let permissionCategoryIdentifier = "kevin.agent-permission"

    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: "kevin.agent-update", actions: [], intentIdentifiers: [], options: [])
    }

    static var approveAction: UNNotificationAction {
        UNNotificationAction(
            identifier: approveActionIdentifier,
            title: String(localized: "Allow once", comment: "Lock-screen notification action to approve a single permission prompt"),
            options: [.authenticationRequired]
        )
    }

    static var denyAction: UNNotificationAction {
        UNNotificationAction(
            identifier: denyActionIdentifier,
            title: String(localized: "Deny", comment: "Lock-screen notification action to decline a permission prompt"),
            options: [.authenticationRequired, .destructive]
        )
    }

    static var permissionCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: permissionCategoryIdentifier,
            actions: [approveAction, denyAction],
            intentIdentifiers: [],
            options: []
        )
    }

    static var allCategories: Set<UNNotificationCategory> {
        [category, permissionCategory]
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
        if let opened {
            rewritten.categoryIdentifier =
                opened.payload.detail?.kind == .permission
                ? permissionCategory.identifier
                : category.identifier
        } else {
            rewritten.categoryIdentifier = ""
        }
        rewritten.threadIdentifier = opened.map { record, payload in
            Self.threadIdentifier(hostID: record.hostID, paneID: payload.paneID)
        } ?? ""
        rewritten.body = alert.body
        rewritten.sound = .default
        return rewritten
    }

    /// Deterministic thread identifier tying every push for one Host + pane
    /// together, shared with the main app when clearing delivered alerts.
    static func threadIdentifier(hostID: UUID, paneID: String) -> String {
        let identity = Data((hostID.uuidString + "\0" + paneID).utf8)
        return Data(SHA256.hash(data: identity)).base64URLEncodedString()
    }

    private static func alert(for payload: NotificationPayload) -> AgentNotificationAlert {
        let folder = NotificationDisplayText.clean(payload.project)
        let kind = AgentNotificationIdentity.kindLabel(payload.agentKind)
        // cmux addresses are surface UUIDs. Older helpers could seal a notice body
        // in title; only the authenticated marker identifies a cmux pane name.
        let usesTitle = payload.named || UUID(uuidString: payload.paneID) == nil
        let name = NotificationDisplayText.clean(usesTitle ? payload.title : nil).flatMap { title -> String? in
            let redundant = [payload.agentKind, kind, folder].compactMap { $0 }.contains {
                title.caseInsensitiveCompare($0) == .orderedSame
            }
            guard !redundant, let fitted = NotificationDisplayText.fit(title, characters: 80, bytes: 320),
                  folder?.caseInsensitiveCompare(fitted) != .orderedSame else { return nil }
            return fitted
        }
        let base = alert(workspace: name ?? folder, agentKind: payload.agentKind, status: payload.status)
        let head = payload.detail?.head
        let subtitle: String
        if name != nil, let folder {
            subtitle = head.map { String(localized: "\(folder) · \($0)") } ?? folder
        } else {
            subtitle = head ?? ""
        }
        let choices = (payload.detail?.options ?? []).enumerated().map { index, label in
            String(localized: "\(index + 1). \(label)", comment: "One numbered choice in an Agent notification")
        }
        let lines = [payload.detail?.text].compactMap { $0 } + choices
        return AgentNotificationAlert(title: base.title, body: lines.isEmpty ? base.body : lines.joined(separator: "\n"),
                                      subtitle: subtitle)
    }

    /// The workspace and status copy used by foreground banners and by
    /// authenticated pushes when the Helper has no distinct Agent name.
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

/// Coordinates the iOS Home Screen app icon badge count between the foreground
/// app (`ActionQueueStore.badgeCount`) and the Notification Service Extension
/// via the shared App Group `UserDefaults`.
///
/// While foregrounded, the app is authoritative and calls `syncLiveCount(_:)`
/// (clearing any background delta). When pushes arrive while suspended, the
/// extension calls `recordBackgroundNotification(threadIdentifier:)` so each
/// distinct waiting Agent increments the badge without double-counting repeated
/// pushes for the same pane.
struct AppBadgeLedger: Sendable {
    private static let defaultsKey = "kevin.app-badge-ledger.v1"
    private static let maxTrackedThreads = 99

    private struct State: Codable, Equatable {
        var liveCount: Int = 0
        var backgroundThreads: [String] = []
        var unthreadedCount: Int = 0
    }

    static var shared: AppBadgeLedger {
        AppBadgeLedger(defaults: UserDefaults(suiteName: AppIdentity.appGroup) ?? .standard)
    }

    private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    @discardableResult
    func syncLiveCount(_ count: Int) -> Int {
        let clamped = max(0, count)
        save(State(liveCount: clamped, backgroundThreads: [], unthreadedCount: 0))
        return clamped
    }

    @discardableResult
    func recordBackgroundNotification(threadIdentifier: String?) -> Int {
        var state = load()
        if let thread = threadIdentifier, !thread.isEmpty {
            if !state.backgroundThreads.contains(thread), state.backgroundThreads.count < Self.maxTrackedThreads {
                state.backgroundThreads.append(thread)
            }
        } else {
            state.unthreadedCount = min(Self.maxTrackedThreads, state.unthreadedCount + 1)
        }
        save(state)
        return max(1, state.liveCount + state.backgroundThreads.count + state.unthreadedCount)
    }

    private func load() -> State {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let state = try? JSONDecoder().decode(State.self, from: data)
        else {
            return State()
        }
        return state
    }

    private func save(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
