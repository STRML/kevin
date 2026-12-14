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
//      raw-deflate of CmuxHostLoop.program; server writes loop-cache atomically.
//   4. All subsequent length-prefixed AEAD frames carry raw NDJSON bytes directly
//      to/from the cached CmuxHostLoop Python process.

import { spawn } from "node:child_process";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  openSync,
  closeSync,
  readFileSync,
  readdirSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { createServer } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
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
const HANDSHAKE_TIMEOUT_MS = 5_000;
const REPLAY_WINDOW_MS = 5 * 60_000;
const MAX_HANDSHAKE_BYTES = 64 * 1024;
const MAX_SCRIPT_PAYLOAD_BYTES = 512 * 1024;
const MAX_INFLATED_FRAME_BYTES = 4 * 1024 * 1024;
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

function atomicWriteJson(filePath, value, mode = 0o600) {
  const tmp = `${filePath}.tmp.${process.pid}.${Date.now()}`;
  const fd = openSync(tmp, "wx", mode);
  try {
    writeSync(fd, JSON.stringify(value, null, 2) + "\n", null, "utf8");
  } finally {
    closeSync(fd);
  }
  chmodSync(tmp, mode);
  renameSync(tmp, filePath);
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

function cachedLoopModulePath(cacheDir, scriptHash) {
  if (!SCRIPT_HASH_RE.test(scriptHash)) return null;
  const filePath = join(cacheDir, `cmux_loop_${scriptHash}.py`);
  try {
    const st = lstatSync(filePath);
    if (!st.isFile() || st.isSymbolicLink()) return null;
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) return null;
    return filePath;
  } catch {
    return null;
  }
}

function writeLoopCache(cacheDir, scriptHash, compressedBase64) {
  if (!SCRIPT_HASH_RE.test(scriptHash)) throw new NoiseError("invalid_hash", "invalid script hash");
  const raw = inflateRawSync(Buffer.from(compressedBase64.trim(), "base64"));
  mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
  const mod = `cmux_loop_${scriptHash}`;
  const target = join(cacheDir, `${mod}.py`);
  const tmp = `${target}.tmp.${process.pid}.${Date.now()}`;
  const fd = openSync(tmp, "wx", 0o600);
  try {
    writeSync(fd, raw);
  } finally {
    closeSync(fd);
  }
  chmodSync(tmp, 0o600);
  renameSync(tmp, target);
  // Best-effort cleanup of older cached versions.
  try {
    for (const name of readdirSync(cacheDir)) {
      if (name.startsWith("cmux_loop_") && name.endsWith(".py") && name !== `${mod}.py`) {
        try {
          unlinkSync(join(cacheDir, name));
        } catch {
          // Ignore races.
        }
      }
    }
  } catch {
    // Ignore cleanup errors.
  }
  return target;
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
      const p = cachedLoopModulePath(cacheDir, m[1]);
      if (!p) continue;
      const st = statSync(p);
      if (st.mtimeMs > bestMtime) {
        bestMtime = st.mtimeMs;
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
} = {}) {
  const keyPair = loadOrCreateEdgeKeyPair(directory);
  const clients = createClientRegistry(directory);
  const cacheDir = loopCacheDirectory(home, env);
  const seenEphemerals = new Map();
  let closed = false;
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
    if (!useStandby || closed || !SCRIPT_HASH_RE.test(targetHash)) return;
    if (standby !== null && standby.scriptHash === targetHash && standby.child.exitCode === null && !standby.child.killed) {
      return;
    }
    const py = findPython();
    if (!py || cachedLoopModulePath(cacheDir, targetHash) === null) return;
    dropStandby();
    const proc = spawnStandbyLoop({ pythonPath: py, cacheDir, scriptHash: targetHash, env });
    const entry = { scriptHash: targetHash, child: proc };
    standby = entry;
    proc.on("exit", () => {
      if (standby === entry) standby = null;
    });
    proc.on("error", () => {
      if (standby === entry) standby = null;
    });
  }

  function scheduleStandbyRefill(targetHash) {
    if (!useStandby || closed) return;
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
    seenEphemerals.set(key, current + REPLAY_WINDOW_MS);
    if (seenEphemerals.size > 1024) {
      for (const [k, exp] of seenEphemerals) {
        if (exp <= current) seenEphemerals.delete(k);
      }
    }
    return true;
  }

  function handleConnection(socket) {
    socket.setNoDelay(true);
    socket.setKeepAlive(true, 10_000);

    const decoder = createLengthFrameDecoder();
    const responder = new NoiseIKResponder({ localStatic: keyPair });
    let stage = "handshake"; // handshake | need_script | streaming
    let txCipher = null;
    let rxCipher = null;
    let child = null;
    let clientName = null;
    let scriptHash = null;
    let pythonPath = null;
    let compressEnabled = false;
    let compressStreamEnabled = false;
    let streamDeflater = null;
    const streamQueue = [];
    let streamDraining = false;
    let endSocketAfterStream = false;

    const handshakeTimer = setTimeout(() => {
      if (stage !== "streaming") socket.destroy();
    }, HANDSHAKE_TIMEOUT_MS);
    handshakeTimer.unref?.();

    function cleanup() {
      clearTimeout(handshakeTimer);
      streamQueue.length = 0;
      if (streamDeflater !== null) {
        try {
          streamDeflater.destroy();
        } catch {
          // Ignore.
        }
        streamDeflater = null;
      }
      if (child !== null) {
        const proc = child;
        child = null;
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

    function drainStreamQueue() {
      if (streamDraining) return;
      if (socket.destroyed || txCipher === null || streamDeflater === null) {
        streamQueue.length = 0;
        return;
      }
      const next = streamQueue.shift();
      if (next === undefined) {
        if (endSocketAfterStream && !socket.destroyed) socket.end();
        return;
      }
      streamDraining = true;
      const chunks = [];
      const onData = (c) => chunks.push(c);
      const onError = () => {
        streamDraining = false;
        socket.destroy();
      };
      streamDeflater.on("data", onData);
      streamDeflater.once("error", onError);
      streamDeflater.write(next);
      streamDeflater.flush(zlibConstants.Z_SYNC_FLUSH, () => {
        if (streamDeflater !== null) {
          streamDeflater.off("data", onData);
          streamDeflater.off("error", onError);
        }
        streamDraining = false;
        if (socket.destroyed || txCipher === null) return;
        try {
          const payload = Buffer.concat([FRAME_TAG_STREAM_DEFLATE, ...chunks]);
          const ct = txCipher.encrypt(payload);
          socket.write(encodeFrame(ct));
        } catch {
          socket.destroy();
          return;
        }
        drainStreamQueue();
      });
    }

    function sendEncrypted(plaintext) {
      if (socket.destroyed || txCipher === null) return;
      if (compressStreamEnabled && streamDeflater !== null) {
        streamQueue.push(Buffer.isBuffer(plaintext) ? plaintext : Buffer.from(plaintext));
        drainStreamQueue();
        return;
      }
      try {
        const framed = encodeTransportPayload(plaintext, compressEnabled);
        const ct = txCipher.encrypt(framed);
        socket.write(encodeFrame(ct));
      } catch {
        socket.destroy();
      }
    }

    function endEncrypted() {
      if (compressStreamEnabled && (streamDraining || streamQueue.length > 0)) {
        endSocketAfterStream = true;
        return;
      }
      if (!socket.destroyed) socket.end();
    }

    function launchLoop() {
      if (pythonPath === null) {
        sendEncrypted(Buffer.from('{"t":"unavailable","reason":"python_missing"}\n', "utf8"));
        endEncrypted();
        return;
      }
      child = claimOrSpawnLoop({ pythonPath, scriptHash, client: clientName });
      child.stdout.on("data", (chunk) => {
        sendEncrypted(chunk);
      });
      child.on("close", () => {
        child = null;
        endEncrypted();
      });
      child.on("error", () => {
        child = null;
        if (!socket.destroyed) socket.destroy();
      });
    }

    socket.on("data", (chunk) => {
      let frames;
      try {
        frames = decoder.push(chunk);
      } catch {
        socket.destroy();
        return;
      }
      for (const frame of frames) {
        if (stage === "handshake") {
          if (frame.length > MAX_HANDSHAKE_BYTES) {
            socket.destroy();
            return;
          }
          let msg1;
          try {
            msg1 = responder.readMessage1(frame, { isAuthorized: (pub) => clients.isAuthorized(pub) });
          } catch {
            socket.destroy();
            return;
          }
          let req;
          try {
            req = JSON.parse(msg1.payload.toString("utf8"));
          } catch {
            socket.destroy();
            return;
          }
          if (
            req?.v !== 1 ||
            typeof req.client !== "string" ||
            !CLIENT_NAME_RE.test(req.client) ||
            typeof req.script_hash !== "string" ||
            !SCRIPT_HASH_RE.test(req.script_hash) ||
            !checkAndRecordReplay(msg1.ephemeralPub, req.ts)
          ) {
            socket.destroy();
            return;
          }
          clientName = req.client;
          scriptHash = req.script_hash;
          compressEnabled = req.compress === true;
          compressStreamEnabled = compressEnabled && req.compress_stream === true;
          if (compressStreamEnabled) {
            streamDeflater = createDeflateRaw({ level: 1 });
          }
          pythonPath = findPython();
          const hasCachedScript = cachedLoopModulePath(cacheDir, scriptHash) !== null;

          let msg2;
          try {
            const ack = Buffer.from(
              JSON.stringify({
                v: 1,
                ok: true,
                script_cached: hasCachedScript,
                compress: compressEnabled,
                compress_stream: compressStreamEnabled,
              }),
              "utf8",
            );
            msg2 = responder.writeMessage2(ack);
          } catch {
            socket.destroy();
            return;
          }
          txCipher = msg2.txCipher;
          rxCipher = msg2.rxCipher;
          clearTimeout(handshakeTimer);
          socket.write(encodeFrame(msg2.message));

          if (hasCachedScript) {
            stage = "streaming";
            launchLoop();
          } else {
            stage = "need_script";
          }
          continue;
        }

        let plain;
        try {
          plain = decodeTransportPayload(rxCipher.decrypt(frame), compressEnabled);
        } catch {
          socket.destroy();
          return;
        }

        if (stage === "need_script") {
          if (plain.length > MAX_SCRIPT_PAYLOAD_BYTES) {
            socket.destroy();
            return;
          }
          try {
            writeLoopCache(cacheDir, scriptHash, plain.toString("utf8"));
          } catch {
            socket.destroy();
            return;
          }
          stage = "streaming";
          launchLoop();
          continue;
        }

        if (stage === "streaming" && child !== null && !child.stdin.destroyed) {
          child.stdin.write(plain);
        }
      }
    });

    socket.on("close", cleanup);
    socket.on("error", cleanup);
  }

  const server = createServer(handleConnection);
  const ready = (async () => {
    try {
      const addr = await listenTcp(server, port, host);
      boundPort = typeof addr === "object" && addr ? addr.port : port;
    } catch (error) {
      if (error?.code === "EADDRINUSE" && port !== 0) {
        const addr = await listenTcp(server, 0, host);
        boundPort = typeof addr === "object" && addr ? addr.port : null;
      } else {
        log(`fast-edge listen skipped: ${error?.message ?? error}`);
        return { port: null, publicKey: keyPair.publicKey.toString("base64") };
      }
    }
    if (!closed && boundPort !== null) {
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
    if (closed) return;
    closed = true;
    dropStandby();
    try {
      server.closeAllConnections?.();
      server.close();
    } catch {
      // Ignore close errors.
    }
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
