import Foundation
import Testing
import UserNotifications

@testable import Heeler

@MainActor
@Suite("Agent notification center delegate")
struct AgentNotificationCenterDelegateTests {
    private static func sealedUserInfo(
        hostID: UUID,
        paneID: String = "%42",
        detail: [String: Any]? = ["k": "permission", "head": "Bash", "text": "ls -la"]
    ) throws -> (userInfo: [AnyHashable: Any], record: NotificationKeyRecord) {
        let key = Data(repeating: 29, count: 32)
        let record = NotificationKeyRecord(hostID: hostID, hostName: "work-host", key: key)
        var fields: [String: Any] = [
            "pane": paneID,
            "kind": "claude",
            "status": "blocked",
            "ts": 1_700_000_000,
        ]
        if let detail {
            fields["detail"] = detail
        }
        let plain = try JSONSerialization.data(withJSONObject: fields)
        let sealed = try SealedEnvelopeCodec.seal(
            plain,
            using: key,
            authenticating: Data("HERDR-NOTIFY:1".utf8))
        return (["envelope": String(decoding: sealed, as: UTF8.self)], record)
    }

    private static func makeRouter(hostID: UUID, paneIDs: [String]) -> AgentNotificationRouter {
        let router = AgentNotificationRouter()
        router.agentsDidChange(paneIDs.map { paneID in
            ConsoleAgent(
                hostID: hostID,
                hostName: "work-host",
                agent: Agent(
                    terminalID: "term_\(paneID)",
                    kind: "claude",
                    title: "Task \(paneID)",
                    status: .blocked,
                    workspaceID: "w1",
                    tabID: "w1:t1",
                    paneID: paneID,
                    cwd: "/work/demo",
                    revision: 1),
                workspaceLabel: "demo",
                repositoryCheckout: nil)
        })
        return router
    }

    @Test func routesDefaultTapAndPermissionActionsStrictlyFromDecryptedPayloads() throws {
        let hostID = UUID()
        let (userInfo, record) = try Self.sealedUserInfo(hostID: hostID, paneID: "%9")
        let expectedTarget = AgentNotificationTarget(hostID: hostID, paneID: "%9", checksForCard: true)

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: userInfo,
                keys: [record]
            ) == .open(expectedTarget))

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: AgentNotificationRenderer.approveActionIdentifier,
                userInfo: userInfo,
                keys: [record]
            ) == .permission(.approve, expectedTarget))

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: AgentNotificationRenderer.denyActionIdentifier,
                userInfo: userInfo,
                keys: [record]
            ) == .permission(.deny, expectedTarget))

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: UNNotificationDismissActionIdentifier,
                userInfo: userInfo,
                keys: [record]
            ) == .ignore)

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: "kevin.action.unknown",
                userInfo: userInfo,
                keys: [record]
            ) == .ignore)
    }

    @Test func undecryptablePushIgnoresPermissionActionsInsteadOfSendingKeys() throws {
        let hostID = UUID()
        let (userInfo, _) = try Self.sealedUserInfo(hostID: hostID, paneID: "%9")

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: AgentNotificationRenderer.approveActionIdentifier,
                userInfo: userInfo,
                keys: []
            ) == .ignore)

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: AgentNotificationRenderer.denyActionIdentifier,
                userInfo: ["envelope": "tampered"],
                keys: []
            ) == .ignore)

        #expect(
            AgentNotificationRouting.route(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: ["envelope": "tampered"],
                keys: []
            ) == .open(nil))
    }

    @Test func delegateDispatchesPermissionActionsToHandlerWithoutOpeningScene() async {
        let hostID = UUID()
        let directory = AgentSceneDirectory()
        let router = Self.makeRouter(hostID: hostID, paneIDs: ["%9"])
        let sceneID = UUID()
        directory.register(sceneID: sceneID, router: router) {}
        directory.sceneDidBecomeActive(sceneID: sceneID)

        var received: [(AgentNotificationPermissionAction, AgentNotificationTarget)] = []
        let delegate = AgentNotificationCenterDelegate(
            directory: directory,
            loadKeys: { [] },
            handlePermissionAction: { action, target in
                received.append((action, target))
            })

        let target = AgentNotificationTarget(hostID: hostID, paneID: "%9", checksForCard: true)
        await delegate.dispatch(route: .permission(.approve, target))
        await delegate.dispatch(route: .permission(.deny, target))
        await delegate.dispatch(route: .ignore)

        #expect(received.count == 2)
        #expect(received[0].0 == .approve)
        #expect(received[0].1 == target)
        #expect(received[1].0 == .deny)
        #expect(received[1].1 == target)
        #expect(router.path.isEmpty)
    }

    @Test func delegateDefaultOpenRoutesToSceneDirectoryAndReplacementHandlerTakesEffect() async {
        let hostID = UUID()
        let directory = AgentSceneDirectory()
        let router = Self.makeRouter(hostID: hostID, paneIDs: ["%12"])
        let sceneID = UUID()
        directory.register(sceneID: sceneID, router: router) {}
        directory.sceneDidBecomeActive(sceneID: sceneID)

        let delegate = AgentNotificationCenterDelegate(directory: directory, loadKeys: { [] })
        let target = AgentNotificationTarget(hostID: hostID, paneID: "%12", checksForCard: true)

        var replacedCalled = false
        delegate.setPermissionActionHandler { action, receivedTarget in
            if action == .approve && receivedTarget == target {
                replacedCalled = true
            }
        }

        await delegate.dispatch(route: .permission(.approve, target))
        #expect(replacedCalled)
        #expect(router.path.isEmpty)

        await delegate.dispatch(route: .open(target))
        #expect(router.path == [target.agentID])
    }

    @Test func appModelPermissionActionFailsSafelyWhenHostIsUnavailable() async {
        let console = ConsoleStore { _, subscriptions in
            EventsSession(
                subscriptions: subscriptions,
                connect: { throw TransportError.sshUnreachable(detail: "offline") },
                keepalive: nil)
        }
        defer { console.setHosts([]) }

        let appModel = HeelerAppModel(
            pushRegistration: PushRegistrationStore(
                client: ScriptedPushRegistrationClient(), environment: .sandbox),
            sceneDirectory: AgentSceneDirectory(),
            hostStore: HostStore(volatileHosts: []),
            console: console)

        let target = AgentNotificationTarget(hostID: UUID(), paneID: "%99", checksForCard: true)
        let handled = await appModel.handleNotificationPermissionAction(
            .approve,
            target: target,
            timeout: .milliseconds(40),
            pollInterval: .milliseconds(10))

        #expect(!handled)
    }
}
