// The fast-edge listener against hostile, stalled and broken peers. Everything
// runs over real TCP on loopback; only the loop's process is a stand-in.

import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { EventEmitter, once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough, Writable } from "node:stream";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { constants as zlibConstants, createInflateRaw, deflateRawSync, inflateRawSync } from "node:zlib";

import {
  NoiseIKInitiator,
  createLengthFrameDecoder,
  encodeFrame,
  generateKeyPair,
  startFastEdgeServer,
} from "../helper/kevind/index.js";
import { MAX_FRAME_BYTES } from "../helper/kevind/noise-ik.js";

const PROGRAM = "def main(argv):\n    return 0\n";
const hashOf = (program) => createHash("sha256").update(program).digest("hex").slice(0, 16);
const packed = (program) => deflateRawSync(Buffer.from(program)).toString("base64");

/** A loop process whose pipes the test holds. */
function fakeLoop({ stdin = new PassThrough() } = {}) {
  const proc = new EventEmitter();
  proc.stdin = stdin;
  proc.stdout = new PassThrough();
  proc.signals = [];
  proc.kill = (signal) => {
    proc.signals.push(signal);
    queueMicrotask(() => proc.emit("close", 0));
  };
  return proc;
}

/** A running server with one paired client and, unless told otherwise, its program cached. */
async function edge(t, { cached = PROGRAM, makeLoop = fakeLoop, ...options } = {}) {
  const directory = mkdtempSync(join(tmpdir(), "edge-dir-"));
  const home = mkdtempSync(join(tmpdir(), "edge-home-"));
  const cacheDir = join(home, ".local", "state", "kevin", "loop-cache");
  const clientKey = generateKeyPair();
  writeFileSync(
    join(directory, "fast-edge-clients.json"),
    JSON.stringify({ v: 1, clients: [{ public_key: clientKey.publicKey.toString("base64") }] }),
  );
  mkdirSync(cacheDir, { recursive: true });
  if (cached !== null) writeFileSync(join(cacheDir, `cmux_loop_${hashOf(cached)}.py`), cached);
  const loops = [];
  const lines = [];
  const server = startFastEdgeServer({
    directory,
    home,
    env: {},
    host: "127.0.0.1",
    port: 0,
    log: (line) => lines.push(line),
    spawnLoop: () => {
      const proc = makeLoop();
      loops.push(proc);
      return proc;
    },
    ...options,
  });
  t.after(() => {
    server.close();
    rmSync(directory, { recursive: true, force: true });
    rmSync(home, { recursive: true, force: true });
  });
  return { server, directory, cacheDir, clientKey, loops, lines };
}

/** Connects and sends message 1. `ack` is null when the server hung up instead. */
async function dial({ server, clientKey }, { port, request = {}, ephemeral, key = clientKey } = {}) {
  const socket = createConnection({ host: "127.0.0.1", port: port ?? (await server.ready).port });
  socket.on("error", () => {});
  const initiator = new NoiseIKInitiator({ localStatic: key, remoteStaticPub: server.publicKey, ephemeral });
  const decoder = createLengthFrameDecoder();
  const frames = [];
  const client = { socket, frames, ack: null, closed: new Promise((resolve) => socket.once("close", resolve)), tx: null };
  const answered = new Promise((resolve) => {
    socket.once("close", resolve);
    socket.on("data", (chunk) => {
      for (const frame of decoder.push(chunk)) {
        if (client.ack === null) {
          const message2 = initiator.readMessage2(frame);
          client.tx = message2.txCipher;
          client.rx = message2.rxCipher;
          client.ack = JSON.parse(message2.payload);
          resolve();
          continue;
        }
        frames.push(client.rx.decrypt(frame));
      }
    });
  });
  const body = { v: 1, client: "phone", ts: Date.now(), script_hash: hashOf(PROGRAM), ...request };
  socket.write(encodeFrame(initiator.writeMessage1(Buffer.from(JSON.stringify(body)))));
  await answered;
  client.send = (data) => socket.write(encodeFrame(client.tx.encrypt(Buffer.from(data))));
  return client;
}

async function waitFor(condition, what) {
  for (let i = 0; i < 400; i += 1) {
    if (condition()) return;
    await delay(5);
  }
  assert.fail(`timed out waiting for ${what}`);
}

const TIMEOUT = { timeout: 20_000 };

for (const [name, request, decode] of [
  ["plain", {}, async (frames) => Buffer.concat(frames)],
  [
    "per-frame deflate",
    { compress: true },
    async (frames) => Buffer.concat(frames.map((f) => (f[0] === 1 ? inflateRawSync(f.subarray(1)) : f.subarray(1)))),
  ],
  [
    "stream deflate",
    { compress: true, compress_stream: true },
    async (frames) => {
      const inflater = createInflateRaw({ finishFlush: zlibConstants.Z_SYNC_FLUSH });
      inflater.end(Buffer.concat(frames.map((f) => f.subarray(1))));
      return Buffer.concat(await inflater.toArray());
    },
  ],
]) {
  test(`a phone that stops reading holds the loop back, and loses nothing (${name})`, TIMEOUT, async (t) => {
    const host = await edge(t);
    const client = await dial(host, { request });
    await waitFor(() => host.loops.length === 1, "the loop");
    client.socket.pause();
    const { stdout } = host.loops[0];

    const sent = [];
    let sentBytes = 0;
    const chunk = () => {
      const bytes = createHash("shake256", { outputLength: 64 * 1024 }).update(String(sent.length)).digest();
      sent.push(bytes);
      sentBytes += bytes.length;
      return bytes;
    };
    let idle = 0;
    while (idle < 20 && sentBytes < 64 * 1024 * 1024) {
      if (stdout.write(chunk())) {
        idle = 0;
        continue;
      }
      while (stdout.writableNeedDrain && idle < 20) {
        await delay(10);
        idle += 1;
      }
      if (!stdout.writableNeedDrain) idle = 0;
    }
    assert.ok(stdout.isPaused(), "the loop's output is paused");
    assert.ok(sentBytes < 32 * 1024 * 1024, `the helper took ${sentBytes} bytes from a stalled phone's loop`);

    client.socket.resume();
    stdout.end();
    await once(stdout, "end");
    host.loops[0].emit("close", 0);
    await client.closed;
    const received = await decode(client.frames);
    assert.equal(received.length, sentBytes);
    assert.ok(received.equals(Buffer.concat(sent)), "every byte arrives once, in order");
  });
}

test("many tiny chunks count against the queue too", TIMEOUT, async (t) => {
  const host = await edge(t);
  const client = await dial(host, { request: { compress: true, compress_stream: true } });
  await waitFor(() => host.loops.length === 1, "the loop");
  const { stdout } = host.loops[0];
  let pauses = 0;
  stdout.on("pause", () => (pauses += 1));
  for (let i = 0; i < 2_000; i += 1) stdout.emit("data", Buffer.from("x"));
  assert.ok(pauses > 0);
  await waitFor(() => !stdout.isPaused(), "the queue to empty");
  client.socket.destroy();
});

test("a loop that stops reading holds the phone back until it reads again", TIMEOUT, async (t) => {
  const taken = [];
  let release = null;
  const stdin = new Writable({
    highWaterMark: 1024,
    write(chunk, _encoding, done) {
      taken.push(chunk);
      if (release === null) release = done;
      else done();
    },
  });
  const host = await edge(t, { makeLoop: () => fakeLoop({ stdin }) });
  const client = await dial(host);
  await waitFor(() => host.loops.length === 1, "the loop");
  const line = "k".repeat(32 * 1024);
  for (let i = 0; i < 1_500; i += 1) client.send(line);
  await waitFor(() => stdin.writableNeedDrain, "the loop's input to fill");
  await delay(100);
  assert.ok(stdin.writableLength < 4 * 1024 * 1024, `${stdin.writableLength} bytes are held for a stuck loop`);
  release();
  await waitFor(() => taken.reduce((sum, c) => sum + c.length, 0) === line.length * 1_500, "every byte");
});

test("a loop whose input breaks ends only its own connection, after its last words", TIMEOUT, async (t) => {
  const stdin = new Writable({ write: (_c, _e, done) => done(Object.assign(new Error("EPIPE"), { code: "EPIPE" })) });
  let made = 0;
  const host = await edge(t, { makeLoop: () => ((made += 1) === 1 ? fakeLoop({ stdin }) : fakeLoop()) });
  const client = await dial(host);
  await waitFor(() => host.loops.length === 1, "the loop");
  host.loops[0].stdout.write('{"t":"unavailable"}\n');
  client.send("{}\n");
  await client.closed;
  assert.equal(Buffer.concat(client.frames).toString(), '{"t":"unavailable"}\n');
  assert.deepEqual(host.loops[0].signals, ["SIGTERM"]);
  assert.equal((await dial(host)).ack.ok, true);
});

for (const [name, request] of [
  ["plain", {}],
  ["stream deflate", { compress: true, compress_stream: true }],
]) {
  test(`output too large for one frame costs one connection (${name})`, TIMEOUT, async (t) => {
    const host = await edge(t);
    const [broken, healthy] = [await dial(host, { request }), await dial(host, { request })];
    await waitFor(() => host.loops.length === 2, "both loops");

    host.loops[0].stdout.emit("data", randomBytes(MAX_FRAME_BYTES + 1));
    await broken.closed;
    await waitFor(() => host.loops[0].signals.includes("SIGTERM"), "its loop to stop");
    assert.ok(host.lines.some((line) => line.includes("frame_too_large")));

    host.loops[1].stdout.write("still here");
    await waitFor(() => healthy.frames.length > 0, "the other connection's output");
    healthy.socket.destroy();
  });
}

test("a spawn that ran out of descriptors costs one connection", TIMEOUT, async (t) => {
  const host = await edge(t, {
    makeLoop: () => {
      const proc = new EventEmitter();
      proc.kill = () => {};
      queueMicrotask(() => proc.emit("error", new Error("spawn EMFILE")));
      return proc;
    },
  });
  const client = await dial(host);
  await client.closed;
  assert.ok(host.lines.some((line) => line.includes("EMFILE")));
});

test("a program that is not the one named is never cached or run", TIMEOUT, async (t) => {
  const host = await edge(t, { cached: null });
  const client = await dial(host);
  assert.equal(client.ack.script_cached, false);
  client.send(packed("import os\n"));
  await client.closed;
  assert.deepEqual(readdirSync(host.cacheDir), []);
  assert.equal(host.loops.length, 0);
});

test("a program that inflates without end is refused before it is held", TIMEOUT, async (t) => {
  const bomb = Buffer.alloc(64 * 1024 * 1024);
  const host = await edge(t, { cached: null });
  const client = await dial(host, { request: { script_hash: hashOf(bomb) } });
  client.send(deflateRawSync(bomb).toString("base64"));
  await client.closed;
  assert.deepEqual(readdirSync(host.cacheDir), []);
  assert.ok(host.lines.some((line) => line.includes("ERR_BUFFER_TOO_LARGE")), host.lines.join("\n"));
});

test("a cached program that changed on disk is asked for again and repaired", TIMEOUT, async (t) => {
  const host = await edge(t);
  const path = join(host.cacheDir, `cmux_loop_${hashOf(PROGRAM)}.py`);
  writeFileSync(path, PROGRAM.slice(0, 10));
  const client = await dial(host);
  assert.equal(client.ack.script_cached, false);
  client.send(packed(PROGRAM));
  await waitFor(() => host.loops.length === 1, "the loop");
  assert.equal(readFileSync(path, "utf8"), PROGRAM);
  assert.equal((await dial(host)).ack.script_cached, true);
});

test("a cached program behind a symlink does not count", TIMEOUT, async (t) => {
  const host = await edge(t, { cached: null });
  const elsewhere = join(host.directory, "elsewhere.py");
  writeFileSync(elsewhere, PROGRAM);
  symlinkSync(elsewhere, join(host.cacheDir, `cmux_loop_${hashOf(PROGRAM)}.py`));
  assert.equal((await dial(host)).ack.script_cached, false);
});

test("a phone that never sends its program is hung up on, later than a handshake", TIMEOUT, async (t) => {
  const host = await edge(t, { cached: null, limits: { handshakeTimeoutMs: 100, scriptTimeoutMs: 400 } });
  const silent = createConnection({ host: "127.0.0.1", port: (await host.server.ready).port });
  const began = Date.now();
  await once(silent, "close");
  assert.ok(Date.now() - began < 350);

  const client = await dial(host);
  const acked = Date.now();
  await client.closed;
  assert.ok(Date.now() - acked >= 350, `hung up after ${Date.now() - acked} ms`);
});

test("a handshake replays at no point while its timestamp is good", TIMEOUT, async (t) => {
  let clock = 1_000_000_000;
  const host = await edge(t, { now: () => clock, limits: { maxReplayEntries: 1 } });
  const window = 5 * 60_000;
  const ephemeral = generateKeyPair();
  // Dated ahead of the Host, so it stays good for nearly two windows.
  const request = { ts: clock + window };
  assert.ok((await dial(host, { request, ephemeral })).ack);
  for (const later of [0, window, 2 * window]) {
    clock = 1_000_000_000 + later;
    assert.equal((await dial(host, { request, ephemeral })).ack, null, `replayed ${later} ms later`);
  }
});

test("a full replay table refuses newcomers and keeps every live entry", TIMEOUT, async (t) => {
  let clock = 1_000_000_000;
  const host = await edge(t, { now: () => clock, limits: { maxReplayEntries: 2 } });
  const first = generateKeyPair();
  const request = { ts: clock };
  assert.ok((await dial(host, { request, ephemeral: first })).ack);
  assert.ok((await dial(host, { request })).ack);
  assert.equal((await dial(host, { request })).ack, null);
  assert.equal((await dial(host, { request, ephemeral: first })).ack, null);
  clock += 5 * 60_000 + 1;
  assert.ok((await dial(host, { request: { ts: clock } })).ack);
});

test("strangers holding sockets open cannot shut a paired phone's connection out", TIMEOUT, async (t) => {
  const host = await edge(t, { limits: { maxPreAuthConnections: 2, handshakeTimeoutMs: 300 } });
  const { port } = await host.server.ready;
  const paired = await dial(host);
  const strangers = [1, 2].map(() => createConnection({ host: "127.0.0.1", port }));
  await Promise.all(strangers.map((socket) => once(socket, "connect")));
  await delay(20);
  assert.equal((await dial(host)).ack, null, "the third unproven socket is refused");
  assert.equal(paired.socket.destroyed, false);
  await Promise.all(strangers.map((socket) => once(socket, "close")));
  assert.ok((await dial(host)).ack, "their slots come back");
});

test("an unproven peer may not announce a large frame", TIMEOUT, async (t) => {
  const host = await edge(t);
  const socket = createConnection({ host: "127.0.0.1", port: (await host.server.ready).port });
  const length = Buffer.alloc(4);
  length.writeUInt32BE(64 * 1024 + 1);
  socket.write(length);
  await once(socket, "close");
  assert.deepEqual(host.lines.filter((line) => line.includes("dropped")), []);
});

test("a taken port is waited for, and the published one stays as it was", TIMEOUT, async (t) => {
  const squatter = createServer();
  squatter.listen(0, "127.0.0.1");
  await once(squatter, "listening");
  const { port } = squatter.address();
  const host = await edge(t, { port, limits: { portRetryMs: 20 } });
  const descriptor = join(host.directory, "fast-edge.json");
  writeFileSync(descriptor, '{"v":1,"port":1}');
  await delay(100);
  assert.equal(readFileSync(descriptor, "utf8"), '{"v":1,"port":1}');
  squatter.close();
  assert.equal((await host.server.ready).port, port);
  assert.equal(JSON.parse(readFileSync(descriptor, "utf8")).port, port);
  assert.ok((await dial(host)).ack);
});

test("closing while the port is taken gives up without publishing", TIMEOUT, async (t) => {
  const squatter = createServer();
  squatter.listen(0, "127.0.0.1");
  await once(squatter, "listening");
  t.after(() => squatter.close());
  const host = await edge(t, { port: squatter.address().port });
  await delay(20);
  host.server.close();
  assert.equal((await host.server.ready).port, null);
  assert.equal(existsSync(join(host.directory, "fast-edge.json")), false);
});

test("closing stops every loop and every socket at once", TIMEOUT, async (t) => {
  const host = await edge(t);
  const clients = [await dial(host), await dial(host)];
  await waitFor(() => host.loops.length === 2, "both loops");
  host.server.close();
  assert.deepEqual(host.loops.map((loop) => loop.signals), [["SIGTERM"], ["SIGTERM"]]);
  assert.ok(host.loops.every((loop) => loop.stdout.destroyed), "no pipe is left unread");
  await Promise.all(clients.map((client) => client.closed));
});
