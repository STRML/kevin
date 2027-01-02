// 2-RTT Noise IK (Noise_IK_25519_ChaChaPoly_SHA256) TCP fast-edge listener for
// cmux Hosts inside the Host Helper.
//
// Wire protocol:
//   1. Client -> Server: length-prefixed Noise IK msg 1 carrying encrypted JSON:
//      { v: 1, client: "<id>", ts: <unix_ms>, script_hash: "<16-hex>" }
//   2. Server verifies client static X25519 key against fast-edge-clients.json
//      (0600), enforces timestamp + ephemeral replay window, and replies with
//      length-prefixed Noise IK msg 2 carrying encrypted JSON:
//      { v: 1, ok: true, script_cached: <bool> }
//   3. If script_cached is false, client sends transport frame #0 with base64
//      raw-deflate of CmuxHostLoop.program; server checks it against script_hash
//      and writes loop-cache atomically.
//   4. All subsequent length-prefixed AEAD frames carry raw NDJSON bytes directly
//      to/from the cached CmuxHostLoop Python process.

import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  chmodSync,
  closeSync,
  constants as fsConstants,
  existsSync,
  fstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { constants as zlibConstants, createDeflateRaw, deflateRawSync, inflateRawSync } from "node:zlib";

import {
  NoiseError,
  NoiseIKResponder,
  constantTimeKeyEquals,
  createLengthFrameDecoder,
  encodeFrame,
  generateKeyPair,
} from "./noise-ik.js";

export const DEFAULT_FAST_EDGE_PORT = 48219;
const REPLAY_WINDOW_MS = 5 * 60_000;
const MAX_HANDSHAKE_BYTES = 64 * 1024;
const MAX_SCRIPT_PAYLOAD_BYTES = 512 * 1024;
const MAX_LOOP_PROGRAM_BYTES = 2 * 1024 * 1024;
const MAX_INFLATED_FRAME_BYTES = 4 * 1024 * 1024;
const MAX_QUEUED_BYTES = 256 * 1024;
const MAX_QUEUED_CHUNKS = 256;
const PORT_RETRY_MAX_MS = 30_000;
const DEFAULT_LIMITS = {
  handshakeTimeoutMs: 5_000,
  scriptTimeoutMs: 30_000,
  maxConnections: 128,
  maxPreAuthConnections: 32,
  maxReplayEntries: 4_096,
  portRetryMs: 250,
};
const COMPRESS_MIN_BYTES = 512;
const FRAME_TAG_RAW = Buffer.from([0x00]);
const FRAME_TAG_DEFLATE = Buffer.from([0x01]);
const FRAME_TAG_STREAM_DEFLATE = Buffer.from([0x02]);
const STANDBY_REFILL_DELAY_MS = 150;
const CLIENT_NAME_RE = /^[A-Za-z0-9-]+$/;
const SCRIPT_HASH_RE = /^[0-9a-f]{16}$/;

function encodeTransportPayload(data, compressEnabled) {
  if (!compressEnabled) return data;
  if (data.length >= COMPRESS_MIN_BYTES) {
    const deflated = deflateRawSync(data, { level: 1 });
    if (deflated.length + 1 < data.length) {
      return Buffer.concat([FRAME_TAG_DEFLATE, deflated]);
    }
  }
  return Buffer.concat([FRAME_TAG_RAW, data]);
}

function decodeTransportPayload(plain, compressEnabled) {
  if (!compressEnabled) return plain;
  if (plain.length === 0) throw new NoiseError("bad_frame", "empty transport frame");
  const tag = plain[0];
  const body = plain.subarray(1);
  if (tag === 0x00) return body;
  if (tag === 0x01) return inflateRawSync(body, { maxOutputLength: MAX_INFLATED_FRAME_BYTES });
  throw new NoiseError("bad_frame", "unknown transport frame tag");
}

const PYTHON_CANDIDATES = [
  "/opt/homebrew/bin/python3",
  "/usr/local/bin/python3",
  "/usr/bin/python3",
];

function atomicWritePrivate(filePath, contents) {
  const tmp = `${filePath}.tmp.${randomBytes(8).toString("hex")}`;
  try {
    writeFileSync(tmp, contents, { flag: "wx", mode: 0o600 });
    chmodSync(tmp, 0o600);
    renameSync(tmp, filePath);
  } catch (error) {
    if (error?.code !== "EEXIST") rmSync(tmp, { force: true });
    throw error;
  }
}

function atomicWriteJson(filePath, value) {
  atomicWritePrivate(filePath, JSON.stringify(value, null, 2) + "\n");
}

export function loadOrCreateEdgeKeyPair(directory) {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const keyPath = join(directory, "fast-edge-key.json");
  try {
    const raw = JSON.parse(readFileSync(keyPath, "utf8"));
    const priv = Buffer.from(raw.private_key, "base64");
    const pub = Buffer.from(raw.public_key, "base64");
    if (priv.length === 32 && pub.length === 32) {
      return { privateKey: priv, publicKey: pub };
    }
  } catch {
    // Generate fresh keypair below.
  }
  const pair = generateKeyPair();
  atomicWriteJson(keyPath, {
    v: 1,
    private_key: pair.privateKey.toString("base64"),
    public_key: pair.publicKey.toString("base64"),
  });
  return pair;
}

function createClientRegistry(directory) {
  const clientsPath = join(directory, "fast-edge-clients.json");
  let cachedMtimeMs = -1;
  let cachedKeys = [];

  function reloadIfNeeded() {
    try {
      const st = statSync(clientsPath);
      if (st.mtimeMs === cachedMtimeMs) return cachedKeys;
      const parsed = JSON.parse(readFileSync(clientsPath, "utf8"));
      const entries = Array.isArray(parsed?.clients) ? parsed.clients : [];
      const keys = [];
      for (const entry of entries) {
        const b64 = typeof entry === "string" ? entry : entry?.public_key;
        if (typeof b64 !== "string") continue;
        const buf = Buffer.from(b64, "base64");
        if (buf.length === 32) keys.push(buf);
      }
      cachedMtimeMs = st.mtimeMs;
      cachedKeys = keys;
      return keys;
    } catch {
      cachedMtimeMs = -1;
      cachedKeys = [];
      return cachedKeys;
    }
  }

  return {
    isAuthorized(remoteStaticPub) {
      const keys = reloadIfNeeded();
      for (const allowed of keys) {
        if (constantTimeKeyEquals(allowed, remoteStaticPub)) return true;
      }
      return false;
    },
  };
}

function findPython() {
  for (const candidate of PYTHON_CANDIDATES) {
    if (candidate === "/usr/bin/python3") {
      // Only run system python3 when Xcode CLT are installed.
      if (!existsSync("/Library/Developer/CommandLineTools/usr/bin/python3") && !existsSync("/Applications/Xcode.app")) {
        continue;
      }
    }
    try {
      const st = statSync(candidate);
      if (st.isFile() && (st.mode & 0o111) !== 0) return candidate;
    } catch {
      // Try next candidate.
    }
  }
  return null;
}

function loopCacheDirectory(home = homedir(), env = process.env) {
  const xdg = env.XDG_STATE_HOME;
  const stateRoot = typeof xdg === "string" && xdg.startsWith("/") ? xdg : join(home, ".local", "state");
  return join(stateRoot, "kevin", "loop-cache");
}

function loopProgramHash(program) {
  return createHash("sha256").update(program).digest("hex").slice(0, 16);
}

/** When the cached program was written, or null without a whole one. */
function cachedLoopTime(cacheDir, scriptHash) {
  let fd;
  try {
    fd = openSync(join(cacheDir, `cmux_loop_${scriptHash}.py`), fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW | fsConstants.O_NONBLOCK);
  } catch {
    return null;
  }
  try {
    const st = fstatSync(fd);
    if (!st.isFile() || st.size > MAX_LOOP_PROGRAM_BYTES || st.uid !== process.getuid?.()) return null;
    return loopProgramHash(readFileSync(fd)) === scriptHash ? st.mtimeMs : null;
  } catch {
    return null;
  } finally {
    closeSync(fd);
  }
}

function writeLoopCache(cacheDir, scriptHash, compressedBase64) {
  const program = inflateRawSync(Buffer.from(compressedBase64, "base64"), { maxOutputLength: MAX_LOOP_PROGRAM_BYTES });
  if (loopProgramHash(program) !== scriptHash) throw new NoiseError("script_mismatch", "program does not match script_hash");
  mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
  const current = `cmux_loop_${scriptHash}.py`;
  atomicWritePrivate(join(cacheDir, current), program);
  for (const name of readdirSync(cacheDir)) {
    if (!name.startsWith("cmux_loop_") || !name.endsWith(".py") || name === current) continue;
    rmSync(join(cacheDir, name), { force: true });
  }
}

function spawnCachedLoop({ pythonPath, cacheDir, scriptHash, client, env }) {
  const mod = `cmux_loop_${scriptHash}`;
  const runner = `import sys;sys.path.insert(0,sys.argv[1]);import ${mod} as m;raise SystemExit(m.main(sys.argv[2:]))`;
  return spawn(pythonPath, ["-I", "-u", "-c", runner, cacheDir, "loop", client], {
    stdio: ["pipe", "pipe", "ignore"],
    env,
  });
}

function spawnStandbyLoop({ pythonPath, cacheDir, scriptHash, env }) {
  const mod = `cmux_loop_${scriptHash}`;
  const runner = `import sys;sys.path.insert(0,sys.argv[1]);import ${mod} as m;line=sys.stdin.readline().strip();raise SystemExit(m.main(["loop",line]) if line else 0)`;
  return spawn(pythonPath, ["-I", "-u", "-c", runner, cacheDir], {
    stdio: ["pipe", "pipe", "ignore"],
    env,
  });
}

function findLatestCachedHash(cacheDir) {
  try {
    let best = null;
    let bestMtime = -1;
    for (const name of readdirSync(cacheDir)) {
      const m = /^cmux_loop_([0-9a-f]{16})\.py$/.exec(name);
      if (!m) continue;
      const mtime = cachedLoopTime(cacheDir, m[1]);
      if (mtime !== null && mtime > bestMtime) {
        bestMtime = mtime;
        best = m[1];
      }
    }
    return best;
  } catch {
    return null;
  }
}

function listenTcp(server, port, host) {
  return new Promise((resolve, reject) => {
    const onError = (err) => {
      server.off("listening", onListening);
      reject(err);
    };
    const onListening = () => {
      server.off("error", onError);
      resolve(server.address());
    };
    server.once("error", onError);
    server.once("listening", onListening);
    server.listen(port, host);
  });
}

export function startFastEdgeServer({
  directory,
  home = homedir(),
  env = process.env,
  host = process.env.KEVIN_FAST_EDGE_HOST || "0.0.0.0",
  port = process.env.KEVIN_FAST_EDGE_PORT ? Number(process.env.KEVIN_FAST_EDGE_PORT) : DEFAULT_FAST_EDGE_PORT,
  spawnLoop = spawnCachedLoop,
  now = Date.now,
  log = () => {},
  limits: limitOverrides = {},
} = {}) {
  const limits = { ...DEFAULT_LIMITS, ...limitOverrides };
  const keyPair = loadOrCreateEdgeKeyPair(directory);
  const clients = createClientRegistry(directory);
  const cacheDir = loopCacheDirectory(home, env);
  const seenEphemerals = new Map();
  const stopping = new AbortController();
  const connections = new Set();
  let preAuthCount = 0;
  let boundPort = null;
  const useStandby = spawnLoop === spawnCachedLoop;
  let standby = null; // { scriptHash, child }
  let standbyTimer = null;

  function dropStandby() {
    if (standbyTimer !== null) {
      clearTimeout(standbyTimer);
      standbyTimer = null;
    }
    if (standby !== null) {
      const proc = standby.child;
      standby = null;
      try {
        proc.stdin?.end();
      } catch {
        // Ignore.
      }
      try {
        proc.kill("SIGTERM");
      } catch {
        // Ignore.
      }
    }
  }

  function warmStandby(targetHash) {
    if (!useStandby || stopping.signal.aborted) return;
    if (standby !== null && standby.scriptHash === targetHash && standby.child.exitCode === null && !standby.child.killed) {
      return;
    }
    const py = findPython();
    if (!py || cachedLoopTime(cacheDir, targetHash) === null) return;
    dropStandby();
    const proc = spawnStandbyLoop({ pythonPath: py, cacheDir, scriptHash: targetHash, env });
    const entry = { scriptHash: targetHash, child: proc };
    standby = entry;
    const forget = () => {
      if (standby === entry) standby = null;
    };
    proc.on("exit", forget);
    proc.on("error", forget);
    proc.stdin?.on("error", forget);
  }

  function scheduleStandbyRefill(targetHash) {
    if (!useStandby || stopping.signal.aborted) return;
    if (standbyTimer !== null) clearTimeout(standbyTimer);
    standbyTimer = setTimeout(() => {
      standbyTimer = null;
      warmStandby(targetHash);
    }, STANDBY_REFILL_DELAY_MS);
    standbyTimer.unref?.();
  }

  function claimOrSpawnLoop({ pythonPath: py, scriptHash: hash, client }) {
    if (useStandby && standby !== null && standby.scriptHash === hash) {
      const proc = standby.child;
      standby = null;
      if (proc.exitCode === null && !proc.killed && proc.stdin && !proc.stdin.destroyed) {
        proc.stdin.write(`${client}\n`);
        scheduleStandbyRefill(hash);
        return proc;
      }
    }
    const proc = spawnLoop({ pythonPath: py, cacheDir, scriptHash: hash, client, env });
    scheduleStandbyRefill(hash);
    return proc;
  }

  function checkAndRecordReplay(ephemeralPub, timestampMs) {
    const current = now();
    if (typeof timestampMs !== "number" || !Number.isFinite(timestampMs) || Math.abs(current - timestampMs) > REPLAY_WINDOW_MS) {
      return false;
    }
    const key = ephemeralPub.toString("hex");
    if (seenEphemerals.has(key)) return false;
    if (seenEphemerals.size >= limits.maxReplayEntries) {
      for (const [k, expiry] of seenEphemerals) {
        if (expiry < current) seenEphemerals.delete(k);
      }
      if (seenEphemerals.size >= limits.maxReplayEntries) return false;
    }
    // The timestamp check above refuses this handshake from then on.
    seenEphemerals.set(key, timestampMs + REPLAY_WINDOW_MS);
    return true;
  }

  function handleConnection(socket) {
    if (preAuthCount >= limits.maxPreAuthConnections) {
      socket.destroy();
      return;
    }
    socket.setNoDelay(true);
    socket.setKeepAlive(true, 10_000);

    let decoder = createLengthFrameDecoder(MAX_HANDSHAKE_BYTES);
    const responder = new NoiseIKResponder({ localStatic: keyPair });
    let stage = "handshake"; // handshake | need_script | streaming
    let txCipher = null;
    let rxCipher = null;
    let child = null;
    let clientName = null;
    let scriptHash = null;
    let compressEnabled = false;
    let streamDeflater = null;
    let deflated = [];
    let outbound = [];
    let outboundBytes = 0;
    let encoding = false;
    let endWhenSent = false;
    let deadline = armDeadline(limits.handshakeTimeoutMs);
    let holdsPreAuthSlot = true;
    preAuthCount += 1;
    connections.add(drop);

    function armDeadline(ms) {
      return setTimeout(() => socket.destroy(), ms).unref();
    }

    function releasePreAuthSlot() {
      if (holdsPreAuthSlot) preAuthCount -= 1;
      holdsPreAuthSlot = false;
    }

    function drop() {
      clearTimeout(deadline);
      releasePreAuthSlot();
      connections.delete(drop);
      outbound = [];
      streamDeflater?.destroy();
      socket.destroy();
      if (child === null) return;
      const proc = child;
      child = null;
      proc.stdin?.end();
      // Unread output would keep the process's pipe, and its exit, open.
      proc.stdout?.destroy();
      proc.kill("SIGTERM");
    }

    /** What goes wrong with one connection ends that connection. */
    function guarded(body) {
      try {
        body();
      } catch (error) {
        if (stage !== "handshake") log(`fast-edge connection dropped: ${error?.code ?? error}`);
        socket.destroy();
      }
    }

    function encode(data, done) {
      if (streamDeflater === null) {
        done(encodeTransportPayload(data, compressEnabled));
        return;
      }
      streamDeflater.write(data, () => {
        const payload = Buffer.concat([FRAME_TAG_STREAM_DEFLATE, ...deflated]);
        deflated = [];
        done(payload);
      });
    }

    // One frame at a time, and only while the socket takes more: the rest waits
    // here up to the limits, and past them in the loop's own pipe.
    function pump() {
      if (encoding || socket.destroyed || socket.writableNeedDrain) return;
      if (outbound.length === 0) {
        if (endWhenSent) socket.end();
        else child?.stdout?.resume();
        return;
      }
      guarded(() => {
        const data = Buffer.concat(outbound);
        outbound = [];
        outboundBytes = 0;
        encoding = true;
        encode(data, (payload) => {
          encoding = false;
          if (socket.destroyed) return;
          guarded(() => socket.write(encodeFrame(txCipher.encrypt(payload))));
          pump();
        });
      });
    }

    function send(data) {
      if (socket.destroyed) return;
      outbound.push(data);
      outboundBytes += data.length;
      if (outboundBytes >= MAX_QUEUED_BYTES || outbound.length >= MAX_QUEUED_CHUNKS) child?.stdout?.pause();
      pump();
    }

    function endAfterSending() {
      endWhenSent = true;
      pump();
    }

    function launchLoop() {
      clearTimeout(deadline);
      stage = "streaming";
      const pythonPath = findPython();
      if (pythonPath === null) {
        send(Buffer.from('{"t":"unavailable","reason":"python_missing"}\n', "utf8"));
        endAfterSending();
        return;
      }
      const proc = claimOrSpawnLoop({ pythonPath, scriptHash, client: clientName });
      child = proc;
      proc.on("error", (error) => {
        log(`fast-edge loop failed: ${error?.message ?? error}`);
        socket.destroy();
      });
      // A spawn that ran out of descriptors has no pipes; its error follows.
      if (!proc.stdin || !proc.stdout) return;
      proc.stdout.on("data", send);
      proc.stdin.on("drain", () => socket.resume());
      // The loop stopped reading. What it already wrote still reaches the client.
      proc.stdin.on("error", () => {
        socket.resume();
        proc.kill("SIGTERM");
      });
      proc.on("close", () => {
        child = null;
        endAfterSending();
      });
    }

    function receiveHandshake(frame) {
      const msg1 = responder.readMessage1(frame, { isAuthorized: (pub) => clients.isAuthorized(pub) });
      const req = JSON.parse(msg1.payload.toString("utf8"));
      if (
        req?.v !== 1 ||
        typeof req.client !== "string" ||
        !CLIENT_NAME_RE.test(req.client) ||
        typeof req.script_hash !== "string" ||
        !SCRIPT_HASH_RE.test(req.script_hash) ||
        !checkAndRecordReplay(msg1.ephemeralPub, req.ts)
      ) {
        throw new NoiseError("bad_request", "handshake refused");
      }
      clientName = req.client;
      scriptHash = req.script_hash;
      compressEnabled = req.compress === true;
      const compressStream = compressEnabled && req.compress_stream === true;
      if (compressStream) {
        streamDeflater = createDeflateRaw({ level: 1, flush: zlibConstants.Z_SYNC_FLUSH });
        streamDeflater.on("data", (chunk) => deflated.push(chunk));
        streamDeflater.on("error", () => socket.destroy());
      }
      const scriptCached = cachedLoopTime(cacheDir, scriptHash) !== null;
      const ack = { v: 1, ok: true, script_cached: scriptCached, compress: compressEnabled, compress_stream: compressStream };
      const msg2 = responder.writeMessage2(Buffer.from(JSON.stringify(ack), "utf8"));
      txCipher = msg2.txCipher;
      rxCipher = msg2.rxCipher;
      decoder = createLengthFrameDecoder();
      releasePreAuthSlot();
      socket.write(encodeFrame(msg2.message));
      if (scriptCached) {
        launchLoop();
        return;
      }
      stage = "need_script";
      clearTimeout(deadline);
      deadline = armDeadline(limits.scriptTimeoutMs);
    }

    function receive(frame) {
      if (stage === "handshake") {
        receiveHandshake(frame);
        return;
      }
      const plain = decodeTransportPayload(rxCipher.decrypt(frame), compressEnabled);
      if (stage === "need_script") {
        if (plain.length > MAX_SCRIPT_PAYLOAD_BYTES) throw new NoiseError("bad_frame", "program too large");
        writeLoopCache(cacheDir, scriptHash, plain.toString("utf8"));
        launchLoop();
        return;
      }
      if (child?.stdin?.writable && !child.stdin.write(plain)) socket.pause();
    }

    socket.on("data", (chunk) => {
      guarded(() => {
        for (const frame of decoder.push(chunk)) {
          if (socket.destroyed) return;
          receive(frame);
        }
      });
    });
    socket.on("drain", pump);
    socket.on("error", drop);
    socket.on("close", drop);
  }

  const server = createServer(handleConnection);
  server.maxConnections = limits.maxConnections;

  // Paired phones remember this port, so another is never taken in its place:
  // the last Helper may still be stopping, and until it lets go SSH carries on.
  async function bindPort() {
    for (let wait = limits.portRetryMs; !stopping.signal.aborted; wait = Math.min(wait * 2, PORT_RETRY_MAX_MS)) {
      try {
        return (await listenTcp(server, port, host)).port;
      } catch (error) {
        if (error?.code !== "EADDRINUSE") {
          log(`fast-edge listen skipped: ${error?.message ?? error}`);
          return null;
        }
        if (wait === limits.portRetryMs) log(`fast-edge port ${port} is in use; waiting for it`);
        await delay(wait, undefined, { ref: false, signal: stopping.signal }).catch(() => {});
      }
    }
    return null;
  }

  const ready = (async () => {
    boundPort = await bindPort();
    if (boundPort !== null && !stopping.signal.aborted) {
      server.on("error", (error) => log(`fast-edge listener error: ${error?.message ?? error}`));
      try {
        atomicWriteJson(join(directory, "fast-edge.json"), {
          v: 1,
          port: boundPort,
          public_key: keyPair.publicKey.toString("base64"),
        });
      } catch (error) {
        log(`fast-edge descriptor write failed: ${error?.message ?? error}`);
      }
      log(`fast-edge listening on ${host}:${boundPort}`);
      const initialHash = findLatestCachedHash(cacheDir);
      if (initialHash) warmStandby(initialHash);
    }
    return { port: boundPort, publicKey: keyPair.publicKey.toString("base64") };
  })();

  function close() {
    stopping.abort();
    dropStandby();
    for (const drop of connections) drop();
    server.close();
  }

  return {
    ready,
    close,
    get port() {
      return boundPort;
    },
    publicKey: keyPair.publicKey,
    publicKeyBase64: keyPair.publicKey.toString("base64"),
  };
}
