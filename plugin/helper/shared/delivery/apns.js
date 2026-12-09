// Sending from the Host straight to APNs, with the owner's key (ADR 0069).
//
// Nothing stands between this and Apple, so this is what keeps a failure from
// becoming a storm: sends to one token go one at a time, a failed send pauses
// what it failed on for a growing while, and a send during a pause is refused
// without a request. Replacing `apns.json` or its key ends every pause.

import { resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

import { effectiveRelayUrl, readNotificationConfig } from "../notification-config.js";
import { deriveKeyId } from "../seal-envelope.js";
import { sendFittingActivity } from "./activity-fit.js";
import { readApnsConfig } from "./apns-config.js";
import { apnsConnections } from "./apns-connections.js";
import { providerTokens } from "./apns-token.js";
import { storeEnvironment } from "./registrations.js";

const SEND_ATTEMPTS = 3;
const REQUEST_TIMEOUT_MS = 10_000;
const PAUSE_CEILING_MS = 15 * 60 * 1000;
const PAYLOAD_LIMIT_BYTES = 4096;
const STALE_AFTER_SECONDS = 900;
const OTHER_ENVIRONMENT = { production: "sandbox", sandbox: "production" };
// The Live Activity registrations are held to the same shape (registrations.js).
const TOKEN_PATTERN = /^[0-9a-f]{16,1024}$/;
// The Notification Service Extension rewrites this; iOS shows it only if that fails.
const FALLBACK_ALERT = { title: "Kevin", body: "Agent update" };

/**
 * `code` is "unconfigured", "bad_token", "bad_env", "too_large",
 * "unreachable", "rejected" or, for a send refused during a pause,
 * "backing_off". `retryInMs` is how long the pause that now holds a send back
 * lasts, where there is one.
 */
export class ApnsError extends Error {
  constructor(code, message, retryInMs) {
    super(message);
    this.name = "ApnsError";
    this.code = code;
    this.retryInMs = retryInMs;
  }
}

function reasonIn(body) {
  try {
    const { reason } = JSON.parse(body);
    return typeof reason === "string" ? reason : "";
  } catch {
    return "";
  }
}

/** What APNs's answer calls for: an outcome, or a failure and what it fails. */
function verdictOn({ status, body }) {
  const reason = reasonIn(body);
  if (status === 200) return { outcome: "ok" };
  if (status === 410) return { outcome: "pruned" };
  // Also what a good token gets from the other environment's origin.
  if (status === 400 && reason === "BadDeviceToken") return { outcome: "wrong_env" };
  if (status === 413) return { outcome: "too_large" };
  const detail = `APNs answered ${status} ${reason}`.trimEnd();
  const failure = { code: "rejected", detail, scope: "device", canRetry: false };
  if (status === 403) {
    return { failure: { ...failure, scope: "provider" }, isExpiredToken: reason === "ExpiredProviderToken" };
  }
  if (reason === "TooManyProviderTokenUpdates") return { failure: { ...failure, scope: "provider" } };
  if (status >= 500) return { failure: { ...failure, scope: "origin", canRetry: true } };
  if (status === 429) return { failure: { ...failure, canRetry: true } };
  return { failure };
}

/** The wait a `Retry-After` header asks, in seconds or as a date; null without one. */
function retryAfterMs(header, nowMs) {
  if (header === undefined) return null;
  const wait = /^\s*\d+\s*$/.test(header) ? Number(header) * 1000 : Date.parse(header) - nowMs;
  return wait > 0 ? wait : 0;
}

const deviceScope = ({ env, token }) => `${env} ${token}`;

function activityPayload(envelope, { event, timestamp, counts }) {
  const aps = { timestamp, event, "content-state": { counts, envelope: JSON.parse(envelope) } };
  if (event === "end") return JSON.stringify({ aps: { ...aps, "dismissal-date": timestamp } });
  const { blocked, working, done } = counts;
  const relevance = blocked >= 1 ? 3 : working >= 1 ? 2 : done >= 1 ? 1 : 0;
  return JSON.stringify({
    aps: { ...aps, "relevance-score": relevance, "stale-date": timestamp + STALE_AFTER_SECONDS },
  });
}

/**
 * A sender for the Helper `directory` holding `apns.json`. `now`, `sleep` and
 * `requestTimeoutMs` are for tests.
 */
export function createApnsSender({
  directory,
  log = () => {},
  now = Date.now,
  sleep = delay,
  requestTimeoutMs = REQUEST_TIMEOUT_MS,
  defaultRelayUrl,
  fetchImpl = globalThis.fetch,
}) {
  const connections = apnsConnections();
  const tokens = providerTokens(now);
  const pauses = new Map();
  const lanes = new Map();
  let lastProblem = null;
  let fingerprint = null;
  let pauseCount = 0;

  function currentDelivery() {
    const result = readApnsConfig(directory);
    if (result.problem === undefined) {
      lastProblem = null;
      const key = `direct:${result.config.fingerprint}`;
      if (key !== fingerprint) pauses.clear();
      fingerprint = key;
      return { kind: "direct", config: result.config };
    }
    if (result.state === "missing") {
      const relayUrl = effectiveRelayUrl(directory, defaultRelayUrl);
      if (relayUrl !== null) {
        lastProblem = null;
        const key = `relay:${relayUrl}`;
        if (key !== fingerprint) pauses.clear();
        fingerprint = key;
        return { kind: "relay", relayUrl };
      }
    }
    if (result.problem !== lastProblem) log(`APNs: ${result.problem}; sending no pushes`);
    lastProblem = result.problem;
    return null;
  }

  function requiredDelivery() {
    const delivery = currentDelivery();
    if (delivery === null) throw new ApnsError("unconfigured", `APNs: ${lastProblem}; nothing was sent`);
    return delivery;
  }

  function pause(scope, delayMs, atLeastMs) {
    const failures = (pauses.get(scope)?.failures ?? 0) + 1;
    const growing = Math.max(delayMs, 1) * 4 * 2 ** failures;
    pauseCount += 1;
    const waitMs = Math.min(Math.max(growing, atLeastMs), PAUSE_CEILING_MS);
    pauses.set(scope, { failures, until: now() + waitMs, order: pauseCount });
    return waitMs;
  }

  /** A success ends the pauses it was sent after, and none set while it was on its way. */
  function endPauses(scopes, sentAfter) {
    for (const scope of scopes) {
      if (pauses.get(scope)?.order <= sentAfter) pauses.delete(scope);
    }
  }

  async function transmitViaRelay({ env, token, key }, { relayBody }, relayUrl) {
    const scopes = { origin: `relay ${relayUrl}`, device: deviceScope({ env, token }) };
    const who = `push for device ${deriveKeyId(key)}`;
    const delayMs = readNotificationConfig(directory).retryDelayMs;
    const payload = JSON.stringify({ ...relayBody, token, env });

    for (let attempt = 1; ; attempt += 1) {
      const heldMs = Math.max(...Object.values(scopes).map((scope) => (pauses.get(scope)?.until ?? 0) - now()));
      if (heldMs > 0) throw new ApnsError("backing_off", `${who} held back after a failure`, heldMs);
      const sentAfter = pauseCount;
      let verdict;
      let askedWaitMs = null;
      try {
        const response = await fetchImpl(`${relayUrl}/push`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: payload,
          signal: AbortSignal.timeout(requestTimeoutMs),
        });
        const body = await response.text().catch(() => "");
        verdict = verdictOn({ status: response.status, body });
        askedWaitMs = retryAfterMs(response.headers?.get?.("retry-after") ?? undefined, now());
      } catch (error) {
        const detail = `Push Relay unreachable: ${error.code ?? error.message}`;
        verdict = { failure: { code: "unreachable", detail, scope: "origin", canRetry: true } };
      }
      const { outcome, failure } = verdict;
      if (outcome !== undefined) {
        if (outcome === "ok") endPauses(Object.values(scopes), sentAfter);
        return outcome;
      }
      if (failure.canRetry && askedWaitMs === null && attempt < SEND_ATTEMPTS) {
        await sleep(delayMs * 2 ** (attempt - 1));
        continue;
      }
      const scopeKey = scopes[failure.scope] ?? scopes.origin;
      const waitMs = pause(scopeKey, delayMs, askedWaitMs ?? 0);
      throw new ApnsError(failure.code, `${who} failed: ${failure.detail}`, waitMs);
    }
  }

  async function transmit({ env, token, key }, payloadSpec) {
    const delivery = requiredDelivery();
    if (delivery.kind === "relay") {
      return transmitViaRelay({ env, token, key }, payloadSpec, delivery.relayUrl);
    }
    const { config } = delivery;
    const { headers, body } = payloadSpec.direct(config);
    const origin = config.origins[env];
    // A key may be issued for one environment, so its refusal is that origin's.
    const scopes = { provider: `provider ${origin}`, origin, device: deviceScope({ env, token }) };
    const who = `push for device ${deriveKeyId(key)}`;
    const delayMs = readNotificationConfig(directory).retryDelayMs;
    let hasSignedAgain = false;

    for (let attempt = 1; ; attempt += 1) {
      const heldMs = Math.max(...Object.values(scopes).map((scope) => (pauses.get(scope)?.until ?? 0) - now()));
      if (heldMs > 0) throw new ApnsError("backing_off", `${who} held back after a failure`, heldMs);
      const jwt = tokens.for(config);
      const request = {
        ":path": `/3/device/${token}`,
        authorization: `bearer ${jwt}`,
        "apns-topic": config.topic,
        ...headers,
      };
      const sentAfter = pauseCount;
      let verdict;
      let askedWaitMs = null;
      try {
        const answer = await connections.post(origin, request, body, requestTimeoutMs);
        if (answer.unconfirmed) {
          // A repeated alert alerts again; a repeated Live Activity push shows the same state.
          if (headers["apns-push-type"] !== "alert") throw new Error("no answer on a closing connection");
          log(`APNs: ${who} got no answer on a closing connection; not sending it again`);
          return "unconfirmed";
        }
        verdict = verdictOn(answer);
        askedWaitMs = retryAfterMs(answer.headers["retry-after"], now());
      } catch (error) {
        const detail = `APNs unreachable: ${error.code ?? error.message}`;
        verdict = { failure: { code: "unreachable", detail, scope: "origin", canRetry: true } };
      }
      const { outcome, failure, isExpiredToken } = verdict;
      if (outcome !== undefined) {
        if (outcome === "ok") endPauses(Object.values(scopes), sentAfter);
        return outcome;
      }
      if (isExpiredToken && !hasSignedAgain && tokens.discard(jwt)) {
        hasSignedAgain = true;
        attempt -= 1;
        continue;
      }
      if (failure.canRetry && askedWaitMs === null && attempt < SEND_ATTEMPTS) {
        await sleep(delayMs * 2 ** (attempt - 1));
        continue;
      }
      const waitMs = pause(scopes[failure.scope], delayMs, askedWaitMs ?? 0);
      throw new ApnsError(failure.code, `${who} failed: ${failure.detail}`, waitMs);
    }
  }

  function remember({ env, token, key }) {
    try {
      storeEnvironment(directory, token, env);
    } catch (error) {
      log(`APNs: could not store the environment for device ${deriveKeyId(key)}: ${error.code ?? error.name}`);
    }
  }

  /**
   * Sends to the device's environment, and to the other when that one calls the
   * token bad: an Xcode build holds a sandbox token and a TestFlight build a
   * production one. Only a token both refuse is dead. Resolves with the outcome
   * and the environment that gave it.
   */
  async function transmitToEither(device, request) {
    const outcome = await transmit(device, request);
    if (outcome !== "wrong_env") return { outcome, env: device.env };
    const other = { ...device, env: OTHER_ENVIRONMENT[device.env] };
    let answer;
    try {
      answer = await transmit(other, request);
    } catch (error) {
      // Or every later send would ask the first environment again at once.
      pause(deviceScope(device), readNotificationConfig(directory).retryDelayMs, 0);
      throw error;
    }
    if (answer === "ok") remember(other);
    return { outcome: answer === "wrong_env" ? "pruned" : answer, env: other.env };
  }

  function refusal(code, device, why) {
    return Promise.reject(new ApnsError(code, `push for device ${deriveKeyId(device.key)} failed: ${why}`));
  }

  /** One at a time per token, so the rest learn from the first before they ask. */
  function inTurn(device, request) {
    if (!TOKEN_PATTERN.test(device.token)) return refusal("bad_token", device, "its token is not hex");
    if (!Object.hasOwn(OTHER_ENVIRONMENT, device.env)) {
      return refusal("bad_env", device, "it names no APNs environment");
    }
    const lane = lanes.get(device.token) ?? { tail: Promise.resolve(), waiting: 0, isGone: false, env: null };
    lanes.set(device.token, lane);
    lane.waiting += 1;
    const sent = lane.tail.then(async () => {
      if (lane.isGone) return "pruned";
      const { outcome, env } = await transmitToEither({ ...device, env: lane.env ?? device.env }, request);
      lane.isGone = outcome === "pruned";
      if (outcome === "ok") lane.env = env;
      // It may have arrived, so the caller must not send it again.
      return outcome === "unconfirmed" ? "ok" : outcome;
    });
    const leave = () => {
      lane.waiting -= 1;
      if (lane.waiting === 0) lanes.delete(device.token);
    };
    lane.tail = sent.then(leave, leave);
    return sent;
  }

  function delivered(outcome, device) {
    if (outcome !== "too_large") return outcome;
    throw new ApnsError("too_large", `push for device ${deriveKeyId(device.key)} failed: payload too large`);
  }

  return {
    /** Whether direct `apns.json` or a Push Relay allows sending. Logs why not, once for each reason. */
    ready: () => currentDelivery() !== null,

    /** One Agent Notification. Resolves "ok", or "pruned" for a dead token. */
    sendAlert: async (device, envelope, collapse) => {
      requiredDelivery();
      const body = JSON.stringify({
        aps: { alert: FALLBACK_ALERT, sound: "default", "mutable-content": 1 },
        envelope,
      });
      if (Buffer.byteLength(body) > PAYLOAD_LIMIT_BYTES) return delivered("too_large", device);
      const headers = { "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": collapse };
      const relayBody = collapse === undefined ? { envelope } : { envelope, collapse };
      return delivered(await inTurn(device, { direct: () => ({ headers, body }), relayBody }), device);
    },

    /**
     * One Live Activity update or end, sealing less of `plaintextObject` until
     * it fits. `request` holds its `event`, `priority`, `timestamp` and `counts`.
     */
    sendActivity: async (device, plaintextObject, request) => {
      requiredDelivery();
      const outcome = await sendFittingActivity(plaintextObject, device.key, {
        fits: (envelope) => Buffer.byteLength(activityPayload(envelope, request)) <= PAYLOAD_LIMIT_BYTES,
        send: (envelope) => {
          const relayBody = {
            kind: "liveactivity",
            event: request.event,
            priority: request.priority,
            timestamp: request.timestamp,
            counts: request.counts,
            envelope,
          };
          if (request.event === "end") relayBody.dismissal_date = request.timestamp;
          else relayBody.stale_date = request.timestamp + STALE_AFTER_SECONDS;
          return inTurn(device, {
            direct: (config) => ({
              headers: {
                "apns-topic": `${config.topic}.push-type.liveactivity`,
                "apns-push-type": "liveactivity",
                "apns-priority": String(request.priority),
              },
              body: activityPayload(envelope, request),
            }),
            relayBody,
          });
        },
      });
      return delivered(outcome, device);
    },

    close: () => connections.close(),
  };
}

const shared = new Map();

/**
 * The process's one sender for `directory`, so every listener shares its token
 * and pauses. It speaks through the last `log` any of them gave.
 */
export function apnsSender({ directory, log }) {
  const folder = resolve(directory);
  let entry = shared.get(folder);
  if (entry === undefined) {
    const made = { log: () => {} };
    made.sender = createApnsSender({ directory: folder, log: (line) => made.log(line) });
    shared.set(folder, made);
    entry = made;
  }
  if (log !== undefined) entry.log = log;
  return entry.sender;
}
