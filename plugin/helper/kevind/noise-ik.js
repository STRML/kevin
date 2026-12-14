// Noise Protocol Framework (Rev 34): Noise_IK_25519_ChaChaPoly_SHA256
// Zero external dependencies; uses Node's built-in node:crypto (OpenSSL).
// Wire-compatible with Sources/Heeler/Transport/FastEdge/NoiseIK.swift (CryptoKit).

import { createCipheriv, createDecipheriv, createHmac, createPrivateKey, createPublicKey, createHash, diffieHellman, generateKeyPairSync, timingSafeEqual } from "node:crypto";

export const NOISE_PROTOCOL_NAME = Buffer.from("Noise_IK_25519_ChaChaPoly_SHA256", "ascii");
export const DEFAULT_PROLOGUE = Buffer.from("kevin-fast-edge-v1", "ascii");
export const MAX_FRAME_BYTES = 16 * 1024 * 1024;

// RFC 8410 DER prefixes for raw 32-byte X25519 keys.
const X25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b656e04220420", "hex");
const X25519_SPKI_PREFIX = Buffer.from("302a300506032b656e032100", "hex");

const MAX_NONCE = 0xfffffffffffffffen;

export class NoiseError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

export function generateKeyPair() {
  const { publicKey, privateKey } = generateKeyPairSync("x25519");
  const privDer = privateKey.export({ type: "pkcs8", format: "der" });
  const pubDer = publicKey.export({ type: "spki", format: "der" });
  return {
    privateKey: Buffer.from(privDer.subarray(privDer.length - 32)),
    publicKey: Buffer.from(pubDer.subarray(pubDer.length - 32)),
  };
}

export function publicKeyFromPrivate(rawPrivateKey) {
  if (!Buffer.isBuffer(rawPrivateKey) || rawPrivateKey.length !== 32) {
    throw new NoiseError("invalid_key", "X25519 private key must be 32 bytes");
  }
  const privObj = createPrivateKey({ key: Buffer.concat([X25519_PKCS8_PREFIX, rawPrivateKey]), format: "der", type: "pkcs8" });
  const pubDer = createPublicKey(privObj).export({ type: "spki", format: "der" });
  return Buffer.from(pubDer.subarray(pubDer.length - 32));
}

function dh(rawPrivateKey, rawPublicKey) {
  if (rawPrivateKey.length !== 32 || rawPublicKey.length !== 32) {
    throw new NoiseError("invalid_key", "X25519 keys must be 32 bytes");
  }
  const privObj = createPrivateKey({ key: Buffer.concat([X25519_PKCS8_PREFIX, rawPrivateKey]), format: "der", type: "pkcs8" });
  const pubObj = createPublicKey({ key: Buffer.concat([X25519_SPKI_PREFIX, rawPublicKey]), format: "der", type: "spki" });
  const shared = diffieHellman({ privateKey: privObj, publicKey: pubObj });
  // Reject all-zero shared secret (low-order point).
  let nonZero = 0;
  for (let i = 0; i < shared.length; i += 1) nonZero |= shared[i];
  if (nonZero === 0) throw new NoiseError("invalid_dh", "X25519 shared secret is all zero");
  return shared;
}

function sha256(a, b = null) {
  const h = createHash("sha256");
  h.update(a);
  if (b !== null) h.update(b);
  return h.digest();
}

function hmacSha256(key, data) {
  return createHmac("sha256", key).update(data).digest();
}

function hkdf2(chainingKey, inputKeyMaterial) {
  const tempKey = hmacSha256(chainingKey, inputKeyMaterial);
  const output1 = hmacSha256(tempKey, Buffer.from([0x01]));
  const output2 = hmacSha256(tempKey, Buffer.concat([output1, Buffer.from([0x02])]));
  return [output1, output2];
}

function nonceBuffer(counter) {
  if (counter > MAX_NONCE) throw new NoiseError("nonce_overflow", "Noise cipher nonce exhausted");
  const buf = Buffer.alloc(12);
  buf.writeBigUInt64LE(counter, 4);
  return buf;
}

export class CipherState {
  #key = null;
  #n = 0n;

  constructor(key = null) {
    this.#key = key ? Buffer.from(key) : null;
  }

  get hasKey() {
    return this.#key !== null;
  }

  initializeKey(key) {
    this.#key = Buffer.from(key);
    this.#n = 0n;
  }

  encryptWithAd(ad, plaintext) {
    if (this.#key === null) return Buffer.from(plaintext);
    const nonce = nonceBuffer(this.#n);
    this.#n += 1n;
    const cipher = createCipheriv("chacha20-poly1305", this.#key, nonce, { authTagLength: 16 });
    if (ad.length > 0) cipher.setAAD(ad);
    const body = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const tag = cipher.getAuthTag();
    return Buffer.concat([body, tag]);
  }

  decryptWithAd(ad, ciphertext) {
    if (this.#key === null) return Buffer.from(ciphertext);
    if (ciphertext.length < 16) throw new NoiseError("decrypt_failed", "ciphertext shorter than auth tag");
    const nonce = nonceBuffer(this.#n);
    const body = ciphertext.subarray(0, ciphertext.length - 16);
    const tag = ciphertext.subarray(ciphertext.length - 16);
    const decipher = createDecipheriv("chacha20-poly1305", this.#key, nonce, { authTagLength: 16 });
    if (ad.length > 0) decipher.setAAD(ad);
    decipher.setAuthTag(tag);
    try {
      const plain = Buffer.concat([decipher.update(body), decipher.final()]);
      this.#n += 1n;
      return plain;
    } catch {
      throw new NoiseError("decrypt_failed", "AEAD authentication failed");
    }
  }

  encrypt(plaintext) {
    return this.encryptWithAd(Buffer.alloc(0), plaintext);
  }

  decrypt(ciphertext) {
    return this.decryptWithAd(Buffer.alloc(0), ciphertext);
  }
}

class SymmetricState {
  #cipher = new CipherState();
  #ck;
  #h;

  constructor(protocolName = NOISE_PROTOCOL_NAME) {
    if (protocolName.length <= 32) {
      this.#h = Buffer.alloc(32);
      protocolName.copy(this.#h);
    } else {
      this.#h = sha256(protocolName);
    }
    this.#ck = Buffer.from(this.#h);
  }

  get handshakeHash() {
    return Buffer.from(this.#h);
  }

  mixHash(data) {
    this.#h = sha256(this.#h, data);
  }

  mixKey(ikm) {
    const [ck, tempK] = hkdf2(this.#ck, ikm);
    this.#ck = ck;
    this.#cipher.initializeKey(tempK);
  }

  encryptAndHash(plaintext) {
    const ct = this.#cipher.encryptWithAd(this.#h, plaintext);
    this.mixHash(ct);
    return ct;
  }

  decryptAndHash(ciphertext) {
    const pt = this.#cipher.decryptWithAd(this.#h, ciphertext);
    this.mixHash(ciphertext);
    return pt;
  }

  split() {
    const [k1, k2] = hkdf2(this.#ck, Buffer.alloc(0));
    return [new CipherState(k1), new CipherState(k2)];
  }
}

export class NoiseIKInitiator {
  #s;
  #rs;
  #e = null;
  #state;
  #step = 0;

  constructor({ localStatic, remoteStaticPub, prologue = DEFAULT_PROLOGUE, ephemeral = null }) {
    this.#s = localStatic;
    this.#rs = Buffer.from(remoteStaticPub);
    this.#e = ephemeral;
    this.#state = new SymmetricState();
    this.#state.mixHash(prologue);
    this.#state.mixHash(this.#rs);
  }

  writeMessage1(payload = Buffer.alloc(0)) {
    if (this.#step !== 0) throw new NoiseError("invalid_state", "message 1 already written");
    this.#e = this.#e ?? generateKeyPair();
    this.#state.mixHash(this.#e.publicKey);
    this.#state.mixKey(dh(this.#e.privateKey, this.#rs));
    const encS = this.#state.encryptAndHash(this.#s.publicKey);
    this.#state.mixKey(dh(this.#s.privateKey, this.#rs));
    const encPayload = this.#state.encryptAndHash(payload);
    this.#step = 1;
    return Buffer.concat([this.#e.publicKey, encS, encPayload]);
  }

  readMessage2(message) {
    if (this.#step !== 1) throw new NoiseError("invalid_state", "expected message 2 after message 1");
    if (message.length < 32 + 16) throw new NoiseError("invalid_frame", "message 2 too short");
    const rePub = message.subarray(0, 32);
    const encPayload = message.subarray(32);
    this.#state.mixHash(rePub);
    this.#state.mixKey(dh(this.#e.privateKey, rePub));
    this.#state.mixKey(dh(this.#s.privateKey, rePub));
    const payload = this.#state.decryptAndHash(encPayload);
    const [txCipher, rxCipher] = this.#state.split();
    this.#step = 2;
    return { payload, txCipher, rxCipher, handshakeHash: this.#state.handshakeHash };
  }
}

export class NoiseIKResponder {
  #s;
  #e;
  #re = null;
  #rs = null;
  #state;
  #step = 0;

  constructor({ localStatic, prologue = DEFAULT_PROLOGUE, ephemeral = null }) {
    this.#s = localStatic;
    this.#e = ephemeral;
    this.#state = new SymmetricState();
    this.#state.mixHash(prologue);
    this.#state.mixHash(this.#s.publicKey);
  }

  readMessage1(message, { isAuthorized = null } = {}) {
    if (this.#step !== 0) throw new NoiseError("invalid_state", "message 1 already read");
    // 32 (e) + 48 (enc_s) + 16 (min enc_payload tag) = 96 bytes minimum.
    if (message.length < 96) throw new NoiseError("invalid_frame", "message 1 too short");
    const rePub = Buffer.from(message.subarray(0, 32));
    const encS = message.subarray(32, 80);
    const encPayload = message.subarray(80);
    this.#state.mixHash(rePub);
    this.#state.mixKey(dh(this.#s.privateKey, rePub));
    const rsPub = this.#state.decryptAndHash(encS);
    if (isAuthorized && !isAuthorized(rsPub)) {
      throw new NoiseError("unauthorized", "unknown client static key");
    }
    this.#state.mixKey(dh(this.#s.privateKey, rsPub));
    const payload = this.#state.decryptAndHash(encPayload);
    this.#re = rePub;
    this.#rs = rsPub;
    this.#step = 1;
    return { ephemeralPub: rePub, remoteStaticPub: rsPub, payload };
  }

  writeMessage2(payload = Buffer.alloc(0)) {
    if (this.#step !== 1) throw new NoiseError("invalid_state", "expected message 1 before message 2");
    const e = this.#e ?? generateKeyPair();
    this.#state.mixHash(e.publicKey);
    this.#state.mixKey(dh(e.privateKey, this.#re));
    this.#state.mixKey(dh(e.privateKey, this.#rs));
    const encPayload = this.#state.encryptAndHash(payload);
    const [rxCipher, txCipher] = this.#state.split();
    this.#step = 2;
    return {
      message: Buffer.concat([e.publicKey, encPayload]),
      txCipher,
      rxCipher,
      handshakeHash: this.#state.handshakeHash,
    };
  }
}

export function encodeFrame(body) {
  const buf = Buffer.isBuffer(body) ? body : Buffer.from(body);
  if (buf.length > MAX_FRAME_BYTES) throw new NoiseError("frame_too_large", `frame ${buf.length} exceeds limit`);
  const out = Buffer.allocUnsafe(4 + buf.length);
  out.writeUInt32BE(buf.length, 0);
  buf.copy(out, 4);
  return out;
}

export function createLengthFrameDecoder(maxBytes = MAX_FRAME_BYTES) {
  let buffer = Buffer.alloc(0);
  return {
    push(chunk) {
      buffer = buffer.length === 0 ? Buffer.from(chunk) : Buffer.concat([buffer, chunk]);
      const frames = [];
      let offset = 0;
      while (buffer.length - offset >= 4) {
        const len = buffer.readUInt32BE(offset);
        if (len > maxBytes) throw new NoiseError("frame_too_large", `frame ${len} exceeds limit ${maxBytes}`);
        if (buffer.length - offset < 4 + len) break;
        frames.push(Buffer.from(buffer.subarray(offset + 4, offset + 4 + len)));
        offset += 4 + len;
      }
      if (offset > 0) buffer = buffer.subarray(offset);
      return frames;
    },
  };
}

export function constantTimeKeyEquals(a, b) {
  if (!Buffer.isBuffer(a) || !Buffer.isBuffer(b) || a.length !== b.length) return false;
  return timingSafeEqual(a, b);
}
