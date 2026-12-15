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

const stampOf = (status) => `${status.dev}:${status.ino}:${status.size}:${status.mtimeMs}`;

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
    const knownStamp = typeof known === "string" ? known : known?.stamp;
    if (stamp === knownStamp) return { stamp, unchanged: true, entries: null, size: status.size, mtimeMs: status.mtimeMs };
    const maxBytes = Math.min(bytes, DEEPEST_TAIL_BYTES);
    let isIncremental =
      known?.incremental === true &&
      known.ino === status.ino &&
      known.dev === status.dev &&
      typeof known.offset === "number" &&
      known.offset >= 0 &&
      status.size >= known.offset &&
      status.size - known.offset <= maxBytes &&
      known.offset >= (known.tailSig?.length ?? 0) &&
      (known.offset === 0 || (Buffer.isBuffer(known.tailSig) && known.tailSig.length > 0));
    if (isIncremental && status.size === known.offset && known.offset === 0) {
      return {
        stamp,
        unchanged: false,
        incremental: true,
        entries: [],
        size: status.size,
        mtimeMs: status.mtimeMs,
        from: 0,
        offset: 0,
        tailSig: Buffer.alloc(0),
        ino: status.ino,
        dev: status.dev,
      };
    }
    let from = isIncremental ? known.offset : Math.max(0, status.size - maxBytes);
    let buffer;
    let bytesRead;
    if (isIncremental && known.offset > 0) {
      const sigLen = known.tailSig.length;
      const readFrom = known.offset - sigLen;
      const totalBuf = Buffer.alloc(status.size - readFrom);
      const res = await file.read(totalBuf, 0, totalBuf.length, readFrom);
      if (res.bytesRead < sigLen || !totalBuf.subarray(0, sigLen).equals(known.tailSig)) {
        // In-place rewrite on same inode: fall back to bounded full tail read.
        isIncremental = false;
        from = Math.max(0, status.size - maxBytes);
        buffer = Buffer.alloc(status.size - from);
        bytesRead = (await file.read(buffer, 0, buffer.length, from)).bytesRead;
      } else {
        buffer = totalBuf.subarray(sigLen, res.bytesRead);
        bytesRead = res.bytesRead - sigLen;
      }
    } else {
      buffer = Buffer.alloc(status.size - from);
      bytesRead = (await file.read(buffer, 0, buffer.length, from)).bytesRead;
    }
    const slice = buffer.subarray(0, bytesRead);
    const lastNewlineByte = slice.lastIndexOf(0x0a);
    const advanceBytes = lastNewlineByte >= 0 ? lastNewlineByte + 1 : 0;
    const nextOffset = from + advanceBytes;
    const tailSig =
      advanceBytes > 0
        ? Buffer.from(slice.subarray(Math.max(0, advanceBytes - 64), advanceBytes))
        : (isIncremental ? known.tailSig : Buffer.alloc(0));
    const raw = slice.toString("utf8");
    // The first line of a non-incremental mid-file slice may be cut short, and the last still being written.
    const lines = raw.split("\n").slice(!isIncremental && from > 0 ? 1 : 0, -1);
    const entries = lines.flatMap((line) => {
      try {
        return [JSON.parse(line)];
      } catch {
        return [];
      }
    });
    return {
      stamp,
      unchanged: false,
      incremental: isIncremental,
      entries,
      size: status.size,
      mtimeMs: status.mtimeMs,
      from,
      offset: nextOffset,
      tailSig,
      ino: status.ino,
      dev: status.dev,
    };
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
  if (sessionId !== null && known?.path) {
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
  if (sessionId !== null && known?.path) {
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

const AGY_BRAIN_HOMES_TTL_MS = 60_000;
const agyBrainHomesCache = new Map();

export function invalidateAgyBrainHomesCache(home = null) {
  if (home == null) {
    agyBrainHomesCache.clear();
    return;
  }
  for (const key of agyBrainHomesCache.keys()) {
    if (key.startsWith(`${home}\0`)) {
      agyBrainHomesCache.delete(key);
    }
  }
}

/**
 * Candidate Antigravity brain directories under `home` (`~/.gemini/...`,
 * optional `AGY_HOME`, and any `~/.agy*` profile directory containing a brain folder).
 */
export function agyBrainHomes(home, agyHomeEnv = process.env.AGY_HOME, { now = Date.now, ttlMs = AGY_BRAIN_HOMES_TTL_MS } = {}) {
  const cacheKey = `${home}\0${agyHomeEnv ?? ""}`;
  if (ttlMs > 0) {
    const cached = agyBrainHomesCache.get(cacheKey);
    if (cached && now() < cached.expiresAt) {
      return cached.roots;
    }
  }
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
  if (ttlMs > 0) {
    agyBrainHomesCache.set(cacheKey, { roots, expiresAt: now() + ttlMs });
  }
  return roots;
}

/** Antigravity's step log: `brain/<session>/.system_generated/logs/transcript_full.jsonl`, found by the session or seeded path. */
export async function agyTail({ agyHome, sessionId, transcriptPath = null, extraHomes = [], known = null, bytes }) {
  if (!isSessionId(sessionId)) return null;
  const read = async (root, path, knownState) => {
    const tail = await readTail(root, path, { known: knownState, bytes });
    return tail === null ? null : { ...tail, path };
  };
  if (known?.path) {
    const knownTarget = agyBrainTarget(known.path, sessionId);
    const again = await read(knownTarget?.root ?? agyHome, known.path, known);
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

const ompEncoded = (path) => path.replace(/[:/\\]/g, "-");
const ompProjectKey = (dir) => `--${ompEncoded(dir.slice(1))}--`;
const ompHomeRelativeKey = (rel) => `-${ompEncoded(rel)}`;

function ompCandidateFolders(sessions, home, cwd) {
  const folders = [];
  if (typeof cwd === "string" && cwd.startsWith("/")) {
    folders.push(join(sessions, ompProjectKey(cwd)));
    if (typeof home === "string" && home !== "" && cwd.startsWith(`${home}/`)) {
      folders.push(join(sessions, ompHomeRelativeKey(cwd.slice(home.length + 1))));
    }
  }
  return folders;
}

function ompTranscriptTarget(transcriptPath, sessionId) {
  if (typeof transcriptPath !== "string" || !transcriptPath.startsWith("/")) return null;
  const name = basename(transcriptPath);
  if (name !== `${sessionId}.jsonl` && !name.endsWith(`_${sessionId}.jsonl`)) return null;
  const projectDir = dirname(transcriptPath);
  const sessionsDir = dirname(projectDir);
  if (basename(sessionsDir) !== "sessions") return null;
  return { root: sessionsDir, path: transcriptPath };
}

/**
 * Oh My Pi's session log under `~/.omp/agent/sessions/<project>/` (or an explicit
 * seeded `transcriptPath` from `kevin-session/<pid>.json`), matched by `sessionId`
 * across `cwd`'s project folders (both absolute and home-relative) and remaining
 * project folders.
 */
export async function ompTail({ ompHome, home = null, sessionId, transcriptPath = null, cwd = null, known = null, bytes }) {
  if (!isSessionId(sessionId)) return null;
  const sessions = join(ompHome, "sessions");
  const read = async (root, path, stamp) => {
    const tail = await readTail(root, path, { known: stamp, bytes });
    return tail === null ? null : { ...tail, path };
  };
  if (known?.path) {
    const knownTarget = ompTranscriptTarget(known.path, sessionId);
    const again = await read(knownTarget?.root ?? sessions, known.path, known.stamp);
    if (again !== null) return again;
  }
  const direct = ompTranscriptTarget(transcriptPath, sessionId);
  if (direct !== null) {
    const found = await read(direct.root, direct.path, null);
    if (found !== null) return found;
  }

  const sessionRoots = [sessions];
  if (typeof home === "string" && home !== "") {
    const piSessions = join(home, ".pi", "agent", "sessions");
    if (piSessions !== sessions) sessionRoots.push(piSessions);
  }

  for (const root of sessionRoots) {
    const sessionsReal = await realpath(root).catch(() => null);
    if (sessionsReal === null) continue;
    const projectFolders = ompCandidateFolders(root, home, cwd);
    const visited = new Set();
    const queue = [];
    for (const dir of projectFolders) {
      if (!visited.has(dir)) {
        visited.add(dir);
        queue.push(dir);
      }
    }
    const others = await folderNames(root);
    for (const name of others.slice(0, PROJECT_LIMIT)) {
      const dir = join(root, name);
      if (!visited.has(dir)) {
        visited.add(dir);
        queue.push(dir);
      }
    }
    for (const dir of queue) {
      let entries;
      try {
        const targetDir = join(sessionsReal, relative(root, dir));
        if ((await reached(sessionsReal, targetDir)) === null) continue;
        entries = await readdir(targetDir, { withFileTypes: true });
      } catch {
        continue;
      }
      const match = entries.find(
        (entry) =>
          entry.isFile() &&
          (entry.name === `${sessionId}.jsonl` || entry.name.endsWith(`_${sessionId}.jsonl`)),
      );
      if (match !== undefined) {
        const found = await read(root, join(dir, match.name), null);
        if (found !== null) return found;
      }
    }
  }
  return null;
}
