// One HTTP/2 connection to each APNs origin, kept open between pushes as Apple
// asks, and replaced when it fails.

import { connect, constants } from "node:http2";

const RESPONSE_LIMIT_BYTES = 4096;

export function apnsConnections() {
  const open = new Map();

  function forget(origin, session) {
    if (open.get(origin)?.session === session) open.delete(origin);
  }

  function connectionTo(origin) {
    const existing = open.get(origin);
    if (existing !== undefined && !existing.session.closed && !existing.session.destroyed) return existing;
    const session = connect(origin);
    const connection = { session, pending: 0 };
    session.on("error", () => forget(origin, session));
    session.on("close", () => forget(origin, session));
    session.on("goaway", () => forget(origin, session));
    session.unref();
    open.set(origin, connection);
    return connection;
  }

  /** Resolves with `{status, headers, body}`; rejects when no answer came. */
  function post(origin, headers, body, timeoutMs) {
    return new Promise((done, fail) => {
      const connection = connectionTo(origin);
      const { session } = connection;
      const stream = session.request({ ...headers, ":method": "POST" });
      let answer = null;
      let text = "";
      let timedOut = false;
      connection.pending += 1;
      session.ref();
      const timer = setTimeout(() => {
        timedOut = true;
        stream.close(constants.NGHTTP2_CANCEL);
        forget(origin, session);
        session.destroy();
      }, timeoutMs);
      stream.setEncoding("utf8");
      stream.on("response", (responseHeaders) => {
        answer = { status: responseHeaders[":status"], headers: responseHeaders };
      });
      stream.on("data", (chunk) => {
        if (text.length < RESPONSE_LIMIT_BYTES) text += chunk;
      });
      // `close` follows and settles the promise.
      stream.on("error", () => {});
      stream.on("close", () => {
        clearTimeout(timer);
        connection.pending -= 1;
        if (connection.pending === 0 && !session.destroyed) session.unref();
        if (answer !== null && !timedOut) return done({ ...answer, body: text });
        forget(origin, session);
        session.destroy();
        fail(new Error(timedOut ? "no answer in time" : `connection failed (${stream.rstCode})`));
      });
      stream.end(body);
    });
  }

  return {
    post,
    close() {
      for (const { session } of open.values()) session.destroy();
      open.clear();
    },
  };
}
