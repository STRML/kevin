import CryptoKit
import Foundation
import Security
import os

/// One Host's Notification Key plus what the service extension needs to name
/// that Host in a rewritten alert. The key id is derived, never stored
/// (`kid = SHA-256(key)[0..8]` base64url per the envelope contract), so a
/// record is selectable by the kid of an incoming envelope.
struct NotificationKeyRecord: Sendable, Equatable {
    let hostID: UUID
    /// The Host's display name at registration time, for alert copy.
    let hostName: String
    /// Raw 32-byte Notification Key.
    let key: Data

    var keyID: String {
        NotificationEnvelope.keyID(for: key)
    }
}

enum NotificationKeyStoreError: Error, Equatable {
    /// The record violates the v1 contract: the key is not 32 bytes or the
    /// Host name is blank.
    case invalidRecord
}

/// Where Notification Keys live: one record per registered Host, keyed by
/// host id, in the Keychain access group shared with the Notification
/// Service Extension — the extension must select a key by an envelope's kid
/// while the app is not running. Records that no longer parse are skipped,
/// never fatal: one corrupt entry must not take down every other Host's
/// notifications, and a Notification Key is cheaply re-registered (unlike
/// the Device Key, losing one locks nobody out).
struct NotificationKeyStore: Sendable {
    /// The app-group id doubling as the Keychain access group (iOS accepts
    /// app groups in `kSecAttrAccessGroup` without the team prefix), granted
    /// to the app and the service extension by their entitlements.
    static let sharedAccessGroup = AppIdentity.appGroup
    static let service = AppIdentity.qualified("notifications")

    private static let keyBytes = 32
    private static let mirrorLock = NSLock()

    private let secrets: any SecretStore
    // Only the main app's sole writer can retain records across lookups.
    private final class RecordCache: Sendable {
        struct State: Sendable {
            var records: [UUID: NotificationKeyRecord?] = [:]
            var generation: UInt64 = 0
        }

        let state = OSAllocatedUnfairLock(initialState: State())
        // Writers publish in backing-store order. Readers never acquire this lock.
        let writers = NSLock()
    }
    private let cache: RecordCache?
    /// Kept in sync on every mutation so the Live Activity widget can
    /// decrypt while the Keychain is unreachable in its locked rendering
    /// context (see `NotificationKeyMirror`). Nil disables mirroring.
    private let mirror: NotificationKeyMirror?

    init(
        secrets: any SecretStore = KeychainSecretStore(
            service: NotificationKeyStore.service,
            accessGroup: NotificationKeyStore.sharedAccessGroup),
        mirror: NotificationKeyMirror? = NotificationKeyMirror(),
        cachesRecords: Bool = false
    ) {
        self.secrets = secrets
        self.mirror = mirror
        self.cache = cachesRecords ? RecordCache() : nil
    }

    /// A fresh random Notification Key, generated on device per the contract.
    static func generateKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    func save(_ record: NotificationKeyRecord) throws {
        guard record.key.count == Self.keyBytes,
            !record.hostName.trimmingCharacters(in: .whitespaces).isEmpty
        else {
            throw NotificationKeyStoreError.invalidRecord
        }
        let stored = StoredRecord(
            v: 1, name: record.hostName, key: record.key.base64URLEncodedString())
        let data = try JSONEncoder().encode(stored)
        try mutate(record.hostID, to: record) {
            try secrets.write(data, account: record.hostID.uuidString)
        }
        refreshMirror()
    }

    /// Rewrites the app-group mirror from the current Keychain contents.
    /// Called after every mutation and once at app start, so installs whose
    /// keys predate the mirror gain one without re-registering.
    func refreshMirror() {
        guard let mirror else { return }
        Self.mirrorLock.withLock {
            guard let records = try? allRecords() else { return }
            mirror.write(records)
        }
    }

    func record(forHost hostID: UUID) throws -> NotificationKeyRecord? {
        guard let cache else { return try readRecord(hostID) }
        while true {
            let (cached, generation) = cache.state.withLock { ($0.records[hostID], $0.generation) }
            if let cached { return cached }
            let record = try readRecord(hostID)
            let current = cache.state.withLock { state in
                guard state.generation == generation else { return false }
                state.records.updateValue(record, forKey: hostID)
                return true
            }
            if current { return record }
        }
    }

    private func readRecord(_ hostID: UUID) throws -> NotificationKeyRecord? {
        let account = hostID.uuidString
        return try secrets.read(account: account).flatMap { Self.decode(account: account, data: $0) }
    }

    func allRecords() throws -> [NotificationKeyRecord] {
        try secrets.readAll().compactMap(Self.decode)
    }

    func removeRecord(forHost hostID: UUID) throws {
        try mutate(hostID, to: nil) {
            try secrets.removeSecret(account: hostID.uuidString)
        }
        refreshMirror()
    }

    private func mutate(_ hostID: UUID, to record: NotificationKeyRecord?, _ write: () throws -> Void) throws {
        guard let cache else { return try write() }
        try cache.writers.withLock {
            do {
                try write()
                cache.state.withLock { state in
                    state.generation &+= 1
                    state.records.updateValue(record, forKey: hostID)
                }
            } catch {
                cache.state.withLock { state in
                    state.generation &+= 1
                    state.records.removeValue(forKey: hostID)
                }
                throw error
            }
        }
    }

    private static func decode(account: String, data: Data) -> NotificationKeyRecord? {
        guard let hostID = UUID(uuidString: account),
            let stored = try? JSONDecoder().decode(StoredRecord.self, from: data),
            stored.v == 1,
            let key = Data(base64URLEncoded: stored.key), key.count == keyBytes,
            !stored.name.isEmpty
        else { return nil }
        return NotificationKeyRecord(hostID: hostID, hostName: stored.name, key: key)
    }

    /// Keychain item payload. Versioned like every persisted shape here so a
    /// future field change cannot be misread by an older extension binary.
    private struct StoredRecord: Codable {
        let v: Int
        let name: String
        let key: String
    }
}
