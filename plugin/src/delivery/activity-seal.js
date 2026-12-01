// Delivering a Live Activity through a self-built Push Relay, for the Herdr TUI
// plugin's activity hook (docs/agents/live-activity-contract.md). The Host
// Helper sends to APNs itself (ADR 0069).

import { sendFittingActivity } from "./activity-fit.js";
import { sendLiveActivityPush } from "./push.js";

const APNS_PAYLOAD_BUDGET = 4096;
const RELAY_REQUEST_BUDGET = 8192;
const STALE_AFTER_SECONDS = 900;

function projectedApnsBytes(envelope, { event, timestamp, counts }) {
  const apns = {
    aps: {
      timestamp,
      event,
      "content-state": { counts, envelope: JSON.parse(envelope) },
    },
  };
  if (event === "update") apns.aps["stale-date"] = timestamp + STALE_AFTER_SECONDS;
  else apns.aps["dismissal-date"] = timestamp;
  return Buffer.byteLength(JSON.stringify(apns));
}

function relayBody({ device, event, priority, timestamp, counts, envelope }) {
  const body = {
    kind: "liveactivity",
    token: device.token,
    env: device.env,
    event,
    priority,
    timestamp,
    counts,
    envelope,
  };
  if (event === "update") body.stale_date = timestamp + STALE_AFTER_SECONDS;
  else body.dismissal_date = timestamp;
  return body;
}

function fitsRelay(envelope, request) {
  if (projectedApnsBytes(envelope, request) > APNS_PAYLOAD_BUDGET) return false;
  return Buffer.byteLength(JSON.stringify(relayBody({ ...request, envelope }))) <= RELAY_REQUEST_BUDGET;
}

/**
 * Seal `plaintextObject` for one device, send it, and keep shedding content
 * while the relay answers a 413. Returns "ok" or "pruned" (APNs 410); `config`
 * names the relay (`relayUrl`, `retryDelayMs`) and `request` the push's
 * `event`, `priority`, `timestamp` and `counts`. Conclusive failures throw.
 */
export async function deliverLiveActivity(config, device, plaintextObject, request) {
  const sized = { ...request, device };
  const outcome = await sendFittingActivity(plaintextObject, device.key, {
    fits: (envelope) => fitsRelay(envelope, sized),
    send: (envelope) => sendLiveActivityPush(config.relayUrl, relayBody({ ...sized, envelope }), config.retryDelayMs),
  });
  if (outcome === "too_large") {
    throw new Error(`push for token ${device.token.slice(0, 8)}… failed: payload too large`);
  }
  return outcome;
}
