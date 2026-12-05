import Foundation
import QuartzCore
import UIKit
import UserNotifications
import os

/// Thin UNUserNotificationCenter delegate (#74). Every decision is pure and
/// unit-tested — `AgentNotificationRouting` resolves the push,
/// `AgentDeepLinkPolicy` picks the window, and each window's MainActor
/// `AgentNotificationRouter` holds its navigation state — because real iOS
/// notification presentation is not automatable (spec #68).
///
/// The completion-handler forms are deliberate: UIKit invokes these callbacks
/// on a background queue, and the tap completion drives main-thread-only
/// UIKit state restoration (SIGABRT otherwise). The async forms hand the
/// completion to whatever executor the continuation resumes on, so only the
/// handler forms let us pin it to the main thread. The push is resolved on
/// the callback queue; only the Sendable target crosses.
final class AgentNotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate,
    @unchecked Sendable
{
    typealias PermissionActionHandler =
        @MainActor @Sendable (AgentNotificationPermissionAction, AgentNotificationTarget) async -> Void

    private let directory: AgentSceneDirectory
    private let loadKeys: @Sendable () -> [NotificationKeyRecord]
    private let permissionActionHandler: OSAllocatedUnfairLock<PermissionActionHandler?>

    init(
        directory: AgentSceneDirectory,
        loadKeys: @escaping @Sendable () -> [NotificationKeyRecord] = {
            (try? NotificationKeyStore.appShared.allRecords()) ?? []
        },
        handlePermissionAction: PermissionActionHandler? = nil
    ) {
        self.directory = directory
        self.loadKeys = loadKeys
        self.permissionActionHandler = OSAllocatedUnfairLock(initialState: handlePermissionAction)
    }

    func setPermissionActionHandler(_ handler: PermissionActionHandler?) {
        permissionActionHandler.withLock { $0 = handler }
    }

    /// Foreground pushes never present (#77): while the app is foregrounded
    /// the live event stream announces transitions through the in-app banner
    /// (`AgentNotificationBannerStore`), so the system banner is fully
    /// silenced. Background and killed-state delivery is untouched —
    /// willPresent only runs for a foregrounded app.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions)
            -> Void
    ) {
        completionHandler([])
    }

    /// A tap (the default action) deep-links to the Agent's Attach through
    /// the single-window rule; lock-screen permission actions run verified
    /// live-screen approval or denial; explicit dismissal routes nowhere.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let tappedAt = CACurrentMediaTime()
        let route = AgentNotificationRouting.route(
            actionIdentifier: response.actionIdentifier,
            userInfo: response.notification.request.content.userInfo,
            keys: loadKeys())
        let complete = UncheckedSendable(completionHandler)
        Task { @MainActor [self] in
            await dispatch(route: route, tappedAt: tappedAt)
            complete.value()
        }
    }

    /// Dispatches a resolved notification response on the main actor.
    @MainActor
    func dispatch(
        route: AgentNotificationRouting.ResponseRoute,
        tappedAt: CFTimeInterval = CACurrentMediaTime()
    ) async {
        switch route {
        case .open(let target):
            if let target { ChatOpenTrace.tap(target.agentID, at: tappedAt) }
            directory.open(target)
        case .permission(let action, let target):
            if let handler = permissionActionHandler.withLock({ $0 }) {
                await handler(action, target)
            } else if let appModel = (UIApplication.shared.delegate as? PushRegistrationDelegate)?.appModel {
                _ = await appModel.handleNotificationPermissionAction(action, target: target)
            }
        case .ignore:
            break
        }
    }
}

/// Carries UIKit's non-Sendable completion handlers to the main actor; each
/// is invoked exactly once there.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
