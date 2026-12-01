// An alert that APNs puts off for longer than the notifier's own retries last.
// The sender's clock and the retry timers are one stood-in clock.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { start } from "../helper/cmux/follower.js";
import { createApnsSender } from "../helper/shared/delivery/apns.js";
import { startApnsFor } from "./support/fake-apns.js";
import { FakeCmux } from "./support/fake-cmux.js";

const DEBOUNCE_MS = 15;
const TIMINGS = { pollMs: 10, reconcileMs: 20, retryDelayMs: 20, refreshGapMs: 5, resubscribeMs: 15 };

function stoodInClock() {
  let now = Date.now();
  const waits = new Set();
  const nextDue = (limit) =>
    [...waits].filter((wait) => wait.at <= limit).sort((left, right) => left.at - right.at)[0];
  return {
    now: () => now,
    retryTimers: {
      set(run, delayMs) {
        const wait = { at: now + delayMs, run };
        waits.add(wait);
        return wait;
      },
      clear: (wait) => waits.delete(wait),
    },
    async advance(ms) {
      const end = now + ms;
      for (let wait = nextDue(end); wait !== undefined; wait = nextDue(end)) {
        waits.delete(wait);
        now = wait.at;
        await wait.run();
      }
      now = end;
    },
  };
}

let directory;
let cmux;
let apns;
let sender;
let clock;
let helper;
let answers;

async function waitFor(condition, what, limitMs = 3000) {
  const deadline = Date.now() + limitMs;
  while (!condition()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}`);
    await sleep(5);
  }
}

const settle = async () => {
  const seen = cmux.snapshots;
  await waitFor(() => cmux.snapshots >= seen + 3, "three snapshots");
  await sleep(DEBOUNCE_MS * 4);
};

const delivered = () => apns.requests.filter((request) => request.answered === 200);

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-pause-"));
  writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: DEBOUNCE_MS, retry_delay_ms: 1 }));
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({
      v: 1,
      devices: [
        {
          token: "a0".repeat(32),
          key: randomBytes(32).toString("base64url"),
          env: "sandbox",
          session: "cmux",
          notify: { blocked: true, done: true },
        },
      ],
    }),
  );
  answers = [{ status: 429, headers: { "retry-after": "900" }, body: { reason: "TooManyRequests" } }];
  apns = await startApnsFor(directory, (request) => {
    const answer = answers.shift() ?? { status: 200 };
    request.answered = answer.status;
    return answer;
  });
  clock = stoodInClock();
  sender = createApnsSender({ directory, now: clock.now });
  cmux = new FakeCmux();
  cmux.addPane("a");
  cmux.addPane("b", { source: "codex" });
  await cmux.start();
  helper = start({
    directory,
    connect: cmux.connect,
    inspectProcess: async () => ({ interactive: true, core: false, tmux: null }),
    userActive: async () => true,
    sendAlert: sender.sendAlert,
    retryTimers: clock.retryTimers,
    timings: TIMINGS,
  });
  await settle();
});

afterEach(async () => {
  await helper.stop();
  sender.close();
  await cmux.stop();
  await apns.close();
  rmSync(directory, { recursive: true, force: true });
});

suite("an alert APNs puts off for fifteen minutes", () => {
  test("is sent when the pause ends, and not before", async () => {
    cmux.notify("a", "Completed");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    await clock.advance(899_000);
    assert.equal(apns.requests.length, 1);
    await clock.advance(2_000);
    await waitFor(() => delivered().length === 1, "the delivery after the pause");
    await clock.advance(3_600_000);
    assert.equal(apns.requests.length, 2);
  });

  test("reaches the device with what else was refused during the pause", async () => {
    cmux.notify("a", "Completed");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    cmux.notify("b", "Permission");
    await settle();
    await clock.advance(899_000);
    assert.equal(apns.requests.length, 1);
    await clock.advance(2_000);
    await waitFor(() => delivered().length === 2, "both deliveries");
    assert.equal(apns.requests.length, 3);
  });

  test("still gives up after five sends that APNs refused", async () => {
    answers = Array.from({ length: 20 }, () => ({ status: 429, headers: { "retry-after": "900" } }));
    cmux.notify("a", "Completed");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    for (let round = 0; round < 12; round += 1) await clock.advance(901_000);
    assert.equal(apns.requests.length, 6);
  });
});
