// Which Agent session a cmux pane holds, read from the files cmux keeps for its
// hooks (`~/.cmuxterm/{claude,codex,antigravity}-hook-sessions.json`), so that a
// pane is known right after the Helper starts and does not wait for a hook. An
// entry counts only while its process is alive and began when the entry says it
// did, which a reused process id cannot fake, and its process group is the
// foreground group of its terminal, which an older Agent put in the background
// of a pane another now holds is not. Read only; nothing is logged.

import { constants } from "node:fs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { join } from "node:path";

import { agentKindNamed } from "./signals.js";
import { cmuxNextUUID } from "./socket.js";
import { isSessionId, reached } from "./transcript.js";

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
// cmux bug #11305 leaves antigravity-hook-sessions.json stuck on agentLifecycle: "running" after Stop / idle.
const STALE_AGY_RUNNING_MS = 2 * 60 * 1000;

/** The status cmux's record of a pane's session implies, or "unknown". */
export function statusOfEntry(entry, now = Date.now()) {
  if (!entry) return "unknown";
  if (entry.kind === "agy") {
    if (entry.hookEvent === "Stop") return "idle";
    if (entry.lifecycle === "running" && Number.isFinite(entry.updatedAt) && now - entry.updatedAt > STALE_AGY_RUNNING_MS) {
      return "idle";
    }
  }
  // SessionStart with an unset/unknown lifecycle (cmux restart or fresh resume
  // before any prompt turn) sits idle at the prompt; cmux bug #11305 otherwise
  // leaves antigravity stuck on sidebar agent_state "Running".
  if (entry.hookEvent === "SessionStart" && (entry.lifecycle === "unknown" || entry.lifecycle === "")) {
    return "idle";
  }
  return LIFECYCLE_STATUS[entry.lifecycle] ?? "unknown";
}

const isRecord = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const isPid = (value) => Number.isSafeInteger(value) && value > 1;

function entryFrom(value) {
  if (!isRecord(value)) return null;
  const { surfaceId, sessionId, pid, pidStartSeconds, updatedAt, cwd, transcriptPath, lastBody, lastSubtitle, agentLifecycle, hookEventName } = value;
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
    ...(typeof hookEventName === "string" && hookEventName !== "" ? { hookEvent: hookEventName } : {}),
  };
}

/**
 * The entries of cmux's file, newest first per surface, or null for a file that
 * may not be read: reached through no link from `root`, a regular file the user
 * owns, read to at most its cap, and told apart from a replacement by its inode.
 */
async function readEntries(root, name, known) {
  let file;
  try {
    const inside = await realpath(root);
    const path = join(inside, ".cmuxterm", name);
    if ((await reached(inside, path)) === null) return null;
    // No link at the end, and no wait on a pipe put where the file should be.
    file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const status = await file.stat();
    const now = await reached(inside, path);
    if (now === null || now.ino !== status.ino || now.dev !== status.dev) return null;
    if (!status.isFile() || status.uid !== process.getuid() || status.size > MAX_FILE_BYTES) return null;
    const stamp = `${status.dev}:${status.ino}:${status.size}:${status.mtimeMs}`;
    if (stamp === known?.stamp) return known;
    // The file may have grown since it was looked at.
    const chunks = [];
    let totalRead = 0;
    let chunkSize = Math.min(status.size + 1, MAX_FILE_BYTES + 1);
    while (totalRead <= MAX_FILE_BYTES) {
      const buffer = Buffer.allocUnsafe(Math.min(chunkSize, MAX_FILE_BYTES + 1 - totalRead));
      const { bytesRead } = await file.read(buffer, 0, buffer.length, totalRead);
      if (bytesRead === 0) break;
      chunks.push(buffer.subarray(0, bytesRead));
      totalRead += bytesRead;
      if (totalRead > MAX_FILE_BYTES) return null;
      if (bytesRead < buffer.length) break;
      chunkSize = 64 * 1024;
    }
    const document = JSON.parse(Buffer.concat(chunks, totalRead).toString("utf8"));
    const sessions = Array.isArray(document?.sessions) ? document.sessions : Object.values(document?.sessions ?? {});
    const bySurface = new Map();
    for (const entry of sessions.map(entryFrom).filter((candidate) => candidate !== null)) {
      const list = bySurface.get(entry.surface) ?? [];
      list.push(entry);
      bySurface.set(entry.surface, list);
    }
    return { stamp, bySurface };
  } catch {
    return null;
  } finally {
    await file?.close().catch(() => {});
  }
}

/**
 * `read(surfaces)` resolves to a Map of surface to the session its newest live
 * entry names, across all of cmux's files: `{kind, id, pid, cwd, transcript,
 * updatedAt, provenAt, lastBody, lastSubtitle, lifecycle}`, times in ms, `kind`
 * being the Agent whose file holds it. An entry is live when `starts(pids)`,
 * which resolves to a Map of the pids alive to `{start, isForeground}`, shows its
 * process began when it says and holds its terminal's foreground, and
 * `surfaceOf(pid)` says that terminal is the entry's own surface: a process in the
 * foreground of another pane proves nothing of this one.
 */
export function hookSessions({ home, starts, surfaceOf, now = Date.now }) {
  const files = new Map();
  const proofs = new Map();
  const surfaceCache = new Map();

  async function proven(entries) {
    const entryPids = new Set(entries.map((entry) => entry.pid));
    for (const pid of surfaceCache.keys()) {
      if (!entryPids.has(pid)) surfaceCache.delete(pid);
    }
    const wanted = [...entryPids].filter((pid) => !(now() - (proofs.get(pid)?.at ?? -Infinity) < PROOF_LIFE_MS));
    if (wanted.length > 0) {
      let alive = new Map();
      try {
        alive = await starts(wanted);
      } catch {
        // A failed look at the process table proves nothing, either way.
        return null;
      }
      const at = now();
      for (const pid of wanted) {
        const alone = alive.get(pid) ?? { start: null, isForeground: false };
        let surface = null;
        if (alone.start == null) {
          surfaceCache.delete(pid);
        } else if (alone.isForeground) {
          const cached = surfaceCache.get(pid);
          if (cached && cached.start === alone.start) {
            surface = cached.surface;
          } else {
            // Only a process that holds its terminal is asked where that terminal is.
            surface = ((await surfaceOf(pid).catch(() => null)) ?? null)?.toUpperCase() ?? null;
            if (surface !== null) surfaceCache.set(pid, { start: alone.start, surface });
          }
        }
        proofs.set(pid, { at, ...alone, surface });
      }
    }
    return (entry) => {
      const proof = proofs.get(entry.pid);
      const isHeld =
        proof?.start != null && Math.abs(proof.start - entry.startedAt) <= START_SLACK_S && proof.isForeground && proof.surface === entry.surface;
      return isHeld ? proof.at : null;
    };
  }

  async function readFiles() {
    for (const kind of Object.keys(FILES)) {
      const read = await readEntries(home, FILES[kind], files.get(kind));
      if (read === null) files.delete(kind);
      else files.set(kind, read);
    }
  }

  async function ompSessionDirs() {
    const dirs = [join(home, ".omp", "agent", "kevin-session"), join(home, ".pi", "agent", "kevin-session")];
    for (const root of [join(home, ".omp", "profiles"), join(home, ".pi", "profiles")]) {
      let entries;
      try {
        entries = await readdir(root, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const entry of entries) {
        if (!entry.isDirectory() || entry.name === "default" || !/^[a-z0-9][a-z0-9._-]{0,63}$/i.test(entry.name)) {
          continue;
        }
        dirs.push(join(root, entry.name, "agent", "kevin-session"));
      }
    }
    return dirs;
  }

  async function readNextSessionLedger(surfaces, alreadySeeded) {
    const missing = surfaces.filter((surface) => !alreadySeeded.has(surface));
    if (missing.length === 0) return [];
    const wantedSurfaces = new Set(missing);
    const ledgerDir = process.env.CMUX_SESSIONS_DIR || join(home, ".cmux", "sessions");
    let names;
    try {
      names = await readdir(ledgerDir);
    } catch {
      return [];
    }
    const activeByKey = new Map();
    for (const name of names) {
      if (!name.endsWith(".jsonl")) continue;
      let file;
      try {
        const path = join(ledgerDir, name);
        file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
        const stat = await file.stat();
        if (!stat.isFile() || stat.uid !== process.getuid() || stat.size > MAX_FILE_BYTES) continue;
        const buf = Buffer.allocUnsafe(stat.size);
        const { bytesRead } = await file.read(buf, 0, stat.size, 0);
        const text = buf.subarray(0, bytesRead).toString("utf8");
        for (const rawLine of text.split("\n")) {
          if (!rawLine) continue;
          let rec;
          try {
            rec = JSON.parse(rawLine);
          } catch {
            continue;
          }
          if (!isRecord(rec) || rec.interactive === false) continue;
          const rawTerm = rec.cmux?.terminal;
          if (typeof rawTerm !== "string" || rawTerm === "") continue;
          const surface = cmuxNextUUID("term", rawTerm);
          if (!wantedSurfaces.has(surface)) continue;
          const kind = agentKindNamed(rec.harness);
          if (!kind || !isSessionId(rec.session)) continue;
          const pid = rec.pid;
          if (!isPid(pid)) continue;
          const key = `${surface}\u0000${rec.session}`;
          if (rec.event === "end") {
            activeByKey.delete(key);
          } else if (rec.event === "start") {
            activeByKey.set(key, {
              surface,
              kind,
              id: rec.session,
              pid,
              cwd: typeof rec.cwd === "string" && rec.cwd.startsWith("/") ? rec.cwd : null,
              transcript: typeof rec.transcript === "string" && rec.transcript.startsWith("/") ? rec.transcript : null,
              updatedAt: Number.isFinite(rec.at_ms) ? Math.round(rec.at_ms) : Math.round(stat.mtimeMs),
            });
          }
        }
      } catch {
        continue;
      } finally {
        await file?.close().catch(() => {});
      }
    }
    if (activeByKey.size === 0) return [];
    const records = [...activeByKey.values()].sort((a, b) => b.updatedAt - a.updatedAt);
    const pids = [...new Set(records.map((r) => r.pid))];
    const wantedPids = pids.filter((pid) => !(now() - (proofs.get(pid)?.at ?? -Infinity) < PROOF_LIFE_MS));
    if (wantedPids.length > 0) {
      let alive;
      try {
        alive = await starts(wantedPids);
      } catch {
        return [];
      }
      const checkedAt = now();
      for (const pid of wantedPids) {
        const alone = alive.get(pid) ?? { start: null, isForeground: false };
        let surface = null;
        if (alone.start == null) {
          surfaceCache.delete(pid);
        } else if (alone.isForeground) {
          const cached = surfaceCache.get(pid);
          if (cached && cached.start === alone.start) {
            surface = cached.surface;
          } else {
            surface = ((await surfaceOf(pid).catch(() => null)) ?? null)?.toUpperCase() ?? null;
            if (surface !== null) surfaceCache.set(pid, { start: alone.start, surface });
          }
        }
        proofs.set(pid, { at: checkedAt, ...alone, surface });
      }
    }
    const matched = [];
    const seenSurfaces = new Set();
    for (const rec of records) {
      if (seenSurfaces.has(rec.surface)) continue;
      const info = proofs.get(rec.pid);
      if (!info?.start || !info.isForeground || info.surface !== rec.surface) continue;
      seenSurfaces.add(rec.surface);
      matched.push({
        surface: rec.surface,
        seed: {
          kind: rec.kind,
          id: rec.id,
          pid: rec.pid,
          cwd: rec.cwd,
          transcript: rec.transcript,
          updatedAt: rec.updatedAt,
          provenAt: info.at,
          lastBody: "",
          lastSubtitle: "",
          lifecycle: "",
        },
      });
    }
    return matched;
  }

  async function readOmpSessions(surfaces, alreadySeeded) {
    const missing = surfaces.filter((surface) => !alreadySeeded.has(surface));
    if (missing.length === 0) return [];
    const wantedSurfaces = new Set(missing);
    const dirs = await ompSessionDirs();
    const records = [];
    for (const dir of dirs) {
      let names;
      try {
        names = await readdir(dir);
      } catch {
        continue;
      }
      for (const name of names) {
        if (!name.endsWith(".json")) continue;
        const pid = Number(name.slice(0, -5));
        if (!isPid(pid)) continue;
        let file;
        try {
          const path = join(dir, name);
          file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
          const stat = await file.stat();
          if (!stat.isFile() || stat.uid !== process.getuid() || stat.size > 65536) continue;
          const buf = Buffer.allocUnsafe(stat.size);
          const { bytesRead } = await file.read(buf, 0, stat.size, 0);
          const doc = JSON.parse(buf.subarray(0, bytesRead).toString("utf8"));
          if (!isRecord(doc) || !isSessionId(doc.session) || doc.pid !== pid) continue;
          const rawStart = typeof doc.start === "string" ? doc.start.trim() : "";
          const parsedStart = rawStart
            ? /(?:Z|[+-]\d\d:?\d\d|GMT|UTC)$/i.test(rawStart)
              ? Date.parse(rawStart)
              : Date.parse(`${rawStart} UTC`)
            : NaN;
          const startedAt = Number.isFinite(parsedStart) ? Math.floor(parsedStart / 1000) : null;
          const rawSurface = typeof doc.surface === "string" && doc.surface !== "" ? doc.surface : null;
          records.push({
            pid,
            id: doc.session,
            cwd: typeof doc.cwd === "string" && doc.cwd.startsWith("/") ? doc.cwd : null,
            surface: rawSurface ? cmuxNextUUID("term", rawSurface) : null,
            startedAt,
            transcript: typeof doc.file === "string" && doc.file.startsWith("/") ? doc.file : null,
            updatedAt: Math.round(stat.mtimeMs),
          });
        } catch {
          continue;
        } finally {
          await file?.close().catch(() => {});
        }
      }
    }
    if (records.length === 0) return [];
    const pids = [...new Set(records.map((r) => r.pid))];
    const wantedPids = pids.filter((pid) => !(now() - (proofs.get(pid)?.at ?? -Infinity) < PROOF_LIFE_MS));
    if (wantedPids.length > 0) {
      let alive;
      try {
        alive = await starts(wantedPids);
      } catch {
        return [];
      }
      const checkedAt = now();
      for (const pid of wantedPids) {
        const alone = alive.get(pid) ?? { start: null, isForeground: false };
        let surface = null;
        if (alone.start == null) {
          surfaceCache.delete(pid);
        } else if (alone.isForeground) {
          const cached = surfaceCache.get(pid);
          if (cached && cached.start === alone.start) {
            surface = cached.surface;
          } else {
            surface = ((await surfaceOf(pid).catch(() => null)) ?? null)?.toUpperCase() ?? null;
            if (surface !== null) surfaceCache.set(pid, { start: alone.start, surface });
          }
        }
        proofs.set(pid, { at: checkedAt, ...alone, surface });
      }
    }
    const matched = [];
    for (const rec of records) {
      const info = proofs.get(rec.pid);
      if (!info?.start || !info.isForeground) continue;
      if (rec.startedAt !== null && Math.abs(info.start - rec.startedAt) > START_SLACK_S) continue;
      const surface = info.surface ?? rec.surface;
      if (!surface || !wantedSurfaces.has(surface)) continue;
      matched.push({
        surface,
        seed: {
          kind: "omp",
          id: rec.id,
          pid: rec.pid,
          cwd: rec.cwd,
          transcript: rec.transcript,
          updatedAt: rec.updatedAt,
          provenAt: info.at,
          lastBody: "",
          lastSubtitle: "",
          lifecycle: "",
        },
      });
    }
    return matched;
  }

  return {
    async read(surfaces) {
      const seeds = new Map();
      if (surfaces.length === 0) return seeds;
      await readFiles();
      const candidates = surfaces.map((surface) =>
        [...files].flatMap(([kind, { bySurface }]) => (bySurface.get(surface) ?? []).map((entry) => ({ kind, entry })))
          .sort((a, b) => b.entry.updatedAt - a.entry.updatedAt)
          .slice(0, PER_SURFACE),
      );
      const proofOf = await proven(candidates.flat().map(({ entry }) => entry));
      if (proofOf !== null) {
        for (const list of candidates) {
          for (const { kind, entry } of list) {
            const provenAt = proofOf(entry);
            if (provenAt === null) continue;
            const { surface, startedAt, ...seed } = entry;
            seeds.set(surface, { kind, ...seed, provenAt });
            break;
          }
        }
      }
      for (const { surface, seed } of await readNextSessionLedger(surfaces, seeds)) {
        if (!seeds.has(surface)) seeds.set(surface, seed);
      }
      for (const { surface, seed } of await readOmpSessions(surfaces, seeds)) {
        if (!seeds.has(surface)) seeds.set(surface, seed);
      }
      return seeds;
    },
    /** Every surface the files list, whether or not anything proves its process. */
    async listed() {
      await readFiles();
      const set = new Set([...files.values()].flatMap(({ bySurface }) => [...bySurface.keys()]));
      const ledgerDir = process.env.CMUX_SESSIONS_DIR || join(home, ".cmux", "sessions");
      try {
        const names = await readdir(ledgerDir);
        for (const name of names) {
          if (!name.endsWith(".jsonl")) continue;
          let file;
          try {
            file = await open(join(ledgerDir, name), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
            const stat = await file.stat();
            if (!stat.isFile() || stat.uid !== process.getuid() || stat.size > MAX_FILE_BYTES) continue;
            const buf = Buffer.allocUnsafe(stat.size);
            const { bytesRead } = await file.read(buf, 0, stat.size, 0);
            for (const rawLine of buf.subarray(0, bytesRead).toString("utf8").split("\n")) {
              if (!rawLine) continue;
              let rec;
              try {
                rec = JSON.parse(rawLine);
              } catch {
                continue;
              }
              const rawTerm = rec?.cmux?.terminal;
              if (typeof rawTerm === "string" && rawTerm !== "") {
                set.add(cmuxNextUUID("term", rawTerm));
              }
            }
          } catch {
            continue;
          } finally {
            await file?.close().catch(() => {});
          }
        }
      } catch {
        // Ledger dir absent is normal on classic cmux.
      }
      return [...set];
    },
    /** Takes what was proven for nothing: the next read asks the process table again. */
    invalidate() {
      proofs.clear();
      surfaceCache.clear();
    },
  };
}

/** Whether a seed names the pane's session: no hook has named one since the entry last changed. */
export const takesSeed = (pane, seed) =>
  (seed.kind === "omp" && pane.kind !== null && pane.kind !== "omp") ||
  !(pane.session && pane.sessionAt >= seed.updatedAt);

/**
 * `pane` as the book holds it, with the session of a live hook entry in place of
 * an older or missing one. A session a hook named more recently stands, and then
 * the entry says nothing of the pane unless it names that same session. Where the
 * entry names the same session, the pane keeps what the hook carried (its
 * workstream) and takes the entry's process and the time it was proven. A pane
 * that takes the entry's session takes its Agent too.
 */
export function withSeed(pane, seed) {
  if (seed === undefined) return pane;
  const entry = {
    ...(seed.kind === "agy" ? { kind: "agy" } : {}),
    lastBody: seed.lastBody,
    lastSubtitle: seed.lastSubtitle,
    lifecycle: seed.lifecycle,
    ...(typeof seed.hookEvent === "string" && seed.hookEvent !== "" ? { hookEvent: seed.hookEvent } : {}),
    updatedAt: seed.updatedAt,
    ...(typeof seed.transcript === "string" && seed.transcript !== "" ? { transcript: seed.transcript } : {}),
  };
  if (!takesSeed(pane, seed)) return pane.session.id === seed.id ? { ...pane, entry } : pane;
  const session = pane.session?.id === seed.id ? pane.session : { id: seed.id, workstream: null, cwd: seed.cwd };
  return { ...pane, kind: seed.kind, entry, session, sessionPid: seed.pid, sessionAt: seed.provenAt };
}
