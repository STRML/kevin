// One HTTP/2 connection to each APNs origin, kept open between pushes as Apple
// asks, and replaced when it fails. A connection being replaced takes no new
// push, and the ones it carries finish: closing it under a push APNs has taken
// would get that push sent twice.

import { connect, constants } from "node:http2";

const RESPONSE_LIMIT_BYTES = 4096;

export function apnsConnections() {
  const open = new Map();

  function forget(connection) {
    if (open.get(connection.origin) === connection) open.delete(connection.origin);
  }

  function retire(connection) {
    forget(connection);
    if (connection.pending === 0) connection.session.destroy();
    else if (!connection.session.closed) connection.session.close();
  }

  function connectionTo(origin) {
    const existing = open.get(origin);
    if (existing !== undefined && !existing.session.closed && !existing.session.destroyed) return existing;
    const session = connect(origin);
    const connection = { origin, session, pending: 0, takenThrough: null };
    session.on("error", () => forget(connection));
    session.on("close", () => forget(connection));
    // GOAWAY names the last stream APNs may have acted on; later ones it refused.
    session.on("goaway", (_code, lastStreamId) => {
      connection.takenThrough = lastStreamId;
      forget(connection);
    });
    session.unref();
    open.set(origin, connection);
    return connection;
  }

  /**
   * Resolves with `{status, headers, body}`, or `{unconfirmed: true}` when APNs
   * may have taken the push and no answer will say. Rejects when sending again
   * cannot deliver it twice because of a GOAWAY, or when APNs refused it and
   * the reason did not arrive. A 200 is accepted however its stream ends.
   */
  function post(origin, headers, body, timeoutMs) {
    return new Promise((done, fail) => {
      const connection = connectionTo(origin);
      const { session } = connection;
      const stream = session.request({ ...headers, ":method": "POST" });
      let answer = null;
      let text = "";
      let hasEnded = false;
      let isSettled = false;
      connection.pending += 1;
      session.ref();

      function settle(timedOut) {
        if (isSettled) return;
        isSettled = true;
        clearTimeout(timer);
        connection.pending -= 1;
        const isWhole = hasEnded && !timedOut && stream.rstCode === constants.NGHTTP2_NO_ERROR;
        if (!isWhole) retire(connection);
        else if (connection.pending === 0 && !session.destroyed) session.unref();

        if (answer !== null && (isWhole || answer.status === 200)) return done({ ...answer, body: text });
        const wasTaken =
          connection.takenThrough !== null &&
          stream.id !== undefined &&
          stream.id <= connection.takenThrough &&
          stream.rstCode !== constants.NGHTTP2_REFUSED_STREAM;
        if (answer === null && wasTaken) return done({ unconfirmed: true });
        fail(new Error(timedOut ? "no answer in time" : `connection failed (${stream.rstCode})`));
      }

      const timer = setTimeout(() => {
        settle(true);
        stream.close(constants.NGHTTP2_CANCEL);
      }, timeoutMs);
      stream.setEncoding("utf8");
      stream.on("response", (responseHeaders) => {
        answer = { status: responseHeaders[":status"], headers: responseHeaders };
      });
      stream.on("data", (chunk) => {
        if (text.length < RESPONSE_LIMIT_BYTES) text += chunk;
      });
      stream.on("end", () => {
        hasEnded = true;
      });
      // `close` follows and settles the promise.
      stream.on("error", () => {});
      stream.on("close", () => settle(false));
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
