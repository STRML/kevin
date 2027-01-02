import Foundation
import Testing

@testable import Heeler

/// A cmux Host's Live Activity (ADR 0070), from the saved Host and its Helper's
/// version to the token in the Helper's directory, wired as the app wires it.
@MainActor
@Suite("Live Activity on a cmux Host", .timeLimit(.minutes(1)))
struct CmuxLiveActivityTests {
    private let host = Host(name: "box", address: "mac.example", username: "dev", serverKind: .cmux)
    private let keys = NotificationKeyStore(secrets: InMemorySecretStore(), mirror: nil)
    private let token = APNSDeviceToken(hex: "0a1b2c3d", environment: .sandbox)

    private func waitUntil(_ what: Comment, _ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
    }

    private static func activityToken(in helper: ScriptedHelperHost) async -> String? {
        let files = await helper.files
        guard let path = files.keys.first(where: { $0.hasSuffix("/host-helper/notifications.json") }),
            let devices = try? NotificationRegistrationFile.decode(files[path]?.contents).devices,
            case .object(let device)? = devices.first, case .object(let activity)? = device["live_activity"],
            case .string(let token)? = activity["token"]
        else { return nil }
        return token
    }

    @Test(arguments: [("0.5.45", false), ("0.5.46", true)])
    func anActivityStartsAndRegistersItsTokenOnceTheHelperCanDriveIt(version: String, drives: Bool) async throws {
        let link = RecordingCmuxTransport()
        let helper = link.files.helper
        let installer = HostHelperInstaller(host: helper)
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: version))
        let console = ConsoleStore(connectCmux: { _, _ in link })
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()
        for event in [
            #"{"t":"connected","gen":1,"socket":"test.sock"}"#,
            #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(UUID().uuidString)","title":"work","terminals":[{"id":"\#(UUID().uuidString)","title":"fix","is_ready":true,"foreground_pid":42,"agent_source":"claude","agent_state":"working"}]}]}"#,
        ] {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        try await waitUntil("the Agent") { console.agents.first?.agent.status == .working }

        let token = token
        let preferences = NotificationPreferencesStore(
            transports: console, deviceToken: { token }, ceremony: NotificationRegistrationCeremony(keys: keys))
        preferences.setHosts([host])
        await preferences.refresh()
        await preferences.setNotificationsEnabled(true, for: host)
        await preferences.refresh()
        #expect(preferences.confirmedTriggers(for: host.id) != nil)

        let hosts = HostStore(volatileHosts: [host])
        let suite = "cmux-activity-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = FakeLiveActivityController()
        let coordinator = HostLiveActivityCoordinator(
            controller: controller,
            preferences: LiveActivityPreferences(defaults: defaults),
            transports: console,
            keys: keys,
            ceremony: NotificationRegistrationCeremony(
                keys: keys, hostSession: { id in hosts.hosts.first { $0.id == id }?.notificationSession }),
            deviceToken: { token },
            knownHostIDs: { Set(hosts.hosts.map(\.id)) },
            hostDisplayName: { _ in "box" },
            isAwaitingSnapshot: { console.hostsAwaitingSnapshot.contains($0) },
            connectionStatus: { console.hostStatuses[$0] },
            supportsHost: { hosts.supportsLiveActivities(for: $0) },
            registrationGate: { preferences.liveActivityGate(forCoreHost: $0) },
            settleDuration: .milliseconds(5))
        coordinator.setEnabled(true, for: host.id)
        coordinator.start()
        coordinator.agentsDidChange(console.agents)

        if drives {
            try await waitUntil("the activity") { !controller.requestedHandles.isEmpty }
            let handle = try #require(controller.requestedHandles.first)
            #expect(handle.hostID == host.id)
            controller.emitToken(id: handle.id, Data([0xAB, 0xCD, 0xEF, 0x01]))
            try await waitUntil("the token") { await Self.activityToken(in: helper) == "abcdef01" }
        } else {
            try await Task.sleep(for: .milliseconds(200))
            #expect(controller.requestedHandles.isEmpty)
            #expect(await Self.activityToken(in: helper) == nil)
        }
        await coordinator.stop()
        controller.finishStreams()
    }
}
