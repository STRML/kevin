// Whether this Mac can send to Apple, for the app to show (ADR 0069). The
// Helper writes `apns-status.json` beside the registrations: the version, one word
// and the time it last looked, never the key's content, path or id.

import { renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { effectiveRelayUrl } from "../notification-config.js";
import { readApnsConfig } from "./apns-config.js";

const STATUS_FILE = "apns-status.json";
const EVERY_MS = 30_000;

/** "ready" (direct apns.json or active Push Relay fallback), "missing", or "unreadable". */
export function apnsStateOf({ problem, state }, relayUrl = null) {
  if (problem === undefined) return "ready";
  if (state === "missing" && typeof relayUrl === "string" && relayUrl.length > 0) return "ready";
  return state;
}

function writeStatus(directory, apns) {
  const path = join(directory, STATUS_FILE);
  const temp = `${path}.${process.pid}.tmp`;
  writeFileSync(temp, JSON.stringify({ v: 1, apns, updated_at: Math.floor(Date.now() / 1000) }), { mode: 0o600 });
  renameSync(temp, path);
}

/**
 * Looks now and every `everyMs`, so a key added or repaired shows without a
 * restart, and `updated_at` shows a Helper that stopped. Returns the stop
 * function. Never throws.
 */
export function keepApnsStatus({ directory, log = () => {}, everyMs = EVERY_MS }) {
  let last = null;
  let lastWriteFailure = null;
  const look = () => {
    const apns = apnsStateOf(readApnsConfig(directory), effectiveRelayUrl(directory));
    if (apns !== last) log(`APNs key: ${apns}`);
    last = apns;
    try {
      writeStatus(directory, apns);
      lastWriteFailure = null;
    } catch (error) {
      const failure = `cannot write ${STATUS_FILE}: ${error.code ?? error.name}`;
      if (failure !== lastWriteFailure) log(failure);
      lastWriteFailure = failure;
    }
  };
  look();
  const timer = setInterval(look, everyMs);
  timer.unref();
  return () => clearInterval(timer);
}
