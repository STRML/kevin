import { timingSafeEqual } from "node:crypto";

import { BlobHttpError, readBlobSlice } from "../transcript-index/blob.js";
import { StoreHttpError } from "../transcript-index/store.js";
import { SwarmHttpError } from "../transcript-index/swarm.js";
import { UnreadHttpError } from "./unread.js";

function parseRoute(msg) {
  const rawCh = typeof msg.ch === "string" ? msg.ch.trim() : "";
  const rawOp = typeof msg.op === "string" ? msg.op.trim() : "";
  if (rawOp.includes(".")) {
    const [ch, op] = rawOp.split(".", 2);
    return { ch, op };
  }
  if (rawCh.includes(".")) {
    const [ch, op] = rawCh.split(".", 2);
    return { ch, op: rawOp || op };
  }
  if (rawCh === "ping" || rawOp === "ping") {
    return { ch: "ping", op: "ping" };
  }
  return { ch: rawCh, op: rawOp };
}

function parseIntParam(value, name) {
  if (value === undefined || value === null) return null;
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) throw new StoreHttpError(400, `${name} must be an integer`);
    return value;
  }
  if (typeof value === "string" && /^-?\d+$/.test(value.trim())) {
    const n = Number(value.trim());
    if (!Number.isSafeInteger(n)) throw new StoreHttpError(400, `${name} is out of range`);
    return n;
  }
  throw new StoreHttpError(400, `${name} must be an integer`);
}

export function isLoopbackAddress(remoteAddress) {
  if (!remoteAddress) return false;
  return (
    remoteAddress === "127.0.0.1" ||
    remoteAddress === "::1" ||
    remoteAddress === "::ffff:127.0.0.1"
  );
}

export function isLoopbackBindHost(host) {
  return !host || host === "127.0.0.1" || host === "::1" || host === "localhost";
}

function timingSafeMatch(expected, actual) {
  const a = Buffer.from(expected, "utf8");
  const b = Buffer.from(actual, "utf8");
  if (a.length !== b.length) return false;
  return timingSafeEqual(a, b);
}

/**
 * Checks bearer token authorization on TCP requests/upgrades.
 * Unix socket connections (`0600`) are local-user authenticated by the OS.
 */
export function authorizeRequest(req, { token, isUnixSocket, bindHost }) {
  if (isUnixSocket) return true;
  const requiresAuth = Boolean(token) || !isLoopbackBindHost(bindHost);
  if (!requiresAuth) return true;

  if (!token) {
    // Non-loopback bind without an explicit token only permits loopback peers.
    return isLoopbackAddress(req.socket?.remoteAddress);
  }

  const authHeader = req.headers.authorization;
  if (typeof authHeader === "string" && authHeader.toLowerCase().startsWith("bearer ")) {
    const provided = authHeader.slice(7).trim();
    if (timingSafeMatch(token, provided)) return true;
  }

  try {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const queryToken = url.searchParams.get("token");
    if (typeof queryToken === "string" && queryToken.length > 0 && timingSafeMatch(token, queryToken)) {
      return true;
    }
  } catch {
    // Ignore invalid URL.
  }

  return false;
}

export function createKevindRouter({ store, swarm, unread, subscriptions, pathValidator }) {
  function validatePathOrThrow(rawPath, label = "path") {
    const check = pathValidator.validate(rawPath);
    if (!check.ok) {
      throw new StoreHttpError(check.status, label === "path" ? check.error : check.error.replace(/^path\b/, label));
    }
    return check.real;
  }

  function attachWebSocketClient(client) {
    const chatSubs = new Map();
    const swarmSubs = new Map();
    let inventoryUnsub = null;

    client.onClose(() => {
      for (const sub of chatSubs.values()) sub.unsub();
      chatSubs.clear();
      for (const sub of swarmSubs.values()) sub.unsub();
      swarmSubs.clear();
      inventoryUnsub?.();
      inventoryUnsub = null;
    });

    const sendOkJson = (id, ch, op, dataJson) => {
      const idPrefix = id !== undefined ? `"id":${JSON.stringify(id)},` : "";
      client.sendText(`{${idPrefix}"ch":${JSON.stringify(ch)},"op":${JSON.stringify(op)},"ok":true,"data":${dataJson}}`);
    };

    const sendOk = (id, ch, op, data) => {
      const payload = { ...(id !== undefined ? { id } : {}), ch, op, ok: true, data };
      client.sendJson(payload);
    };

    const sendErr = (id, ch, op, status, message) => {
      client.sendJson({
        ...(id !== undefined ? { id } : {}),
        ch,
        op,
        ok: false,
        error: { status, message },
      });
    };

    return {
      onText(rawText) {
        let msg;
        try {
          msg = JSON.parse(rawText);
        } catch {
          sendErr(undefined, "protocol", "error", 400, "invalid JSON frame");
          return;
        }
        if (!msg || typeof msg !== "object") {
          sendErr(undefined, "protocol", "error", 400, "message must be a JSON object");
          return;
        }

        const id = msg.id;
        const { ch, op } = parseRoute(msg);
        const data = msg.data && typeof msg.data === "object" ? msg.data : {};

        try {
          if (ch === "ping") {
            client.sendJson({
              ...(id !== undefined ? { id } : {}),
              ch: "ping",
              ev: "pong",
              op: "pong",
              ok: true,
              data: { ...data, serverTs: Date.now() },
            });
            return;
          }

          if (ch === "chat") {
            if (op === "tail") {
              const canonical = validatePathOrThrow(data.path);
              const limit = parseIntParam(data.limit, "limit");
              if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
              sendOkJson(id, "chat", "tail", store.tailJson(canonical, limit));
              return;
            }
            if (op === "page") {
              const canonical = validatePathOrThrow(data.path);
              const before = parseIntParam(data.before, "before");
              const limit = parseIntParam(data.limit, "limit");
              if (before !== null && before < 0) throw new StoreHttpError(400, "before must be non-negative");
              if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
              sendOkJson(id, "chat", "page", store.pageJson(canonical, before, limit));
              return;
            }
            if (op === "since") {
              const canonical = validatePathOrThrow(data.path);
              const after = parseIntParam(data.after, "after");
              const limit = parseIntParam(data.limit, "limit");
              if (limit !== null && limit < 0) throw new StoreHttpError(400, "limit must be non-negative");
              sendOkJson(id, "chat", "since", store.sinceJson(canonical, after, limit));
              return;
            }
            if (op === "blob") {
              const canonical = validatePathOrThrow(data.path);
              const offset = parseIntParam(data.offset, "offset");
              const length = parseIntParam(data.length, "length");
              if (offset === null || length === null) {
                throw new BlobHttpError(400, "offset and length are required");
              }
              const slice = readBlobSlice(canonical, offset, length);
              sendOk(id, "chat", "blob", {
                path: canonical,
                offset,
                length: slice.data.length,
                fileSize: slice.fileSize,
                encoding: "base64",
                data: slice.data.toString("base64"),
              });
              return;
            }
            if (op === "subscribe") {
              const canonical = validatePathOrThrow(data.path);
              const after = parseIntParam(data.after, "after");
              const limit = parseIntParam(data.limit, "limit");
              const initialJson =
                after !== null ? store.sinceJson(canonical, after, limit ?? 200) : store.tailJson(canonical, limit ?? 50);
              const initialMeta = store.tailResult(canonical, 0);

              if (!chatSubs.has(canonical)) {
                const subState = { cursorSeq: initialMeta.nextSeq - 1, unsub: null };
                subState.unsub = subscriptions.acquireChatWatcher(canonical, (res, prevSeq) => {
                  const deltaRes =
                    res.reset || subState.cursorSeq === prevSeq
                      ? res
                      : store.sinceResult(canonical, subState.cursorSeq, 500);
                  if (!deltaRes.reset && deltaRes.rowCount === 0) return;
                  subState.cursorSeq = deltaRes.nextSeq - 1;
                  if (typeof client.sendRawEvent === "function") {
                    client.sendRawEvent("chat", "chat.rows", deltaRes.json, `chat.rows:${canonical}`);
                  } else {
                    const payload = JSON.parse(deltaRes.json);
                    client.sendEvent("chat", "chat.rows", payload, `chat.rows:${canonical}`);
                  }
                });
                chatSubs.set(canonical, subState);
              } else {
                chatSubs.get(canonical).cursorSeq = initialMeta.nextSeq - 1;
              }
              sendOkJson(id, "chat", "subscribe", initialJson);
              return;
            }
            if (op === "unsubscribe") {
              const canonical = validatePathOrThrow(data.path);
              const existing = chatSubs.get(canonical);
              if (existing) {
                existing.unsub();
                chatSubs.delete(canonical);
              }
              sendOk(id, "chat", "unsubscribe", { path: canonical, unsubscribed: Boolean(existing) });
              return;
            }
          }

          if (ch === "swarm") {
            if (op === "get" || op === "subscribe") {
              const canonicalBrain = validatePathOrThrow(data.brain, "brain");
              const afterRev = parseIntParam(data.afterRev, "afterRev");
              if (afterRev !== null && afterRev < 0) throw new SwarmHttpError(400, "afterRev must be non-negative");
              const snap = swarm.summarizeSwarm(canonicalBrain, afterRev);

              if (op === "subscribe") {
                if (!swarmSubs.has(canonicalBrain)) {
                  const subState = { lastRev: snap.rev, unsub: null };
                  subState.unsub = subscriptions.acquireSwarmWatcher(canonicalBrain, snap.swarmDir, (watcherSnap) => {
                    let delta;
                    const hasReset =
                      Number.isFinite(watcherSnap?.resetAtRev) && watcherSnap.resetAtRev > subState.lastRev;
                    if (
                      watcherSnap &&
                      Array.isArray(watcherSnap.posts) &&
                      subState.lastRev <= watcherSnap.rev &&
                      !watcherSnap.reset &&
                      !hasReset
                    ) {
                      delta =
                        subState.lastRev === 0
                          ? watcherSnap
                          : {
                              ...watcherSnap,
                              posts: watcherSnap.posts.filter((entry) => entry.rev > subState.lastRev),
                            };
                    } else {
                      delta = swarm.summarizeSwarm(canonicalBrain, subState.lastRev);
                    }
                    subState.lastRev = delta.rev;
                    client.sendEvent("swarm", "swarm.delta", delta, `swarm.delta:${canonicalBrain}`);
                  });
                  swarmSubs.set(canonicalBrain, subState);
                } else {
                  swarmSubs.get(canonicalBrain).lastRev = snap.rev;
                }
              }
              sendOk(id, "swarm", op, snap);
              return;
            }
            if (op === "unsubscribe") {
              const canonicalBrain = validatePathOrThrow(data.brain, "brain");
              const existing = swarmSubs.get(canonicalBrain);
              if (existing) {
                existing.unsub();
                swarmSubs.delete(canonicalBrain);
              }
              sendOk(id, "swarm", "unsubscribe", { brain: canonicalBrain, unsubscribed: Boolean(existing) });
              return;
            }
          }

          if (ch === "inventory") {
            if (op === "get" || op === "subscribe") {
              const snap = subscriptions.readInventorySnapshot();
              if (op === "subscribe" && !inventoryUnsub) {
                inventoryUnsub = subscriptions.acquireInventoryWatcher((delta) => {
                  client.sendEvent("inventory", "inventory.delta", delta, "inventory.delta");
                });
              }
              sendOk(id, "inventory", op, snap);
              return;
            }
            if (op === "unsubscribe") {
              const had = Boolean(inventoryUnsub);
              inventoryUnsub?.();
              inventoryUnsub = null;
              sendOk(id, "inventory", "unsubscribe", { unsubscribed: had });
              return;
            }
          }

          if (ch === "unread") {
            if (op === "get" || op === "subscribe") {
              const agentId = typeof data.agentId === "string" ? data.agentId : null;
              const state = unread.getState(agentId);
              sendOk(id, "unread", op, op === "subscribe" ? { ...state, subscribed: true } : state);
              return;
            }
            if (op === "unsubscribe") {
              sendOk(id, "unread", "unsubscribe", { unsubscribed: true });
              return;
            }
            if (op === "set") {
              const res = unread.applyMutation(data);
              sendOk(id, "unread", "set", {
                revision: res.revision,
                markAllReadAt: res.markAllReadAt,
                watermarks: res.watermarks,
              });
              return;
            }
            if (op === "markAll") {
              const res = unread.applyMutation({ ...data, op: "markAllRead" });
              sendOk(id, "unread", "markAll", {
                revision: res.revision,
                markAllReadAt: res.markAllReadAt,
                watermarks: res.watermarks,
              });
              return;
            }
          }

          sendErr(id, ch || "unknown", op || "unknown", 404, `unsupported channel/op: ${ch}.${op}`);
        } catch (error) {
          if (
            error instanceof StoreHttpError ||
            error instanceof BlobHttpError ||
            error instanceof SwarmHttpError ||
            error instanceof UnreadHttpError
          ) {
            sendErr(id, ch, op, error.status, error.message);
            return;
          }
          sendErr(id, ch, op, 500, error?.message ?? "internal server error");
        }
      },
    };
  }

  return {
    attachWebSocketClient,
  };
}
