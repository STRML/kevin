import { chmodSync, mkdirSync, unlinkSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

import {
  UnreadHttpError,
  authorizeRequest,
  createKevindRouter,
  createSubscriptionManager,
  createUnreadStore,
  createWebSocketServer,
} from "../kevind/index.js";
import { BlobHttpError, readBlobSlice } from "./blob.js";
import { createPathValidator } from "./paths.js";
import { StoreHttpError, createTranscriptStore } from "./store.js";
import { SwarmHttpError, createSwarmSummarizer } from "./swarm.js";

const PROTOCOL_VERSION = 1;
const GZIP_THRESHOLD_BYTES = 512;
const GZIP_ACCEPT_RE = /\bgzip\b/i;
const MAX_POST_BODY_BYTES = 256 * 1024;

function parseOptionalInt(raw, name) {
  if (raw === null) return null;
  if (raw.trim() === "" || !/^-?\d+$/.test(raw.trim())) {
    throw new StoreHttpError(400, `${name} must be an integer`);
  }
  const value = Number(raw);
  if (!Number.isSafeInteger(value)) {
    throw new StoreHttpError(400, `${name} is out of range`);
  }
  return value;
}

function sendPayload(req, res, status, contentType, payload, extraHeaders = null) {
  const rawBuf = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, "utf8");
  const acceptEncoding = req.headers["accept-encoding"] ?? "";
  const shouldGzip = rawBuf.length >= GZIP_THRESHOLD_BYTES && GZIP_ACCEPT_RE.test(acceptEncoding);
  const outBuf = shouldGzip ? gzipSync(rawBuf, { level: 1 }) : rawBuf;

  const headers = {
    "Content-Type": contentType,
    "Content-Length": outBuf.length,
    "Cache-Control": "no-store",
  };
  if (shouldGzip) {
    headers["Content-Encoding"] = "gzip";
    headers["Vary"] = "Accept-Encoding";
  }
  if (extraHeaders) {
    Object.assign(headers, extraHeaders);
  }
  res.writeHead(status, headers);
  res.end(outBuf);
}

function sendJson(req, res, status, valueOrJsonString) {
  const json = typeof valueOrJsonString === "string" ? valueOrJsonString : JSON.stringify(valueOrJsonString);
  sendPayload(req, res, status, "application/json; charset=utf-8", json);
}

function readJsonBody(req, maxBytes = MAX_POST_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };
    req.on("data", (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > maxBytes) {
        req.destroy();
        finishErr(new StoreHttpError(413, "request body too large"));
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (settled) return;
      settled = true;
      try {
        const text = Buffer.concat(chunks, total).toString("utf8");
        resolve(text.trim() === "" ? {} : JSON.parse(text));
      } catch {
        reject(new StoreHttpError(400, "invalid JSON request body"));
      }
    });
    req.on("error", (err) => finishErr(new StoreHttpError(400, err?.message ?? "request body read error")));
  });
}

function rejectUpgrade(socket, statusCode, statusText, body = "") {
  const payload = body ? Buffer.from(body, "utf8") : Buffer.alloc(0);
  socket.write(
    `HTTP/1.1 ${statusCode} ${statusText}\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ${payload.length}\r\n\r\n`,
  );
  if (payload.length > 0) socket.write(payload);
  socket.destroy();
}

function unlinkQuiet(filePath) {
  if (!filePath) return;
  try {
    unlinkSync(filePath);
  } catch (error) {
    if (error && error.code !== "ENOENT") throw error;
  }
}

export function createTranscriptIndexApp({
  directory = null,
  cacheDir,
  allowRoots = null,
  home,
  host = "127.0.0.1",
  token = null,
  heartbeatMs,
  pongTimeoutMs,
  highWaterBytes,
} = {}) {
  const pathValidator = createPathValidator({ home, allowRoots });
  const store = createTranscriptStore({ cacheDir });
  const swarm = createSwarmSummarizer({ pathValidator });

  let wsServer = null;
  const unread = createUnreadStore({
    cacheDir,
    onDelta: (delta) => {
      wsServer?.broadcastEvent("unread", "unread.delta", delta, "unread.delta");
    },
  });
  const subscriptions = createSubscriptionManager({ directory, store, swarm, pathValidator });
  const router = createKevindRouter({ store, swarm, unread, subscriptions, pathValidator });
  wsServer = createWebSocketServer({
    heartbeatMs,
    pongTimeoutMs,
    highWaterBytes,
    onClient: (client) => router.attachWebSocketClient(client),
  });

  function validatePathOrThrow(rawPath, label = "path") {
    const check = pathValidator.validate(rawPath);
    if (!check.ok) {
      throw new StoreHttpError(check.status, label === "path" ? check.error : check.error.replace(/^path\b/, label));
    }
    return check.real;
  }

  function handleError(req, res, error) {
    if (
      error instanceof StoreHttpError ||
      error instanceof BlobHttpError ||
      error instanceof SwarmHttpError ||
      error instanceof UnreadHttpError
    ) {
      sendJson(req, res, error.status, { error: error.message });
      return;
    }
    sendJson(req, res, 500, { error: error?.message ?? "internal server error" });
  }

  function handleRequest(req, res, { isUnixSocket = false } = {}) {
    let url;
    try {
      url = new URL(req.url ?? "/", "http://127.0.0.1");
    } catch {
      sendJson(req, res, 400, { error: "invalid request url" });
      return;
    }

    const { pathname, searchParams } = url;

    if (req.method === "GET" && pathname === "/v1/health") {
      sendJson(req, res, 200, {
        ok: true,
        version: PROTOCOL_VERSION,
        pid: process.pid,
      });
      return;
    }

    if (!authorizeRequest(req, { token, isUnixSocket, bindHost: host })) {
      sendJson(req, res, 401, { error: "unauthorized" });
      return;
    }

    if (req.method === "POST" && pathname === "/v1/unread") {
      readJsonBody(req)
        .then((body) => {
          const result = unread.applyMutation(body);
          sendJson(req, res, 200, {
            revision: result.revision,
            markAllReadAt: result.markAllReadAt,
            watermarks: result.watermarks,
          });
        })
        .catch((error) => handleError(req, res, error));
      return;
    }

    if (req.method !== "GET") {
      sendJson(req, res, 405, { error: "method not allowed" });
      return;
    }

    try {
      if (pathname === "/v1/tail") {
        const canonical = validatePathOrThrow(searchParams.get("path"));
        const limit = parseOptionalInt(searchParams.get("limit"), "limit");
        if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
        sendJson(req, res, 200, store.tailJson(canonical, limit));
        return;
      }

      if (pathname === "/v1/page") {
        const canonical = validatePathOrThrow(searchParams.get("path"));
        const before = parseOptionalInt(searchParams.get("before"), "before");
        const limit = parseOptionalInt(searchParams.get("limit"), "limit");
        if (before !== null && before < 0) throw new StoreHttpError(400, "before must be non-negative");
        if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
        sendJson(req, res, 200, store.pageJson(canonical, before, limit));
        return;
      }

      if (pathname === "/v1/since") {
        const canonical = validatePathOrThrow(searchParams.get("path"));
        const after = parseOptionalInt(searchParams.get("after"), "after");
        const limit = parseOptionalInt(searchParams.get("limit"), "limit");
        if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
        sendJson(req, res, 200, store.sinceJson(canonical, after, limit));
        return;
      }

      if (pathname === "/v1/blob") {
        const canonical = validatePathOrThrow(searchParams.get("path"));
        const offset = parseOptionalInt(searchParams.get("offset"), "offset");
        const length = parseOptionalInt(searchParams.get("length"), "length");
        if (offset === null || length === null) {
          throw new BlobHttpError(400, "offset and length are required");
        }
        const { data, fileSize } = readBlobSlice(canonical, offset, length);
        sendPayload(req, res, 200, "application/octet-stream", data, {
          "X-Blob-Offset": String(offset),
          "X-Blob-Length": String(data.length),
          "X-File-Size": String(fileSize),
        });
        return;
      }

      if (pathname === "/v1/swarm") {
        const canonicalBrain = validatePathOrThrow(searchParams.get("brain"), "brain");
        const afterRev = parseOptionalInt(searchParams.get("afterRev"), "afterRev");
        if (afterRev !== null && afterRev < 0) throw new SwarmHttpError(400, "afterRev must be non-negative");
        const metaHash = searchParams.get("metaHash");
        const result = swarm.summarizeSwarm(canonicalBrain, afterRev, Date.now(), metaHash);
        sendJson(req, res, 200, result);
        return;
      }

      if (pathname === "/v1/unread") {
        const agentId = searchParams.get("agentId");
        sendJson(req, res, 200, unread.getState(agentId));
        return;
      }

      sendJson(req, res, 404, { error: "not found" });
    } catch (error) {
      handleError(req, res, error);
    }
  }

  function handleUpgrade(req, socket, head, { isUnixSocket = false } = {}) {
    let url;
    try {
      url = new URL(req.url ?? "/", "http://127.0.0.1");
    } catch {
      rejectUpgrade(socket, 400, "Bad Request", "invalid url");
      return;
    }

    if (url.pathname !== "/v1/ws") {
      rejectUpgrade(socket, 404, "Not Found", "unknown websocket endpoint");
      return;
    }

    if (!authorizeRequest(req, { token, isUnixSocket, bindHost: host })) {
      rejectUpgrade(socket, 401, "Unauthorized", "unauthorized");
      return;
    }

    wsServer.handleUpgrade(req, socket, head);
  }

  return {
    handleRequest,
    handleUpgrade,
    unread,
    get wsClientCount() {
      return wsServer.clientCount;
    },
    close() {
      wsServer.closeAll();
      subscriptions.closeAll();
      unread.close();
      store.close();
    },
  };
}

function listenAsync(server, ...args) {
  return new Promise((resolve, reject) => {
    const onError = (error) => {
      server.off("listening", onListening);
      reject(error);
    };
    const onListening = () => {
      server.off("error", onError);
      resolve();
    };
    server.once("error", onError);
    server.once("listening", onListening);
    server.listen(...args);
  });
}

function resolveConfiguredPort(rawPort) {
  if (rawPort === undefined || rawPort === null || rawPort === "") return null;
  const n = Number(rawPort);
  if (!Number.isInteger(n) || n < 0 || n > 65535) return null;
  return n;
}

/**
 * Starts the HTTP + Unix-socket + WebSocket transcript index server.
 * Calls listen synchronously for fast startup when invoked from main.js,
 * and exposes `ready` promise for tests awaiting bound socket/port.
 */
export function startTranscriptIndexServer({
  directory,
  cacheDir = join(directory, "transcript-index-cache"),
  socketPath = join(directory, "transcript-index.sock"),
  port = resolveConfiguredPort(process.env.KEVIN_INDEX_PORT),
  host = process.env.KEVIN_INDEX_HOST || "127.0.0.1",
  token = process.env.KEVIN_INDEX_TOKEN || null,
  allowRoots = null,
  home,
  heartbeatMs,
  pongTimeoutMs,
  highWaterBytes,
  log = () => {},
} = {}) {
  mkdirSync(directory, { recursive: true });
  mkdirSync(cacheDir, { recursive: true });

  const app = createTranscriptIndexApp({
    directory,
    cacheDir,
    allowRoots,
    home,
    host,
    token,
    heartbeatMs,
    pongTimeoutMs,
    highWaterBytes,
  });
  const servers = [];
  let unixServer = null;
  let tcpServer = null;
  let boundSocketPath = null;
  let boundTcpPort = null;
  let closed = false;

  const readyPromises = [];

  if (socketPath) {
    // macOS sun_path limit is 104 bytes; guard gracefully so Host Helper never crashes.
    if (Buffer.byteLength(socketPath, "utf8") >= 104) {
      log(`transcript-index unix socket path too long (${socketPath.length} chars), skipping unix listener`);
    } else {
      try {
        unlinkQuiet(socketPath);
        unixServer = createServer((req, res) => app.handleRequest(req, res, { isUnixSocket: true }));
        unixServer.on("upgrade", (req, socket, head) => app.handleUpgrade(req, socket, head, { isUnixSocket: true }));
        servers.push(unixServer);
        readyPromises.push(
          listenAsync(unixServer, socketPath)
            .then(() => {
              if (closed) return;
              try {
                chmodSync(socketPath, 0o600);
              } catch {
                // Ignore chmod race on shutdown.
              }
              boundSocketPath = socketPath;
            })
            .catch((error) => {
              log(`transcript-index unix socket error: ${error.message}`);
            }),
        );
      } catch (error) {
        log(`transcript-index unix socket setup failed: ${error.message}`);
      }
    }
  }

  if (port !== null) {
    tcpServer = createServer((req, res) => app.handleRequest(req, res, { isUnixSocket: false }));
    tcpServer.on("upgrade", (req, socket, head) => app.handleUpgrade(req, socket, head, { isUnixSocket: false }));
    servers.push(tcpServer);
    readyPromises.push(
      listenAsync(tcpServer, port, host)
        .then(() => {
          if (closed) return;
          const addr = tcpServer.address();
          boundTcpPort = typeof addr === "object" && addr ? addr.port : port;
        })
        .catch((error) => {
          log(`transcript-index tcp listen error: ${error.message}`);
        }),
    );
  }

  const ready = Promise.all(readyPromises).then(() => ({
    socketPath: boundSocketPath,
    port: boundTcpPort,
  }));

  function close() {
    if (closed) return;
    closed = true;
    app.close();
    for (const server of servers) {
      try {
        server.closeAllConnections?.();
        server.close();
      } catch {
        // Ignore close errors.
      }
    }
    if (socketPath && (boundSocketPath || unixServer)) {
      try {
        unlinkQuiet(socketPath);
      } catch {
        // Ignore unlink errors on shutdown.
      }
    }
  }

  return {
    ready,
    get socketPath() {
      return boundSocketPath;
    },
    get port() {
      return boundTcpPort;
    },
    get wsClientCount() {
      return app.wsClientCount;
    },
    unread: app.unread,
    close,
  };
}
