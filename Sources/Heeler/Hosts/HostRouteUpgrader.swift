import Darwin
import Foundation
import OSLog

/// Which routes are worth a look for a Host that settled on a slower one
/// (ADR 0058).
enum HostRouteUpgrade {
    private static let localSuffixes = [
        ".local",
        ".lan",
        ".home",
        ".home.arpa",
        ".internal",
        ".localdomain",
    ]

    /// The Host's faster routes, as indices:
    /// - When holding an Overlay Network or Jump Host route: all direct routes.
    /// - When holding a direct system-VPN Tailscale route (`*.ts.net` or
    ///   CGNAT `100.64.0.0/10`): direct local/LAN routes so arriving home
    ///   upgrades seamlessly to LAN.
    /// - Otherwise none, so a LAN route never ping-pongs to another route.
    static func candidates(among routes: [HostRoute], holding held: Int?) -> [Int] {
        guard let held, routes.indices.contains(held) else { return [] }
        let current = routes[held]
        if !current.isDirect {
            return routes.indices.filter { routes[$0].isDirect }
        }
        if isTailscaleAddress(current.address) {
            return routes.indices.filter { index in
                index != held && routes[index].isDirect && isLocalAddress(routes[index].address)
            }
        }
        return []
    }

    static func isTailscaleAddress(_ raw: String) -> Bool {
        let host = normalizedHost(raw)
        guard !host.isEmpty else { return false }
        if host.hasSuffix(".ts.net"), host.count > ".ts.net".count {
            return true
        }
        if let octets = parseIPv4(host) {
            return octets.0 == 100 && (octets.1 & 0xC0) == 64
        }
        return isTailscaleIPv6(host)
    }

    static func isLocalAddress(_ raw: String) -> Bool {
        let host = normalizedHost(raw)
        guard !host.isEmpty else { return false }
        for suffix in localSuffixes where host.hasSuffix(suffix) && host.count > suffix.count {
            return true
        }
        if let octets = parseIPv4(host) {
            return octets.0 == 10
                || (octets.0 == 172 && (16...31).contains(octets.1))
                || (octets.0 == 192 && octets.1 == 168)
                || (octets.0 == 169 && octets.1 == 254)
        }
        return isIPv6ULA(host) && !isTailscaleIPv6(host)
    }

    private static func normalizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    private static func parseIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        let value = UInt32(bigEndian: addr.s_addr)
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    private static func parseIPv6(_ host: String) -> in6_addr? {
        let withoutZone = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        guard withoutZone.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return addr
    }

    private static func isIPv6ULA(_ host: String) -> Bool {
        guard let addr = parseIPv6(host) else { return false }
        let firstByte = withUnsafeBytes(of: addr) { $0[0] }
        return (firstByte & 0xFE) == 0xFC
    }

    /// Tailscale's ULA prefix `fd7a:115c:a1e0::/48` lives inside `fc00::/7`
    /// but reaches the machine over Tailscale, not the local LAN.
    private static func isTailscaleIPv6(_ host: String) -> Bool {
        guard let addr = parseIPv6(host) else { return false }
        return withUnsafeBytes(of: addr) { bytes in
            bytes[0] == 0xFD
                && bytes[1] == 0x7A
                && bytes[2] == 0x11
                && bytes[3] == 0x5C
                && bytes[4] == 0xA1
                && bytes[5] == 0xE0
        }
    }
}

/// Moves a Host onto a direct route once one comes into reach (ADR 0058).
///
/// A race settles a Host on a route through an Overlay Network or a Jump
/// Host only when no direct route answered, and its connections then keep
/// that route for as long as they live. So each time the device's network
/// changes or the app comes back, this looks at the direct routes of every
/// such Host; when one presents the Host's key, the Host moves to it and its
/// Servers dial again. It never looks on a timer: away from home, a LAN
/// address belongs to somebody else's machine.
@MainActor
final class HostRouteUpgrader {
    private static let log = Logger(subsystem: AppIdentity.bundleID, category: "Routes")

    private let leases: HostRouteLeases
    private let machines: @MainActor () -> [HostMachine]
    private let isConnected: @MainActor (Host.ID) -> Bool
    private let probe: @Sendable (Host, [Int]) async -> Int?
    private let redial: @MainActor (Host.ID) async -> Void
    private var tail: Task<Void, Never>?

    /// `probe` answers which of a Host's routes, by index, reaches it now.
    /// `redial` restarts one Server's connection.
    init(
        leases: HostRouteLeases = .shared,
        machines: @escaping @MainActor () -> [HostMachine],
        isConnected: @escaping @MainActor (Host.ID) -> Bool,
        probe: @escaping @Sendable (Host, [Int]) async -> Int?,
        redial: @escaping @MainActor (Host.ID) async -> Void
    ) {
        self.leases = leases
        self.machines = machines
        self.isConnected = isConnected
        self.probe = probe
        self.redial = redial
    }

    /// Looks once at every connected Host on a slower route. A look asked
    /// for while one runs waits its turn, so two never move the same Host.
    func check() async {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await self.look()
        }
        tail = task
        await task.value
    }

    private func look() async {
        let connected = machines().filter { machine in
            machine.servers.contains { isConnected($0.id) }
        }
        await withTaskGroup(of: Void.self) { group in
            for machine in connected {
                group.addTask { await self.upgrade(machine) }
            }
        }
    }

    private func upgrade(_ machine: HostMachine) async {
        let record = machine.representative
        let held = await leases.route(for: machine.id)
        let candidates = HostRouteUpgrade.candidates(among: record.routes, holding: held)
        guard !candidates.isEmpty, let faster = await probe(record, candidates) else { return }
        guard await leases.route(for: machine.id) == held else {
            await leases.discardStashedConnection(for: machine.id)
            return
        }
        Self.log.notice("Moving a Host to a direct route that came into reach")
        await leases.move(machine.id, to: faster)
        let serverIDs = machine.servers.map(\.id).filter(isConnected)
        guard !serverIDs.isEmpty else {
            await leases.discardStashedConnection(for: machine.id)
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for serverID in serverIDs {
                group.addTask { await self.redial(serverID) }
            }
        }
    }
}
