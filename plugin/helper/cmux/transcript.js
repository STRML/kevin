// The end of an Agent's own transcript: Claude Code's and Codex's session files.
// Only the file named for the session is read, only its last 512 KB, and only a
// regular file the user owns, reached from the Agent's folder through no link.

import { constants } from "node:fs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { join, relative, sep } from "node:path";

const TAIL_BYTES = 512 * 1024;
const PROJECT_LIMIT = 2000;
const SESSION_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const DAY_MS = 24 * 60 * 60 * 1000;

export const isSessionId = (value) => typeof value === "string" && SESSION_ID.test(value) && !value.includes("..");

/** What stands at `path` under `root`, or null where any step to it is a link or leaves `root`. */
async function reached(root, path) {
  let step = root;
  let status = null;
  for (const name of relative(root, path).split(sep)) {
    if (name === "..") return null;
    step = join(step, name);
    status = await lstat(step);
    if (status.isSymbolicLink()) return null;
  }
  return status;
}

/** The JSON lines at the end of `path`, or null for a file that may not be read. */
export async function tailOf(root, path, { beforeOpen = () => {} } = {}) {
  let file;
  try {
    // The root may itself be a link: the user's own choice of folder.
    const inside = await realpath(root);
    const target = join(inside, relative(root, path));
    if ((await reached(inside, target)) === null) return null;
    beforeOpen();
    // No link at the end, and no wait on a pipe put where the file should be.
    file = await open(target, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const status = await file.stat();
    // A folder on the way may have changed since: what is open must still be what the path reaches.
    const now = await reached(inside, target);
    if (now === null || now.ino !== status.ino || now.dev !== status.dev) return null;
    if (!status.isFile() || status.uid !== process.getuid()) return null;
    const from = Math.max(0, status.size - TAIL_BYTES);
    const buffer = Buffer.alloc(status.size - from);
    const { bytesRead } = await file.read(buffer, 0, buffer.length, from);
    // The first line may be cut short, and the last still being written.
    const lines = buffer.toString("utf8", 0, bytesRead).split("\n").slice(from > 0 ? 1 : 0, -1);
    return lines.flatMap((line) => {
      try {
        return [JSON.parse(line)];
      } catch {
        return [];
      }
    });
  } catch {
    return null;
  } finally {
    await file?.close().catch(() => {});
  }
}

const folderNames = async (path) => {
  try {
    const entries = await readdir(path, { withFileTypes: true });
    return entries.filter((entry) => entry.isDirectory()).map((entry) => entry.name);
  } catch {
    return [];
  }
};

/** Claude Code's transcript: the working folder's project first, then the rest. */
export async function claudeEntries({ configDir, sessionId, cwd }) {
  if (!isSessionId(sessionId)) return null;
  const projects = join(configDir, "projects");
  // The CLI's key (ClaudeProjectKey.swift). One too long to be exact is found by the listing.
  const guess = typeof cwd === "string" ? cwd.normalize("NFC").replace(/[^A-Za-z0-9]/g, "-") : null;
  const others = await folderNames(projects);
  const folders = [...new Set([...(guess === null ? [] : [guess]), ...others.slice(0, PROJECT_LIMIT)])];
  for (const folder of folders) {
    const entries = await tailOf(projects, join(projects, folder, `${sessionId}.jsonl`));
    if (entries !== null) return entries;
  }
  return null;
}

// A Codex thread id is a UUIDv7, whose first 48 bits say when it began.
function rolloutDays(sessionId) {
  const hex = sessionId.replaceAll("-", "");
  if (!/^[0-9a-f]{12}7/i.test(hex)) return [];
  const began = Number.parseInt(hex.slice(0, 12), 16);
  const two = (value) => String(value).padStart(2, "0");
  return [0, -1, 1].map((offset) => {
    const day = new Date(began + offset * DAY_MS);
    return join(String(day.getFullYear()), two(day.getMonth() + 1), two(day.getDate()));
  });
}

export async function codexEntries({ codexHome, sessionId }) {
  if (!isSessionId(sessionId)) return null;
  const sessions = join(codexHome, "sessions");
  for (const day of rolloutDays(sessionId)) {
    let names;
    try {
      names = await readdir(join(sessions, day));
    } catch {
      continue;
    }
    const name = names.find(
      (entry) =>
        entry.startsWith("rollout-") && (entry.endsWith(`-${sessionId}.jsonl`) || entry.includes(`-${sessionId}_`)),
    );
    if (name !== undefined) return tailOf(sessions, join(sessions, day, name));
  }
  return null;
}
