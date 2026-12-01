import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxHostCatalogTests {
    @Test func scanningAStoppedOrRefusedCmuxShowsTheReason() throws {
        #expect(TransportError.cmuxNotRunning.isServerFailure)
        #expect(TransportError.cmuxAccessRefused.isServerFailure)
        for (reason, expectedRunning) in [("not_running", false), ("refused", false)] {
            let text = """
                scan herdr-tui begin
                scan herdr-tui status 127
                scan cmux begin
                {"t":"unavailable","reason":"\(reason)"}
                scan cmux end
                """
            let output = try ServerKindDetectionScript.parse(stdout: Data(text.utf8), session: "/", nonce: "scan")
            let scan = HostServerScan(ServerKindDetection(output, session: "/"))
            if reason == "not_running" {
                let server = try #require(scan.servers.first { $0.key.kind.rawValue == "cmux" })
                #expect(server.isRunning == expectedRunning)
                #expect(!server.startsChecked)
            } else {
                let missing = try #require(scan.missing.first { $0.kind.rawValue == "cmux" })
                #expect(missing.note?.contains("Automation") == true)
            }
        }
    }

    private func output() throws -> ServerKindDetectionScript.Output {
        let text = """
            scan herdr-tui begin
            {"sessions":[{"name":"default","default":true,"running":true}]}
            scan herdr-tui status 0
            scan cmux begin
            {"t":"unavailable","reason":"not_running"}
            scan cmux end
            """
        return try ServerKindDetectionScript.parse(stdout: Data(text.utf8), session: "/", nonce: "scan")
    }

    @Test func aScanListsCmuxAheadOfEveryOtherServer() throws {
        let scan = HostServerScan(ServerKindDetection(try output(), session: "/"))

        #expect(scan.servers.map(\.key.kind) == [.cmux, .herdrTUI])
    }

    @Test func addByNameDoesNotOfferCmuxOnNativeWindows() throws {
        let scan = HostServerScan(ServerKindDetection(try output(), session: "/", isNativeWindows: true))

        #expect(HostServerNameKinds(scan).offered == [.herdrTUI, .herdrCore, .tmux])
        #expect(HostServerNameKinds(scan).initial == .herdrTUI)
    }

    @Test func turningOnCmuxSurvivesRelaunchBesideAnotherServer() throws {
        let suite = "cmux-hosts-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore()
        let store = HostStore(defaults: defaults, secrets: secrets)
        let existing = Host(address: "mac.example", username: "dev", serverKind: .herdrTUI)
        try store.add(existing)
        let kind = try #require(ServerKind(rawValue: "cmux"))
        let added = try store.turnOn(HostServerKey(kind: kind, name: ""), onHostOf: existing.id)
        let reopened = HostStore(defaults: defaults, secrets: secrets)
        #expect(Set(reopened.hosts.map(\.id)) == [added.id, existing.id])
        #expect(reopened.hosts.first(where: { $0.id == added.id })?.serverKind == kind)
        #expect(added.sessionName == "")
    }
}
