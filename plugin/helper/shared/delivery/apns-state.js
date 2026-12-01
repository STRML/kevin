// Whether this Mac can send to Apple, for the app to show (ADR 0069). The
// Helper writes `apns-state.json` beside the registrations: the version and one
// word, never the key's content, path or id. The app counts a file that is
// absent or does not parse as not reported, as an older Helper's would be.

import { existsSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { readApnsConfig } from "./apns-config.js";

const STATE_FILE = "apns-state.json";
const EVERY_MS = 30_000;

/** "ready", "missing" (no apns.json) or "unreadable" (apns.json or its key is there but not usable). */
export function apnsStateOf({ problem, state }) {
  return problem === undefined ? "ready" : state;
}

function writeState(directory, apns) {
  const path = join(directory, STATE_FILE);
  const temp = `${path}.${process.pid}.tmp`;
  writeFileSync(temp, JSON.stringify({ v: 1, apns }), { mode: 0o600 });
  renameSync(temp, path);
}

/**
 * Looks now and every `everyMs`, and writes when the state changes or the file
 * is gone, so a key added or repaired shows without a restart. Returns the stop
 * function. Never throws.
 */
export function keepApnsState({ directory, log = () => {}, everyMs = EVERY_MS }) {
  let written = null;
  let lastFailure = null;
  const look = () => {
    const apns = apnsStateOf(readApnsConfig(directory));
    if (apns === written && existsSync(join(directory, STATE_FILE))) return;
    try {
      writeState(directory, apns);
      if (apns !== written) log(`APNs key: ${apns}`);
      written = apns;
      lastFailure = null;
    } catch (error) {
      const failure = `cannot write ${STATE_FILE}: ${error.code ?? error.name}`;
      if (failure !== lastFailure) log(failure);
      lastFailure = failure;
    }
  };
  look();
  const timer = setInterval(look, everyMs);
  timer.unref();
  return () => clearInterval(timer);
}
