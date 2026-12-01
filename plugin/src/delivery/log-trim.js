// Keeping `helper.log` bounded. launchd holds it open for appending as the
// service's output, so renaming it would only move where that output goes:
// the file is cut down in place to its newest lines.

import { closeSync, fstatSync, ftruncateSync, openSync, readSync, writeSync } from "node:fs";
import { join } from "node:path";

const LOG_FILE = "helper.log";
const LIMITS = { maxBytes: 1024 * 1024, keepBytes: 256 * 1024 };
const EVERY_MS = 60 * 60 * 1000;

export function trimLog(path, { maxBytes, keepBytes } = LIMITS) {
  let descriptor;
  try {
    descriptor = openSync(path, "r+");
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  try {
    const { size } = fstatSync(descriptor);
    if (size <= maxBytes) return;
    const buffer = Buffer.alloc(keepBytes);
    const read = readSync(descriptor, buffer, 0, keepBytes, size - keepBytes);
    const tail = buffer.subarray(0, read);
    const wholeLines = tail.subarray(tail.indexOf("\n") + 1);
    ftruncateSync(descriptor, 0);
    writeSync(descriptor, wholeLines, 0, wholeLines.length, 0);
  } finally {
    closeSync(descriptor);
  }
}

/** Trims the Helper `directory`'s log now and every hour. Returns what stops it. */
export function keepLogBounded(directory, { everyMs = EVERY_MS, ...limits } = {}) {
  const bounds = { ...LIMITS, ...limits };
  const trim = () => {
    try {
      trimLog(join(directory, LOG_FILE), bounds);
    } catch (error) {
      console.log(`could not trim ${LOG_FILE}: ${error.code ?? error.message}`);
    }
  };
  trim();
  const timer = setInterval(trim, everyMs);
  timer.unref();
  return () => clearInterval(timer);
}
