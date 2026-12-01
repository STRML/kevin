// A local stand-in for APNs: HTTP/2 without TLS on loopback, one server per
// APNs environment, so a test sees which origin each push went to. Each request
// also carries `body`, the push's fields flattened for assertions.

import { generateKeyPairSync, verify } from "node:crypto";
import { chmodSync, writeFileSync } from "node:fs";
import { createServer } from "node:http2";
import { join } from "node:path";

export const TEAM_ID = "TEAMID1234";
export const KEY_ID = "KEYID56789";
export const TOPIC = "com.example.app";

function flattened(env, headers, token, payload) {
  const { aps } = payload;
  if (headers["apns-push-type"] !== "liveactivity") {
    return { token, env, envelope: payload.envelope, collapse: headers["apns-collapse-id"] };
  }
  const body = {
    kind: "liveactivity",
    token,
    env,
    event: aps.event,
    priority: Number(headers["apns-priority"]),
    timestamp: aps.timestamp,
    counts: aps["content-state"].counts,
    envelope: JSON.stringify(aps["content-state"].envelope),
  };
  if (aps["stale-date"] !== undefined) body.stale_date = aps["stale-date"];
  if (aps["dismissal-date"] !== undefined) body.dismissal_date = aps["dismissal-date"];
  return body;
}

/**
 * `respond(request, index)` answers `{status, body, headers}`; `{hang: true}`
 * never answers, and `{cutOff: true}` drops the connection partway through.
 */
export async function startFakeApns(respond = () => ({ status: 200 })) {
  const requests = [];
  const sessions = new Set();
  const sockets = new Set();
  const dropSockets = () => {
    for (const socket of sockets) socket.destroy();
  };
  let seen = 0;

  async function listen(env) {
    const server = createServer();
    server.on("connection", (socket) => {
      sockets.add(socket);
      socket.on("close", () => sockets.delete(socket));
    });
    server.on("session", (session) => {
      sessions.add(session);
      session.on("error", () => {});
      session.on("close", () => sessions.delete(session));
    });
    server.on("stream", (stream, headers) => {
      let raw = "";
      stream.setEncoding("utf8");
      stream.on("error", () => {});
      stream.on("data", (chunk) => (raw += chunk));
      stream.on("end", async () => {
        const path = headers[":path"];
        const token = path.split("/").at(-1);
        const payload = JSON.parse(raw);
        const request = { env, path, headers, raw, payload, body: flattened(env, headers, token, payload) };
        Object.defineProperties(request, {
          session: { value: stream.session },
          stream: { value: stream },
          streamId: { value: stream.id },
        });
        const index = seen;
        seen += 1;
        const answer = await respond(request, index);
        requests.push(request);
        if (answer.hang || stream.destroyed) return;
        stream.respond({ ":status": answer.status, ...answer.headers });
        const text = answer.body === undefined ? "" : JSON.stringify(answer.body);
        if (!answer.cutOff) return stream.end(text);
        // The headers and part of the body arrive, then the connection drops.
        stream.write(text.slice(0, 4));
        setTimeout(dropSockets, 15);
      });
    });
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    return server;
  }

  const production = await listen("production");
  const sandbox = await listen("sandbox");
  const originOf = (server) => `http://127.0.0.1:${server.address().port}`;

  return {
    requests,
    origins: { production: originOf(production), sandbox: originOf(sandbox) },
    sessionCount: () => sessions.size,
    /** Cuts every connection with no GOAWAY, as a lost network does. */
    dropSockets,
    dropConnections() {
      for (const session of sessions) session.destroy();
    },
    async close() {
      for (const session of sessions) session.destroy();
      await Promise.all([production, sandbox].map((server) => new Promise((done) => server.close(done))));
    },
  };
}

export function generateApnsKey() {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  return { pem: privateKey.export({ type: "pkcs8", format: "pem" }), publicKey };
}

/** Writes a throwaway key and `apns.json` pointing at `fake`. */
export function writeApnsConfig(directory, fake, { mode = 0o600, keyMode = 0o600, fields = {} } = {}) {
  const key = generateApnsKey();
  const keyPath = join(directory, "AuthKey_TEST.p8");
  writeFileSync(keyPath, key.pem, { mode: 0o600 });
  chmodSync(keyPath, keyMode);
  const configPath = join(directory, "apns.json");
  const config = { key_path: keyPath, key_id: KEY_ID, team_id: TEAM_ID, topic: TOPIC, origins: fake?.origins, ...fields };
  writeFileSync(configPath, JSON.stringify(config), { mode: 0o600 });
  chmodSync(configPath, mode);
  return { ...key, keyPath, configPath };
}

const NOTHING_LISTENS = { production: "http://127.0.0.1:9", sandbox: "http://127.0.0.1:9" };

/** A fake APNs that the Helper `directory`'s `apns.json` points at. */
export async function startApnsFor(directory, respond) {
  const fake = await startFakeApns(respond);
  writeApnsConfig(directory, fake);
  return Object.assign(fake, {
    unreachable: () => writeApnsConfig(directory, { origins: NOTHING_LISTENS }),
    reachable: () => writeApnsConfig(directory, fake),
  });
}

/** The claims of a request's provider token, once its signature verifies. */
export function providerClaims(request, publicKey) {
  const [scheme, jwt] = request.headers.authorization.split(" ");
  const [header, claims, signature] = jwt.split(".");
  const valid = verify(
    "sha256",
    Buffer.from(`${header}.${claims}`),
    { key: publicKey, dsaEncoding: "ieee-p1363" },
    Buffer.from(signature, "base64url"),
  );
  if (scheme !== "bearer" || !valid) throw new Error("provider token does not verify");
  const decode = (part) => JSON.parse(Buffer.from(part, "base64url").toString("utf8"));
  return { ...decode(header), ...decode(claims), jwt };
}
