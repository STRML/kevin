// Which session a cmux pane holds, read from the files cmux keeps for its hooks
// and trusted only while the entry's process is alive and began when it says.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, renameSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { hookSessions, statusOfEntry, withSeed } from "../helper/cmux/hook-sessions.js";

const SURFACE = "D84DB764-1111-4222-8333-444455556666";
const ID = "0199c1de-1111-7222-8333-444455556666";
const OTHER = "0199c1de-9999-7222-8333-444455556666";
const NOW = 1_796_165_000_000;

let home;
let clock;
let alive;
let background;
let surfaces;
let asked;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "hh-hooks-"));
  mkdirSync(join(home, ".cmuxterm"));
  clock = NOW;
  alive = new Map();
  background = new Set();
  surfaces = new Map();
  asked = [];
});

afterEach(() => rmSync(home, { recursive: true, force: true }));

const entry = (extra = {}) => ({
  surfaceId: SURFACE,
  sessionId: ID,
  pid: 4242,
  pidStartSeconds: 1_796_100_000,
  startedAt: 1_796_100_100.5,
  updatedAt: 1_796_164_900.25,
  cwd: "/work/api",
  transcriptPath: "/home/.claude/projects/-work-api/x.jsonl",
  lastBody: "",
  agentLifecycle: "idle",
  ...extra,
});

const store = (entries, file = "claude-hook-sessions.json") =>
  writeFileSync(join(home, ".cmuxterm", file), JSON.stringify({ version: 1, sessions: Object.fromEntries(entries.map((e, i) => [`k${i}`, e])) }));

const sessions = () =>
  hookSessions({
    home,
    now: () => clock,
    // A process carries the surface it was started in; an unlisted one carries the pane's own.
    surfaceOf: async (pid) => (surfaces.has(pid) ? surfaces.get(pid) : SURFACE),
    starts: async (pids) => {
      asked.push([...pids]);
      return new Map([...alive].filter(([pid]) => pids.includes(pid)).map(([pid, start]) => [pid, { start, isForeground: !background.has(pid) }]));
    },
  });

const wanted = (surface = SURFACE) => [surface];

suite("a pane's session from cmux's hook file", () => {
  test("is the entry for the pane whose process is alive and began when it says", async () => {
    store([entry({ lastBody: "Done.", lastSubtitle: "Completed in api" })]);
    alive.set(4242, 1_796_100_000);
    const seeds = await sessions().read(wanted());
    assert.deepEqual(seeds.get(SURFACE), {
      kind: "claude",
      id: ID,
      pid: 4242,
      cwd: "/work/api",
      transcript: "/home/.claude/projects/-work-api/x.jsonl",
      updatedAt: 1_796_164_900_250,
      provenAt: NOW,
      lastBody: "Done.",
      lastSubtitle: "Completed in api",
      lifecycle: "idle",
    });
  });

  test("matches the surface whatever its case", async () => {
    store([entry({ surfaceId: SURFACE.toLowerCase() })]);
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).get(SURFACE).id, ID);
  });

  test("is none when the process is gone", async () => {
    store([entry()]);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("is none when the process id now belongs to a process that began later", async () => {
    store([entry()]);
    alive.set(4242, 1_796_160_000);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("allows a second of difference in the start time", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_001);
    assert.equal((await sessions().read(wanted())).size, 1);
  });

  test("is the newest entry of those alive, not a newer one whose process is gone", async () => {
    store([entry({ sessionId: OTHER, pid: 999, updatedAt: 1_796_164_950 }), entry()]);
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).get(SURFACE).id, ID);
  });

  test("is the newest of two that are alive", async () => {
    store([entry(), entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050, updatedAt: 1_796_164_950 })]);
    alive.set(4242, 1_796_100_000);
    alive.set(999, 1_796_100_050);
    assert.equal((await sessions().read(wanted())).get(SURFACE).id, OTHER);
  });

  test("takes its Agent from the file that holds the entry", async () => {
    store([entry()], "codex-hook-sessions.json");
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).get(SURFACE).kind, "codex");
    rmSync(join(home, ".cmuxterm", "codex-hook-sessions.json"));
    store([entry()], "antigravity-hook-sessions.json");
    assert.equal((await sessions().read(wanted())).get(SURFACE).kind, "agy");
  });

  test("is the live entry of whichever file, not a stale one of another Agent in the same pane", async () => {
    store([entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050, updatedAt: 1_796_164_990 })], "codex-hook-sessions.json");
    store([entry()], "claude-hook-sessions.json");
    alive.set(4242, 1_796_100_000);
    const seeds = await sessions().read(wanted());
    assert.deepEqual([seeds.get(SURFACE).kind, seeds.get(SURFACE).id], ["claude", ID]);
  });

  test("is the newest of live entries in different files", async () => {
    store([entry()], "claude-hook-sessions.json");
    store([entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050, updatedAt: 1_796_164_990 })], "codex-hook-sessions.json");
    alive.set(4242, 1_796_100_000);
    alive.set(999, 1_796_100_050);
    assert.deepEqual([(await sessions().read(wanted())).get(SURFACE).kind], ["codex"]);
  });

  test("is none for a process alive in the background of its terminal, which another Agent may hold now", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    background.add(4242);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("is none for a process in the foreground of another terminal", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    surfaces.set(4242, "0BB6A771-1111-4222-8333-444455556666");
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("is none for a process whose surface cannot be read", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    surfaces.set(4242, null);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("takes the surface of the process whatever the case of the variable", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    surfaces.set(4242, SURFACE.toLowerCase());
    assert.equal((await sessions().read(wanted())).size, 1);
  });

  test("is the foreground one when an older Agent still lives in the background", async () => {
    store([entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050, updatedAt: 1_796_164_990 }), entry()]);
    alive.set(4242, 1_796_100_000);
    alive.set(999, 1_796_100_050);
    background.add(999);
    assert.equal((await sessions().read(wanted())).get(SURFACE).id, ID);
  });

  test("skips an entry whose session id could name a path", async () => {
    store([entry({ sessionId: "../../etc/passwd" })]);
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("skips an entry missing its process, its start or its time", async () => {
    store([entry({ pid: undefined }), entry({ pidStartSeconds: "soon" }), entry({ updatedAt: null }), entry({ pid: 1 })]);
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("reads a file that lists its sessions in an array", async () => {
    writeFileSync(join(home, ".cmuxterm", "claude-hook-sessions.json"), JSON.stringify({ sessions: [entry()] }));
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).get(SURFACE).id, ID);
  });

  test("is none for a file that is not JSON, or is a link, or is missing", async () => {
    alive.set(4242, 1_796_100_000);
    writeFileSync(join(home, ".cmuxterm", "claude-hook-sessions.json"), "{not json");
    assert.equal((await sessions().read(wanted())).size, 0);
    rmSync(join(home, ".cmuxterm", "claude-hook-sessions.json"));
    assert.equal((await sessions().read(wanted())).size, 0);
    store([entry()], "real.json");
    symlinkSync(join(home, ".cmuxterm", "real.json"), join(home, ".cmuxterm", "claude-hook-sessions.json"));
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("notices a file that changed", async () => {
    alive.set(4242, 1_796_100_000);
    alive.set(999, 1_796_100_050);
    const seen = sessions();
    store([entry()]);
    assert.equal((await seen.read(wanted())).get(SURFACE).id, ID);
    store([entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050 }), entry({ updatedAt: 1_796_160_000 })]);
    clock += 1;
    assert.equal((await seen.read(wanted())).get(SURFACE).id, OTHER);
  });
});

suite("Antigravity hook session status edge cases", () => {
  test("treats Stop and stale running entries as idle and needsInput as blocked", async () => {
    alive.set(4242, 1_796_100_000);
    store(
      [
        entry({
          agentLifecycle: "running",
          hookEventName: "Stop",
          activePromptDepth: 103,
          turnSettled: false,
          updatedAt: (clock - 5_000) / 1000,
        }),
      ],
      "antigravity-hook-sessions.json",
    );
    const stopSeed = (await sessions().read(wanted())).get(SURFACE);
    assert.equal(stopSeed.kind, "agy");
    assert.equal(statusOfEntry(stopSeed, clock), "idle");

    // Stale running entry (9h ago, even without Stop) -> idle
    store(
      [
        entry({
          agentLifecycle: "running",
          hookEventName: "PreInvocation",
          updatedAt: (clock - 9 * 3600 * 1000) / 1000,
        }),
      ],
      "antigravity-hook-sessions.json",
    );
    const staleSeed = (await sessions().read(wanted())).get(SURFACE);
    assert.equal(statusOfEntry(staleSeed, clock), "idle");

    // Fresh running entry -> working
    store(
      [
        entry({
          agentLifecycle: "running",
          hookEventName: "PreInvocation",
          updatedAt: (clock - 10_000) / 1000,
        }),
      ],
      "antigravity-hook-sessions.json",
    );
    const activeSeed = (await sessions().read(wanted())).get(SURFACE);
    assert.equal(statusOfEntry(activeSeed, clock), "working");

    // needsInput -> blocked
    store(
      [
        entry({
          agentLifecycle: "needsInput",
          hookEventName: "Notification",
          updatedAt: (clock - 2_000) / 1000,
        }),
      ],
      "antigravity-hook-sessions.json",
    );
    const blockedSeed = (await sessions().read(wanted())).get(SURFACE);
    assert.equal(blockedSeed.kind, "agy");
    assert.equal(statusOfEntry(blockedSeed, clock), "blocked");

    // SessionStart with agentLifecycle "unknown" (resumed idle pane after cmux restart) -> idle
    store(
      [
        entry({
          agentLifecycle: "unknown",
          hookEventName: "SessionStart",
          updatedAt: (clock - 4 * 3600 * 1000) / 1000,
        }),
      ],
      "antigravity-hook-sessions.json",
    );
    const resumedSeed = (await sessions().read(wanted())).get(SURFACE);
    assert.equal(resumedSeed.kind, "agy");
    assert.equal(statusOfEntry(resumedSeed, clock), "idle");

    // Codex SessionStart with agentLifecycle "unknown" -> idle as well
    assert.equal(
      statusOfEntry({ kind: "codex", hookEvent: "SessionStart", lifecycle: "unknown", updatedAt: clock - 10_000 }, clock),
      "idle",
    );
  });
});

suite("how often the process table is asked", () => {
  test("is once for a pid within ten seconds, and again after", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    const seen = sessions();
    await seen.read(wanted());
    clock += 9000;
    await seen.read(wanted());
    assert.equal(asked.length, 1);
    clock += 2000;
    await seen.read(wanted());
    assert.equal(asked.length, 2);
  });

  test("is again after the proofs are taken as stale", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    const seen = sessions();
    await seen.read(wanted());
    seen.invalidate();
    clock += 5;
    const seeds = await seen.read(wanted());
    assert.equal(asked.length, 2);
    assert.equal(seeds.get(SURFACE).provenAt, NOW + 5);
  });

  test("shows a process gone since the last look as gone", async () => {
    store([entry()]);
    alive.set(4242, 1_796_100_000);
    const seen = sessions();
    assert.equal((await seen.read(wanted())).size, 1);
    alive.clear();
    clock += 11_000;
    assert.equal((await seen.read(wanted())).size, 0);
  });

  test("asks about at most the eight newest entries of a surface, and nothing when none is wanted", async () => {
    store(Array.from({ length: 12 }, (_, i) => entry({ sessionId: `${ID.slice(0, -2)}${String(i).padStart(2, "0")}`, pid: 100 + i, updatedAt: 1_796_164_000 + i })));
    await sessions().read(wanted());
    assert.equal(asked[0].length, 8);
    asked = [];
    await sessions().read([]);
    assert.equal(asked.length, 0);
  });

  test("proves nothing, and shows no session, when the process table cannot be read", async () => {
    store([entry()]);
    const failing = hookSessions({ home, now: () => clock, starts: async () => Promise.reject(new Error("ps failed")) });
    assert.equal((await failing.read(wanted())).size, 0);
  });
});

suite("a seed against what a hook reported", () => {
  const seed = { kind: "claude", id: ID, pid: 4242, cwd: "/work/api", updatedAt: 2_000_000, provenAt: 3_000_000, lastBody: "Hi", lastSubtitle: "Completed in api", lifecycle: "idle" };
  const kept = { lastBody: "Hi", lastSubtitle: "Completed in api", lifecycle: "idle", updatedAt: 2_000_000 };
  const hooked = (extra = {}) => ({ kind: "claude", session: { id: OTHER, workstream: "ws", cwd: "/x" }, sessionPid: 77, sessionAt: 1_000_000, ...extra });

  test("is the session of a pane no hook has named", () => {
    assert.deepEqual(withSeed({ kind: "claude", session: null, sessionPid: null, sessionAt: 0 }, seed), {
      kind: "claude",
      entry: kept,
      session: { id: ID, workstream: null, cwd: "/work/api" },
      sessionPid: 4242,
      sessionAt: 3_000_000,
    });
  });

  test("replaces the session of an older hook", () => {
    const pane = withSeed(hooked(), seed);
    assert.equal(pane.session.id, ID);
    assert.equal(pane.sessionPid, 4242);
  });

  test("gives way to a hook that came later, and says nothing of that pane", () => {
    const pane = hooked({ sessionAt: 2_500_000 });
    assert.equal(withSeed(pane, seed), pane);
    assert.equal(withSeed(pane, seed).entry, undefined);
  });

  test("lends what cmux kept to a later hook only when it names the same session", () => {
    const pane = hooked({ sessionAt: 2_500_000, session: { id: ID, workstream: "ws", cwd: "/x" } });
    assert.deepEqual(withSeed(pane, seed), { ...pane, entry: kept });
  });

  test("takes the Agent of the entry along with its session", () => {
    assert.equal(withSeed(hooked({ kind: "codex" }), seed).kind, "claude");
    assert.equal(withSeed(hooked({ kind: "codex", sessionAt: 2_500_000 }), seed).kind, "codex");
  });

  test("keeps the hook's workstream when it names the same session", () => {
    const pane = withSeed(hooked({ session: { id: ID, workstream: "ws", cwd: "/x" } }), seed);
    assert.deepEqual(pane.session, { id: ID, workstream: "ws", cwd: "/x" });
    assert.equal(pane.sessionAt, 3_000_000);
    assert.equal(pane.sessionPid, 4242);
  });

  test("is the pane itself when there is no seed", () => {
    const pane = hooked();
    assert.equal(withSeed(pane, undefined), pane);
  });
});

suite("the file's own safety", () => {
  test("is not read through a linked .cmuxterm", async () => {
    store([entry()]);
    rmSync(join(home, ".cmuxterm"), { recursive: true });
    const elsewhere = mkdtempSync(join(tmpdir(), "hh-hooks-else-"));
    try {
      mkdirSync(join(elsewhere, "real"));
      writeFileSync(join(elsewhere, "real", "claude-hook-sessions.json"), JSON.stringify({ sessions: [entry()] }));
      symlinkSync(join(elsewhere, "real"), join(home, ".cmuxterm"));
      alive.set(4242, 1_796_100_000);
      assert.equal((await sessions().read(wanted())).size, 0);
    } finally {
      rmSync(elsewhere, { recursive: true, force: true });
    }
  });

  test("is not read when it is larger than the cap", async () => {
    store([entry({ cwd: "x".repeat(9 * 1024 * 1024) })]);
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted())).size, 0);
  });

  test("is read again when a replacement of the same size and time takes its place", async () => {
    alive.set(4242, 1_796_100_000);
    alive.set(999, 1_796_100_050);
    const seen = sessions();
    const path = join(home, ".cmuxterm", "claude-hook-sessions.json");
    store([entry()]);
    const fixed = new Date(1_796_000_000_000);
    utimesSync(path, fixed, fixed);
    assert.equal((await seen.read(wanted())).get(SURFACE).id, ID);
    const same = JSON.stringify({ version: 1, sessions: { k0: entry({ sessionId: OTHER, pid: 999, pidStartSeconds: 1_796_100_050 }) } });
    const original = JSON.stringify({ version: 1, sessions: { k0: entry() } });
    // Same length, so a size and time cannot tell the two apart.
    const padded = same + " ".repeat(original.length - same.length);
    assert.equal(padded.length, original.length);
    writeFileSync(`${path}.new`, padded);
    renameSync(`${path}.new`, path);
    utimesSync(path, fixed, fixed);
    clock += 11_000;
    assert.equal((await seen.read(wanted())).get(SURFACE)?.id, OTHER);
  });
});

suite("omp kevin-session breadcrumb seeding", () => {
  test("seeds a live foreground omp session from ~/.omp/agent/kevin-session/<pid>.json", async () => {
    const ompDir = join(home, ".omp", "agent", "kevin-session");
    mkdirSync(ompDir, { recursive: true });
    writeFileSync(
      join(ompDir, "4242.json"),
      JSON.stringify({ pid: 4242, session: ID, file: "/work/repo/.omp/session.jsonl" }),
    );
    alive.set(4242, 1_796_100_000);
    const result = await sessions().read(wanted());
    const seed = result.get(SURFACE);
    assert.equal(seed?.kind, "omp");
    assert.equal(seed?.id, ID);
    assert.equal(seed?.pid, 4242);
    assert.equal(seed?.transcript, "/work/repo/.omp/session.jsonl");
  });

  test("seeds OMP from a profile directory using doc.surface fallback when surfaceOf returns null", async () => {
    const profileDir = join(home, ".omp", "profiles", "work", "agent", "kevin-session");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(
      join(profileDir, "5151.json"),
      JSON.stringify({
        pid: 5151,
        session: OTHER,
        file: "/work/repo/.omp/profile-session.jsonl",
        surface: SURFACE,
        cwd: "/work/repo",
        start: "2026-12-06T07:53:20Z",
      }),
    );
    const startSec = Math.floor(Date.parse("2026-12-06T07:53:20Z") / 1000);
    alive.set(5151, startSec);
    const seen = hookSessions({
      home,
      now: () => clock,
      starts: async (pids) => new Map(pids.filter((pid) => alive.has(pid)).map((pid) => [pid, { start: alive.get(pid), isForeground: true }])),
      surfaceOf: async () => null,
    });
    const result = await seen.read(wanted());
    const seed = result.get(SURFACE);
    assert.equal(seed?.kind, "omp");
    assert.equal(seed?.id, OTHER);
    assert.equal(seed?.pid, 5151);
    assert.equal(seed?.cwd, "/work/repo");
    assert.equal(seed?.transcript, "/work/repo/.omp/profile-session.jsonl");
  });

  test("rejects an OMP breadcrumb whose recorded start timestamp disagrees with the live PID", async () => {
    const ompDir = join(home, ".omp", "agent", "kevin-session");
    mkdirSync(ompDir, { recursive: true });
    writeFileSync(
      join(ompDir, "4242.json"),
      JSON.stringify({
        pid: 4242,
        session: ID,
        surface: SURFACE,
        start: "2020-01-01T00:00:00Z",
      }),
    );
    alive.set(4242, 1_796_100_000);
    const result = await sessions().read(wanted());
    assert.equal(result.get(SURFACE), undefined);
  });

  test("lets a live foreground OMP seed supersede a prior non-OMP hook session on the same pane", () => {
    const claudePane = {
      kind: "claude",
      session: { id: OTHER, workstream: "ws", cwd: "/work/api" },
      sessionPid: 77,
      sessionAt: 5_000_000,
    };
    const ompSeed = {
      kind: "omp",
      id: ID,
      pid: 4242,
      cwd: "/work/api",
      updatedAt: 2_000_000,
      provenAt: 3_000_000,
      transcript: "/work/api/session.jsonl",
    };
    const updated = withSeed(claudePane, ompSeed);
    assert.equal(updated.kind, "omp");
    assert.equal(updated.session?.id, ID);
    assert.equal(updated.sessionPid, 4242);
    assert.equal(updated.entry?.transcript, "/work/api/session.jsonl");
  });
});
