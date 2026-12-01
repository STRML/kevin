// An alert that APNs puts off for longer than the notifier's own retries last.
// The sender's clock and the retry timers are one stood-in clock.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdtempSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { start } from "../helper/cmux/follower.js";
import { createApnsSender } from "../helper/shared/delivery/apns.js";
import { startApnsFor } from "./support/fake-apns.js";
import { FakeCmux, surfaceId } from "./support/fake-cmux.js";

const DEBOUNCE_MS = 15;
const TIMINGS = { pollMs: 10, reconcileMs: 20, retryDelayMs: 20, refreshGapMs: 5, resubscribeMs: 15 };

function stoodInClock() {
  let now = Date.now();
  const waits = new Set();
  const delays = [];
  const nextDue = (limit) =>
    [...waits].filter((wait) => wait.at <= limit).sort((left, right) => left.at - right.at)[0];
  return {
    now: () => now,
    delays,
    retryTimers: {
      now: () => now,
      set(run, delayMs) {
        delays.push(delayMs);
        const wait = { at: now + delayMs, run };
        waits.add(wait);
        return wait;
      },
      clear: (wait) => waits.delete(wait),
    },
    async advance(ms) {
      const end = now + ms;
      let ran = 0;
      for (let wait = nextDue(end); wait !== undefined; wait = nextDue(end)) {
        assert.ok((ran += 1) <= 100, `more than 100 retry waits within ${ms} ms`);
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
let answer;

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

const register = (...tokens) =>
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({
      v: 1,
      devices: tokens.map((token) => ({
        token,
        key: randomBytes(32).toString("base64url"),
        env: "sandbox",
        session: "cmux",
        notify: { blocked: true, done: true },
      })),
    }),
  );

const delivered = () => apns.requests.filter((request) => request.answered === 200);

/** Without `sendAlert`, the Helper's own sender reads `apns.json` as it does in service. */
function startHelper(delivery = {}) {
  helper = start({
    directory,
    connect: cmux.connect,
    inspectProcess: async () => ({ interactive: true, core: false, tmux: null }),
    userActive: async () => true,
    retryTimers: clock.retryTimers,
    timings: TIMINGS,
    ...delivery,
  });
}

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-pause-"));
  writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: DEBOUNCE_MS, retry_delay_ms: 1 }));
  register("a0".repeat(32));
  answers = [{ status: 429, headers: { "retry-after": "900" }, body: { reason: "TooManyRequests" } }];
  answer = () => answers.shift() ?? { status: 200 };
  apns = await startApnsFor(directory, (request) => {
    const response = answer(request);
    request.answered = response.status;
    return response;
  });
  clock = stoodInClock();
  sender = createApnsSender({ directory, now: clock.now });
  cmux = new FakeCmux();
  cmux.addPane("a");
  cmux.addPane("b", { source: "codex" });
  await cmux.start();
  startHelper({ sendAlert: sender.sendAlert });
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

  test("reaches one device after another has used up its own retries", async () => {
    const slow = "a0".repeat(32);
    const failing = "b0".repeat(32);
    register(slow, failing);
    let slowAnswers = [{ status: 429, headers: { "retry-after": "900" } }];
    answer = (request) =>
      request.body.token === failing
        ? { status: 429, headers: { "retry-after": "1" } }
        : (slowAnswers.shift() ?? { status: 200 });
    cmux.notify("a", "Permission");
    await waitFor(() => apns.requests.length === 2, "a send to each device");
    await sleep(30);
    const sentTo = (token) => apns.requests.filter((request) => request.body.token === token);
    await clock.advance(899_000);
    assert.deepEqual([sentTo(slow).length, sentTo(failing).length], [1, 6]);
    await clock.advance(2_000);
    await waitFor(() => delivered().length === 1, "the slow device's delivery");
    await clock.advance(3_600_000);
    assert.deepEqual([sentTo(slow).length, sentTo(failing).length], [2, 6]);
  });

  test("keeps a device's last try though another device's shorter wait comes first", async () => {
    const slow = "a0".repeat(32);
    const failing = "b0".repeat(32);
    register(slow, failing);
    const tries = { [slow]: 0, [failing]: 0 };
    answer = (request) => {
      const { token } = request.body;
      tries[token] += 1;
      if (token === failing) return { status: 429, headers: { "retry-after": "1" } };
      // The fifth send, at 450 s, is put off for fifteen minutes; the sixth goes through.
      if (tries[token] === 5) return { status: 429, headers: { "retry-after": "900" } };
      return tries[token] < 5 ? { status: 429, headers: { "retry-after": "1" } } : { status: 200 };
    };
    cmux.notify("a", "Permission");
    await waitFor(() => apns.requests.length === 2, "a send to each device");
    await sleep(30);
    await clock.advance(1_349_000);
    assert.equal(tries[slow], 5);
    await clock.advance(2_000);
    await waitFor(() => delivered().length === 1, "the slow device's delivery");
    await clock.advance(3_600_000);
    assert.deepEqual([tries[slow], tries[failing]], [6, 6]);
  });

  test("is still sent when the pause ends though the pane was decided again during it", async () => {
    cmux.notify("a", "Permission");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    await clock.advance(100_000);
    for (const focused of [surfaceId("a"), null]) {
      cmux.focused = focused;
      await settle();
    }
    await clock.advance(801_000);
    await waitFor(() => delivered().length === 1, "the delivery after the pause");
  });

  test("arms nothing while there is no push key, and sends once there is one again", async () => {
    await helper.stop();
    startHelper();
    await settle();
    cmux.notify("a", "Permission");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    unlinkSync(join(directory, "apns.json"));
    await clock.advance(901_000);
    await clock.advance(3_600_000);
    assert.equal(apns.requests.length, 1);
    apns.reachable();
    await waitFor(() => delivered().length === 1, "the delivery once the key is back");
  });

  for (const [name, before, during] of [
    ["late in the pause", 899_000, 0],
    ["for most of the pause", 100_000, 700_000],
    ["until after the pause ended", 100_000, 900_000],
  ]) {
    test(`keeps its deadline though the same cmux was gone ${name}`, async () => {
      cmux.notify("a", "Completed");
      await waitFor(() => apns.requests.length === 1, "the first send");
      await sleep(30);
      await clock.advance(before);
      await cmux.stop();
      await sleep(60);
      await clock.advance(during);
      await cmux.start();
      await settle();
      await clock.advance(Math.max(901_000 - before - during, 0));
      await waitFor(() => delivered().length === 1, "the delivery by the end of the pause");
      await clock.advance(3_600_000);
      assert.equal(apns.requests.length, 2);
    });
  }

  test("follows a debounce's try, made when a retry was due, with a wait and not with another try", async () => {
    answers.push({ status: 429, headers: { "retry-after": "5" } });
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: 150, retry_delay_ms: 1 }));
    cmux.notify("a", "Permission");
    await waitFor(() => apns.requests.length === 1, "the first send");
    await sleep(30);
    cmux.focused = surfaceId("a");
    await sleep(40);
    // The retry comes due while the change's debounce is still running.
    await clock.advance(900_001);
    await waitFor(() => apns.requests.length === 2, "the debounce's try");
    await sleep(30);
    assert.ok(!clock.delays.includes(0), `waits ${clock.delays.join(", ")}`);
    assert.ok(clock.delays.at(-1) >= 5000, `waits ${clock.delays.join(", ")}`);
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
