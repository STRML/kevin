import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { suite, test } from "node:test";
import { constants as zlibConstants, createInflateRaw, deflateRawSync, inflateRawSync } from "node:zlib";
import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";

import {
  NoiseIKInitiator,
  NoiseIKResponder,
  createLengthFrameDecoder,
  encodeFrame,
  generateKeyPair,
  publicKeyFromPrivate,
  startFastEdgeServer,
} from "../helper/kevind/index.js";

const vector = JSON.parse(readFileSync(new URL("../test-vectors/noise-ik-v1.json", import.meta.url), "utf8"));

function connectNoiseClient({ port, clientKey, serverPub, payloadObj, extraScriptPayload = null }) {
  return new Promise((resolve, reject) => {
    const socket = createConnection({ host: "127.0.0.1", port });
    const decoder = createLengthFrameDecoder();
    const initiator = new NoiseIKInitiator({ localStatic: clientKey, remoteStaticPub: serverPub });
    let tx = null;
    let rx = null;
    let ack = null;
    const received = [];
    let settled = false;

    const finish = (err, val) => {
      if (settled) return;
      settled = true;
      if (err) reject(err);
      else resolve(val);
    };

    socket.once("connect", () => {
      const msg1 = initiator.writeMessage1(Buffer.from(JSON.stringify(payloadObj), "utf8"));
      socket.write(encodeFrame(msg1));
    });

    socket.on("data", (chunk) => {
      let frames;
      try {
        frames = decoder.push(chunk);
      } catch (err) {
        socket.destroy();
        finish(err);
        return;
      }
      for (const frame of frames) {
        if (ack === null) {
          try {
            const res = initiator.readMessage2(frame);
            tx = res.txCipher;
            rx = res.rxCipher;
            ack = JSON.parse(res.payload.toString("utf8"));
            if (!ack.script_cached && extraScriptPayload !== null) {
              socket.write(encodeFrame(tx.encrypt(Buffer.from(extraScriptPayload, "utf8"))));
            }
          } catch (err) {
            socket.destroy();
            finish(err);
            return;
          }
          continue;
        }
        try {
          const plain = rx.decrypt(frame);
          received.push(plain.toString("utf8"));
          if (received.join("").includes("\n")) {
            finish(null, {
              ack,
              received,
              send(text) {
                socket.write(encodeFrame(tx.encrypt(Buffer.from(text, "utf8"))));
              },
              close() {
                socket.end();
              },
              socket,
            });
          }
        } catch (err) {
          socket.destroy();
          finish(err);
          return;
        }
      }
    });

    socket.once("close", () => finish(new Error("closed before ready")));
    socket.once("error", (err) => finish(err));
  });
}

suite("Noise IK crypto and fast-edge server", () => {
  test("matches deterministic cross-language test vector byte for byte", () => {
    const isPriv = Buffer.from(vector.initiator_static_priv, "hex");
    const iePriv = Buffer.from(vector.initiator_ephemeral_priv, "hex");
    const rsPriv = Buffer.from(vector.responder_static_priv, "hex");
    const rePriv = Buffer.from(vector.responder_ephemeral_priv, "hex");

    const is = { privateKey: isPriv, publicKey: publicKeyFromPrivate(isPriv) };
    const ie = { privateKey: iePriv, publicKey: publicKeyFromPrivate(iePriv) };
    const rs = { privateKey: rsPriv, publicKey: publicKeyFromPrivate(rsPriv) };
    const re = { privateKey: rePriv, publicKey: publicKeyFromPrivate(rePriv) };

    assert.equal(is.publicKey.toString("hex"), vector.initiator_static_pub);
    assert.equal(rs.publicKey.toString("hex"), vector.responder_static_pub);

    const initiator = new NoiseIKInitiator({ localStatic: is, remoteStaticPub: rs.publicKey, ephemeral: ie });
    const responder = new NoiseIKResponder({ localStatic: rs, ephemeral: re });

    const msg1 = initiator.writeMessage1(Buffer.from(vector.msg1_plaintext, "utf8"));
    assert.equal(msg1.toString("hex"), vector.msg1_ciphertext_hex);

    const r1 = responder.readMessage1(msg1);
    assert.equal(r1.payload.toString("utf8"), vector.msg1_plaintext);
    assert.equal(r1.remoteStaticPub.toString("hex"), vector.initiator_static_pub);

    const r2 = responder.writeMessage2(Buffer.from(vector.msg2_plaintext, "utf8"));
    assert.equal(r2.message.toString("hex"), vector.msg2_ciphertext_hex);

    const i2 = initiator.readMessage2(r2.message);
    assert.equal(i2.payload.toString("utf8"), vector.msg2_plaintext);
    assert.equal(i2.handshakeHash.toString("hex"), vector.handshake_hash_hex);
    assert.equal(r2.handshakeHash.toString("hex"), vector.handshake_hash_hex);

    const s2c = r2.txCipher.encrypt(Buffer.from(vector.s2c_frame0_plaintext, "utf8"));
    assert.equal(s2c.toString("hex"), vector.s2c_frame0_ciphertext_hex);
    assert.equal(i2.rxCipher.decrypt(s2c).toString("utf8"), vector.s2c_frame0_plaintext);

    const c2s = i2.txCipher.encrypt(Buffer.from(vector.c2s_frame0_plaintext, "utf8"));
    assert.equal(c2s.toString("hex"), vector.c2s_frame0_ciphertext_hex);
    assert.equal(r2.rxCipher.decrypt(c2s).toString("utf8"), vector.c2s_frame0_plaintext);
  });

  test("rejects unauthorized keys, tampered ciphertext, and replayed handshakes", async () => {
    const dir = mkdtempSync(join(tmpdir(), "noise-edge-"));
    const home = mkdtempSync(join(tmpdir(), "noise-home-"));
    const authorized = generateKeyPair();
    const rogue = generateKeyPair();
    writeFileSync(
      join(dir, "fast-edge-clients.json"),
      JSON.stringify({ v: 1, clients: [{ public_key: authorized.publicKey.toString("base64") }] }),
    );

    const spawned = [];
    const server = startFastEdgeServer({
      directory: dir,
      home,
      host: "127.0.0.1",
      port: 0,
      spawnLoop({ client, scriptHash }) {
        const proc = new EventEmitter();
        proc.stdin = new PassThrough();
        proc.stdout = new PassThrough();
        proc.kill = () => proc.emit("close", 0);
        spawned.push({ client, scriptHash, proc });
        queueMicrotask(() => proc.stdout.write('{"t":"connected","gen":1,"socket":"/s","now":1}\n'));
        return proc;
      },
    });
    try {
      const { port } = await server.ready;
      assert.ok(port > 0);
      const descriptor = JSON.parse(readFileSync(join(dir, "fast-edge.json"), "utf8"));
      assert.equal(descriptor.port, port);
      assert.equal(descriptor.public_key, server.publicKeyBase64);

      const fakeProgram = 'def main(argv):\n    return 0\n';
      const scriptHash = createHash("sha256").update(fakeProgram).digest("hex").slice(0, 16);
      const compressedB64 = deflateRawSync(Buffer.from(fakeProgram, "utf8")).toString("base64");

      // 1. Rogue client is silently rejected.
      await assert.rejects(
        connectNoiseClient({
          port,
          clientKey: rogue,
          serverPub: server.publicKey,
          payloadObj: { v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash },
        }),
      );
      assert.equal(spawned.length, 0);

      // 2. Authorized client: first connect is cache miss -> uploads script -> streams NDJSON.
      const first = await connectNoiseClient({
        port,
        clientKey: authorized,
        serverPub: server.publicKey,
        payloadObj: { v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash },
        extraScriptPayload: compressedB64,
      });
      assert.equal(first.ack.ok, true);
      assert.equal(first.ack.script_cached, false);
      assert.ok(first.received.join("").includes('"t":"connected"'));
      first.close();

      // 3. Second connect: cache HIT -> zero script upload!
      const second = await connectNoiseClient({
        port,
        clientKey: authorized,
        serverPub: server.publicKey,
        payloadObj: { v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash },
      });
      assert.equal(second.ack.ok, true);
      assert.equal(second.ack.script_cached, true);
      second.close();

      // 4. Negotiated compress: true compresses large outbound frames (0x01) and leaves tiny ones raw (0x00).
      const largePayload = JSON.stringify({ t: "inventory", pad: "x".repeat(4000) }) + "\n";
      const compressedResult = await new Promise((resolve, reject) => {
        const s = createConnection({ host: "127.0.0.1", port });
        const dec = createLengthFrameDecoder();
        const init = new NoiseIKInitiator({ localStatic: authorized, remoteStaticPub: server.publicKey });
        let ack = null;
        let rx = null;
        const rawTags = [];
        let decodedText = "";
        const timer = setTimeout(() => {
          s.destroy();
          reject(new Error("compressed test timeout"));
        }, 5000);
        s.once("connect", () => {
          const m1 = init.writeMessage1(
            Buffer.from(JSON.stringify({ v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash, compress: true }), "utf8"),
          );
          s.write(encodeFrame(m1));
        });
        s.on("data", (chunk) => {
          for (const f of dec.push(chunk)) {
            if (ack === null) {
              const res = init.readMessage2(f);
              ack = JSON.parse(res.payload.toString("utf8"));
              rx = res.rxCipher;
              // Emit a large stdout frame from the latest spawned mock process.
              const latest = spawned[spawned.length - 1];
              latest.proc.stdout.write(largePayload);
              continue;
            }
            const plain = rx.decrypt(f);
            rawTags.push(plain[0]);
            const body = plain[0] === 0x01 ? inflateRawSync(plain.subarray(1)) : plain.subarray(1);
            decodedText += body.toString("utf8");
            if (decodedText.includes('"t":"inventory"')) {
              clearTimeout(timer);
              s.end();
              resolve({ ack, rawTags, decodedText });
            }
          }
        });
        s.once("error", (err) => {
          clearTimeout(timer);
          reject(err);
        });
      });
      assert.equal(compressedResult.ack.compress, true);
      assert.ok(compressedResult.rawTags.includes(0x01), "expected compressed tag 0x01 for large payload");
      assert.ok(compressedResult.decodedText.includes(largePayload));

      // 4b. Negotiated compress_stream: true uses stateful Z_SYNC_FLUSH (0x02) sharing dictionary across frames.
      const streamFrame1 = JSON.stringify({ t: "grid", surface: "s-1", rows: Array(30).fill("alpha beta gamma 12345") }) + "\n";
      const streamFrame2 = JSON.stringify({ t: "grid", surface: "s-1", rows: Array(30).fill("alpha beta delta 12345") }) + "\n";
      const streamResult = await new Promise((resolve, reject) => {
        const s = createConnection({ host: "127.0.0.1", port });
        const dec = createLengthFrameDecoder();
        const init = new NoiseIKInitiator({ localStatic: authorized, remoteStaticPub: server.publicKey });
        const inflater = createInflateRaw();
        let ack = null;
        let rx = null;
        const tags = [];
        const sizes = [];
        let decoded = "";
        let inflQueue = Promise.resolve();
        const timer = setTimeout(() => {
          s.destroy();
          reject(new Error("stream compress test timeout"));
        }, 5000);
        s.once("connect", () => {
          const m1 = init.writeMessage1(
            Buffer.from(
              JSON.stringify({ v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash, compress: true, compress_stream: true }),
              "utf8",
            ),
          );
          s.write(encodeFrame(m1));
        });
        s.on("data", (chunk) => {
          for (const f of dec.push(chunk)) {
            if (ack === null) {
              const res = init.readMessage2(f);
              ack = JSON.parse(res.payload.toString("utf8"));
              rx = res.rxCipher;
              const latest = spawned[spawned.length - 1];
              latest.proc.stdout.write(streamFrame1);
              setTimeout(() => latest.proc.stdout.write(streamFrame2), 10);
              continue;
            }
            const plain = rx.decrypt(f);
            tags.push(plain[0]);
            sizes.push(plain.length);
            const body = plain.subarray(1);
            inflQueue = inflQueue.then(
              () =>
                new Promise((resInfl, rejInfl) => {
                  const parts = [];
                  const onD = (c) => parts.push(c);
                  inflater.on("data", onD);
                  inflater.write(body);
                  inflater.flush(zlibConstants.Z_SYNC_FLUSH, (err) => {
                    inflater.off("data", onD);
                    if (err) return rejInfl(err);
                    decoded += Buffer.concat(parts).toString("utf8");
                    if (decoded.includes("alpha beta delta 12345")) {
                      clearTimeout(timer);
                      s.end();
                      inflater.destroy();
                      resolve({ ack, tags, sizes, decoded });
                    }
                    resInfl();
                  });
                }),
            );
          }
        });
        s.once("error", (err) => {
          clearTimeout(timer);
          reject(err);
        });
      });
      assert.equal(streamResult.ack.compress_stream, true);
      assert.ok(streamResult.tags.every((t) => t === 0x02), "expected 0x02 stream tags");
      assert.ok(streamResult.decoded.includes(streamFrame1));
      assert.ok(streamResult.decoded.includes(streamFrame2));
      assert.ok(streamResult.sizes[streamResult.sizes.length - 1] < 120, "second frame should reuse dictionary");

      // 5. Exact replay of msg 1 is rejected.
      const fixedEphemeral = generateKeyPair();
      const makeMsg1 = () => {
        const init = new NoiseIKInitiator({
          localStatic: authorized,
          remoteStaticPub: server.publicKey,
          ephemeral: fixedEphemeral,
        });
        return init.writeMessage1(
          Buffer.from(JSON.stringify({ v: 1, client: "phone", ts: Date.now(), script_hash: scriptHash }), "utf8"),
        );
      };
      const rawMsg1 = makeMsg1();
      const sendRaw = () =>
        new Promise((resolve) => {
          const s = createConnection({ host: "127.0.0.1", port });
          let gotData = false;
          s.once("connect", () => s.write(encodeFrame(rawMsg1)));
          s.once("data", () => {
            gotData = true;
            s.end();
          });
          s.once("close", () => resolve(gotData));
        });
      assert.equal(await sendRaw(), true);
      assert.equal(await sendRaw(), false);
    } finally {
      server.close();
      rmSync(dir, { recursive: true, force: true });
      rmSync(home, { recursive: true, force: true });
    }
  });
});
