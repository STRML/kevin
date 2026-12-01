import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxHostCatalogTests {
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
