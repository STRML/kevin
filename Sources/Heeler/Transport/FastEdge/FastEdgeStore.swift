import Foundation
import Security
import Synchronization

/// Persisted Noise IK endpoint descriptor learned automatically over SSH.
struct FastEdgePeer: Codable, Equatable, Sendable {
    let port: UInt16
    let serverPublicKey: Data
}

/// Persistent device-local X25519 static keypair for Noise IK authentication.
final class FastEdgeDeviceKeyStore: Sendable {
    static let shared = FastEdgeDeviceKeyStore()

    private let service = AppIdentity.qualified("fast-edge-key")
    private let account = "device-x25519-v1"
    private let cached = Mutex<NoiseIK.KeyPair?>(nil)

    func keyPair() -> NoiseIK.KeyPair {
        if let existing = cached.withLock({ $0 }) {
            return existing
        }
        if let loaded = loadFromKeychain() {
            cached.withLock { $0 = loaded }
            return loaded
        }
        let generated = NoiseIK.KeyPair()
        saveToKeychain(generated)
        cached.withLock { $0 = generated }
        return generated
    }

    private func loadFromKeychain() -> NoiseIK.KeyPair? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? NoiseIK.KeyPair(rawPrivateKey: data)
    }

    private func saveToKeychain(_ pair: NoiseIK.KeyPair) {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData] = pair.privateKeyBytes
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }
}

/// Persists non-secret per-Host fast-edge peer descriptors (TCP port + static X25519 pubkey).
final class FastEdgePeerStore: Sendable {
    static let shared = FastEdgePeerStore()

    private let defaultsKey = AppIdentity.qualified("fast-edge-peers-v1")
    private let lock = Mutex<[String: FastEdgePeer]?>(nil)

    func peer(for key: String) -> FastEdgePeer? {
        loadAll()[key]
    }

    func setPeer(_ peer: FastEdgePeer, for key: String) {
        lock.withLock { cache in
            var map = cache ?? readFromDefaults()
            map[key] = peer
            cache = map
            writeToDefaults(map)
        }
    }

    func removePeer(for key: String) {
        lock.withLock { cache in
            var map = cache ?? readFromDefaults()
            guard map.removeValue(forKey: key) != nil else { return }
            cache = map
            writeToDefaults(map)
        }
    }

    private func loadAll() -> [String: FastEdgePeer] {
        lock.withLock { cache in
            if let cache { return cache }
            let loaded = readFromDefaults()
            cache = loaded
            return loaded
        }
    }

    private func readFromDefaults() -> [String: FastEdgePeer] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: FastEdgePeer].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func writeToDefaults(_ map: [String: FastEdgePeer]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    static func cacheKey(for settings: SSHTransportSettings) -> String {
        if let host = settings.routeLease?.host {
            return "host:\(host)"
        }
        let first = settings.routes.first
        return "ep:\(settings.username)@\(first?.host ?? ""):\(first?.port ?? 22)"
    }
}

/// Keeps a Host whose fast edge does not answer from costing each reconnect the
/// edge's whole timeout: after a failure its dials go straight to SSH for a
/// while, longer each time up to `longest`. An edge that answers, or that was
/// paired again on another port or key, starts afresh.
final class FastEdgeBreaker: Sendable {
    static let shared = FastEdgeBreaker()
    static let shortest: Duration = .seconds(30)
    static let longest: Duration = .seconds(300)

    private struct Trip {
        let peer: FastEdgePeer
        let cooldown: Duration
        let until: ContinuousClock.Instant
    }

    private let trips = Mutex<[String: Trip]>([:])
    private let now: @Sendable () -> ContinuousClock.Instant

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// What `dial` opened, or nil when the edge is cooling down or the dial
    /// failed, and SSH has to serve. Throws only for cancellation.
    func attempt<Connection: Sendable>(
        _ peer: FastEdgePeer, for key: String, dial: () async throws -> Connection
    ) async throws -> Connection? {
        guard !isCoolingDown(peer, for: key) else { return nil }
        do {
            let opened = try await dial()
            trips.withLock { $0[key] = nil }
            return opened
        } catch {
            try Task.checkCancellation()
            if !(error is FastEdgeRouteUnavailable) { trip(peer, for: key) }
            return nil
        }
    }

    private func isCoolingDown(_ peer: FastEdgePeer, for key: String) -> Bool {
        trips.withLock { trips in
            guard let trip = trips[key], trip.peer == peer else { return false }
            return now() < trip.until
        }
    }

    private func trip(_ peer: FastEdgePeer, for key: String) {
        trips.withLock { trips in
            let last = trips[key].flatMap { $0.peer == peer ? $0 : nil }
            // Several Servers of a Host dial at once, and fail as one.
            if let last, now() < last.until { return }
            let cooldown = last.map { min($0.cooldown * 2, Self.longest) } ?? Self.shortest
            trips[key] = Trip(peer: peer, cooldown: cooldown, until: now().advanced(by: cooldown))
        }
    }
}

/// Auto-pairs this device's X25519 static public key with the Mac Host Helper
/// over an already-authenticated SSH connection (runs off the critical path).
enum FastEdgeAutoPairer {
    private struct WireDescriptor: Decodable {
        let port: UInt16
        let publicKey: String

        enum CodingKeys: String, CodingKey {
            case port
            case publicKey = "public_key"
        }
    }

    static func pairInBackground(
        over connection: any CmuxHostConnection,
        cacheKey: String,
        deviceKey: FastEdgeDeviceKeyStore = .shared,
        peerStore: FastEdgePeerStore = .shared
    ) {
        let pubBase64 = deviceKey.keyPair().publicKeyBytes.base64EncodedString()
        Task.detached(priority: .utility) {
            if let peer = try? await pair(over: connection, devicePublicKeyBase64: pubBase64) {
                peerStore.setPeer(peer, for: cacheKey)
                return
            }
            // If the Mac Host Helper is mid-upgrade (e.g. 0.5.33 -> 0.5.35),
            // retry once shortly after over the same live SSH connection so
            // fast-edge pairs without waiting for another SSH reconnect.
            try? await Task.sleep(for: .seconds(6))
            if let peer = try? await pair(over: connection, devicePublicKeyBase64: pubBase64) {
                peerStore.setPeer(peer, for: cacheKey)
            }
        }
    }

    static func pair(
        over connection: any CmuxHostConnection,
        devicePublicKeyBase64: String
    ) async throws -> FastEdgePeer? {
        let script = pairingScript(devicePublicKeyBase64: devicePublicKeyBase64)
        let result = try await connection.runCmuxProbe(Data(script.utf8))
        guard result.exitStatus == 0, !result.stdout.isEmpty else { return nil }
        guard let decoded = try? JSONDecoder().decode(WireDescriptor.self, from: result.stdout),
              let pub = Data(base64Encoded: decoded.publicKey),
              pub.count == 32,
              decoded.port > 0
        else {
            return nil
        }
        return FastEdgePeer(port: decoded.port, serverPublicKey: pub)
    }

    static func pairingScript(devicePublicKeyBase64: String) -> String {
        let quotedPub = "'" + devicePublicKeyBase64.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let py = """
            import json, os, sys, time
            pub = sys.argv[1]
            root = os.path.expanduser("~/Library/Application Support/kevin/host-helper")
            if not os.path.isdir(root):
                raise SystemExit(0)
            clients_path = os.path.join(root, "fast-edge-clients.json")
            try:
                with open(clients_path, "r", encoding="utf-8") as f:
                    data = json.load(f)
                clients = data.get("clients") if isinstance(data.get("clients"), list) else []
            except Exception:
                clients = []
            existing = {c.get("public_key") if isinstance(c, dict) else c for c in clients}
            if pub not in existing:
                clients.append({"public_key": pub, "added_at": int(time.time() * 1000)})
                tmp = clients_path + ".tmp." + str(os.getpid())
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                try:
                    os.write(fd, (json.dumps({"v": 1, "clients": clients}, indent=2) + "\\n").encode("utf-8"))
                finally:
                    os.close(fd)
                os.replace(tmp, clients_path)
            desc_path = os.path.join(root, "fast-edge.json")
            if not os.path.isfile(desc_path):
                raise SystemExit(0)
            with open(desc_path, "r", encoding="utf-8") as f:
                desc = json.load(f)
            sys.stdout.write(json.dumps(desc))
            """
        let quotedPy = "'" + py.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
            p=
            for c in '/opt/homebrew/bin/python3' '/usr/local/bin/python3'; do
            if [ -x "$c" ]; then p=$c; break; fi
            done
            if [ -z "$p" ] && /usr/bin/xcode-select -p >/dev/null 2>&1 && [ -x '/usr/bin/python3' ]; then
            p='/usr/bin/python3'
            fi
            [ -n "$p" ] || exit 0
            "$p" -I -c \(quotedPy) \(quotedPub)
            """
    }
}
