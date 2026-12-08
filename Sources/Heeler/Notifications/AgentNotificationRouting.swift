import Foundation
import UserNotifications

/// Lock-screen notification action for a verified permission prompt.
enum AgentNotificationPermissionAction: Equatable, Sendable {
    case approve
    case deny

    init?(actionIdentifier: String) {
        switch actionIdentifier {
        case AgentNotificationRenderer.approveActionIdentifier:
            self = .approve
        case AgentNotificationRenderer.denyActionIdentifier:
            self = .deny
        default:
            return nil
        }
    }
}

/// The Host + pane an Agent Notification points at, resolved from a push's
/// encrypted envelope (#74). The key id → Host mapping is the one
/// established at Notification Registration: each `NotificationKeyRecord`
/// carries the hostID it was minted for, and the kid is derived from its key.
struct AgentNotificationTarget: Hashable, Sendable {
    let hostID: UUID
    let paneID: String
    var checksForCard = false

    /// The Console row this target lands on.
    var agentID: ConsoleAgent.ID {
        ConsoleAgent.ID(hostID: hostID, paneID: paneID)
    }
}

/// The deep-link and suppression decisions (#74) as pure functions, so the
/// UNUserNotificationCenter delegate stays a thin shim around them: real
/// notification presentation is not automatable, but these are.
enum AgentNotificationRouting {
    /// How a notification response should be handled by `AgentNotificationCenterDelegate`.
    enum ResponseRoute: Equatable, Sendable {
        case open(AgentNotificationTarget?)
        case permission(AgentNotificationPermissionAction, AgentNotificationTarget)
        case ignore
    }

    /// Resolves a notification action identifier and payload into a routing decision.
    /// Permission actions require a decrypted target so forged or unknown pushes never send keys.
    static func route(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        keys: [NotificationKeyRecord]
    ) -> ResponseRoute {
        if actionIdentifier == UNNotificationDefaultActionIdentifier {
            return .open(target(userInfo: userInfo, keys: keys))
        }
        if let permissionAction = AgentNotificationPermissionAction(actionIdentifier: actionIdentifier) {
            guard let resolvedTarget = target(userInfo: userInfo, keys: keys) else {
                return .ignore
            }
            return .permission(permissionAction, resolvedTarget)
        }
        return .ignore
    }

    /// Resolves a push's `userInfo` to its Agent target: select the
    /// Notification Key by the envelope's kid, decrypt, read the pane. Nil —
    /// route to the Console — when the push carries no envelope, the kid
    /// matches no registered Host, or the envelope does not decrypt.
    static func target(
        userInfo: [AnyHashable: Any], keys: [NotificationKeyRecord]
    ) -> AgentNotificationTarget? {
        guard let (record, payload) = NotificationEnvelope.open(userInfo: userInfo, keys: keys)
        else { return nil }
        return AgentNotificationTarget(hostID: record.hostID, paneID: payload.paneID,
                                       checksForCard: payload.detail?.kind.status == "blocked")
    }

    /// The presentation-time rule (spec #68, user story 8), applied by the
    /// in-app banner store when a held transition fires (#77): suppress the
    /// banner only when the user is already viewing that exact Agent; any
    /// mismatch — another pane, another Host, the Console list, an
    /// unresolvable target — shows it.
    static func shouldSuppressBanner(
        target: AgentNotificationTarget?, presentedAgent: ConsoleAgent.ID?
    ) -> Bool {
        guard let target, let presentedAgent else { return false }
        return target.agentID == presentedAgent
    }
}

/// Clears delivered iOS Notification Center items for an Agent once the user
/// views it, answers its prompt, or clears/dismisses its notification in-app.
enum AgentNotificationCleaner {
    static func threadIdentifier(for agentID: ConsoleAgent.ID) -> String {
        AgentNotificationRenderer.threadIdentifier(hostID: agentID.hostID, paneID: agentID.paneID)
    }

    static func matchingIdentifiers(
        in delivered: [(identifier: String, threadIdentifier: String)],
        for agentIDs: Set<ConsoleAgent.ID>
    ) -> [String] {
        guard !agentIDs.isEmpty else { return [] }
        let threads = Set(agentIDs.map(threadIdentifier(for:)))
        return delivered.compactMap { item in
            guard !item.threadIdentifier.isEmpty, threads.contains(item.threadIdentifier) else { return nil }
            return item.identifier
        }
    }

    static func removeDelivered(for agentIDs: Set<ConsoleAgent.ID>) {
        guard !agentIDs.isEmpty else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            let pairs = delivered.map { (identifier: $0.request.identifier, threadIdentifier: $0.request.content.threadIdentifier) }
            let matching = matchingIdentifiers(in: pairs, for: agentIDs)
            if !matching.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: matching)
            }
        }
    }
}
