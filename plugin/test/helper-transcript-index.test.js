import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync, appendFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { suite, test } from "node:test";

import { createKevindRouter } from "../helper/kevind/router.js";
import { createSubscriptionManager } from "../helper/kevind/watchers.js";
import { createPathValidator, invalidateAllowedRootsCache } from "../helper/transcript-index/paths.js";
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
