import { createHash } from "node:crypto";

/**
 * The `apns-collapse-id` that lets a newer status replace an older notification
 * for the same pane. Keyed by the device's Notification Key so it stays opaque:
 * whoever carries it can neither read nor dictionary-guess the pane id behind
 * it. 16 bytes -> 22 chars, well under APNs' 64-byte cap.
 */
export function collapseKeyFor(key, paneId) {
  return createHash("sha256")
    .update(key)
    .update("HERDR-NOTIFY-COLLAPSE:")
    .update(paneId, "utf8")
    .digest()
    .subarray(0, 16)
    .toString("base64url");
}
