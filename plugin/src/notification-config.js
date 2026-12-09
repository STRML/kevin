import { readFileSync } from "node:fs";
import { join } from "node:path";

// The upstream project's relay, under every name it has had. This fork's app is
// signed under another team, so none of them can reach it, and a config still
// naming one reads as naming no relay.
export const RETIRED_RELAY_HOSTS = new Set([
  "heeler-apns.bybee.dev",
  "herdr-apns.bybee.dev",
  "herdr-push-relay.69709991236.workers.dev",
]);
// Deployed Kevin Cloudflare Worker Push Relay: gives public App Store users
// out-of-the-box end-to-end encrypted push notifications without an APNs .p8 key.
// Users with a local `apns.json` send directly to APNs instead, and setting
// `"relay_url": ""` in `notify.json` disables the relay completely.
export const DEFAULT_KEVIN_RELAY_URL = "https://kevin-push-relay.sreed.workers.dev";
const DEFAULT_DEBOUNCE_MS = 5000;
const DEFAULT_ACTIVITY_DEBOUNCE_MS = 1500;
const DEFAULT_RETRY_DELAY_MS = 1000;

function normalizeRelayURL(value) {
  if (typeof value !== "string") return null;
  const normalized = value.trim().replace(/\/+$/, "");
  if (!URL.canParse(normalized)) return null;
  const { protocol, hostname } = new URL(normalized);
  if (protocol !== "http:" && protocol !== "https:") return null;
  // A trailing root dot names the same host.
  return RETIRED_RELAY_HOSTS.has(hostname.replace(/\.+$/, "")) ? null : normalized;
}

/**
 * Read the plugin-side `notify.json`. `relayUrl` is the self-built Push Relay
 * the Herdr TUI hooks send through, or null, and then they send nothing. The
 * Host Helper reads only the delays: it sends to APNs itself (ADR 0069).
 */
export function readNotificationConfig(configDir) {
  let parsed;
  try {
    parsed = JSON.parse(readFileSync(join(configDir, "notify.json"), "utf8"));
  } catch {
    parsed = {};
  }
  const positiveInt = (value, fallback) =>
    Number.isInteger(value) && value >= 0 ? value : fallback;
  return {
    relayUrl: normalizeRelayURL(parsed.relay_url),
    debounceMs: positiveInt(parsed.debounce_ms, DEFAULT_DEBOUNCE_MS),
    activityDebounceMs: positiveInt(parsed.activity_debounce_ms, DEFAULT_ACTIVITY_DEBOUNCE_MS),
    retryDelayMs: positiveInt(parsed.retry_delay_ms, DEFAULT_RETRY_DELAY_MS),
  };
}

/**
 * Effective Push Relay URL for the Host Helper fallback when `apns.json` is
 * absent:
 * - explicit `notify.json` `relay_url: ""` or `null` disables the relay (direct APNs only);
 * - explicit valid `notify.json` `relay_url` wins;
 * - otherwise Kevin's hosted default relay (`DEFAULT_KEVIN_RELAY_URL`) is used.
 */
export function effectiveRelayUrl(configDir, defaultUrl = DEFAULT_KEVIN_RELAY_URL) {
  let parsed = {};
  try {
    parsed = JSON.parse(readFileSync(join(configDir, "notify.json"), "utf8"));
  } catch {
    parsed = {};
  }
  if (Object.hasOwn(parsed, "relay_url")) {
    if (parsed.relay_url === "" || parsed.relay_url === null) return null;
    const configured = normalizeRelayURL(parsed.relay_url);
    if (configured !== null) return configured;
  }
  return normalizeRelayURL(defaultUrl);
}
