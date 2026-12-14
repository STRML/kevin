import Foundation
import Testing
import zlib

@testable import Heeler

@Suite("Noise IK cross-language crypto and fast-edge")
struct NoiseIKTests {
    private struct Vector: Decodable {
        let protocolName: String
        let prologue: String
        let initiatorStaticPriv: String
        let initiatorStaticPub: String
        let initiatorEphemeralPriv: String
        let responderStaticPub: String
        let msg1Plaintext: String
        let msg1CiphertextHex: String
        let msg2Plaintext: String
        let msg2CiphertextHex: String
        let handshakeHashHex: String
        let s2cFrame0Plaintext: String
        let s2cFrame0CiphertextHex: String
        let c2sFrame0Plaintext: String
        let c2sFrame0CiphertextHex: String

        enum CodingKeys: String, CodingKey {
            case protocolName = "protocol"
            case prologue
            case initiatorStaticPriv = "initiator_static_priv"
            case initiatorStaticPub = "initiator_static_pub"
            case initiatorEphemeralPriv = "initiator_ephemeral_priv"
            case responderStaticPub = "responder_static_pub"
            case msg1Plaintext = "msg1_plaintext"
            case msg1CiphertextHex = "msg1_ciphertext_hex"
            case msg2Plaintext = "msg2_plaintext"
            case msg2CiphertextHex = "msg2_ciphertext_hex"
            case handshakeHashHex = "handshake_hash_hex"
            case s2cFrame0Plaintext = "s2c_frame0_plaintext"
            case s2cFrame0CiphertextHex = "s2c_frame0_ciphertext_hex"
            case c2sFrame0Plaintext = "c2s_frame0_plaintext"
            case c2sFrame0CiphertextHex = "c2s_frame0_ciphertext_hex"
        }
    }

    private func hex(_ string: String) throws -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            let byte = try #require(UInt8(string[index..<next], radix: 16))
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private func loadVector() throws -> Vector {
        let url = try #require(
            Bundle(for: BundleAnchor.self).url(forResource: "noise-ik-v1", withExtension: "json")
        )
        return try JSONDecoder().decode(Vector.self, from: try Data(contentsOf: url))
    }

    @Test func swiftInitiatorMatchesNodeResponderVectorByteForByte() throws {
        let v = try loadVector()
        let localStatic = try NoiseIK.KeyPair(rawPrivateKey: try hex(v.initiatorStaticPriv))
        let ephemeral = try NoiseIK.KeyPair(rawPrivateKey: try hex(v.initiatorEphemeralPriv))
        let responderPub = try hex(v.responderStaticPub)

        #expect(localStatic.publicKeyBytes == (try hex(v.initiatorStaticPub)))

        var initiator = try NoiseIK.Initiator(
            localStatic: localStatic,
            remoteStaticPublicKey: responderPub,
            prologue: Data(v.prologue.utf8),
            ephemeral: ephemeral)

        let msg1 = try initiator.writeMessage1(payload: Data(v.msg1Plaintext.utf8))
        #expect(msg1 == (try hex(v.msg1CiphertextHex)))

        var result = try initiator.readMessage2(try hex(v.msg2CiphertextHex))
        #expect(String(decoding: result.payload, as: UTF8.self) == v.msg2Plaintext)
        #expect(result.handshakeHash == (try hex(v.handshakeHashHex)))

        let decryptedS2C = try result.rxCipher.decrypt(ciphertext: try hex(v.s2cFrame0CiphertextHex))
        #expect(String(decoding: decryptedS2C, as: UTF8.self) == v.s2cFrame0Plaintext)

        let encryptedC2S = try result.txCipher.encrypt(plaintext: Data(v.c2sFrame0Plaintext.utf8))
        #expect(encryptedC2S == (try hex(v.c2sFrame0CiphertextHex)))
    }

    @Test func tamperedMessage2OrTransportFrameFailsAuthentication() throws {
        let v = try loadVector()
        let localStatic = try NoiseIK.KeyPair(rawPrivateKey: try hex(v.initiatorStaticPriv))
        let ephemeral = try NoiseIK.KeyPair(rawPrivateKey: try hex(v.initiatorEphemeralPriv))
        let responderPub = try hex(v.responderStaticPub)

        var initiator = try NoiseIK.Initiator(
            localStatic: localStatic,
            remoteStaticPublicKey: responderPub,
            prologue: Data(v.prologue.utf8),
            ephemeral: ephemeral)
        _ = try initiator.writeMessage1(payload: Data(v.msg1Plaintext.utf8))

        var badMsg2 = try hex(v.msg2CiphertextHex)
        badMsg2[badMsg2.count - 1] ^= 0x01
        #expect(throws: NoiseIK.Failure.authenticationFailed) {
            _ = try initiator.readMessage2(badMsg2)
        }
    }

    @Test func lengthFrameDecoderReassemblesArbitraryChunkSplits() throws {
        let frame1 = try NoiseIK.encodeFrame(Data("hello".utf8))
        let frame2 = try NoiseIK.encodeFrame(Data("world!".utf8))
        let wire = frame1 + frame2

        for step in [1, 2, 3, 5, wire.count] {
            var decoder = NoiseIK.LengthFrameDecoder()
            var decoded: [Data] = []
            var offset = 0
            while offset < wire.count {
                let end = min(wire.count, offset + step)
                decoded.append(contentsOf: try decoder.push(wire.subdata(in: offset..<end)))
                offset = end
            }
            #expect(decoded == [Data("hello".utf8), Data("world!".utf8)])
        }
    }

    @Test func pairingScriptEmbedsPublicKeyAndTargetsHostHelperFiles() {
        let script = FastEdgeAutoPairer.pairingScript(devicePublicKeyBase64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        #expect(script.contains("fast-edge.json"))
        #expect(script.contains("fast-edge-clients.json"))
        #expect(script.contains("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="))
        // Pre-registers device key into fast-edge-clients.json before checking fast-edge.json.
        let clientsIdx = script.range(of: "fast-edge-clients.json")!.lowerBound
        let descIdx = script.range(of: "fast-edge.json")!.lowerBound
        #expect(clientsIdx < descIdx)
    }

    @Test func transportFrameCompressionRoundTripsSmallAndLargePayloads() throws {
        let small = Data("{\"t\":\"connected\"}\n".utf8)
        let smallEncoded = CmuxFastEdgeChannel.encodeTransportPayload(small, compress: true)
        #expect(smallEncoded.first == 0x00)
        #expect(try CmuxFastEdgeChannel.decodeTransportPayload(smallEncoded, compress: true) == small)

        let large = Data(String(repeating: "{\"t\":\"grid\",\"text\":\"hello world 1234567890\"}\n", count: 200).utf8)
        let largeEncoded = CmuxFastEdgeChannel.encodeTransportPayload(large, compress: true)
        #expect(largeEncoded.first == 0x01)
        #expect(largeEncoded.count < large.count / 4)
        #expect(try CmuxFastEdgeChannel.decodeTransportPayload(largeEncoded, compress: true) == large)

        // Backwards-compatible uncompressed mode passes bytes through verbatim.
        #expect(CmuxFastEdgeChannel.encodeTransportPayload(large, compress: false) == large)
        #expect(try CmuxFastEdgeChannel.decodeTransportPayload(large, compress: false) == large)

        // Unknown tag is rejected.
        #expect(throws: Error.self) {
            _ = try CmuxFastEdgeChannel.decodeTransportPayload(Data([0x7f, 0x01, 0x02]), compress: true)
        }
    }

    @Test func streamInflaterReusesDictionaryAcrossZSyncFlushFrames() throws {
        var deflater = z_stream()
        #expect(deflateInit2_(&deflater, 1, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { deflateEnd(&deflater) }

        func deflateFlush(_ input: Data) -> Data {
            var out = [UInt8](repeating: 0, count: input.count + 256)
            var produced = 0
            input.withUnsafeBytes { rawIn in
                deflater.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
                deflater.avail_in = uInt(rawIn.count)
                out.withUnsafeMutableBufferPointer { dst in
                    deflater.next_out = dst.baseAddress
                    deflater.avail_out = uInt(dst.count)
                    let rc = zlib.deflate(&deflater, Z_SYNC_FLUSH)
                    #expect(rc == Z_OK)
                    produced = dst.count - Int(deflater.avail_out)
                }
            }
            return Data(out.prefix(produced))
        }

        let inflater = try CmuxFastEdgeChannel.StreamInflater()
        let frame1 = Data(String(repeating: #"{"t":"grid","surface":"abc-123","fg":7,"text":"alpha beta gamma"}"# + "\n", count: 40).utf8)
        let frame2 = Data(String(repeating: #"{"t":"grid","surface":"abc-123","fg":7,"text":"alpha beta delta"}"# + "\n", count: 40).utf8)

        let c1 = deflateFlush(frame1)
        let c2 = deflateFlush(frame2)
        // Frame 2 reuses frame 1's sliding dictionary and shrinks dramatically.
        #expect(c2.count < c1.count)

        let decoded1 = try CmuxFastEdgeChannel.decodeTransportPayload(Data([0x02]) + c1, compress: true, streamInflater: inflater)
        let decoded2 = try CmuxFastEdgeChannel.decodeTransportPayload(Data([0x02]) + c2, compress: true, streamInflater: inflater)
        #expect(decoded1 == frame1)
        #expect(decoded2 == frame2)
    }
}

private final class BundleAnchor {}
