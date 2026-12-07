import assert from "node:assert/strict";
import { appendFileSync, mkdtempSync, mkdirSync, renameSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { suite, test } from "node:test";

import { hookSessions } from "../helper/cmux/hook-sessions.js";
import { agyBrainHomes, agyTail, invalidateAgyBrainHomesCache, ompTail, readTail } from "../helper/cmux/transcript.js";

function makeTempDir(t, prefix = "heeler-cmux-perf-") {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

suite("cmux hookSessions surfaceOf cache", () => {
  test("caches surfaceOf(pid) per (pid, start) across 10s proof expirations and evicts dead PIDs", async (t) => {
    const home = makeTempDir(t);
    const cmuxDir = join(home, ".cmuxterm");
    mkdirSync(cmuxDir, { recursive: true });
    const surface = "11111111-1111-4111-8111-111111111111";
    const sessionId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    writeFileSync(
      join(cmuxDir, "claude-hook-sessions.json"),
      JSON.stringify({
        sessions: [
          {
            surfaceId: surface,
            sessionId,
            pid: 4242,
            pidStartSeconds: 1000,
            updatedAt: 100,
            cwd: "/work",
          },
        ],
      }),
    );

    let clock = 10_000;
    let alive = true;
    let surfaceCalls = 0;
    let startsCalls = 0;
    const reader = hookSessions({
      home,
      now: () => clock,
      starts: async (pids) => {
        startsCalls += 1;
        const map = new Map();
        for (const pid of pids) {
          if (alive && pid === 4242) map.set(pid, { start: 1000, isForeground: true });
        }
        return map;
      },
      surfaceOf: async () => {
        surfaceCalls += 1;
        return surface;
      },
    });

    const s1 = await reader.read([surface]);
    assert.equal(s1.get(surface)?.id, sessionId);
    assert.equal(startsCalls, 1);
    assert.equal(surfaceCalls, 1);

    // Advance past PROOF_LIFE_MS (10_000): starts() is re-checked, but surfaceOf() is cached!
    clock += 15_000;
    const s2 = await reader.read([surface]);
    assert.equal(s2.get(surface)?.id, sessionId);
    assert.equal(startsCalls, 2);
    assert.equal(surfaceCalls, 1);

    // PID disappears from starts -> evicted; when it comes back with same/new start, surfaceOf is called again.
    clock += 15_000;
    alive = false;
    const s3 = await reader.read([surface]);
    assert.equal(s3.size, 0);

    clock += 15_000;
    alive = true;
    const s4 = await reader.read([surface]);
    assert.equal(s4.get(surface)?.id, sessionId);
    assert.equal(surfaceCalls, 2);
  });

  test("does not poison surfaceCache when surfaceOf(pid) transiently returns null", async (t) => {
    const home = makeTempDir(t);
    const cmuxDir = join(home, ".cmuxterm");
    mkdirSync(cmuxDir, { recursive: true });
    const surface = "11111111-1111-4111-8111-111111111111";
    const sessionId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    writeFileSync(
      join(cmuxDir, "claude-hook-sessions.json"),
      JSON.stringify({
        sessions: [{ surfaceId: surface, sessionId, pid: 5151, pidStartSeconds: 1000, updatedAt: 100, cwd: "/work" }],
      }),
    );

    let clock = 10_000;
    let surfaceAnswer = null;
    let surfaceCalls = 0;
    const reader = hookSessions({
      home,
      now: () => clock,
      starts: async () => new Map([[5151, { start: 1000, isForeground: true }]]),
      surfaceOf: async () => {
        surfaceCalls += 1;
        return surfaceAnswer;
      },
    });

    const s1 = await reader.read([surface]);
    assert.equal(s1.size, 0);
    assert.equal(surfaceCalls, 1);

    clock += 15_000;
    surfaceAnswer = surface;
    const s2 = await reader.read([surface]);
    assert.equal(s2.get(surface)?.id, sessionId);
    assert.equal(surfaceCalls, 2);
  });
});

suite("cmux transcript caching and incremental agyTail", () => {
  test("caches agyBrainHomes for 60s and supports invalidation", (t) => {
    const home = makeTempDir(t);
    let clock = 1000;
    const r1 = agyBrainHomes(home, "", { now: () => clock });
    assert.equal(r1.length, 1);

    // Create a new .agy-extra profile after initial cache population.
    const extraBrain = join(home, ".agy-extra", ".gemini", "antigravity-cli", "brain");
    mkdirSync(extraBrain, { recursive: true });
    const r2 = agyBrainHomes(home, "", { now: () => clock + 30_000 });
    assert.equal(r2.length, 1);

    // After 60s TTL, cache refreshes and picks up .agy-extra.
    const r3 = agyBrainHomes(home, "", { now: () => clock + 60_001 });
    assert.equal(r3.includes(extraBrain), true);

    invalidateAgyBrainHomesCache(home);
  });

  test("agyTail reads incrementally on monotonic append and falls back on truncation", async (t) => {
    const home = makeTempDir(t);
    const sessionId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    const agyHome = join(home, ".gemini", "antigravity-cli", "brain");
    const logDir = join(agyHome, sessionId, ".system_generated", "logs");
    mkdirSync(logDir, { recursive: true });
    const file = join(logDir, "transcript_full.jsonl");
    const line1 = JSON.stringify({ type: "USER_INPUT", source: "USER_EXPLICIT", content: "hi" }) + "\n";
    const line2 = JSON.stringify({ type: "PLANNER_RESPONSE", source: "MODEL", tool_calls: [{ id: "1", name: "run_command" }] }) + "\n";
    const line3 = JSON.stringify({ type: "GENERIC", status: "DONE", tool_call_id: "1" }) + "\n";
    writeFileSync(file, line1);

    const t1 = await agyTail({ agyHome, sessionId });
    assert.equal(t1.incremental, false);
    assert.equal(t1.entries.length, 1);

    appendFileSync(file, line2);
    const t2 = await agyTail({
      agyHome,
      sessionId,
      known: { path: t1.path, stamp: t1.stamp, incremental: true, offset: t1.offset, tailSig: t1.tailSig, ino: t1.ino, dev: t1.dev },
    });
    assert.equal(t2.incremental, true);
    assert.equal(t2.entries.length, 1);
    assert.equal(t2.entries[0].type, "PLANNER_RESPONSE");

    appendFileSync(file, line3);
    const t3 = await agyTail({
      agyHome,
      sessionId,
      known: { path: t2.path, stamp: t2.stamp, incremental: true, offset: t2.offset, tailSig: t2.tailSig, ino: t2.ino, dev: t2.dev },
    });
    assert.equal(t3.incremental, true);
    assert.equal(t3.entries.length, 1);
    assert.equal(t3.entries[0].type, "GENERIC");

    // Truncation falls back to full tail read (incremental: false).
    writeFileSync(file, line1);
    const t4 = await agyTail({
      agyHome,
      sessionId,
      known: { path: t3.path, stamp: t3.stamp, incremental: true, offset: t3.offset, tailSig: t3.tailSig, ino: t3.ino, dev: t3.dev },
    });
    assert.equal(t4.incremental, false);
    assert.equal(t4.entries.length, 1);
    assert.equal(t4.entries[0].type, "USER_INPUT");
  });

  test("readTail caps incremental reads at bytes and avoids UTF-8 mid-codepoint offset overshoot", async (t) => {
    const home = makeTempDir(t);
    const file = join(home, "chat.jsonl");
    const emojiLine = JSON.stringify({ text: "🚀🎉🔥✨" }) + "\n";
    writeFileSync(file, emojiLine.repeat(6));
    const fullSize = Buffer.byteLength(emojiLine.repeat(6), "utf8");

    // Slice mid-codepoint by choosing bytes smaller than fullSize.
    const mid = await readTail(home, file, { bytes: fullSize - 42 });
    assert.equal(mid.offset <= fullSize, true);
    assert.equal(mid.offset, fullSize);

    // Incremental delta exceeding bytes cap falls back to bounded non-incremental tail read.
    appendFileSync(file, emojiLine.repeat(10));
    const capped = await readTail(home, file, {
      bytes: 120,
      known: { stamp: mid.stamp, incremental: true, offset: mid.offset, tailSig: mid.tailSig, ino: mid.ino, dev: mid.dev },
    });
    assert.equal(capped.incremental, false);
    assert.equal(capped.size - capped.from <= 120, true);
  });

  test("readTail detects equal-size file replacement at identical mtime via ino/dev", async (t) => {
    const home = makeTempDir(t);
    const file = join(home, "chat.jsonl");
    const replacement = join(home, "chat.jsonl.next");
    const lineA = JSON.stringify({ msg: "alpha-1234" }) + "\n";
    const lineB = JSON.stringify({ msg: "bravo-5678" }) + "\n";
    assert.equal(lineA.length, lineB.length);
    writeFileSync(file, lineA);
    const origStat = statSync(file);

    const first = await readTail(home, file);
    assert.equal(first.entries[0].msg, "alpha-1234");

    // Replace with equal-size file on a new inode and restore exact same mtime/atime.
    writeFileSync(replacement, lineB);
    utimesSync(replacement, origStat.atime, origStat.mtime);
    renameSync(replacement, file);

    const second = await readTail(home, file, { known: first.stamp });
    assert.equal(second.unchanged, false);
    assert.equal(second.entries[0].msg, "bravo-5678");
  });

  test("ompTail without sessionId switches to a newer session file in project dir", async (t) => {
    const home = makeTempDir(t);
    const ompHome = join(home, ".omp", "agent");
    const cwd = "/work/api";
    const projectDir = join(ompHome, "sessions", "--work-api--");
    mkdirSync(projectDir, { recursive: true });

    const older = join(projectDir, "2026-12-06T00-00-00_11111111-1111-4111-8111-111111111111.jsonl");
    const newer = join(projectDir, "2026-12-06T00-05-00_22222222-2222-4222-8222-222222222222.jsonl");
    writeFileSync(older, JSON.stringify({ type: "message", message: { role: "user", content: "old task" } }) + "\n");
    const oldTime = new Date("2026-12-06T00:00:00Z");
    utimesSync(older, oldTime, oldTime);

    const first = await ompTail({ ompHome, home, sessionId: null, cwd });
    assert.equal(first.path, older);
    assert.equal(first.entries[0].message.content, "old task");

    // Same newest file returns unchanged: true when stamp matches.
    const same = await ompTail({ ompHome, home, sessionId: null, cwd, known: { path: first.path, stamp: first.stamp } });
    assert.equal(same.unchanged, true);
    assert.equal(same.path, older);

    // Newer session file appears in the same project directory -> ompTail switches to it.
    writeFileSync(newer, JSON.stringify({ type: "message", message: { role: "user", content: "new task" } }) + "\n");
    const newTime = new Date("2026-12-06T00:05:00Z");
    utimesSync(newer, newTime, newTime);

    const switched = await ompTail({ ompHome, home, sessionId: null, cwd, known: { path: first.path, stamp: first.stamp } });
    assert.equal(switched.unchanged, false);
    assert.equal(switched.path, newer);
    assert.equal(switched.entries[0].message.content, "new task");
  });

  test("ompTail without sessionId compares candidates across absolute and home-relative layouts", async (t) => {
    const home = makeTempDir(t);
    const ompHome = join(home, ".omp", "agent");
    const cwd = join(home, "work", "api");
    const absKey = `--${cwd.slice(1).replace(/[:/\\]/g, "-")}--`;
    const relKey = "-work-api";
    const absDir = join(ompHome, "sessions", absKey);
    const relDir = join(ompHome, "sessions", relKey);
    mkdirSync(absDir, { recursive: true });
    mkdirSync(relDir, { recursive: true });

    const olderAbs = join(absDir, "2026-12-06T00-00-00_11111111-1111-4111-8111-111111111111.jsonl");
    const newerRel = join(relDir, "2026-12-06T00-10-00_22222222-2222-4222-8222-222222222222.jsonl");
    writeFileSync(olderAbs, JSON.stringify({ type: "message", message: { role: "user", content: "old abs" } }) + "\n");
    writeFileSync(newerRel, JSON.stringify({ type: "message", message: { role: "user", content: "new rel" } }) + "\n");
    const oldTime = new Date("2026-12-06T00:00:00Z");
    const newTime = new Date("2026-12-06T00:10:00Z");
    utimesSync(olderAbs, oldTime, oldTime);
    utimesSync(newerRel, newTime, newTime);

    const found = await ompTail({ ompHome, home, sessionId: null, cwd });
    assert.equal(found.path, newerRel);
    assert.equal(found.entries[0].message.content, "new rel");
  });
});
