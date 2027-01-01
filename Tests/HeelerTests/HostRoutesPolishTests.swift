import Foundation
import Synchronization
import Testing

@testable import Heeler

@Suite("Host routes polish")
struct HostRoutesPolishTests {
    // MARK: - URL and host:port normalization

    @Test func parsesSSHURLWithUserPortAndTrailingPath() throws {
        var draft = HostRouteDraft()
        draft.address = "ssh://sam@192.168.1.50:2222/extra/path"
        draft.port = "22"

        #expect(draft.isValid)
        let route = try #require(draft.makeRoute())
        #expect(route.address == "192.168.1.50")
        #expect(route.port == 2222)
    }

    @Test func parsesTCPURLAndAdoptsPortWhenPortFieldIsEmpty() throws {
        var draft = HostRouteDraft()
        draft.address = "TCP://macbook.local:2200/"
        draft.port = ""

        #expect(draft.isValid)
        let route = try #require(draft.makeRoute())
        #expect(route.address == "macbook.local")
        #expect(route.port == 2200)
    }

    @Test func explicitCustomPortFieldWinsOverEmbeddedPort() throws {
        var draft = HostRouteDraft()
        draft.address = "192.168.1.50:2222"
        draft.port = "2200"

        #expect(draft.isValid)
        let route = try #require(draft.makeRoute())
        #expect(route.address == "192.168.1.50")
        #expect(route.port == 2200)
    }

    @Test func parsesBracketedIPv6WithAndWithoutPort() throws {
        var withPort = HostRouteDraft()
        withPort.address = "[fd00::1]:2222"
        withPort.port = "22"

        let routeWithPort = try #require(withPort.makeRoute())
        #expect(routeWithPort.address == "fd00::1")
        #expect(routeWithPort.port == 2222)

        var withoutPort = HostRouteDraft()
        withoutPort.address = "[fd00::1]"
        withoutPort.port = "22"

        let routeWithoutPort = try #require(withoutPort.makeRoute())
        #expect(routeWithoutPort.address == "fd00::1")
        #expect(routeWithoutPort.port == 22)
    }

    @Test func preservesBareIPv6AndPlainHostnames() throws {
        var bareIPv6 = HostRouteDraft()
        bareIPv6.address = "fd00::dead:beef"
        bareIPv6.port = "22"

        let ipv6Route = try #require(bareIPv6.makeRoute())
        #expect(ipv6Route.address == "fd00::dead:beef")
        #expect(ipv6Route.port == 22)

        var plain = HostRouteDraft()
        plain.address = "  studio.local  "
        plain.port = "22"

        let plainRoute = try #require(plain.makeRoute())
        #expect(plainRoute.address == "studio.local")
        #expect(plainRoute.port == 22)
    }

    @Test(arguments: [
        "192.168.1.50:99999",
        "192.168.1.50:0",
        "192.168.1.50:+2222",
        "box.local:abc",
        "[fd00::1]:70000",
        "sftp://192.168.1.50",
        "https://192.168.1.50",
        "ssh://ssh://192.168.1.50",
        "192.168.1.50\\bad",
        "bad host.local",
        "bad\u{0007}host.local",
    ])
    func rejectsInvalidEmbeddedPortsAndSchemes(_ input: String) {
        var draft = HostRouteDraft()
        draft.address = input
        draft.port = "22"

        #expect(!draft.isValid)
        #expect(draft.makeRoute() == nil)
    }

    @Test func truncatesQueryAndFragmentBeforeUserDelimiter() throws {
        var queryDraft = HostRouteDraft()
        queryDraft.address = "ssh://192.168.1.50:2222?user=a@b"
        queryDraft.port = "22"
        let queryRoute = try #require(queryDraft.makeRoute())
        #expect(queryRoute.address == "192.168.1.50")
        #expect(queryRoute.port == 2222)

        var fragmentDraft = HostRouteDraft()
        fragmentDraft.address = "ssh://192.168.1.50#foo@bar"
        fragmentDraft.port = "22"
        let fragmentRoute = try #require(fragmentDraft.makeRoute())
        #expect(fragmentRoute.address == "192.168.1.50")
        #expect(fragmentRoute.port == 22)
    }

    // MARK: - System-VPN Tailscale -> LAN upgrade

    @Test func upgradesOverlayAndJumpToAllDirectRoutes() {
        let overlayID = UUID()
        let routes = [
            HostRoute(address: "192.168.1.10"),
            HostRoute(address: "100.64.0.10", overlayNetworkID: overlayID),
            HostRoute(address: "127.0.0.1", port: 2222, jumpAddress: "jump.example"),
            HostRoute(address: "203.0.113.10"),
        ]

        #expect(HostRouteUpgrade.candidates(among: routes, holding: 1) == [0, 3])
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 2) == [0, 3])
    }

    @Test func upgradesSystemVPNTailscaleToDirectLANRoutesOnly() {
        let overlayID = UUID()
        let routes = [
            HostRoute(address: "Mac.Example.TS.NET"),
            HostRoute(address: "192.168.1.50"),
            HostRoute(address: "10.0.0.5"),
            HostRoute(address: "172.16.4.2"),
            HostRoute(address: "169.254.1.2"),
            HostRoute(address: "fd12:3456::1"),
            HostRoute(address: "studio.local"),
            HostRoute(address: "203.0.113.10"),
            HostRoute(address: "192.168.1.99", overlayNetworkID: overlayID),
        ]

        #expect(HostRouteUpgrade.candidates(among: routes, holding: 0) == [1, 2, 3, 4, 5, 6])
    }

    @Test func upgradesCGNATTailscaleIPToLANAndRejectsNonCGNAT() {
        let routes = [
            HostRoute(address: "100.64.0.1"),
            HostRoute(address: "100.127.255.254"),
            HostRoute(address: "100.63.0.1"),
            HostRoute(address: "100.128.0.1"),
            HostRoute(address: "box.home.arpa"),
        ]

        #expect(HostRouteUpgrade.candidates(among: routes, holding: 0) == [4])
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 1) == [4])
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 2).isEmpty)
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 3).isEmpty)
    }

    @Test func upgradesTailscaleIPv6ToLANAndSkipsTailscaleIPv6AsLANCandidate() {
        let routes = [
            HostRoute(address: "100.64.0.10"),
            HostRoute(address: "fd7a:115c:a1e0::1"),
            HostRoute(address: "192.168.1.50"),
            HostRoute(address: "fd12:3456::1"),
        ]

        // Holding IPv4 Tailscale skips Tailscale IPv6 (not a LAN route) and picks LAN IPv4 + non-Tailscale ULA.
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 0) == [2, 3])
        // Holding Tailscale IPv6 upgrades to LAN IPv4 + non-Tailscale ULA.
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 1) == [2, 3])
    }

    @Test func neverUpgradesFromLANOrPublicDirectRoute() {
        let routes = [
            HostRoute(address: "192.168.1.50"),
            HostRoute(address: "10.0.0.5"),
            HostRoute(address: "203.0.113.10"),
        ]

        #expect(HostRouteUpgrade.candidates(among: routes, holding: 0).isEmpty)
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 1).isEmpty)
        #expect(HostRouteUpgrade.candidates(among: routes, holding: 2).isEmpty)
    }

    // MARK: - CmuxFastTransport direct-first stagger and lease hold

    @Test func directFirstStaggerLetsDirectWinBeforeOverlayDials() async throws {
        let direct = SSHRoute(host: "192.168.1.50", port: 22)
        let overlay = SSHRoute(
            host: "100.64.0.50",
            port: 22,
            overlay: OverlayRoute(networkName: "Tailscale") { _, _, _ in
                throw TransportError.cancelled
            })
        let dialedHosts = Mutex<[String]>([])

        let (winnerIndex, winnerRoute, _) = try await CmuxFastTransport.raceCandidates(
            candidates: [(0, overlay), (1, direct)],
            preferredIndex: nil,
            directFirstStagger: .seconds(5),
            dial: { route in
                dialedHosts.withLock { $0.append(route.host) }
                return route.host
            },
            abandon: { _ in })

        #expect(winnerIndex == 1)
        #expect(winnerRoute.host == "192.168.1.50")
        #expect(dialedHosts.withLock { $0 } == ["192.168.1.50"])
    }

    @Test func directFirstStaggerReleasesOverlayImmediatelyWhenAllDirectFail() async throws {
        let direct = SSHRoute(host: "192.168.1.50", port: 22)
        let overlay = SSHRoute(
            host: "100.64.0.50",
            port: 22,
            overlay: OverlayRoute(networkName: "Tailscale") { _, _, _ in
                throw TransportError.cancelled
            })
        let start = ContinuousClock.now

        let (winnerIndex, winnerRoute, _) = try await CmuxFastTransport.raceCandidates(
            candidates: [(0, direct), (1, overlay)],
            preferredIndex: nil,
            directFirstStagger: .seconds(10),
            dial: { route in
                if route.overlay == nil {
                    throw TransportError.sshUnreachable(detail: "LAN unreachable")
                }
                return route.host
            },
            abandon: { _ in })

        let elapsed = ContinuousClock.now - start
        #expect(winnerIndex == 1)
        #expect(winnerRoute.host == "100.64.0.50")
        #expect(elapsed < .seconds(2))
    }

    @Test func registerRouteLeasePreservesSiblingHolderWhenSecondLinkCloses() async {
        let clock = Mutex(ContinuousClock.now)
        let leases = HostRouteLeases(now: { clock.withLock { $0 } })
        let host = HostMachine.Connection(
            Host(
                username: "dev",
                routes: [HostRoute(address: "192.168.1.50"), HostRoute(address: "100.64.0.50")]))
        let lease = HostRouteLease(host: host, leases: leases)
        let linkAAlive = Mutex(true)
        let linkBAlive = Mutex(true)

        await CmuxFastTransport.registerRouteLease(lease, routeIndex: 0) { linkAAlive.withLock { $0 } }
        await CmuxFastTransport.registerRouteLease(lease, routeIndex: 0) { linkBAlive.withLock { $0 } }

        // Link B closes while link A stays live; lease must survive past moveGrace.
        linkBAlive.withLock { $0 = false }
        clock.withLock { $0 = $0.advanced(by: HostRouteLeases.moveGrace + .seconds(5)) }
        #expect(await leases.route(for: host) == 0)

        // Once link A also closes, the lease is pruned.
        linkAAlive.withLock { $0 = false }
        #expect(await leases.route(for: host) == nil)
    }

    // MARK: - Direct Add Route persistence across HostMachine servers

    @MainActor
    @Test func persistAddedRouteUpdatesAllServersOfHostMachine() throws {
        let primary = HostRoute(address: "mac.example.ts.net")
        let serverA = Host(name: "Studio", username: "dev", serverKind: .herdrTUI, routes: [primary])
        let serverB = Host(name: "Studio", username: "dev", serverKind: .tmux, routes: [primary])
        let store = HostStore(volatileHosts: [serverA, serverB])
        let machine = try #require(store.machine(containing: serverA.id))

        var draft = HostDraft(host: machine.formRecord)
        var lanRoute = HostRouteDraft()
        lanRoute.address = "ssh://dev@192.168.1.50:2222"
        draft.routes.append(lanRoute)

        try HostMachineDetailView.persistAddedRoute(draft, to: machine, in: store)

        #expect(store.hosts.count == 2)
        for record in store.hosts {
            #expect(record.routes.count == 2)
            #expect(record.routes[0].address == "mac.example.ts.net")
            #expect(record.routes[1].address == "192.168.1.50")
            #expect(record.routes[1].port == 2222)
        }
    }
}
