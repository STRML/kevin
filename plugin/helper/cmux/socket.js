// cmux's control socket: one request per line, one JSON frame per line back.
// This sends only reads and the event subscription.

import { existsSync } from "node:fs";
import { createConnection } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";

const REQUEST_TIMEOUT_MS = 5000;
// cmux heartbeats every 15 s.
const STREAM_SILENCE_MS = 45_000;
const LINE_LIMIT = 8 * 1024 * 1024;
const REFUSAL_CODES = /auth|denied|forbidden|unauthorized/i;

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
