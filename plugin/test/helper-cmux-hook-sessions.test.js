// Which session a cmux pane holds, read from the files cmux keeps for its hooks
// and trusted only while the entry's process is alive and began when it says.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { hookSessions, withSeed } from "../helper/cmux/hook-sessions.js";

const SURFACE = "D84DB764-1111-4222-8333-444455556666";
const ID = "0199c1de-1111-7222-8333-444455556666";
const OTHER = "0199c1de-9999-7222-8333-444455556666";
const NOW = 1_796_165_000_000;

let home;
let clock;
let alive;
let asked;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "hh-hooks-"));
  mkdirSync(join(home, ".cmuxterm"));
  clock = NOW;
  alive = new Map();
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
    starts: async (pids) => {
      asked.push([...pids]);
      return new Map([...alive].filter(([pid]) => pids.includes(pid)));
    },
  });

const wanted = (kind = "claude", surface = SURFACE) => [{ surface, kind }];

suite("a pane's session from cmux's hook file", () => {
  test("is the entry for the pane whose process is alive and began when it says", async () => {
    store([entry({ lastBody: "Done.", lastSubtitle: "Completed in api" })]);
    alive.set(4242, 1_796_100_000);
    const seeds = await sessions().read(wanted());
    assert.deepEqual(seeds.get(SURFACE), {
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

  test("is taken from the file of the pane's own Agent", async () => {
    store([entry()], "codex-hook-sessions.json");
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted("claude"))).size, 0);
    assert.equal((await sessions().read(wanted("codex"))).get(SURFACE).id, ID);
  });

  test("reads Antigravity's file for an agy pane", async () => {
    store([entry()], "antigravity-hook-sessions.json");
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted("agy"))).get(SURFACE).id, ID);
  });

  test("is none for an Agent that has no file", async () => {
    alive.set(4242, 1_796_100_000);
    assert.equal((await sessions().read(wanted("omp"))).size, 0);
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
  const seed = { id: ID, pid: 4242, cwd: "/work/api", updatedAt: 2_000_000, provenAt: 3_000_000, lastBody: "Hi", lastSubtitle: "Completed in api", lifecycle: "idle" };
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

  test("gives way to a hook that came later", () => {
    const pane = hooked({ sessionAt: 2_500_000 });
    assert.deepEqual(withSeed(pane, seed), { ...pane, entry: kept });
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
