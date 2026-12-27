// cmux's control socket (classic v1) and cmux-next's cmux-tui daemon + app sockets:
// one request per line, one JSON frame per line back.
// This sends only reads and the event subscription.

import { createHash } from "node:crypto";
import { existsSync, readdirSync, statSync } from "node:fs";
import { createConnection } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";

const REQUEST_TIMEOUT_MS = 5000;
// cmux heartbeats every 15 s.
const STREAM_SILENCE_MS = 45_000;
const LINE_LIMIT = 8 * 1024 * 1024;
const REFUSAL_CODES = /auth|denied|forbidden|unauthorized/i;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DNS_NAMESPACE = Buffer.from([
  0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1,
  0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
]);

const CMUX_NEXT_APP_SOCKET_ORDER = [
  "cmux.sock",
  "cmux-nightly.sock",
  "cmux-nightly-cmux-next.sock",
  "cmux-rc.sock",
  "cmux-staging.sock",
];

const CMUX_TUI_SESSION_ORDER = [
  "cmux-app.sock",
  "cmux-app-nightly.sock",
  "cmux-app-cmux-next.sock",
  "cmux-app-rc.sock",
  "cmux-app-staging.sock",
];

/**
 * Deterministic RFC 4122 UUIDv5 matching Swift (`HerdrCoreTerminalProcesses.cmuxNextTerminalUUID`)
 * and Python (`cmux_next_uuid`) byte-for-byte. Valid UUID strings pass through uppercased.
 */
export function cmuxNextUUID(kind, rawId) {
  const value = String(rawId ?? "");
  if (UUID_RE.test(value)) return value.toUpperCase();
  const digest = createHash("sha1")
    .update(DNS_NAMESPACE)
    .update(`cmux-next:${kind}:${value}`, "utf8")
    .digest();
  const bytes = Buffer.from(digest.subarray(0, 16));
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString("hex").toUpperCase();
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

/** cmux answered one request with an error. */
export class CmuxRequestError extends Error {
  constructor(method, code) {
    super(`cmux refused ${method}: ${code}`);
    this.name = "CmuxRequestError";
    this.code = code;
  }
}

export class CmuxRefusedError extends Error {
  constructor(detail) {
    super(detail);
    this.name = "CmuxRefusedError";
  }
}

/** Whether an error says cmux will not serve this process. */
export const isRefusal = (error) =>
  error instanceof CmuxRefusedError || (error instanceof CmuxRequestError && REFUSAL_CODES.test(error.code));

export function resolveCmuxSocket(env = process.env, home = homedir()) {
  if (env.CMUX_SOCKET_PATH) return env.CMUX_SOCKET_PATH;
  const current = join(home, ".local", "state", "cmux", "cmux.sock");
  const older = join(home, "Library", "Application Support", "cmux", "cmux.sock");
  return !existsSync(current) && existsSync(older) ? older : current;
}

function isLiveSocketPath(path) {
  try {
    return statSync(path).isSocket();
  } catch {
    return false;
  }
}

function listOrderedSockets(dir, preferredNames, prefixFilter = null) {
  let entries;
  try {
    entries = readdirSync(dir);
  } catch {
    return [];
  }
  const socks = [];
  for (const name of entries) {
    if (!name.endsWith(".sock")) continue;
    if (prefixFilter !== null && !name.startsWith(prefixFilter)) continue;
    const full = join(dir, name);
    try {
      const st = statSync(full);
      if (st.isSocket()) socks.push({ name, full, mtimeMs: st.mtimeMs });
    } catch {
      continue;
    }
  }
  const rank = (name) => {
    const idx = preferredNames.indexOf(name);
    if (idx >= 0) return idx;
    if (name.startsWith("cmux-app")) return preferredNames.length;
    return preferredNames.length + 1;
  };
  socks.sort((a, b) => rank(a.name) - rank(b.name) || b.mtimeMs - a.mtimeMs);
  return socks.map((item) => item.full);
}

/** Candidate `cmux-next` macOS app control sockets in preference order. */
export function resolveCmuxNextAppSockets(env = process.env, home = homedir()) {
  const candidates = [];
  const push = (path) => {
    if (typeof path === "string" && path !== "" && !candidates.includes(path) && isLiveSocketPath(path)) {
      candidates.push(path);
    }
  };
  push(env.CMUX_NEXT_SOCKET_PATH);
  const stateDir = join(home, ".local", "state", "cmux-next");
  for (const path of listOrderedSockets(stateDir, CMUX_NEXT_APP_SOCKET_ORDER, "cmux")) {
    push(path);
  }
  return candidates;
}

/** Candidate `cmux-tui` Rust daemon sockets in preference order. */
export function resolveCmuxTuiSockets(env = process.env) {
  const candidates = [];
  const push = (path) => {
    if (typeof path === "string" && path !== "" && !candidates.includes(path) && isLiveSocketPath(path)) {
      candidates.push(path);
    }
  };
  push(env.CMUX_TUI_SOCKET);
  push(env.CMUX_MUX_SOCKET);
  const uid = typeof process.getuid === "function" ? process.getuid() : null;
  if (uid !== null) {
    const dirs = [];
    for (const base of [env.DARWIN_USER_TEMP_DIR, env.TMPDIR, "/tmp"]) {
      if (typeof base === "string" && base !== "") {
        const dir = join(base, `cmux-tui-${uid}`);
        if (!dirs.includes(dir)) dirs.push(dir);
      }
    }
    for (const dir of dirs) {
      for (const path of listOrderedSockets(dir, CMUX_TUI_SESSION_ORDER)) {
        push(path);
      }
    }
  }
  return candidates;
}

/** Whether either classic cmux or cmux-next has a live Unix socket on this host. */
export function hasAnyCmuxSocket(env = process.env, home = homedir()) {
  if (existsSync(resolveCmuxSocket(env, home))) return true;
  if (resolveCmuxNextAppSockets(env, home).length > 0) return true;
  if (resolveCmuxTuiSockets(env).length > 0) return true;
  return false;
}

export const socketConnector = (path) => () => createConnection(path ?? resolveCmuxSocket());

/** Calls `onFrame` for each JSON line and `onClose` once, with why. */
function readFrames(socket, { onFrame, onClose }) {
  let buffer = "";
  let failure = null;
  const drop = (error) => {
    failure ??= error;
    socket.destroy();
  };
  socket.setEncoding("utf8");
  socket.on("data", (chunk) => {
    buffer += chunk;
    let end;
    while (!socket.destroyed && (end = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      // The socket mode check answers in plain text before any JSON.
      if (line.startsWith("ERROR:")) return drop(new CmuxRefusedError(line));
      let frame;
      try {
        frame = JSON.parse(line);
      } catch {
        continue;
      }
      onFrame(frame);
    }
    if (buffer.length > LINE_LIMIT) drop(new Error("cmux sent an oversized line"));
  });
  socket.on("error", (error) => {
    failure ??= error;
  });
  socket.on("close", () => onClose(failure ?? new Error("cmux closed the connection")));
  return drop;
}

const requestLine = (id, method, params) => `${JSON.stringify({ id, method, params })}\n`;

/**
 * `{request(method, params, options), isClosed, close()}` over one connection. A
 * request unanswered in time drops the connection, except one given `giveUpMs`,
 * which only gives up on itself.
 */
export function openRequests(connect) {
  const socket = connect();
  const pending = new Map();
  let closed = null;
  let nextId = 0;
  const drop = readFrames(socket, {
    onFrame(frame) {
      const waiting = pending.get(frame?.id);
      if (waiting === undefined) return;
      pending.delete(frame.id);
      if (frame.ok === true) waiting.resolve(frame.result);
      else waiting.reject(new CmuxRequestError(waiting.method, String(frame.error?.code ?? "unknown error")));
    },
    onClose(reason) {
      closed = reason;
      for (const waiting of pending.values()) waiting.reject(reason);
      pending.clear();
    },
  });

  return {
    get isClosed() {
      return closed !== null || socket.destroyed;
    },
    request(method, params = {}, { giveUpMs } = {}) {
      if (closed !== null) return Promise.reject(closed);
      nextId += 1;
      const id = `heeler-${nextId}`;
      return new Promise((resolve, reject) => {
        const unanswered = () => new Error(`cmux did not answer ${method}`);
        const timer = setTimeout(() => {
          if (giveUpMs === undefined) return drop(unanswered());
          pending.delete(id);
          reject(unanswered());
        }, giveUpMs ?? REQUEST_TIMEOUT_MS);
        const settle = (finish) => (value) => {
          clearTimeout(timer);
          finish(value);
        };
        pending.set(id, { method, resolve: settle(resolve), reject: settle(reject) });
        socket.write(requestLine(id, method, params));
      });
    },
    close: () => socket.destroy(),
  };
}

/**
 * `{request(cmd, params, options), isClosed, close()}` over a `cmux-tui` v12
 * daemon socket (`{"id": N, "cmd": ..., ...params}` -> `{"id": N, "ok": true, "data": ...}`).
 * Optional `onEvent` receives pushed daemon events on the same socket.
 */
export function openCmuxTuiRequests(connect, { onEvent = null } = {}) {
  const socket = connect();
  const pending = new Map();
  let closed = null;
  let nextId = 0;
  const drop = readFrames(socket, {
    onFrame(frame) {
      if (typeof frame?.event === "string") {
        onEvent?.(frame);
        return;
      }
      const waiting = pending.get(frame?.id);
      if (waiting === undefined) return;
      pending.delete(frame.id);
      if (frame.ok === true) waiting.resolve(frame.data ?? frame.result ?? {});
      else {
        const code = typeof frame.error === "string"
          ? frame.error
          : String(frame.error?.code ?? frame.error?.message ?? "unknown error");
        waiting.reject(new CmuxRequestError(waiting.cmd, code));
      }
    },
    onClose(reason) {
      closed = reason;
      for (const waiting of pending.values()) waiting.reject(reason);
      pending.clear();
    },
  });

  const closedPromise = new Promise((resolve) => {
    socket.once("close", () => resolve(closed ?? new Error("cmux-tui closed the connection")));
  });

  return {
    get isClosed() {
      return closed !== null || socket.destroyed;
    },
    closed: closedPromise,
    request(cmd, params = {}, { giveUpMs } = {}) {
      if (closed !== null) return Promise.reject(closed);
      nextId += 1;
      const id = nextId;
      return new Promise((resolve, reject) => {
        const unanswered = () => new Error(`cmux-tui did not answer ${cmd}`);
        const timer = setTimeout(() => {
          if (giveUpMs === undefined) return drop(unanswered());
          pending.delete(id);
          reject(unanswered());
        }, giveUpMs ?? REQUEST_TIMEOUT_MS);
        const settle = (finish) => (value) => {
          clearTimeout(timer);
          finish(value);
        };
        pending.set(id, { cmd, resolve: settle(resolve), reject: settle(reject) });
        socket.write(`${JSON.stringify({ id, cmd, ...params })}\n`);
      });
    },
    close: () => socket.destroy(),
  };
}

async function probeCmuxTui(socketPath) {
  const conn = openCmuxTuiRequests(socketConnector(socketPath));
  try {
    const info = await conn.request("identify", {}, { giveUpMs: 1200 });
    return info?.app === "cmux-tui" ? info : null;
  } catch {
    return null;
  } finally {
    conn.close();
  }
}

async function probeCmuxNextApp(socketPath) {
  const conn = openRequests(socketConnector(socketPath));
  try {
    const result = await conn.request("agent.acpmux", { include_daemon: true }, { giveUpMs: 1200 });
    return typeof result === "object" && result !== null ? result : null;
  } catch {
    return null;
  } finally {
    conn.close();
  }
}

function probeClassicSocket(socketPath) {
  if (!isLiveSocketPath(socketPath)) return Promise.resolve(false);
  return new Promise((resolve) => {
    const sock = createConnection(socketPath);
    let settled = false;
    const done = (ok) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      resolve(ok);
    };
    const timer = setTimeout(() => done(false), 800);
    sock.once("connect", () => done(true));
    sock.once("error", () => done(false));
  });
}

async function connectCmuxNextFrom(appSockets, daemonSockets) {
  let liveAppSocket = null;
  for (const appSocket of appSockets) {
    const info = await probeCmuxNextApp(appSocket);
    if (!info) continue;
    liveAppSocket = appSocket;
    if (typeof info.daemon_socket_path === "string" && info.daemon_socket_path !== "") {
      const daemonInfo = await probeCmuxTui(info.daemon_socket_path);
      if (daemonInfo) {
        return { kind: "cmux-next", daemonSocket: info.daemon_socket_path, appSocket: liveAppSocket, daemonInfo };
      }
    }
  }
  for (const daemonSocket of daemonSockets) {
    const daemonInfo = await probeCmuxTui(daemonSocket);
    if (daemonInfo) {
      return { kind: "cmux-next", daemonSocket, appSocket: liveAppSocket, daemonInfo };
    }
  }
  return null;
}

/**
 * Auto-detects whether `cmux-next` (`cmux-tui` daemon + optional app socket) or
 * classic `cmux` is currently running.
 * Precedence:
 * 1. Explicit `CMUX_SOCKET_PATH` -> classic
 * 2. Explicit `CMUX_NEXT_SOCKET_PATH` / `CMUX_TUI_SOCKET` / `CMUX_MUX_SOCKET` -> cmux-next
 * 3. Production `~/.local/state/cmux-next/cmux.sock` -> cmux-next
 * 4. Live classic `~/.local/state/cmux/cmux.sock` (or legacy Application Support path) -> classic
 *    (so side-by-side nightly/dev/debug cmux-next builds never hijack an active classic cmux)
 * 5. Any other live cmux-next nightly/dev/debug app or standalone `cmux-tui` daemon -> cmux-next
 */
export async function detectCmuxBackend(env = process.env, home = homedir()) {
  if (env.CMUX_SOCKET_PATH) {
    return existsSync(env.CMUX_SOCKET_PATH) ? { kind: "classic", socket: env.CMUX_SOCKET_PATH } : null;
  }
  const explicitApp = env.CMUX_NEXT_SOCKET_PATH && isLiveSocketPath(env.CMUX_NEXT_SOCKET_PATH) ? [env.CMUX_NEXT_SOCKET_PATH] : [];
  const explicitDaemons = [env.CMUX_TUI_SOCKET, env.CMUX_MUX_SOCKET].filter((p) => p && isLiveSocketPath(p));
  if (explicitApp.length > 0 || explicitDaemons.length > 0) {
    const explicitNext = await connectCmuxNextFrom(explicitApp, explicitDaemons);
    if (explicitNext) return explicitNext;
  }
  const prodNextApp = join(home, ".local", "state", "cmux-next", "cmux.sock");
  if (isLiveSocketPath(prodNextApp)) {
    const prodNext = await connectCmuxNextFrom([prodNextApp], []);
    if (prodNext) return prodNext;
  }
  const classicSocket = resolveCmuxSocket(env, home);
  if (await probeClassicSocket(classicSocket)) {
    return { kind: "classic", socket: classicSocket };
  }
  const fallbackNext = await connectCmuxNextFrom(resolveCmuxNextAppSockets(env, home), resolveCmuxTuiSockets(env));
  if (fallbackNext) return fallbackNext;
  return null;
}

/**
 * Subscribes to the event stream. `onAck` and `onEvent` are called as the frames
 * arrive, and `closed` resolves with `{reason, isAcknowledged}`. A heartbeat only
 * shows the stream is alive.
 */
export function openEventStream(connect, params, { onAck, onEvent }) {
  const socket = connect();
  let isAcknowledged = false;
  let silence = null;
  let drop = () => {};
  const expectMore = () => {
    clearTimeout(silence);
    silence = setTimeout(() => drop(new Error("the event stream went silent")), STREAM_SILENCE_MS);
  };
  const closed = new Promise((resolve) => {
    drop = readFrames(socket, {
      onFrame(frame) {
        expectMore();
        if (frame?.type === "ack") {
          isAcknowledged = true;
          onAck(frame);
        } else if (frame?.type === "event") onEvent(frame);
        else if (frame?.ok === false) {
          drop(new CmuxRequestError("events.stream", String(frame.error?.code ?? "unknown error")));
        }
      },
      onClose(reason) {
        clearTimeout(silence);
        resolve({ reason, isAcknowledged });
      },
    });
  });
  expectMore();
  socket.write(requestLine("heeler-events", "events.stream", params));
  return { closed, close: () => socket.destroy() };
}
