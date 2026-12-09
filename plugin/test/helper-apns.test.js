// The Helper's real notification and Live Activity listeners, sending to a fake
// APNs (ADR 0069). Reports are handed to the listeners directly, so no core,
// tmux or Rex socket is needed.

import { afterEach, beforeEach, mock, suite, test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { liveActivityListener, tmuxLiveActivityListener } from "../helper/notifications/activity.js";
import { notificationListener, tmuxNotificationListener } from "../helper/notifications/notifier.js";
import { startFakeApns, writeApnsConfig } from "./support/fake-apns.js";
import { waitFor } from "./support/fake-core.js";

const SESSION = "work";
const KEY_A = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
const TOKEN_A = "a".repeat(64);
const ACTIVITY_A = "c".repeat(64);
const CLAUDE = { pid: 4242, name: "claude", argv: ["claude"], cwd: "/work/app" };

let directory;
let fake;
let logs;

const log = (line) => logs.push(line);
const settle = () => new Promise((done) => setTimeout(done, 120));

function register() {
  const entry = {
    token: TOKEN_A,
    key: KEY_A.toString("base64url"),
    env: "sandbox",
    session: SESSION,
    notify: { blocked: true, done: true },
    live_activity: { token: ACTIVITY_A },
  };
  writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [entry] }));
}

const registrations = () => JSON.parse(readFileSync(join(directory, "notifications.json"), "utf8")).devices;

function terminal(state) {
  return {
    address: "t1",
    state: "live",
    pid: 7,
    argv: ["/bin/zsh"],
    cwd: "/work/app",
    title: "Fix the bug",
    foreground: CLAUDE,
    status: { state, app: "claude-code" },
    reported: true,
    turn: 0,
  };
}

const inventory = (state) => new Map([["t1", terminal(state)]]);

/** A known core whose Agent moves from Working to Blocked. */
function becomeBlocked(listener) {
  listener.connected({ session: SESSION, coreId: "core-1", inventory: inventory("working") });
  listener.inventoryReplaced({ session: SESSION, inventory: inventory("blocked") });
}

beforeEach(async () => {
  directory = join(mkdtempSync(join(tmpdir(), "helper-apns-")), "helper");
  mkdirSync(directory, { mode: 0o700 });
  writeFileSync(
    join(directory, "notify.json"),
    JSON.stringify({ relay_url: "", debounce_ms: 10, activity_debounce_ms: 10, retry_delay_ms: 1 }),
  );
  logs = [];
  fake = undefined;
});

afterEach(async () => {
  await fake?.close();
  rmSync(join(directory, ".."), { recursive: true, force: true });
});

async function apns(respond) {
  fake = await startFakeApns(respond);
  writeApnsConfig(directory, fake);
}

const alerts = () => fake.requests.filter((request) => request.headers["apns-push-type"] === "alert");
const activities = () => fake.requests.filter((request) => request.headers["apns-push-type"] === "liveactivity");

suite("the Helper without apns.json", () => {
  test("sends nothing when relay is disabled, says so once, and keeps every registration", async () => {
    fake = await startFakeApns();
    writeFileSync(
      join(directory, "notify.json"),
      JSON.stringify({ relay_url: "", debounce_ms: 10, activity_debounce_ms: 10 }),
    );
    register();
    const before = registrations();
    const alert = notificationListener({ directory, log });
    const activity = liveActivityListener({ directory, log });

    becomeBlocked(alert);
    becomeBlocked(activity);
    await settle();
    activity.inventoryReplaced({ session: SESSION, inventory: inventory("working") });
    await settle();

    assert.equal(fake.requests.length, 0);
    assert.deepEqual(registrations(), before);
    assert.equal(logs.filter((line) => line.includes("no apns.json")).length, 1, logs.join("\n"));
    assert.equal(logs.length, 1, logs.join("\n"));
  });

  test("marks nothing as sent, so the next report delivers once apns.json is there", async () => {
    register();
    const alert = notificationListener({ directory, log });
    becomeBlocked(alert);
    await settle();

    await apns();
    alert.inventoryReplaced({ session: SESSION, inventory: inventory("blocked") });

    await waitFor(() => alerts().length === 1, "the alert that waited for apns.json");
  });

  // tmux and cmux report every Pane at each poll, and arm only what changed.
  test("a Pane that stays Blocked through its polls is sent once apns.json is there", async () => {
    const entry = { token: TOKEN_A, key: KEY_A.toString("base64url"), env: "sandbox", session: "tmux/work", notify: { blocked: true } };
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [entry] }));
    const listener = tmuxNotificationListener({ directory, log });
    const panes = (state) => [
      { paneID: "%1", agentKind: "claude", isDead: false, sessionName: "main", status: `state=${state}:app=claude-code:turn=0:blocked=1` },
    ];
    const poll = () => listener.panesUpdated({ socket: "work", instance: "server-1", panes: panes("blocked") });
    listener.serverStarted({ socket: "work", instance: "server-1", panes: panes("working") });
    // Polls closer together than the debounce must not hold it back for ever.
    const polling = setInterval(poll, 4);
    try {
      await settle();
      await apns();
      await waitFor(() => alerts().length === 1, "the alert that waited for apns.json", 2000);
      await settle();
      assert.equal(alerts().length, 1);
    } finally {
      clearInterval(polling);
      listener.serverEnded({ socket: "work" });
    }
  });

  const tmuxDevice = () => {
    const entry = {
      token: TOKEN_A, key: KEY_A.toString("base64url"), env: "sandbox", session: "tmux/work",
      notify: { blocked: true }, live_activity: { token: ACTIVITY_A },
    };
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [entry] }));
  };
  const blockedPanes = {
    socket: "work",
    instance: "server-1",
    panes: [{ paneID: "%1", agentKind: "claude", isDead: false, sessionName: "main", status: "state=blocked:app=claude-code:turn=0:blocked=1" }],
  };

  test("polls arm no further decisions while nothing can be sent", async (t) => {
    const debounceMs = 37;
    writeFileSync(
      join(directory, "notify.json"),
      JSON.stringify({ relay_url: "", debounce_ms: debounceMs, activity_debounce_ms: debounceMs }),
    );
    tmuxDevice();
    const listeners = [tmuxNotificationListener({ directory, log }), tmuxLiveActivityListener({ directory, log })];
    for (const listener of listeners) listener.serverStarted(blockedPanes);
    // The first decision of each, which finds no apns.json.
    await settle();
    const armed = t.mock.method(globalThis, "setTimeout");
    for (let poll = 0; poll < 5; poll += 1) {
      for (const listener of listeners) listener.panesUpdated(blockedPanes);
      await new Promise((done) => setImmediate(done));
    }
    assert.equal(armed.mock.calls.filter((call) => call.arguments[1] === debounceMs).length, 0);
    for (const listener of listeners) listener.serverEnded({ socket: "work" });
  });

  test("a Live Activity that stayed unsent goes at a poll after apns.json appears", async () => {
    tmuxDevice();
    const listener = tmuxLiveActivityListener({ directory, log });
    listener.serverStarted(blockedPanes);
    await settle();
    await apns();

    listener.panesUpdated(blockedPanes);

    await waitFor(() => activities().length === 1, "the activity that waited for apns.json", 2000);
    listener.serverEnded({ socket: "work" });
  });

  test("says so as soon as it starts listening", () => {
    notificationListener({ directory, log });
    assert.match(logs.join("\n"), /no apns\.json/);
    assert.equal(existsSync(join(directory, "apns.json")), false);
  });
});

suite("the Helper's network use without apns.json", () => {
  test("opens no connection when relay_url is explicitly disabled", async () => {
    writeFileSync(
      join(directory, "notify.json"),
      JSON.stringify({ relay_url: "", debounce_ms: 10, activity_debounce_ms: 10 }),
    );
    register();
    const connect = mock.method(Socket.prototype, "connect");
    const fetched = mock.method(globalThis, "fetch", async () => new Response("{}"));
    try {
      becomeBlocked(notificationListener({ directory, log }));
      becomeBlocked(liveActivityListener({ directory, log }));
      await new Promise((done) => setTimeout(done, 120));

      assert.equal(connect.mock.callCount(), 0);
      assert.equal(fetched.mock.callCount(), 0);
    } finally {
      mock.restoreAll();
    }
  });

  test("falls back to Kevin's hosted Push Relay (never upstream) on a fresh Host or retired relay URL", async () => {
    writeFileSync(
      join(directory, "notify.json"),
      JSON.stringify({ relay_url: "https://heeler-apns.bybee.dev", debounce_ms: 10, activity_debounce_ms: 10 }),
    );
    register();
    const urls = [];
    const fetched = mock.method(globalThis, "fetch", async (url) => {
      urls.push(String(url));
      return new Response(JSON.stringify({ apnsId: "ok" }), { status: 200 });
    });
    try {
      becomeBlocked(notificationListener({ directory, log }));
      await waitFor(() => urls.length >= 1, "relay alert post", 2000);
      assert.equal(urls[0], "https://kevin-push-relay.sreed.workers.dev/push");
      assert.equal(fetched.mock.callCount() >= 1, true);
    } finally {
      mock.restoreAll();
    }
  });

  test("the same listeners do connect once apns.json is there", async () => {
    await apns();
    register();
    const connect = mock.method(Socket.prototype, "connect");
    try {
      becomeBlocked(notificationListener({ directory, log }));
      await waitFor(() => alerts().length === 1, "the alert");
      assert.ok(connect.mock.callCount() > 0);
    } finally {
      mock.restoreAll();
    }
  });
});

suite("the Helper with apns.json", () => {
  test("sends Blocked and the Live Activity update to APNs", async () => {
    await apns();
    register();
    becomeBlocked(notificationListener({ directory, log }));
    becomeBlocked(liveActivityListener({ directory, log }));

    await waitFor(() => alerts().length === 1 && activities().length >= 1, "both pushes");

    assert.equal(alerts()[0].path, `/3/device/${TOKEN_A}`);
    assert.equal(activities()[0].path, `/3/device/${ACTIVITY_A}`);
  });

  test("a relay_url the app wrote is ignored", async () => {
    await apns();
    writeFileSync(
      join(directory, "notify.json"),
      JSON.stringify({ relay_url: "http://127.0.0.1:9", debounce_ms: 10 }),
    );
    register();
    becomeBlocked(notificationListener({ directory, log }));
    await waitFor(() => alerts().length === 1, "the alert");
  });

  test("410 for an alert token drops that registration", async () => {
    await apns(() => ({ status: 410, body: { reason: "Unregistered" } }));
    register();
    becomeBlocked(notificationListener({ directory, log }));
    await waitFor(() => registrations().length === 0, "the pruning");
    assert.equal(fake.requests.length, 1);
  });

  test("BadDeviceToken in one environment moves the registration to the one that accepts", async () => {
    await apns((request) =>
      request.env === "production" ? { status: 200 } : { status: 400, body: { reason: "BadDeviceToken" } });
    register();
    becomeBlocked(notificationListener({ directory, log }));

    await waitFor(() => registrations()[0]?.env === "production", "the stored environment");
    assert.deepEqual(alerts().map((request) => request.env), ["sandbox", "production"]);
    assert.equal(registrations()[0].token, TOKEN_A);
  });

  test("BadDeviceToken in both environments drops that registration", async () => {
    await apns(() => ({ status: 400, body: { reason: "BadDeviceToken" } }));
    register();
    becomeBlocked(notificationListener({ directory, log }));
    await waitFor(() => registrations().length === 0, "the pruning");
    assert.equal(fake.requests.length, 2);
  });

  test("410 for an activity token drops only live_activity", async () => {
    await apns(() => ({ status: 410, body: { reason: "Unregistered" } }));
    register();
    becomeBlocked(liveActivityListener({ directory, log }));
    await waitFor(() => registrations()[0].live_activity === undefined, "the pruning");
    assert.equal(registrations()[0].token, TOKEN_A);
  });

  for (const [status, reason] of [
    [403, "InvalidProviderToken"],
    [400, "DeviceTokenNotForTopic"],
    [429, "TooManyRequests"],
    [500, "InternalServerError"],
  ]) {
    test(`${status} ${reason} keeps the registration and does not repeat on every report`, async () => {
      await apns(() => ({ status, body: { reason } }));
      writeFileSync(
        join(directory, "notify.json"),
        JSON.stringify({ debounce_ms: 10, activity_debounce_ms: 10, retry_delay_ms: 20 }),
      );
      register();
      const before = registrations();
      const activity = liveActivityListener({ directory, log });

      becomeBlocked(activity);
      await waitFor(() => logs.some((line) => line.includes(reason)), "the failure");
      const sent = fake.requests.length;
      const said = logs.length;
      for (let report = 0; report < 4; report += 1) {
        activity.inventoryReplaced({ session: SESSION, inventory: inventory(report % 2 ? "blocked" : "working") });
        await new Promise((done) => setTimeout(done, 25));
      }

      assert.ok(sent <= 3, `${sent} requests`);
      assert.equal(fake.requests.length, sent);
      assert.equal(logs.length, said, logs.join("\n"));
      assert.deepEqual(registrations(), before);
    });
  }
});
