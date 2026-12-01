// One HTTP/2 connection to each APNs origin, kept open between pushes as Apple
// asks, and replaced when it fails. A connection being replaced takes no new
// push, and the ones it carries finish: closing it under a push APNs has taken
// would get that push sent twice.

import { connect, constants } from "node:http2";

const RESPONSE_LIMIT_BYTES = 4096;
// A server closing gracefully first names this, which says nothing of any push.
const LARGEST_STREAM_ID = 2 ** 31 - 1;

export function apnsConnections() {
  const open = new Map();

  function forget(connection) {
    if (open.get(connection.origin) === connection) open.delete(connection.origin);
  }

  // Node leaves the socket half open after a GOAWAY until APNs closes it.
  function discard({ session, socket }) {
    session.destroy();
    socket?.destroy();
  }

  function retire(connection) {
    forget(connection);
    if (connection.pending === 0) discard(connection);
    else if (!connection.session.closed) connection.session.close();
  }

  function connectionTo(origin) {
    const existing = open.get(origin);
    if (existing !== undefined && !existing.session.closed && !existing.session.destroyed) return existing;
    const session = connect(origin);
    const connection = { origin, session, socket: null, pending: 0, takenThrough: null };
    session.once("connect", (_session, socket) => {
      connection.socket = socket;
    });
    session.on("error", () => forget(connection));
    session.on("close", () => forget(connection));
    // GOAWAY names the last stream APNs may have acted on, whatever its code;
    // later ones it refused.
    session.on("goaway", (_code, lastStreamId) => {
      connection.takenThrough = lastStreamId < LARGEST_STREAM_ID ? lastStreamId : null;
      retire(connection);
    });
    session.unref();
    open.set(origin, connection);
    return connection;
  }

  /**
   * Resolves with `{status, headers, body}`, or `{unconfirmed: true}` when a
   * GOAWAY covers the push, APNs did not reset it and no answer will say
   * whether it was taken. Rejects when there is otherwise no whole answer. A 200
   * is accepted however its stream ends.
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
        // A reset while the connection stands is APNs failing this push alone.
        const wasReset = !timedOut && stream.rstCode !== constants.NGHTTP2_NO_ERROR && !session.destroyed;
        if (!isWhole || open.get(origin) !== connection) retire(connection);
        else if (connection.pending === 0) session.unref();

        if (answer !== null && (isWhole || answer.status === 200)) return done({ ...answer, body: text });
        const wasTaken =
          connection.takenThrough !== null &&
          stream.id !== undefined &&
          stream.id <= connection.takenThrough &&
          stream.rstCode !== constants.NGHTTP2_REFUSED_STREAM &&
          !wasReset;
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
