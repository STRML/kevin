import CryptoKit
import Foundation

/// Noise Protocol Framework (Rev 34): `Noise_IK_25519_ChaChaPoly_SHA256`.
/// Wire-compatible with `plugin/helper/kevind/noise-ik.js` (Node `node:crypto`).
enum NoiseIK {
    static let protocolName = Data("Noise_IK_25519_ChaChaPoly_SHA256".utf8)
    static let defaultPrologue = Data("kevin-fast-edge-v1".utf8)
    static let maxFrameBytes = 16 * 1024 * 1024

    enum Failure: Error, Equatable, Sendable {
        case invalidKey
        case invalidState
        case invalidFrame
        case authenticationFailed
        case nonceOverflow
        case frameTooLarge
    }

    struct KeyPair: Sendable {
        let privateKey: Curve25519.KeyAgreement.PrivateKey

        var privateKeyBytes: Data { privateKey.rawRepresentation }
        var publicKeyBytes: Data { privateKey.publicKey.rawRepresentation }

        init() {
            privateKey = Curve25519.KeyAgreement.PrivateKey()
        }

        init(rawPrivateKey: Data) throws {
            guard rawPrivateKey.count == 32 else { throw Failure.invalidKey }
            do {
                privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivateKey)
            } catch {
                throw Failure.invalidKey
            }
        }
    }

    struct CipherState: Sendable {
        private var key: SymmetricKey?
        private var nonceCounter: UInt64 = 0

        init(keyBytes: Data? = nil) {
            if let keyBytes {
                key = SymmetricKey(data: keyBytes)
            }
        }

        mutating func initializeKey(_ keyBytes: Data) {
            key = SymmetricKey(data: keyBytes)
            nonceCounter = 0
        }

        mutating func encrypt(plaintext: Data, ad: Data = Data()) throws -> Data {
            guard let key else { return plaintext }
            let nonce = try makeNonce(nonceCounter)
            nonceCounter += 1
            let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: ad)
            var out = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        }

        mutating func decrypt(ciphertext: Data, ad: Data = Data()) throws -> Data {
            guard let key else { return ciphertext }
            guard ciphertext.count >= 16 else { throw Failure.authenticationFailed }
            let nonce = try makeNonce(nonceCounter)
            let splitIndex = ciphertext.index(ciphertext.endIndex, offsetBy: -16)
            let body = ciphertext[..<splitIndex]
            let tag = ciphertext[splitIndex...]
            do {
                let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body, tag: tag)
                let plain = try ChaChaPoly.open(box, using: key, authenticating: ad)
                nonceCounter += 1
                return plain
            } catch {
                throw Failure.authenticationFailed
            }
        }

        private func makeNonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
            guard counter < UInt64.max else { throw Failure.nonceOverflow }
            var bytes = Data(repeating: 0, count: 12)
            var le = counter.littleEndian
            withUnsafeBytes(of: &le) { src in
                bytes.replaceSubrange(4..<12, with: src)
            }
            do {
                return try ChaChaPoly.Nonce(data: bytes)
            } catch {
                throw Failure.invalidFrame
            }
        }
    }

    struct SymmetricState: Sendable {
        private var cipher = CipherState()
        private var ck: Data
        private var h: Data

        init(protocolName: Data = NoiseIK.protocolName) {
            if protocolName.count <= 32 {
                var padded = Data(repeating: 0, count: 32)
                padded.replaceSubrange(0..<protocolName.count, with: protocolName)
                h = padded
            } else {
                h = Data(SHA256.hash(data: protocolName))
            }
            ck = h
        }

        var handshakeHash: Data { h }

        mutating func mixHash(_ data: Data) {
            var hasher = SHA256()
            hasher.update(data: h)
            hasher.update(data: data)
            h = Data(hasher.finalize())
        }

        mutating func mixKey(_ ikm: Data) {
            let (nextCK, tempK) = Self.hkdf2(chainingKey: ck, inputKeyMaterial: ikm)
            ck = nextCK
            cipher.initializeKey(tempK)
        }

        mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
            let ct = try cipher.encrypt(plaintext: plaintext, ad: h)
            mixHash(ct)
            return ct
        }

        mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
            let pt = try cipher.decrypt(ciphertext: ciphertext, ad: h)
            mixHash(ciphertext)
            return pt
        }

        func split() -> (CipherState, CipherState) {
            let (k1, k2) = Self.hkdf2(chainingKey: ck, inputKeyMaterial: Data())
            return (CipherState(keyBytes: k1), CipherState(keyBytes: k2))
        }

        private static func hmacSHA256(key: Data, data: Data) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
        }

        private static func hkdf2(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
            let tempKey = hmacSHA256(key: chainingKey, data: inputKeyMaterial)
            let out1 = hmacSHA256(key: tempKey, data: Data([0x01]))
            var in2 = Data(capacity: out1.count + 1)
            in2.append(out1)
            in2.append(0x02)
            let out2 = hmacSHA256(key: tempKey, data: in2)
            return (out1, out2)
        }
    }

    struct HandshakeResult: Sendable {
        let payload: Data
        var txCipher: CipherState
        var rxCipher: CipherState
        let handshakeHash: Data
    }

    struct Initiator: Sendable {
        private let localStatic: KeyPair
        private let remoteStaticPub: Curve25519.KeyAgreement.PublicKey
        private var ephemeral: KeyPair?
        private var state: SymmetricState
        private var step = 0

        init(
            localStatic: KeyPair,
            remoteStaticPublicKey: Data,
            prologue: Data = NoiseIK.defaultPrologue,
            ephemeral: KeyPair? = nil
        ) throws {
            guard remoteStaticPublicKey.count == 32 else { throw Failure.invalidKey }
            do {
                self.remoteStaticPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStaticPublicKey)
            } catch {
                throw Failure.invalidKey
            }
            self.localStatic = localStatic
            self.ephemeral = ephemeral
            var state = SymmetricState()
            state.mixHash(prologue)
            state.mixHash(remoteStaticPublicKey)
            self.state = state
        }

        mutating func writeMessage1(payload: Data = Data()) throws -> Data {
            guard step == 0 else { throw Failure.invalidState }
            let e = ephemeral ?? KeyPair()
            ephemeral = e
            state.mixHash(e.publicKeyBytes)
            state.mixKey(try NoiseIK.dh(privateKey: e.privateKey, publicKey: remoteStaticPub))
            let encS = try state.encryptAndHash(localStatic.publicKeyBytes)
            state.mixKey(try NoiseIK.dh(privateKey: localStatic.privateKey, publicKey: remoteStaticPub))
            let encPayload = try state.encryptAndHash(payload)
            step = 1
            var out = Data(capacity: 32 + encS.count + encPayload.count)
            out.append(e.publicKeyBytes)
            out.append(encS)
            out.append(encPayload)
            return out
        }

        mutating func readMessage2(_ message: Data) throws -> HandshakeResult {
            guard step == 1, let e = ephemeral else { throw Failure.invalidState }
            guard message.count >= 32 + 16 else { throw Failure.invalidFrame }
            let reBytes = Data(message.prefix(32))
            let encPayload = Data(message.dropFirst(32))
            let rePub: Curve25519.KeyAgreement.PublicKey
            do {
                rePub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: reBytes)
            } catch {
                throw Failure.invalidKey
            }
            state.mixHash(reBytes)
            state.mixKey(try NoiseIK.dh(privateKey: e.privateKey, publicKey: rePub))
            state.mixKey(try NoiseIK.dh(privateKey: localStatic.privateKey, publicKey: rePub))
            let payload = try state.decryptAndHash(encPayload)
            let (txCipher, rxCipher) = state.split()
            step = 2
            return HandshakeResult(
                payload: payload,
                txCipher: txCipher,
                rxCipher: rxCipher,
                handshakeHash: state.handshakeHash)
        }
    }

    static func encodeFrame(_ body: Data) throws -> Data {
        guard body.count <= maxFrameBytes else { throw Failure.frameTooLarge }
        var len = UInt32(body.count).bigEndian
        var out = Data(capacity: 4 + body.count)
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }

    struct LengthFrameDecoder: Sendable {
        private var buffer = Data()
        private let maxBytes: Int

        init(maxBytes: Int = NoiseIK.maxFrameBytes) {
            self.maxBytes = maxBytes
        }

        mutating func push(_ chunk: Data) throws -> [Data] {
            if !chunk.isEmpty { buffer.append(chunk) }
            var frames: [Data] = []
            var offset = buffer.startIndex
            while buffer.distance(from: offset, to: buffer.endIndex) >= 4 {
                let len =
                    (Int(buffer[offset]) << 24)
                    | (Int(buffer[buffer.index(offset, offsetBy: 1)]) << 16)
                    | (Int(buffer[buffer.index(offset, offsetBy: 2)]) << 8)
                    | Int(buffer[buffer.index(offset, offsetBy: 3)])
                guard len <= maxBytes else { throw Failure.frameTooLarge }
                guard buffer.distance(from: offset, to: buffer.endIndex) >= 4 + len else { break }
                let bodyStart = buffer.index(offset, offsetBy: 4)
                let bodyEnd = buffer.index(bodyStart, offsetBy: len)
                frames.append(Data(buffer[bodyStart..<bodyEnd]))
                offset = bodyEnd
            }
            if offset != buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<offset)
            }
            return frames
        }
    }

    private static func dh(
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        do {
            let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
            return shared.withUnsafeBytes { Data($0) }
        } catch {
            throw Failure.invalidKey
        }
    }
}
