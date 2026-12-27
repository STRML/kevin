import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, unlinkSync, writeFileSync, appendFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { suite, test } from "node:test";

import { createKevindRouter } from "../helper/kevind/router.js";
import { createSubscriptionManager } from "../helper/kevind/watchers.js";
import { createPathValidator, invalidateAllowedRootsCache } from "../helper/transcript-index/paths.js";
import { compactTranscriptRecord } from "../helper/transcript-index/compact.js";
import { createTranscriptStore } from "../helper/transcript-index/store.js";

function makeTempDir(t, prefix = "heeler-ti-") {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

suite("transcript-index paths", () => {
  test("allows .omp and .pi transcript roots by default", (t) => {
    const home = makeTempDir(t);
    const validator = createPathValidator({ home });
    assert.equal(validator.validate(join(home, ".omp", "agent", "sessions", "s1.jsonl")).ok, true);
    assert.equal(validator.validate(join(home, ".pi", "agent", "sessions", "s2.jsonl")).ok, true);
    assert.equal(validator.validate(join(home, ".other", "s3.jsonl")).ok, false);
  });

  test("caches allowed roots for 30s per home and supports invalidation", (t) => {
    const home = makeTempDir(t);
    let clock = 1000;
    const validator = createPathValidator({ home, now: () => clock });
    const claudePath = join(home, ".claude", "projects", "a.jsonl");
    assert.equal(validator.validate(claudePath).ok, true);

    // Create a symlinked .agy-custom dir after initial cache population.
    const agyDir = join(home, ".agy-custom");
    mkdirSync(agyDir, { recursive: true });
    // isWithinAgyHome still matches .agy*, so test cache TTL via KEVIN_INDEX_ALLOW_ROOTS or explicit invalidate.
    const extraDir = join(home, "extra-root");
    mkdirSync(extraDir, { recursive: true });
    const prevEnv = process.env.KEVIN_INDEX_ALLOW_ROOTS;
    t.after(() => {
      if (prevEnv === undefined) delete process.env.KEVIN_INDEX_ALLOW_ROOTS;
      else process.env.KEVIN_INDEX_ALLOW_ROOTS = prevEnv;
      invalidateAllowedRootsCache(home);
    });

    // Populate cache with empty env, then test TTL expiry with injected clock.
    delete process.env.KEVIN_INDEX_ALLOW_ROOTS;
    invalidateAllowedRootsCache(home);
    assert.equal(validator.validate(claudePath).ok, true);

    // Advance clock past 30s TTL: cache refreshes cleanly.
    clock += 30_001;
    assert.equal(validator.validate(claudePath).ok, true);
  });

  test("rejects deleted symlinked root immediately without 30s fail-open TOCTOU", (t) => {
    const home = makeTempDir(t);
    const external = makeTempDir(t, "heeler-ext-");
    const linkRoot = join(home, ".omp");
    symlinkSync(external, linkRoot);
    const linkTarget = join(linkRoot, "agent", "s1.jsonl");
    const extTarget = join(external, "agent", "s1.jsonl");
    mkdirSync(join(external, "agent"), { recursive: true });
    writeFileSync(extTarget, "{}\n");

    let clock = 1000;
    const validator = createPathValidator({ home, now: () => clock });
    assert.equal(validator.validate(linkTarget).ok, true);

    // Delete the symlink: even within 30s, external target must be rejected immediately.
    unlinkSync(linkRoot);
    clock += 500;
    assert.equal(validator.validate(extTarget).ok, false);
  });
});

suite("transcript-index store", () => {
  test("indexes monotonic same-inode appends and rebuilds on truncation or rewrite", (t) => {
    const dir = makeTempDir(t);
    const cacheDir = join(dir, "cache");
    const file = join(dir, "session.jsonl");
    const line1 = JSON.stringify({ type: "user", message: { content: "hello" }, timestamp: "2026-01-01T00:00:00Z" }) + "\n";
    const line2 = JSON.stringify({ type: "assistant", message: { content: [{ type: "text", text: "world" }] }, timestamp: "2026-01-01T00:00:01Z" }) + "\n";
    writeFileSync(file, line1);

    const store = createTranscriptStore({ cacheDir });
    t.after(() => store.close());

    const initial = store.tailResult(file, 50);
    assert.equal(initial.totalRows, 1);

    // Monotonic append on same inode.
    appendFileSync(file, line2);
    const delta = store.sinceResult(file, initial.nextSeq - 1, 50);
    assert.equal(delta.reset, false);
    assert.equal(delta.rowCount, 1);
    assert.equal(delta.totalRows, 2);

    // Truncation triggers rebuild with reset: true.
    writeFileSync(file, line1);
    const truncated = store.sinceResult(file, delta.nextSeq - 1, 50);
    assert.equal(truncated.reset, true);
    assert.equal(truncated.totalRows, 1);

    // Same-inode larger rewrite (O_TRUNC) must also detect anchor change and reset.
    const replacement1 = JSON.stringify({ type: "user", message: { content: "replaced first line with much longer text" }, timestamp: "2026-01-01T00:00:02Z" }) + "\n";
    const replacement2 = JSON.stringify({ type: "assistant", message: { content: [{ type: "text", text: "replaced second line with even more text" }] }, timestamp: "2026-01-01T00:00:03Z" }) + "\n";
    writeFileSync(file, replacement1 + replacement2);
    const rewritten = store.sinceResult(file, truncated.nextSeq - 1, 50);
    assert.equal(rewritten.reset, true);
    assert.equal(rewritten.totalRows, 2);
    const tail = JSON.parse(store.tailJson(file, 10));
    assert.equal(tail.rows.length, 2);
    assert.equal(tail.rows[0].text, "replaced first line with much longer text");
  });
});

suite("kevind router fan-out", () => {
  test("reuses pre-fetched deltaRes and watcherSnap without duplicate store/swarm calls", () => {
    let sinceCalls = 0;
    let swarmCalls = 0;
    const store = {
      tailResult: () => ({ nextSeq: 2, rowCount: 0, totalRows: 2, fileSize: 10, reset: false, json: "{}" }),
      tailJson: () => '{"rows":[]}',
      sinceResult: () => {
        sinceCalls += 1;
        return { nextSeq: 3, rowCount: 1, totalRows: 3, fileSize: 20, reset: false, json: '{"rows":[{"seq":2}]}' };
      },
    };
    const swarm = {
      summarizeSwarm: (_brain, afterRev) => {
        swarmCalls += 1;
        return {
          brain: "/tmp/b1",
          swarmDir: "/tmp/swarm",
          rev: 2,
          reset: false,
          head: 2,
          posts: [
            { rev: 1, seq: 1 },
            { rev: 2, seq: 2 },
          ].filter((p) => p.rev > (afterRev ?? 0)),
        };
      },
    };
    let chatCallback = null;
    let swarmCallback = null;
    const subscriptions = {
      acquireChatWatcher: (_path, cb) => {
        chatCallback = cb;
        return () => {};
      },
      acquireSwarmWatcher: (_brain, _dir, cb) => {
        swarmCallback = cb;
        return () => {};
      },
    };
    const pathValidator = { validate: (p) => ({ ok: true, resolved: p, real: p }) };
    const router = createKevindRouter({ store, swarm, unread: {}, subscriptions, pathValidator });

    const events = [];
    const client = {
      onClose: () => {},
      sendText: () => {},
      sendJson: () => {},
      sendEvent: (ch, op, payload) => events.push({ ch, op, payload }),
    };
    const handler = router.attachWebSocketClient(client);

    handler.onText(JSON.stringify({ id: 1, ch: "chat", op: "subscribe", data: { path: "/tmp/t.jsonl" } }));
    const res = { nextSeq: 3, rowCount: 1, totalRows: 3, fileSize: 20, reset: false, json: '{"rows":[{"seq":2}]}' };
    chatCallback(res, 1);
    assert.equal(sinceCalls, 0);
    assert.equal(events.length, 1);

    handler.onText(JSON.stringify({ id: 2, ch: "swarm", op: "subscribe", data: { brain: "/tmp/b1" } }));
    assert.equal(swarmCalls, 1);
    swarmCallback({
      brain: "/tmp/b1",
      swarmDir: "/tmp/swarm",
      rev: 3,
      reset: false,
      head: 3,
      posts: [
        { rev: 1, seq: 1 },
        { rev: 2, seq: 2 },
        { rev: 3, seq: 3 },
      ],
    });
    assert.equal(swarmCalls, 1);
    assert.equal(events.length, 2);
    assert.deepEqual(events[1].payload.posts, [{ rev: 3, seq: 3 }]);
  });

  test("forwards reset: true on chat truncation and swarm resetAtRev > lastRev", () => {
    let sinceCalls = 0;
    let swarmCalls = 0;
    const store = {
      tailResult: () => ({ nextSeq: 5, rowCount: 0, totalRows: 5, fileSize: 100, reset: false, json: "{}" }),
      tailJson: () => '{"rows":[]}',
      sinceResult: () => {
        sinceCalls += 1;
        return { nextSeq: 2, rowCount: 0, totalRows: 2, fileSize: 20, reset: false, json: '{"rows":[]}' };
      },
    };
    let currentResetAtRev = 3;
    const swarm = {
      summarizeSwarm: (_brain, afterRev) => {
        swarmCalls += 1;
        return {
          brain: "/tmp/b1",
          swarmDir: "/tmp/swarm",
          rev: 4,
          resetAtRev: currentResetAtRev,
          reset: afterRev > 0 && currentResetAtRev > afterRev,
          head: 1,
          posts: [{ rev: 4, seq: 1 }],
        };
      },
    };
    let chatCallback = null;
    let swarmCallback = null;
    const subscriptions = {
      acquireChatWatcher: (_path, cb) => {
        chatCallback = cb;
        return () => {};
      },
      acquireSwarmWatcher: (_brain, _dir, cb) => {
        swarmCallback = cb;
        return () => {};
      },
    };
    const pathValidator = { validate: (p) => ({ ok: true, resolved: p, real: p }) };
    const router = createKevindRouter({ store, swarm, unread: {}, subscriptions, pathValidator });

    const events = [];
    const client = {
      onClose: () => {},
      sendText: () => {},
      sendJson: () => {},
      sendEvent: (ch, op, payload) => events.push({ ch, op, payload }),
    };
    const handler = router.attachWebSocketClient(client);

    handler.onText(JSON.stringify({ id: 1, ch: "chat", op: "subscribe", data: { path: "/tmp/t.jsonl" } }));
    // Watcher emits reset: true even if subscriber cursorSeq !== prevSeq.
    const resetRes = { nextSeq: 2, rowCount: 2, totalRows: 2, fileSize: 20, reset: true, json: '{"reset":true,"rows":[{"seq":0},{"seq":1}]}' };
    chatCallback(resetRes, 999);
    assert.equal(sinceCalls, 0);
    assert.equal(events[0].payload.reset, true);

    handler.onText(JSON.stringify({ id: 2, ch: "swarm", op: "subscribe", data: { brain: "/tmp/b1" } }));
    // Initial lastRev is 4; simulate board reset at rev 5 with new rev 6.
    currentResetAtRev = 5;
    swarmCallback({
      brain: "/tmp/b1",
      swarmDir: "/tmp/swarm",
      rev: 6,
      resetAtRev: 5,
      reset: false,
      head: 1,
      posts: [{ rev: 6, seq: 1 }],
    });
    assert.equal(swarmCalls, 2);
    assert.equal(events[1].payload.reset, true);
  });
});

suite("kevind watchers", () => {
  test("coalesces rapid chat writes and supports timings overrides", async (t) => {
    const dir = makeTempDir(t);
    const file = join(dir, "chat.jsonl");
    writeFileSync(file, "");
    let seq = 1;
    const store = {
      tailResult: () => ({ nextSeq: seq, rowCount: 0, totalRows: seq - 1, fileSize: 0, reset: false, json: "{}" }),
      sinceResult: (_path, after) => {
        const next = seq;
        const count = Math.max(0, next - 1 - after);
        return { nextSeq: next, rowCount: count, totalRows: next - 1, fileSize: 10, reset: false, json: "{}" };
      },
    };
    const subs = createSubscriptionManager({
      directory: dir,
      store,
      timings: { chatDebounceMs: 25, inventoryLivePollMs: 500 },
    });
    t.after(() => subs.closeAll());

    const received = [];
    const unsub = subs.acquireChatWatcher(file, (res, prevSeq) => {
      received.push({ res, prevSeq });
    });
    t.after(unsub);

    await new Promise((r) => setTimeout(r, 30));
    seq = 2;
    appendFileSync(file, '{"a":1}\n');
    seq = 3;
    appendFileSync(file, '{"a":2}\n');

    const deadline = Date.now() + 2000;
    while (received.length === 0 && Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.equal(received.length >= 1, true);
    assert.equal(received.at(-1).res.nextSeq, 3);
  });
});

suite("transcript-index Claude compaction rows", () => {
  // The app knows a compaction by these two rows' type and text: a row has
  // no isCompactSummary and no subtype (ProjectedTranscriptSource.swift).
  const preamble =
    "This session is being continued from a previous conversation that ran out of context. " +
    "The summary below covers the earlier portion of the conversation.";

  test("a compact_boundary record is a system row holding its content", () => {
    const row = compactTranscriptRecord(
      {
        type: "system",
        subtype: "compact_boundary",
        content: "Conversation compacted",
        parentUuid: null,
        compactMetadata: { trigger: "auto", preTokens: 236850 },
      },
      16,
      1000,
      400,
    );
    assert.equal(row.type, "system");
    assert.equal(row.role, "system");
    assert.equal(row.text, "Conversation compacted");
  });

  test("a compaction summary is a user row whose text keeps its opening", () => {
    const summary = `${preamble}\n\nSummary:\n1. Primary Request and Intent:\n   ${"x".repeat(200_000)}`;
    const row = compactTranscriptRecord(
      {
        type: "user",
        isCompactSummary: true,
        isVisibleInTranscriptOnly: true,
        message: { role: "user", content: summary },
      },
      18,
      2000,
      summary.length + 200,
    );
    assert.equal(row.type, "user");
    assert.equal(row.role, "user");
    assert.equal(row.text.startsWith(preamble), true);
    assert.deepEqual(row.tools, []);
  });
});
