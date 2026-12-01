// Keeping `helper.log` bounded. launchd holds it open for appending as the
// service's output, so renaming it would only move where that output goes:
// the file is cut down in place to its newest lines.

import { closeSync, fstatSync, ftruncateSync, openSync, readSync, writeSync } from "node:fs";
import { join } from "node:path";

const LOG_FILE = "helper.log";
const LIMITS = { maxBytes: 1024 * 1024, keepBytes: 256 * 1024 };
const EVERY_MS = 60 * 60 * 1000;

export function trimLog(path, { maxBytes = LIMITS.maxBytes, keepBytes = LIMITS.keepBytes } = {}) {
  let descriptor;
  try {
    descriptor = openSync(path, "r+");
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  try {
    const { size } = fstatSync(descriptor);
    const from = Math.max(0, size - keepBytes);
    if (size <= maxBytes || from === 0) return;
    const buffer = Buffer.alloc(size - from);
    const read = readSync(descriptor, buffer, 0, buffer.length, from);
    const tail = buffer.subarray(0, read);
    // The first line is cut short, unless it is all there is.
    const newline = tail.indexOf("\n");
    const kept = newline === -1 || newline === tail.length - 1 ? tail : tail.subarray(newline + 1);
    ftruncateSync(descriptor, 0);
    writeSync(descriptor, kept, 0, kept.length, 0);
  } finally {
    closeSync(descriptor);
  }
}

/** Trims the Helper `directory`'s log now and every hour. Returns what stops it. */
export function keepLogBounded(directory, { everyMs = EVERY_MS, ...limits } = {}) {
  // Said once for each reason: under launchd this line lands in the log itself.
  let said = null;
  const trim = () => {
    try {
      trimLog(join(directory, LOG_FILE), limits);
      said = null;
    } catch (error) {
      const reason = error.code ?? error.message;
      if (reason !== said) console.log(`could not trim ${LOG_FILE}: ${reason}`);
      said = reason;
    }
  };
  trim();
  const timer = setInterval(trim, everyMs);
  timer.unref();
  return () => clearInterval(timer);
}
