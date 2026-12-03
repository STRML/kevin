import { chmodSync, mkdirSync, unlinkSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

import { BlobHttpError, readBlobSlice } from "./blob.js";
import { createPathValidator } from "./paths.js";
import { StoreHttpError, createTranscriptStore } from "./store.js";
import { SwarmHttpError, createSwarmSummarizer } from "./swarm.js";

const PROTOCOL_VERSION = 1;
const GZIP_THRESHOLD_BYTES = 1024;
const GZIP_ACCEPT_RE = /\bgzip\b/i;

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
  const outBuf = shouldGzip ? gzipSync(rawBuf) : rawBuf;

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

function unlinkQuiet(filePath) {
  if (!filePath) return;
  try {
    unlinkSync(filePath);
  } catch (error) {
    if (error && error.code !== "ENOENT") throw error;
  }
}

export function createTranscriptIndexApp({
  cacheDir,
  allowRoots = null,
  home,
} = {}) {
  const pathValidator = createPathValidator({ home, allowRoots });
  const store = createTranscriptStore({ cacheDir });
  const swarm = createSwarmSummarizer({ pathValidator });

  function validatePathOrThrow(rawPath, label = "path") {
    const check = pathValidator.validate(rawPath);
    if (!check.ok) {
      throw new StoreHttpError(check.status, label === "path" ? check.error : check.error.replace(/^path\b/, label));
    }
    return check.real;
  }

  function handleRequest(req, res) {
    if (req.method !== "GET") {
      sendJson(req, res, 405, { error: "method not allowed" });
      return;
    }

    let url;
    try {
      url = new URL(req.url ?? "/", "http://127.0.0.1");
    } catch {
      sendJson(req, res, 400, { error: "invalid request url" });
      return;
    }

    try {
      const { pathname, searchParams } = url;

      if (pathname === "/v1/health") {
        sendJson(req, res, 200, { ok: true, version: PROTOCOL_VERSION, pid: process.pid });
        return;
      }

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
        const result = swarm.summarizeSwarm(canonicalBrain, afterRev);
        sendJson(req, res, 200, result);
        return;
      }

      sendJson(req, res, 404, { error: "not found" });
    } catch (error) {
      if (error instanceof StoreHttpError || error instanceof BlobHttpError || error instanceof SwarmHttpError) {
        sendJson(req, res, error.status, { error: error.message });
        return;
      }
      sendJson(req, res, 500, { error: error?.message ?? "internal server error" });
    }
  }

  return {
    handleRequest,
    close() {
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
 * Starts the HTTP + Unix-socket transcript index server.
 * Calls listen synchronously for fast startup when invoked from main.js,
 * and exposes `ready` promise for tests awaiting bound socket/port.
 */
export function startTranscriptIndexServer({
  directory,
  cacheDir = join(directory, "transcript-index-cache"),
  socketPath = join(directory, "transcript-index.sock"),
  port = resolveConfiguredPort(process.env.KEVIN_INDEX_PORT),
  allowRoots = null,
  home,
  log = () => {},
} = {}) {
  mkdirSync(directory, { recursive: true });
  mkdirSync(cacheDir, { recursive: true });

  const app = createTranscriptIndexApp({ cacheDir, allowRoots, home });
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
        unixServer = createServer(app.handleRequest);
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
    tcpServer = createServer(app.handleRequest);
    servers.push(tcpServer);
    readyPromises.push(
      listenAsync(tcpServer, port, "127.0.0.1")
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
    for (const server of servers) {
      try {
        server.closeAllConnections?.();
        server.close();
      } catch {
        // Ignore close errors.
      }
    }
    if (socketPath && boundSocketPath) {
      try {
        unlinkQuiet(socketPath);
      } catch {
        // Ignore unlink errors on shutdown.
      }
    } else if (socketPath && unixServer) {
      try {
        unlinkQuiet(socketPath);
      } catch {
        // Ignore unlink errors on shutdown.
      }
    }
    app.close();
  }

  return {
    ready,
    get socketPath() {
      return boundSocketPath;
    },
    get port() {
      return boundTcpPort;
    },
    close,
  };
}
