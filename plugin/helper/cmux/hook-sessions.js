// Which Agent session a cmux pane holds, read from the files cmux keeps for its
// hooks (`~/.cmuxterm/{claude,codex,antigravity}-hook-sessions.json`), so that a
// pane is known right after the Helper starts and does not wait for a hook. An
// entry counts only while its process is alive and began when the entry says it
// did, which a reused process id cannot fake. Read only; nothing is logged.

import { constants } from "node:fs";
import { lstat, open } from "node:fs/promises";
import { join } from "node:path";

import { isSessionId } from "./transcript.js";

const FILES = { claude: "claude-hook-sessions.json", codex: "codex-hook-sessions.json", agy: "antigravity-hook-sessions.json" };
// The largest file read whole, far over what cmux keeps.
const MAX_FILE_BYTES = 8 * 1024 * 1024;
// A process shown alive or gone is taken as so for this long.
const PROOF_LIFE_MS = 10_000;
// A surface's newest entries that are asked about: older ones are not worth a process each.
const PER_SURFACE = 8;
// The process table's start time is whole seconds, floored.
const START_SLACK_S = 1;

// What cmux's own record says a pane is doing, for a pane none of whose signals the Helper has seen.
const LIFECYCLE_STATUS = { idle: "idle", running: "working", backgroundWorkPending: "idle", needsInput: "blocked" };

/** The status cmux's record of a pane's session implies, or "unknown". */
export const statusOfEntry = (entry) => LIFECYCLE_STATUS[entry?.lifecycle] ?? "unknown";

const isRecord = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const isPid = (value) => Number.isSafeInteger(value) && value > 1;

function entryFrom(value) {
  if (!isRecord(value)) return null;
  const { surfaceId, sessionId, pid, pidStartSeconds, updatedAt, cwd, transcriptPath, lastBody, lastSubtitle, agentLifecycle } = value;
  const isSound =
    typeof surfaceId === "string" &&
    surfaceId !== "" &&
    isSessionId(sessionId) &&
    isPid(pid) &&
    Number.isFinite(pidStartSeconds) &&
    Number.isFinite(updatedAt);
  if (!isSound) return null;
  return {
    surface: surfaceId.toUpperCase(),
    id: sessionId,
    pid,
    startedAt: pidStartSeconds,
    updatedAt: Math.round(updatedAt * 1000),
    cwd: typeof cwd === "string" ? cwd : null,
    transcript: typeof transcriptPath === "string" ? transcriptPath : null,
    lastBody: typeof lastBody === "string" ? lastBody : "",
    lastSubtitle: typeof lastSubtitle === "string" ? lastSubtitle : "",
    lifecycle: typeof agentLifecycle === "string" ? agentLifecycle : "",
  };
}

/** The entries of cmux's file for one Agent, newest first per surface, or null for a file that may not be read. */
async function readEntries(path, known) {
  let file;
  try {
    const status = await lstat(path);
    if (!status.isFile() || status.uid !== process.getuid() || status.size > MAX_FILE_BYTES) return null;
    const stamp = `${status.size}:${status.mtimeMs}`;
    if (stamp === known?.stamp) return known;
    // No link at the end, and no wait on a pipe put where the file should be.
    file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const opened = await file.stat();
    if (!opened.isFile() || opened.ino !== status.ino || opened.dev !== status.dev) return null;
    const document = JSON.parse(await file.readFile("utf8"));
    const sessions = Array.isArray(document?.sessions) ? document.sessions : Object.values(document?.sessions ?? {});
    const bySurface = new Map();
    for (const entry of sessions.map(entryFrom).filter((candidate) => candidate !== null)) {
      const list = bySurface.get(entry.surface) ?? [];
      list.push(entry);
      bySurface.set(entry.surface, list);
    }
    for (const [surface, list] of bySurface) {
      bySurface.set(surface, list.sort((a, b) => b.updatedAt - a.updatedAt).slice(0, PER_SURFACE));
    }
    return { stamp, bySurface };
  } catch {
    return null;
  } finally {
    await file?.close().catch(() => {});
  }
}

/**
 * `read(wanted)` takes `[{surface, kind}]` and resolves to a Map of surface to the
 * session its Agent's newest live entry names: `{id, pid, cwd, transcript,
 * updatedAt, provenAt, lastBody, lastSubtitle, lifecycle}`, times in ms. `starts(pids)`
 * resolves to a Map of the pids alive to their start times in seconds.
 */
export function hookSessions({ home, starts, now = Date.now }) {
  const directory = join(home, ".cmuxterm");
  const files = new Map();
  const proofs = new Map();

  async function proven(entries) {
    const wanted = [...new Set(entries.map((entry) => entry.pid))].filter((pid) => !(now() - (proofs.get(pid)?.at ?? -Infinity) < PROOF_LIFE_MS));
    if (wanted.length > 0) {
      let alive = new Map();
      try {
        alive = await starts(wanted);
      } catch {
        // A failed look at the process table proves nothing, either way.
        return null;
      }
      const at = now();
      for (const pid of wanted) proofs.set(pid, { at, start: alive.get(pid) ?? null });
    }
    return (entry) => {
      const proof = proofs.get(entry.pid);
      return proof?.start != null && Math.abs(proof.start - entry.startedAt) <= START_SLACK_S ? proof.at : null;
    };
  }

  return {
    async read(wanted) {
      const seeds = new Map();
      const kinds = [...new Set(wanted.map(({ kind }) => kind).filter((kind) => Object.hasOwn(FILES, kind)))];
      for (const kind of kinds) {
        const read = await readEntries(join(directory, FILES[kind]), files.get(kind));
        if (read === null) {
          files.delete(kind);
          continue;
        }
        files.set(kind, read);
      }
      const candidates = wanted.flatMap(({ surface, kind }) => (files.get(kind)?.bySurface.get(surface) ?? []).map((entry) => ({ kind, entry })));
      const proofOf = candidates.length === 0 ? null : await proven(candidates.map(({ entry }) => entry));
      if (proofOf === null) return seeds;
      for (const { entry } of candidates) {
        const provenAt = proofOf(entry);
        if (provenAt === null || (seeds.get(entry.surface)?.updatedAt ?? -Infinity) >= entry.updatedAt) continue;
        const { surface, startedAt, ...seed } = entry;
        seeds.set(surface, { ...seed, provenAt });
      }
      return seeds;
    },
    /** Every surface the files list, with its Agent, whether or not anything proves its process. */
    async listed() {
      const surfaces = [];
      for (const kind of Object.keys(FILES)) {
        const read = await readEntries(join(directory, FILES[kind]), files.get(kind));
        if (read === null) continue;
        files.set(kind, read);
        for (const surface of read.bySurface.keys()) surfaces.push({ surface, kind });
      }
      return surfaces;
    },
    /** Takes what was proven for nothing: the next read asks the process table again. */
    invalidate() {
      proofs.clear();
    },
  };
}

/**
 * `pane` as the book holds it, with the session of a live hook entry in place of
 * an older or missing one. A session a hook named more recently stands. Where the
 * entry names the same session, the pane keeps what the hook carried (its
 * workstream) and takes the entry's process and the time it was proven.
 */
export function withSeed(pane, seed) {
  if (seed === undefined) return pane;
  const entry = { lastBody: seed.lastBody, lastSubtitle: seed.lastSubtitle, lifecycle: seed.lifecycle, updatedAt: seed.updatedAt };
  if (pane.session && pane.sessionAt >= seed.updatedAt) return { ...pane, entry };
  const session = pane.session?.id === seed.id ? pane.session : { id: seed.id, workstream: null, cwd: seed.cwd };
  return { ...pane, entry, session, sessionPid: seed.pid, sessionAt: seed.provenAt };
}
