// The end of an Agent's own transcript: Claude Code's and Codex's session files.
// Only the file named for the session is read, only its last 512 KB, and only a
// regular file the user owns, reached from the Agent's folder through no link.

import { constants, existsSync, readdirSync } from "node:fs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { basename, dirname, join, relative, sep } from "node:path";

const TAIL_BYTES = 512 * 1024;
/** How far back a read may go for the last words of an idle pane. */
export const DEEPEST_TAIL_BYTES = 4 * 1024 * 1024;
const PROJECT_LIMIT = 2000;
const SESSION_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const DAY_MS = 24 * 60 * 60 * 1000;

export const isSessionId = (value) => typeof value === "string" && SESSION_ID.test(value) && !value.includes("..");

/** What stands at `path` under `root`, or null where any step to it is a link or leaves `root`. */
export async function reached(root, path) {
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

const stampOf = (status) => `${status.size}:${status.mtimeMs}`;

/**
 * The JSON lines at the end of `path` with a stamp of the file as read, or null
 * for a file that may not be read. With `known` equal to the file's stamp the
 * lines are left unread and `unchanged` is set.
 */
export async function readTail(root, path, { beforeOpen = () => {}, known = null, bytes = TAIL_BYTES } = {}) {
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
    const stamp = stampOf(status);
    if (stamp === known) return { stamp, unchanged: true, entries: null, size: status.size, mtimeMs: status.mtimeMs };
    const from = Math.max(0, status.size - Math.min(bytes, DEEPEST_TAIL_BYTES));
    const buffer = Buffer.alloc(status.size - from);
    const { bytesRead } = await file.read(buffer, 0, buffer.length, from);
    // The first line may be cut short, and the last still being written.
    const lines = buffer.toString("utf8", 0, bytesRead).split("\n").slice(from > 0 ? 1 : 0, -1);
    const entries = lines.flatMap((line) => {
      try {
        return [JSON.parse(line)];
      } catch {
        return [];
      }
    });
    return { stamp, unchanged: false, entries, size: status.size, mtimeMs: status.mtimeMs, from };
  } catch {
    return null;
  } finally {
    await file?.close().catch(() => {});
  }
}

/** The JSON lines at the end of `path`, or null for a file that may not be read. */
export async function tailOf(root, path, options) {
  return (await readTail(root, path, options))?.entries ?? null;
}

const folderNames = async (path) => {
  try {
    const entries = await readdir(path, { withFileTypes: true });
    return entries.filter((entry) => entry.isDirectory()).map((entry) => entry.name);
  } catch {
    return [];
  }
};

/**
 * Claude Code's transcript: the working folder's project first, then the rest.
 * `known` is what an earlier read of this session returned (`path` and `stamp`).
 */
export async function claudeTail({ configDir, sessionId, cwd, known = null, bytes }) {
  if (!isSessionId(sessionId)) return null;
  const projects = join(configDir, "projects");
  const read = async (path, stamp) => {
    const tail = await readTail(projects, path, { known: stamp, bytes });
    return tail === null ? null : { ...tail, path };
  };
  if (known?.path) {
    const again = await read(known.path, known.stamp);
    if (again !== null) return again;
  }
  // The CLI's key (ClaudeProjectKey.swift). One too long to be exact is found by the listing.
  const guess = typeof cwd === "string" ? cwd.normalize("NFC").replace(/[^A-Za-z0-9]/g, "-") : null;
  const others = await folderNames(projects);
  const folders = [...new Set([...(guess === null ? [] : [guess]), ...others.slice(0, PROJECT_LIMIT)])];
  for (const folder of folders) {
    const found = await read(join(projects, folder, `${sessionId}.jsonl`), null);
    if (found !== null) return found;
  }
  return null;
}

export async function claudeEntries(options) {
  return (await claudeTail(options))?.entries ?? null;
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

export async function codexTail({ codexHome, sessionId, known = null, bytes }) {
  if (!isSessionId(sessionId)) return null;
  const sessions = join(codexHome, "sessions");
  const read = async (path, stamp) => {
    const tail = await readTail(sessions, path, { known: stamp, bytes });
    return tail === null ? null : { ...tail, path };
  };
  if (known?.path) {
    const again = await read(known.path, known.stamp);
    if (again !== null) return again;
  }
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
    if (name !== undefined) return read(join(sessions, day, name), null);
  }
  return null;
}

function agyBrainTarget(transcriptPath, sessionId) {
  if (typeof transcriptPath !== "string" || transcriptPath === "") return null;
  if (basename(transcriptPath) === sessionId) {
    return {
      root: dirname(transcriptPath),
      path: join(transcriptPath, ".system_generated", "logs", "transcript_full.jsonl"),
    };
  }
  const logs = dirname(transcriptPath);
  const sys = dirname(logs);
  const folder = dirname(sys);
  if (
    basename(transcriptPath) === "transcript_full.jsonl" &&
    basename(logs) === "logs" &&
    basename(sys) === ".system_generated" &&
    basename(folder) === sessionId
  ) {
    return { root: dirname(folder), path: transcriptPath };
  }
  return null;
}

/**
 * Candidate Antigravity brain directories under `home` (`~/.gemini/...`,
 * optional `AGY_HOME`, and any `~/.agy*` profile directory containing a brain folder).
 */
export function agyBrainHomes(home, agyHomeEnv = process.env.AGY_HOME) {
  const roots = [];
  const seen = new Set();
  const push = (dir) => {
    if (typeof dir === "string" && dir !== "" && !seen.has(dir)) {
      seen.add(dir);
      roots.push(dir);
    }
  };
  push(join(home, ".gemini", "antigravity-cli", "brain"));
  if (typeof agyHomeEnv === "string" && agyHomeEnv.trim() !== "") {
    const trimmed = agyHomeEnv.trim();
    push(trimmed.endsWith("brain") ? trimmed : join(trimmed, ".gemini", "antigravity-cli", "brain"));
  }
  try {
    for (const entry of readdirSync(home, { withFileTypes: true })) {
      if (entry.name.startsWith(".agy") && (entry.isDirectory() || entry.isSymbolicLink())) {
        const brain = join(home, entry.name, ".gemini", "antigravity-cli", "brain");
        if (existsSync(brain)) push(brain);
      }
    }
  } catch {
    // Ignore unreadable home; default ~/.gemini and explicit transcriptPath still work.
  }
  return roots;
}

/** Antigravity's step log: `brain/<session>/.system_generated/logs/transcript_full.jsonl`, found by the session or seeded path. */
export async function agyTail({ agyHome, sessionId, transcriptPath = null, extraHomes = [], known = null, bytes }) {
  if (!isSessionId(sessionId)) return null;
  const read = async (root, path, stamp) => {
    const tail = await readTail(root, path, { known: stamp, bytes });
    return tail === null ? null : { ...tail, path };
  };
  if (known?.path) {
    const knownTarget = agyBrainTarget(known.path, sessionId);
    const again = await read(knownTarget?.root ?? agyHome, known.path, known.stamp);
    if (again !== null) return again;
  }
  const candidates = [];
  const seen = new Set();
  const add = (target) => {
    if (target === null || seen.has(target.path)) return;
    seen.add(target.path);
    candidates.push(target);
  };
  add(agyBrainTarget(transcriptPath, sessionId));
  for (const root of [agyHome, ...extraHomes]) {
    if (typeof root === "string" && root !== "") {
      add({ root, path: join(root, sessionId, ".system_generated", "logs", "transcript_full.jsonl") });
    }
  }
  for (const candidate of candidates) {
    const found = await read(candidate.root, candidate.path, null);
    if (found !== null) return found;
  }
  return null;
}

export async function codexEntries(options) {
  return (await codexTail(options))?.entries ?? null;
}
