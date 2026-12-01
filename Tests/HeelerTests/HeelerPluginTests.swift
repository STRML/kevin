import Foundation
import Testing

@testable import Heeler

@Suite("Heeler plugin version")
struct HeelerPluginVersionTests {
    @Test(arguments: [
        ("0.6.0", PluginVersion(0, 6, 0)),
        ("1.12.3", PluginVersion(1, 12, 3)),
        ("0.6", PluginVersion(0, 6, 0)),
        ("0.7.0-beta.1", PluginVersion(0, 7, 0)),
        ("0.7.0+abc", PluginVersion(0, 7, 0)),
    ])
    func parsesReleaseNumbers(raw: String, expected: PluginVersion) {
        #expect(PluginVersion(raw) == expected)
    }

    @Test(arguments: ["", "0", "v0.6.0", "0.6.0.1", "0..6", "0.6.x", "-1.0.0", " 0.6.0", "０.6.0"])
    func rejectsAnythingElse(raw: String) {
        #expect(PluginVersion(raw) == nil)
    }

    @Test func comparesNumericallyByComponent() {
        #expect(PluginVersion(0, 5, 9) < PluginVersion(0, 6, 0))
        #expect(PluginVersion(0, 10, 0) > PluginVersion(0, 9, 3))
        #expect(PluginVersion(1, 0, 0) > PluginVersion(0, 99, 99))
        #expect(PluginVersion(0, 6, 0).description == "0.6.0")
    }

    /// The plugin's Node tests pin herdr-plugin.toml to the same vector, so a
    /// plugin release cannot leave the app recommending the previous one.
    @Test func bundledVersionMatchesTheSharedVector() throws {
        struct Vector: Decodable { let version: String }
        let url = try #require(
            Bundle(for: BundleLocator.self).url(forResource: "plugin-version-v1", withExtension: "json"))
        let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        #expect(PluginVersion(vector.version) == HeelerPluginCompatibility.bundled)
        #expect(HeelerPluginCompatibility.bundled.description == vector.version)
        for feature in HeelerPluginFeature.allCases {
            #expect(feature.minimumVersion <= HeelerPluginCompatibility.bundled)
        }
    }

    private final class BundleLocator {}
}

@Suite("Heeler plugin list result")
struct HeelerPluginListResultTests {
    /// herdr 0.9.3's `plugin.list` answer for a linked checkout, trimmed of
    /// nothing: manifest arrays and all.
    private static let liveResponse = #"""
        {"id":"r1","result":{"plugins":[{"actions":[{"command":["node","src/pair-action.js"],"contexts":["global"],"description":"Show a Pairing Code QR for the Heeler app","id":"pair","title":"Pair a mobile device"}],"build":[{"command":["npm","ci"]}],"description":"Pair a Kevin device by scanning a QR Pairing Code","enabled":true,"events":[{"command":["node","src/activity-hook.js"],"on":"pane.agent_status_changed"}],"manifest_path":"/u/Heeler/plugin/herdr-plugin.toml","min_herdr_version":"0.7.5","name":"heeler","panes":[{"command":["node","src/pair-popup.js"],"height":"100%","id":"pair","placement":"popup","title":"Pair device","width":"100%"}],"platforms":["linux","macos"],"plugin_id":"heeler","plugin_root":"/u/Heeler/plugin","source":{"kind":"local"},"startup":[{"command":["node","src/sidebar-hook.js"]}],"version":"0.6.0"}],"type":"plugin_list"}}
        """#

    private func decode(_ plugins: String) throws -> HeelerPluginInstallation? {
        let line = #"{"id":"r1","result":{"type":"plugin_list","plugins":["# + plugins + "]}}"
        return HeelerPluginInstallation(
            try HerdrWire.decodeResult(
                PluginListResult.self, fromResponseLine: Data(line.utf8), requestID: "r1"))
    }

    @Test func decodesHerdrsLiveAnswer() throws {
        let result = try HerdrWire.decodeResult(
            PluginListResult.self, fromResponseLine: Data(Self.liveResponse.utf8), requestID: "r1")
        #expect(
            HeelerPluginInstallation(result)
                == HeelerPluginInstallation(
                    pluginRoot: "/u/Heeler/plugin", version: "0.6.0", source: .local))
    }

    @Test func prefersTheCurrentIDAndIgnoresOtherPlugins() throws {
        let installation = try decode(
            #"{"plugin_id":"other","version":"9.9.9"},"#
                + #"{"plugin_id":"heeler","version":"0.5.0","source":{"kind":"github"}}"#)
        #expect(installation == HeelerPluginInstallation(version: "0.5.0"))
    }

    /// Both run their hooks, so the leftover is worth naming.
    @Test func anEnabledLegacyIDBesideTheCurrentOneIsALeftover() throws {
        let installation = try decode(
            #"{"plugin_id":"herdr-mobile.pairing","version":"0.3.0","source":{"kind":"github"}},"#
                + #"{"plugin_id":"heeler","version":"0.6.0","source":{"kind":"github"}}"#)
        #expect(
            installation
                == HeelerPluginInstallation(
                    version: "0.6.0", leftoverLegacyIDs: ["herdr-mobile.pairing"]))
        let disabledLegacy = try decode(
            #"{"plugin_id":"herdr-mobile.pairing","version":"0.3.0","enabled":false},"#
                + #"{"plugin_id":"heeler","version":"0.6.0","source":{"kind":"github"}}"#)
        #expect(disabledLegacy?.leftoverLegacyIDs == [])
    }

    /// herdr runs hooks only for enabled plugins, and registration follows
    /// the enabled one, so a disabled current id must not hide it.
    @Test func anEnabledLegacyIDOutranksADisabledCurrentOne() throws {
        let installation = try #require(
            try decode(
                #"{"plugin_id":"heeler","version":"0.6.0","enabled":false},"#
                    + #"{"plugin_id":"herdr-mobile.pairing","version":"0.3.0"}"#))
        #expect(installation.pluginID == "herdr-mobile.pairing")
        #expect(installation.isEnabled)
        let result = PluginListResult(plugins: [
            .init(pluginID: "heeler", version: "0.6.0", enabled: false, source: nil, warnings: nil),
            .init(pluginID: "herdr-mobile.pairing", version: nil, enabled: nil, source: nil, warnings: nil),
        ])
        #expect(result.heelerEntry(enabledOnly: true)?.pluginID == "herdr-mobile.pairing")
        #expect(
            PluginListResult(plugins: [result.plugins[0]]).heelerEntry(enabledOnly: true) == nil)
    }

    @Test func reportsALegacyIDAndADisabledPluginRatherThanCallingThemAbsent() throws {
        let legacy = try #require(
            try decode(#"{"plugin_id":"herdr-mobile.pairing","version":"0.3.0","enabled":false}"#))
        #expect(legacy.isLegacyID)
        #expect(!legacy.isEnabled)
        #expect(legacy.source == .unknown)
    }

    @Test func readsAnEmptyListAsNotInstalled() throws {
        #expect(try decode("") == nil)
        #expect(try decode(#"{"plugin_id":"other","version":"1.0.0"}"#) == nil)
    }

    @Test func toleratesMissingFieldsAndFlagsAStaleManifest() throws {
        let installation = try #require(
            try decode(
                #"{"plugin_id":"heeler","warnings":["manifest unavailable: missing file"]}"#))
        #expect(installation.version == "")
        #expect(installation.isEnabled)
        #expect(installation.hasManifestWarning)
        let unrelatedWarning = try #require(
            try decode(#"{"plugin_id":"heeler","version":"0.6.0","warnings":["slow build"]}"#))
        #expect(!unrelatedWarning.hasManifestWarning)
    }
}

@Suite("Heeler plugin presentation")
struct HeelerPluginPresentationTests {
    @Test func theRowShowsTheValueAHostsPluginReads() {
        let cases: [(HeelerPluginStatus, String)] = [
            (.checking, "Checking…"),
            (.unsupportedPlatform, "Not supported on Windows"),
            (.unsupportedServerKind, "Not supported on Herdr Core"),
            (.unavailable, "Unknown"),
            (.notInstalled, "Not installed"),
            (.installed(HeelerPluginInstallation(version: "0.6.0")), "0.6.0"),
            (.installed(HeelerPluginInstallation(version: "0.6.0", source: .local)), "0.6.0 · Linked locally"),
            (.installed(HeelerPluginInstallation(version: "0.6.0", isEnabled: false)), "0.6.0 · Disabled"),
            (
                .installed(HeelerPluginInstallation(
                    version: "0.6.0", isEnabled: false, leftoverLegacyIDs: ["herdr-mobile.pairing"])),
                "0.6.0"
            ),
            (
                .installed(HeelerPluginInstallation(pluginID: "herdr-mobile.pairing", version: "0.3.0")),
                "0.3.0"
            ),
            (.installed(HeelerPluginInstallation(version: "dev")), "dev"),
            (.installed(HeelerPluginInstallation(version: "")), "Unknown version"),
        ]
        for (status, value) in cases {
            #expect(HeelerPluginPresentation(status).value == value, "\(status)")
        }
    }

    @Test func aCorePluginFailureIsUnsupportedNotWindows() {
        let status = HeelerPluginStatus(.failure(HeelerPluginUnavailableError.herdrCore))
        #expect(status == .unsupportedServerKind)
        #expect(HeelerPluginPresentation(status).value == "Not supported on Herdr Core")
        #expect(status.confirmedVersion == nil)
    }

    @Test(arguments: [
        ("0.3.0", true, [HeelerPluginFeature.sessionScopedNotifications, .liveActivityUpdates]),
        ("0.4.0", true, [.sessionScopedNotifications, .liveActivityRows]),
        ("0.5.0", true, [.sessionScopedNotifications]),
        ("0.3.0", false, [.sessionScopedNotifications]),
        ("0.6.0", true, []),
    ])
    func notificationSettingsNoteWhatTheHostLacks(
        version: String, liveActivity: Bool, expected: [HeelerPluginFeature]
    ) {
        let status = HeelerPluginStatus.installed(HeelerPluginInstallation(version: version))
        let requirements = status.notificationRequirements(liveActivityEnabled: liveActivity)
        #expect(requirements.map(\.feature) == expected)
        #expect(requirements.allSatisfy { $0.note.contains(version) })
    }

    /// Plugin 0.10.0 adds Antigravity Usage and Usage Limits.
    @Test func antigravityUsageNeedsPlugin0100() {
        #expect(HeelerPluginFeature.antigravityUsage.minimumVersion == PluginVersion(0, 10, 0))
        #expect(!HeelerPluginFeature.antigravityUsage.isSupported(by: PluginVersion(0, 9, 0)))
        #expect(HeelerPluginFeature.antigravityUsage.isSupported(by: PluginVersion(0, 10, 0)))
        #expect(
            HeelerPluginFeature.antigravityUsage.requirementNote(installed: PluginVersion(0, 9, 0))
                == "Usage counts Antigravity from plugin 0.10.0; this Host has 0.9.0.")
    }

    /// Plugin 0.9.0 counts Codex Accounts in Usage (#621).
    @Test func codexAccountsNeedPlugin090() {
        #expect(HeelerPluginFeature.codexAccounts.minimumVersion == PluginVersion(0, 9, 0))
        #expect(!HeelerPluginFeature.codexAccounts.isSupported(by: PluginVersion(0, 8, 0)))
        #expect(
            HeelerPluginFeature.codexAccounts.requirementNote(installed: PluginVersion(0, 8, 0))
                == "Usage counts Codex Accounts from plugin 0.9.0; this Host has 0.8.0.")
    }

    /// Plugin 0.8.0 reports Accounts and reads the Account file the app
    /// writes; 0.7.x does neither, so Usage names it.
    @Test func claudeCodeAccountsNeedPlugin080() {
        #expect(HeelerPluginFeature.claudeAccounts.minimumVersion == PluginVersion(0, 8, 0))
        #expect(!HeelerPluginFeature.claudeAccounts.isSupported(by: PluginVersion(0, 7, 1)))
        #expect(HeelerPluginFeature.claudeAccounts.isSupported(by: PluginVersion(0, 8, 0)))
        #expect(HeelerPluginFeature.claudeAccounts.isSupported(by: PluginVersion(0, 9, 0)))
        let status = HeelerPluginStatus.installed(HeelerPluginInstallation(version: "0.7.1"))
        #expect(
            status.requirements(for: [.usage, .claudeAccounts]).map(\.note)
                == ["Claude Code Accounts need plugin 0.8.0 or newer; this Host has 0.7.1."])
        #expect(
            HeelerPluginStatus.installed(HeelerPluginInstallation(version: "0.10.0"))
                .requirements(for: HeelerPluginFeature.allCases).isEmpty)
    }

    @Test func requirementNotesNeedAConfirmedVersion() {
        let old = HeelerPluginStatus.installed(HeelerPluginInstallation(version: "0.3.0"))
        #expect(old.requirements(for: [.sidebarFields]).map(\.feature) == [.sidebarFields])
        #expect(
            HeelerPluginStatus.installed(HeelerPluginInstallation(version: "0.4.0"))
                .requirements(for: [.sidebarFields]).isEmpty)
        let unconfirmed: [HeelerPluginStatus] = [
            .checking, .unavailable, .notInstalled, .unsupportedPlatform, .unsupportedServerKind,
            .installed(HeelerPluginInstallation(version: "0.3.0", isEnabled: false)),
            .installed(HeelerPluginInstallation(version: "0.3.0", hasManifestWarning: true)),
            .installed(HeelerPluginInstallation(version: "dev")),
        ]
        for status in unconfirmed {
            #expect(status.requirements(for: HeelerPluginFeature.allCases).isEmpty, "\(status)")
        }
    }
}

@MainActor
@Suite("Heeler plugin status reads", .timeLimit(.minutes(1)))
struct HeelerPluginStatusReadTests {
    private let hostID = UUID()

    @Test func mapsTransportAnswersToStatuses() async {
        let transport = ScriptedTransport()
        #expect(await HeelerPluginStatus.read(over: transport) == .notInstalled)
        let installation = HeelerPluginInstallation(version: "0.6.0")
        await transport.setHeelerPlugin(.success(installation))
        #expect(await HeelerPluginStatus.read(over: transport) == .installed(installation))
        await transport.setHeelerPlugin(
            .failure(TransportError.hostFeatureUnavailable(feature: "The Heeler plugin")))
        #expect(await HeelerPluginStatus.read(over: transport) == .unsupportedPlatform)
        // A refusal or a garbled answer says nothing about the plugin.
        for failure: any Error in [
            HerdrAPIError(code: "plugin_registry_load_failed", message: "x"),
            TransportError.malformedResponse("x"), TransportError.timedOut,
        ] {
            await transport.setHeelerPlugin(.failure(failure))
            #expect(await HeelerPluginStatus.read(over: transport) == .unavailable)
        }
    }

    @Test func storeReadsOnDemandAndAnUnconnectedHostIsUnavailable() async {
        let transport = ScriptedTransport()
        let installation = HeelerPluginInstallation(version: "0.5.0")
        await transport.setHeelerPlugin(.success(installation))
        let offlineID = UUID()
        let provider = ScriptedTransportProvider(transports: [hostID: transport])
        let store = HeelerPluginStatusStore()
        #expect(store.status(for: hostID) == nil)
        await store.refresh([hostID, offlineID], transports: provider)
        #expect(store.status(for: hostID) == .installed(installation))
        #expect(store.status(for: offlineID) == .unavailable)
        #expect(await transport.heelerPluginReads == 1)
        store.invalidate(hostID)
        #expect(store.status(for: hostID) == nil)
    }

    @Test func aRefreshKeepsTheLastStatusUntilItsReadLands() async {
        let transport = ScriptedTransport()
        let old = HeelerPluginInstallation(version: "0.5.0")
        await transport.setHeelerPlugin(.success(old))
        let provider = ScriptedTransportProvider(transports: [hostID: transport])
        let store = HeelerPluginStatusStore()
        await store.refresh([hostID], transports: provider)

        let updated = HeelerPluginInstallation(version: "0.6.0")
        await transport.setHeelerPlugin(.success(updated))
        let gate = ScriptedTransportCallGate()
        await transport.gateNextHeelerPluginRead(gate)
        let refresh = Task { await store.refresh([hostID], transports: provider) }
        await gate.waitForEntry()
        #expect(store.status(for: hostID) == .installed(old))
        await gate.open()
        await refresh.value
        #expect(store.status(for: hostID) == .installed(updated))
    }

    @Test func anInvalidationDropsAnInFlightRead() async {
        let transport = ScriptedTransport()
        await transport.setHeelerPlugin(.success(HeelerPluginInstallation(version: "0.5.0")))
        let provider = ScriptedTransportProvider(transports: [hostID: transport])
        let store = HeelerPluginStatusStore()
        let gate = ScriptedTransportCallGate()
        await transport.gateNextHeelerPluginRead(gate)
        let refresh = Task { await store.refresh([hostID], transports: provider) }
        await gate.waitForEntry()
        #expect(store.status(for: hostID) == .checking)
        store.invalidate(hostID)
        await gate.open()
        await refresh.value
        #expect(store.status(for: hostID) == nil)
    }

    /// A screen that leaves mid-read must not turn a known version into
    /// "unknown" for every other screen.
    @Test func aCancelledRefreshKeepsTheLastStatus() async {
        let transport = ScriptedTransport()
        let old = HeelerPluginInstallation(version: "0.5.0")
        await transport.setHeelerPlugin(.success(old))
        let provider = ScriptedTransportProvider(transports: [hostID: transport])
        let store = HeelerPluginStatusStore()
        await store.refresh([hostID], transports: provider)

        await transport.setHeelerPlugin(.failure(CancellationError()))
        let gate = ScriptedTransportCallGate()
        await transport.gateNextHeelerPluginRead(gate)
        let refresh = Task { await store.refresh([hostID], transports: provider) }
        await gate.waitForEntry()
        refresh.cancel()
        await gate.open()
        await refresh.value
        #expect(store.status(for: hostID) == .installed(old))
    }

    @Test func aCancelledFirstRefreshLeavesNoStatus() async {
        let transport = ScriptedTransport()
        let provider = ScriptedTransportProvider(transports: [hostID: transport])
        let store = HeelerPluginStatusStore()
        let gate = ScriptedTransportCallGate()
        await transport.gateNextHeelerPluginRead(gate)
        let refresh = Task { await store.refresh([hostID], transports: provider) }
        await gate.waitForEntry()
        refresh.cancel()
        await gate.open()
        await refresh.value
        #expect(store.status(for: hostID) == nil)
    }
}
