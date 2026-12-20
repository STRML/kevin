import Foundation
import HeelerOverlay
import Testing

@Suite("Dynamic overlay runtime loader")
struct OverlayRuntimeLoaderTests {
    @Test func appStartsWithEmbeddedOverlayFrameworkLoadedLazily() {
        // The embedded framework should exist in the app bundle's Frameworks/
        // directory so dlopen succeeds on first overlay use.
        let frameworksURL = Bundle.main.privateFrameworksURL
        let binaryURL = frameworksURL?
            .appendingPathComponent("\(OverlayRuntimeLoader.frameworkName).framework", isDirectory: true)
            .appendingPathComponent(OverlayRuntimeLoader.frameworkName, isDirectory: false)
        #expect(binaryURL != nil)
        if let binaryURL {
            #expect(FileManager.default.fileExists(atPath: binaryURL.path))
        }
    }

    @Test func dlopenLoadsRuntimeFrameworkAndInstantiatesAllFourNodeKinds() async throws {
        // Explicitly invoke the lazy loader (exercises real dlopen + dlsym + @_cdecl registration).
        let factory = try OverlayRuntimeLoader.factory().get()
        #expect(OverlayRuntimeLoader.isLoaded)

        // Idempotent under concurrent calls.
        let concurrent = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    if case .success = OverlayRuntimeLoader.factory() {
                        return true
                    }
                    return false
                }
            }
            var allSucceeded = true
            for await ok in group where !ok { allSucceeded = false }
            return allSucceeded
        }
        #expect(concurrent)

        // Verify all 4 overlay kinds construct cleanly without starting network loops.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("heeler-overlay-loader-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tsNode = factory.tailscale(TailscaleConfiguration(
            stateDirectory: tempDir.appendingPathComponent("ts", isDirectory: true),
            hostname: "kevin-test",
            authKey: nil,
            controlURL: nil))
        #expect(tsNode.kind == .tailscale)

        let ztNode = factory.zerotier(
            ZeroTierConfiguration(networkID: 0x1234_5678_9abc_def0, identity: nil),
            identityGenerated: { _ in })
        #expect(ztNode.kind == .zerotier)

        let etNode = factory.easytier(EasyTierConfiguration(
            networkName: "test",
            networkSecret: "secret",
            peers: [],
            hostname: "kevin-test",
            ipv4: nil,
            instanceKey: "test-\(UUID().uuidString)"))
        #expect(etNode.kind == .easytier)

        let tcNode = factory.tailcat(TailcatConfiguration(address: "invalid-address", serverName: "test"))
        #expect(tcNode.kind == .tailcat)

        // Pure helper routes through the loaded factory without networking.
        #expect(factory.tailcatAddressInfo("not-a-tailcat-address") == nil)
    }
}
