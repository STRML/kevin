import { createHash } from "node:crypto";
import { constants as zlibConstants, deflateRawSync, inflateRawSync } from "node:zlib";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const OPCODE_CONTINUATION = 0x0;
const OPCODE_TEXT = 0x1;
const OPCODE_BINARY = 0x2;
const OPCODE_CLOSE = 0x8;
const OPCODE_PING = 0x9;
const OPCODE_PONG = 0xa;

const DEFAULT_MAX_MESSAGE_BYTES = 16 * 1024 * 1024;
const DEFAULT_HIGH_WATER_BYTES = 512 * 1024;
const DEFAULT_MAX_BUFFER_BYTES = 8 * 1024 * 1024;
const DEFAULT_HEARTBEAT_MS = 25_000;
const DEFAULT_PONG_TIMEOUT_MS = 10_000;
const DEFLATE_THRESHOLD_BYTES = 512;
const DEFLATE_TAIL = Buffer.from([0x00, 0x00, 0xff, 0xff]);

function clientOffersPerMessageDeflate(headerValue) {
  if (typeof headerValue !== "string" || headerValue.length === 0) return false;
  for (const offer of headerValue.split(",")) {
    const parts = offer
      .split(";")
      .map((part) => part.trim().toLowerCase())
      .filter(Boolean);
    if (parts[0] === "permessage-deflate") {
      return true;
    }
  }
  return false;
}

function deflateWebSocketMessage(data) {
  const out = deflateRawSync(data, {
    level: 1,
    finishFlush: zlibConstants.Z_SYNC_FLUSH,
  });
  if (
    out.length >= 4 &&
    out[out.length - 4] === 0x00 &&
    out[out.length - 3] === 0x00 &&
    out[out.length - 2] === 0xff &&
    out[out.length - 1] === 0xff
  ) {
    return out.subarray(0, out.length - 4);
  }
  return out;
}

function inflateWebSocketMessage(data, maxMessageBytes) {
  return inflateRawSync(Buffer.concat([data, DEFLATE_TAIL]), {
    finishFlush: zlibConstants.Z_SYNC_FLUSH,
    maxOutputLength: maxMessageBytes,
  });
}

export function computeWebSocketAccept(secWebSocketKey) {
  return createHash("sha1").update(`${secWebSocketKey.trim()}${WS_GUID}`).digest("base64");
}

export function encodeWebSocketFrame(
  opcode,
  payload = Buffer.alloc(0),
  { fin = true, mask = false, rsv1 = false } = {},
) {
  const data = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, "utf8");
  const len = data.length;
  let headerLen = 2;
  if (len >= 126 && len <= 0xffff) headerLen += 2;
  else if (len > 0xffff) headerLen += 8;
  if (mask) headerLen += 4;

  const header = Buffer.allocUnsafe(headerLen);
  header[0] = (fin ? 0x80 : 0x00) | (rsv1 ? 0x40 : 0x00) | (opcode & 0x0f);

  let offset = 2;
  if (len < 126) {
    header[1] = (mask ? 0x80 : 0x00) | len;
  } else if (len <= 0xffff) {
    header[1] = (mask ? 0x80 : 0x00) | 126;
    header.writeUInt16BE(len, 2);
    offset = 4;
  } else {
    header[1] = (mask ? 0x80 : 0x00) | 127;
    header.writeBigUInt64BE(BigInt(len), 2);
    offset = 10;
  }

  if (!mask) {
    return len === 0 ? header : Buffer.concat([header, data]);
  }

  // Masking helper primarily used by tests/clients.
  const maskKey = Buffer.allocUnsafe(4);
  for (let i = 0; i < 4; i += 1) maskKey[i] = Math.floor(Math.random() * 256);
  maskKey.copy(header, offset);
  const masked = Buffer.allocUnsafe(len);
  for (let i = 0; i < len; i += 1) masked[i] = data[i] ^ maskKey[i & 3];
  return Buffer.concat([header, masked]);
}

function encodeClosePayload(code = 1000, reason = "") {
  const reasonBuf = reason ? Buffer.from(reason, "utf8") : Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(2 + reasonBuf.length);
  buf.writeUInt16BE(code, 0);
  if (reasonBuf.length > 0) reasonBuf.copy(buf, 2);
  return buf;
}

/**
 * Incremental RFC 6455 frame decoder for server (expects masked client frames).
 */
export function createFrameDecoder({
  requireMask = true,
  allowPerMessageDeflate = false,
  maxMessageBytes = DEFAULT_MAX_MESSAGE_BYTES,
  onMessage,
  onControl,
  onError,
} = {}) {
  let buffer = Buffer.alloc(0);
  let fragOpcode = null;
  let fragCompressed = false;
  let fragChunks = [];
  let fragBytes = 0;

  function deliverMessage(opcode, payload, compressed) {
    if (!compressed) {
      onMessage(opcode, payload);
      return true;
    }
    try {
      const inflated = inflateWebSocketMessage(payload, maxMessageBytes);
      onMessage(opcode, inflated);
      return true;
    } catch (error) {
      const code = error?.code === "ERR_BUFFER_TOO_LARGE" ? 1009 : 1007;
      onError(code, "invalid compressed message");
      return false;
    }
  }

  function push(chunk) {
    if (!chunk || chunk.length === 0) return;
    buffer = buffer.length === 0 ? chunk : Buffer.concat([buffer, chunk]);

    while (buffer.length >= 2) {
      const b0 = buffer[0];
      const b1 = buffer[1];
      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const rsv1 = (b0 & 0x40) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let offset = 2;

      const isDataStart = opcode === OPCODE_TEXT || opcode === OPCODE_BINARY;
      const rsvAllowed = allowPerMessageDeflate && isDataStart && (rsv & 0x30) === 0;
      if (rsv !== 0 && !rsvAllowed) {
        onError(1002, "unexpected RSV bits");
        return;
      }
      if (requireMask && !masked) {
        onError(1002, "client frames must be masked");
        return;
      }

      if (len === 126) {
        if (buffer.length < 4) return;
        len = buffer.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (buffer.length < 10) return;
        const bigLen = buffer.readBigUInt64BE(2);
        if (bigLen > BigInt(maxMessageBytes)) {
          onError(1009, "frame exceeds max message size");
          return;
        }
        len = Number(bigLen);
        offset = 10;
      }

      const maskLen = masked ? 4 : 0;
      const frameEnd = offset + maskLen + len;
      if (buffer.length < frameEnd) return;

      const isControl = (opcode & 0x08) !== 0;
      if (isControl && (!fin || len > 125)) {
        onError(1002, "invalid control frame");
        return;
      }

      let payload;
      if (masked) {
        const m0 = buffer[offset];
        const m1 = buffer[offset + 1];
        const m2 = buffer[offset + 2];
        const m3 = buffer[offset + 3];
        payload = Buffer.allocUnsafe(len);
        const start = offset + 4;
        for (let i = 0; i < len; i += 1) {
          const m = (i & 3) === 0 ? m0 : (i & 3) === 1 ? m1 : (i & 3) === 2 ? m2 : m3;
          payload[i] = buffer[start + i] ^ m;
        }
      } else {
        payload = Buffer.from(buffer.subarray(offset, frameEnd));
      }

      buffer = frameEnd === buffer.length ? Buffer.alloc(0) : Buffer.from(buffer.subarray(frameEnd));

      if (isControl) {
        onControl(opcode, payload);
        continue;
      }

      if (opcode === OPCODE_CONTINUATION) {
        if (fragOpcode === null) {
          onError(1002, "unexpected continuation frame");
          return;
        }
        fragBytes += payload.length;
        if (fragBytes > maxMessageBytes) {
          onError(1009, "fragmented message exceeds max size");
          return;
        }
        fragChunks.push(payload);
        if (fin) {
          const full = fragChunks.length === 1 ? fragChunks[0] : Buffer.concat(fragChunks, fragBytes);
          const op = fragOpcode;
          const wasCompressed = fragCompressed;
          fragOpcode = null;
          fragCompressed = false;
          fragChunks = [];
          fragBytes = 0;
          if (!deliverMessage(op, full, wasCompressed)) return;
        }
        continue;
      }

      if (opcode !== OPCODE_TEXT && opcode !== OPCODE_BINARY) {
        onError(1003, "unsupported opcode");
        return;
      }

      if (fragOpcode !== null) {
        onError(1002, "interleaved data frame during fragmentation");
        return;
      }

      if (!fin) {
        if (payload.length > maxMessageBytes) {
          onError(1009, "message exceeds max size");
          return;
        }
        fragOpcode = opcode;
        fragCompressed = rsv1;
        fragChunks = [payload];
        fragBytes = payload.length;
      } else {
        if (payload.length > maxMessageBytes) {
          onError(1009, "message exceeds max size");
          return;
        }
        if (!deliverMessage(opcode, payload, rsv1)) return;
      }
    }
  }

  return { push };
}

function rejectUpgrade(socket, statusCode, statusText, body = "") {
  const payload = body ? Buffer.from(body, "utf8") : Buffer.alloc(0);
  socket.write(
    `HTTP/1.1 ${statusCode} ${statusText}\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ${payload.length}\r\n\r\n`,
  );
  if (payload.length > 0) socket.write(payload);
  socket.destroy();
}

export function createWebSocketServer({
  maxMessageBytes = DEFAULT_MAX_MESSAGE_BYTES,
  highWaterBytes = DEFAULT_HIGH_WATER_BYTES,
  maxBufferBytes = DEFAULT_MAX_BUFFER_BYTES,
  heartbeatMs = DEFAULT_HEARTBEAT_MS,
  pongTimeoutMs = DEFAULT_PONG_TIMEOUT_MS,
  onClient,
} = {}) {
  const clients = new Set();

  function handleUpgrade(req, socket, head) {
    const upgrade = String(req.headers.upgrade ?? "").toLowerCase();
    const connection = String(req.headers.connection ?? "").toLowerCase();
    const key = req.headers["sec-websocket-key"];
    const version = req.headers["sec-websocket-version"];

    if (
      req.method !== "GET" ||
      upgrade !== "websocket" ||
      !connection.split(",").some((part) => part.trim() === "upgrade") ||
      typeof key !== "string" ||
      key.trim().length === 0 ||
      version !== "13"
    ) {
      rejectUpgrade(socket, 400, "Bad Request", "invalid websocket upgrade");
      return null;
    }

    const accept = computeWebSocketAccept(key);
    const perMessageDeflate = clientOffersPerMessageDeflate(req.headers["sec-websocket-extensions"]);
    socket.setNoDelay?.(true);
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n` +
        (perMessageDeflate
          ? "Sec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover; server_no_context_takeover\r\n"
          : "") +
        "\r\n",
    );

    const encodeDataFrame = (opcode, payload) => {
      const raw = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, "utf8");
      if (perMessageDeflate && raw.length >= DEFLATE_THRESHOLD_BYTES) {
        const deflated = deflateWebSocketMessage(raw);
        if (deflated.length < raw.length) {
          return encodeWebSocketFrame(opcode, deflated, { rsv1: true });
        }
      }
      return encodeWebSocketFrame(opcode, raw);
    };

    let closed = false;
    let closeSent = false;
    let awaitingPong = false;
    let pongDeadlineTimer = null;
    const coalescedQueue = new Map();
    const cleanups = new Set();
    const stats = {
      coalescedEvents: 0,
      droppedEvents: 0,
      sentFrames: 0,
      receivedFrames: 0,
    };

    const writeRawFrame = (frame) => {
      if (closed || socket.destroyed) return false;
      if (socket.writableLength > maxBufferBytes) {
        stats.droppedEvents += 1;
        close(1008, "slow consumer buffer exceeded");
        return false;
      }
      stats.sentFrames += 1;
      socket.write(frame);
      return true;
    };

    const flushCoalesced = () => {
      if (closed || socket.destroyed || coalescedQueue.size === 0) return;
      for (const [coalesceKey, frame] of coalescedQueue) {
        if (socket.writableLength >= highWaterBytes) break;
        coalescedQueue.delete(coalesceKey);
        if (!writeRawFrame(frame)) break;
      }
    };

    const close = (code = 1000, reason = "") => {
      if (closed) return;
      closed = true;
      clearInterval(heartbeatTimer);
      clearTimeout(pongDeadlineTimer);
      clients.delete(client);
      coalescedQueue.clear();
      for (const fn of cleanups) {
        try {
          fn();
        } catch {
          // Ignore cleanup errors.
        }
      }
      cleanups.clear();

      if (!closeSent && !socket.destroyed && socket.writable) {
        closeSent = true;
        try {
          socket.end(encodeWebSocketFrame(OPCODE_CLOSE, encodeClosePayload(code, reason)));
        } catch {
          socket.destroy();
        }
      } else {
        socket.destroy();
      }
    };

    const client = {
      get isClosed() {
        return closed || socket.destroyed;
      },
      get stats() {
        return { ...stats, queuedCoalesced: coalescedQueue.size };
      },
      sendText(text) {
        return writeRawFrame(encodeDataFrame(OPCODE_TEXT, text));
      },
      sendJson(value) {
        return writeRawFrame(encodeDataFrame(OPCODE_TEXT, JSON.stringify(value)));
      },
      /**
       * Pushes an event frame; under socket backpressure (>= highWaterBytes),
       * coalesces by `coalesceKey` so only the newest state is queued.
       */
      sendEvent(ch, ev, data, coalesceKey = `${ch}:${ev}`) {
        return client.sendRawEvent(ch, ev, JSON.stringify(data), coalesceKey);
      },
      sendRawEvent(ch, ev, rawDataJson, coalesceKey = `${ch}:${ev}`) {
        if (closed || socket.destroyed) return false;
        const text = `{"ch":${JSON.stringify(ch)},"ev":${JSON.stringify(ev)},"data":${rawDataJson}}`;
        const frame = encodeDataFrame(OPCODE_TEXT, text);
        if (socket.writableLength >= highWaterBytes) {
          if (coalescedQueue.has(coalesceKey)) {
            stats.coalescedEvents += 1;
          } else if (coalescedQueue.size >= 256) {
            const oldestKey = coalescedQueue.keys().next().value;
            coalescedQueue.delete(oldestKey);
            stats.droppedEvents += 1;
          } else {
            stats.coalescedEvents += 1;
          }
          coalescedQueue.set(coalesceKey, frame);
          return true;
        }
        return writeRawFrame(frame);
      },
      sendPing(payload = Buffer.alloc(0)) {
        return writeRawFrame(encodeWebSocketFrame(OPCODE_PING, payload));
      },
      onClose(fn) {
        if (closed) {
          fn();
          return;
        }
        cleanups.add(fn);
      },
      close,
    };

    clients.add(client);
    const handler = onClient?.(client, req);

    const decoder = createFrameDecoder({
      requireMask: true,
      allowPerMessageDeflate: perMessageDeflate,
      maxMessageBytes,
      onMessage(opcode, payload) {
        if (closed) return;
        stats.receivedFrames += 1;
        awaitingPong = false;
        clearTimeout(pongDeadlineTimer);
        if (opcode !== OPCODE_TEXT) return;
        const text = payload.toString("utf8");
        handler?.onText?.(text);
      },
      onControl(opcode, payload) {
        if (closed) return;
        if (opcode === OPCODE_PING) {
          writeRawFrame(encodeWebSocketFrame(OPCODE_PONG, payload));
        } else if (opcode === OPCODE_PONG) {
          awaitingPong = false;
          clearTimeout(pongDeadlineTimer);
        } else if (opcode === OPCODE_CLOSE) {
          const code = payload.length >= 2 ? payload.readUInt16BE(0) : 1000;
          if (!closeSent && !socket.destroyed && socket.writable) {
            closeSent = true;
            try {
              socket.end(encodeWebSocketFrame(OPCODE_CLOSE, encodeClosePayload(code, "")));
            } catch {
              // Ignore write error on close echo.
            }
          }
          close(code);
        }
      },
      onError(code, reason) {
        close(code, reason);
      },
    });

    const heartbeatTimer =
      heartbeatMs > 0
        ? setInterval(() => {
            if (closed || socket.destroyed) return;
            if (awaitingPong) return;
            awaitingPong = true;
            client.sendPing(Buffer.from("hb"));
            pongDeadlineTimer = setTimeout(() => {
              if (!closed && awaitingPong) {
                close(1001, "pong timeout");
              }
            }, pongTimeoutMs);
            pongDeadlineTimer.unref?.();
          }, heartbeatMs)
        : null;
    heartbeatTimer?.unref?.();

    socket.on("drain", flushCoalesced);
    socket.on("data", (chunk) => decoder.push(chunk));
    socket.on("error", () => close(1006, "socket error"));
    socket.on("close", () => close(1000));

    if (head && head.length > 0) {
      decoder.push(head);
    }

    return client;
  }

  function broadcastEvent(ch, ev, data, coalesceKey) {
    for (const client of clients) {
      client.sendEvent(ch, ev, data, coalesceKey);
    }
  }

  function closeAll() {
    for (const client of [...clients]) {
      client.close(1001, "server shutting down");
    }
    clients.clear();
  }

  return {
    handleUpgrade,
    broadcastEvent,
    closeAll,
    get clientCount() {
      return clients.size;
    },
  };
}
