import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { createApnsSender } from "../src/delivery/apns.js";
import { apnsStateOf } from "../src/delivery/apns-status.js";
import { readApnsConfig } from "../src/delivery/apns-config.js";

let directory;
const DEVICE = {
  token: "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
  env: "production",
  key: Buffer.alloc(32, 0x42),
};

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "apns-relay-fallback-"));
  chmodSync(directory, 0o700);
});

afterEach(() => {
  rmSync(directory, { recursive: true, force: true });
});

suite("Host Helper Push Relay fallback when apns.json is absent", () => {
  test("reports ready and sends alerts + Live Activities through relay when apns.json is missing", async () => {
    const requests = [];
    const fetchImpl = async (url, init) => {
      requests.push({ url, body: JSON.parse(init.body) });
      return {
        status: 200,
        headers: new Headers(),
        text: async () => JSON.stringify({ apnsId: "apns-1" }),
      };
    };

    assert.equal(apnsStateOf(readApnsConfig(directory), "https://kevin-push-relay.example.workers.dev"), "ready");

    const sender = createApnsSender({
      directory,
      defaultRelayUrl: "https://kevin-push-relay.example.workers.dev",
      fetchImpl,
    });
    assert.equal(sender.ready(), true);

    const alertOutcome = await sender.sendAlert(DEVICE, '{"v":1}', "collapse-1");
    assert.equal(alertOutcome, "ok");

    const nowSec = Math.floor(Date.now() / 1000);
    const activityOutcome = await sender.sendActivity(
      DEVICE,
      { agents: [], host: "mbp", v: 1 },
      { event: "update", priority: 5, timestamp: nowSec, counts: { working: 1, blocked: 0, done: 0 } },
    );
    assert.equal(activityOutcome, "ok");

    assert.equal(requests.length, 2);
    assert.equal(requests[0].url, "https://kevin-push-relay.example.workers.dev/push");
    assert.equal(requests[0].body.token, DEVICE.token);
    assert.equal(requests[0].body.env, "production");
    assert.equal(requests[0].body.collapse, "collapse-1");

    assert.equal(requests[1].url, "https://kevin-push-relay.example.workers.dev/push");
    assert.equal(requests[1].body.kind, "liveactivity");
    assert.equal(requests[1].body.event, "update");
    assert.equal(requests[1].body.stale_date, nowSec + 900);
    assert.deepEqual(requests[1].body.counts, { working: 1, blocked: 0, done: 0 });
  });

  test("retries alternate APNs environment on 400 BadDeviceToken through relay", async () => {
    const envs = [];
    const fetchImpl = async (_url, init) => {
      const body = JSON.parse(init.body);
      envs.push(body.env);
      if (body.env === "production") {
        return {
          status: 400,
          headers: new Headers(),
          text: async () => JSON.stringify({ reason: "BadDeviceToken" }),
        };
      }
      return {
        status: 200,
        headers: new Headers(),
        text: async () => JSON.stringify({ apnsId: "apns-2" }),
      };
    };

    const sender = createApnsSender({
      directory,
      defaultRelayUrl: "https://kevin-push-relay.example.workers.dev",
      fetchImpl,
    });
    const outcome = await sender.sendAlert(DEVICE, '{"v":1}', "c1");
    assert.equal(outcome, "ok");
    assert.deepEqual(envs, ["production", "sandbox"]);
  });

  test("fails closed when apns.json exists but is unreadable instead of leaking to relay", async () => {
    writeFileSync(join(directory, "apns.json"), "{invalid", { mode: 0o600 });
    assert.equal(apnsStateOf(readApnsConfig(directory), "https://kevin-push-relay.example.workers.dev"), "unreadable");

    let called = false;
    const sender = createApnsSender({
      directory,
      defaultRelayUrl: "https://kevin-push-relay.example.workers.dev",
      fetchImpl: async () => {
        called = true;
        return { status: 200, headers: new Headers(), text: async () => "{}" };
      },
    });
    assert.equal(sender.ready(), false);
    await assert.rejects(sender.sendAlert(DEVICE, '{"v":1}', "c1"), { code: "unconfigured" });
    assert.equal(called, false);
  });
});
