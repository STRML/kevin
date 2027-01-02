// Live Activity updates for cmux panes (ADR 0070): a fake cmux on one side, the
// fake APNs on the other, and the Helper's own follower and listener between.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { cmuxLiveActivityListener } from "../helper/cmux/activity.js";
import { start } from "../helper/cmux/follower.js";
import { watchCmuxNext } from "../helper/cmux/next-follower.js";
import { cmuxNotifier } from "../helper/cmux/notifier.js";
import { PaneBook } from "../helper/cmux/panes.js";
import { cmuxNextUUID } from "../helper/cmux/socket.js";
import { decryptActivityEnvelope } from "../src/activity-envelope.js";
import { startApnsFor } from "./support/fake-apns.js";
import { FakeCmux, surfaceId } from "./support/fake-cmux.js";

const KEY = Buffer.alloc(32, 7);
const ALERT = "a0".repeat(32);
const ACTIVITY = "c0".repeat(32);
const DEBOUNCE_MS = 15;
const TIMINGS = {
  pollMs: 10,
  reconcileMs: 20,
  retryDelayMs: 20,
  retryCeilingMs: 200,
  refreshGapMs: 5,
  resubscribeMs: 15,
  catchUpMs: 2,
  steadyMs: 150,
  stallSkipMs: 400,
};
const TITLE = "Fix the flaky login test";

let directory;
let cmux;
let apns;
let logs;
let helper;
let present;
let processes;

const log = (line) => logs.push(line);

function register({ live = { token: ACTIVITY } } = {}) {
  const device = {
    token: ALERT,
    key: KEY.toString("base64url"),
    env: "sandbox",
    session: "cmux",
    notify: { blocked: true, done: true },
    ...(live === null ? {} : { live_activity: { started_at: "2026-12-30T00:00:00Z", ...live } }),
  };
  writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [device] }));
}

const verdictOf = (pid) => ({
  interactive: processes[pid] !== "headless",
  core: processes[pid] === "core",
  tmux: null,
});

function startHelper() {
  helper = start({
    directory,
    home: directory,
    log,
    connect: cmux.connect,
    inspectProcess: async (pid) => verdictOf(pid),
    userActive: async () => present,
    sendAlert: async () => "ok",
    listener: cmuxLiveActivityListener({ directory, log, hostName: "studio" }),
    timings: TIMINGS,
  });
}

async function waitFor(condition, what, limitMs = 3000) {
  const deadline = Date.now() + limitMs;
  while (!condition()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}\n${logs.join("\n")}`);
    await sleep(5);
  }
}

const updates = () => apns.requests.map(({ body }) => body).filter(({ token }) => token === ACTIVITY);
const agentsIn = (body) => decryptActivityEnvelope(body.envelope, KEY).agents;

async function nextUpdate(change) {
  const before = updates().length;
  change();
  await waitFor(() => updates().length > before, "a Live Activity update");
  return updates().at(-1);
}

/** Long enough for three looks at cmux and a debounce. */
async function quiet() {
  const seen = cmux.snapshots;
  await waitFor(() => cmux.snapshots >= seen + 3, "three snapshots");
  await sleep(DEBOUNCE_MS * 4);
}

async function connected() {
  startHelper();
  await waitFor(() => cmux.streaming, "the event stream");
  await quiet();
}

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-cmux-live-"));
  writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: DEBOUNCE_MS, activity_debounce_ms: DEBOUNCE_MS }));
  cmux = new FakeCmux();
  cmux.addPane("a", { title: `✳ ${TITLE}` });
  await cmux.start();
  apns = await startApnsFor(directory);
  logs = [];
  helper = null;
  present = false;
  processes = {};
  register();
});

afterEach(async () => {
  await helper?.stop();
  await cmux.stop();
  await apns.close();
  rmSync(directory, { recursive: true, force: true });
});

suite("what a cmux pane sends a Live Activity", () => {
  test("Working, Blocked, Done and the end, as the pane's own notices decide", async () => {
    await connected();
    const working = await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    assert.deepEqual([working.event, working.priority, working.counts], ["update", 5, { working: 1, blocked: 0, done: 0 }]);
    const blocked = await nextUpdate(() => cmux.notify("a", "Permission"));
    assert.deepEqual([blocked.event, blocked.priority, blocked.counts], ["update", 10, { working: 0, blocked: 1, done: 0 }]);
    const again = await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    assert.deepEqual(again.counts, { working: 1, blocked: 0, done: 0 });
    const done = await nextUpdate(() => cmux.notify("a", "Completed"));
    assert.deepEqual([done.event, done.priority, done.counts], ["update", 5, { working: 0, blocked: 0, done: 1 }]);
    const ended = await nextUpdate(() => cmux.read("a"));
    assert.deepEqual([ended.event, ended.counts], ["end", { working: 0, blocked: 0, done: 0 }]);
    assert.deepEqual(agentsIn(ended), []);
  });

  test("the pane's name travels sealed, and no workspace or session does", async () => {
    await connected();
    const working = await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    assert.deepEqual(agentsIn(working), [{ kind: "claude", pane: surfaceId("a"), status: "working", title: TITLE }]);
    const wire = apns.requests.map(({ raw }) => raw).join("\n");
    assert.ok(!wire.includes(TITLE));
    assert.ok(!logs.join("\n").includes(TITLE));
    assert.ok(!readFileSync(join(directory, "cmux", "activity.json"), "utf8").includes(TITLE));
  });

  test("without include_text a pane goes by its Agent's label", async () => {
    writeFileSync(join(directory, "cmux-notify.json"), JSON.stringify({ include_text: false }));
    register({ live: { token: ACTIVITY, row_layout: { rows: [[{ token: "terminal_title" }, { token: "terminal_title_stripped" }, { token: "directory" }]] } } });
    await connected();
    const working = await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    const [agent] = agentsIn(working);
    assert.equal(agent.title, "Claude");
    assert.deepEqual(agent.rows, [[{ text: "Claude" }, { text: " · " }, { text: "a" }]]);
  });

  test("panes that are another follower's or no one's conversation are not counted", async () => {
    cmux.addPane("b", { source: "codex" });
    cmux.addPane("c", { source: "zsh" });
    cmux.addPane("d");
    processes = { 200: "core", 300: "headless" };
    await connected();
    cmux.hook("b", "UserPromptSubmit", 200, "codex");
    cmux.hook("d", "UserPromptSubmit", 300);
    const working = await nextUpdate(() => cmux.hook("a", "UserPromptSubmit", 100));
    await quiet();
    assert.deepEqual(working.counts, { working: 1, blocked: 0, done: 0 });
    assert.deepEqual(updates().at(-1).counts, working.counts);
  });

  test("a pane that closes takes its Agent with it", async () => {
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    const ended = await nextUpdate(() => cmux.panes.delete(surfaceId("a")));
    assert.equal(ended.event, "end");
  });
});

suite("when a cmux Agent's Done clears", () => {
  const finished = async () => {
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    const done = await nextUpdate(() => cmux.notify("a", "Completed"));
    assert.equal(done.counts.done, 1);
  };

  for (const [name, clear, counts] of [
    ["its notice is cleared", () => cmux.remove("a"), { working: 0, blocked: 0, done: 0 }],
    ["the user is active at the unlocked Mac", () => (present = true), { working: 0, blocked: 0, done: 0 }],
    ["a new prompt starts the next turn", () => cmux.hook("a", "UserPromptSubmit"), { working: 1, blocked: 0, done: 0 }],
  ]) {
    test(name, async () => {
      await finished();
      assert.deepEqual((await nextUpdate(clear)).counts, counts);
    });
  }

  test("a turn finished in front of the user never counts as Done", async () => {
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    present = true;
    const ended = await nextUpdate(() => cmux.notify("a", "Completed"));
    assert.deepEqual([ended.event, ended.counts.done], ["end", 0]);
  });
});

suite("how often a cmux pane is sent", () => {
  test("a busy pane's events neither repeat an update nor hold back another's Blocked", async () => {
    cmux.addPane("b", { source: "codex" });
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    const before = updates().length;
    const busy = setInterval(() => cmux.hook("a", "PostToolUse"), DEBOUNCE_MS / 3);
    try {
      await quiet();
      assert.equal(updates().length, before);
      const blocked = await nextUpdate(() => cmux.notify("b", "Permission"));
      assert.deepEqual([blocked.priority, blocked.counts.blocked], [10, 1]);
    } finally {
      clearInterval(busy);
    }
  });

  test("a second prompt in a pane already Blocked is sent at once, and the same one is not", async () => {
    await connected();
    cmux.hook("a", "PermissionRequest");
    await nextUpdate(() => cmux.notify("a", "Permission"));
    const before = updates().length;
    await quiet();
    assert.equal(updates().length, before);
    cmux.running("a");
    await quiet();
    cmux.hook("a", "PermissionRequest");
    await quiet();
    const second = await nextUpdate(() => cmux.notify("a", "Permission"));
    assert.deepEqual([second.priority, second.counts.blocked], [10, 1]);
  });

  test("a Helper that starts again does not repeat what the last one sent", async () => {
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    await helper.stop();
    const before = updates().length;
    await connected();
    assert.equal(updates().length, before);
    const done = await nextUpdate(() => cmux.notify("a", "Completed"));
    assert.equal(done.counts.done, 1);
  });

  test("a device that starts an activity later is told what shows now", async () => {
    register({ live: null });
    await connected();
    cmux.hook("a", "UserPromptSubmit");
    await quiet();
    assert.equal(updates().length, 0);
    assert.equal((await nextUpdate(() => register())).counts.working, 1);
  });
});

suite("the listener beside the follower", () => {
  test("what it keeps is private, and goes with the registration", async () => {
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    const path = join(directory, "cmux", "activity.json");
    await waitFor(() => existsSync(path), "the saved state");
    assert.equal(statSync(path).mode & 0o777, 0o600);
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [] }));
    await waitFor(() => !existsSync(path), "the saved state to go");
  });

  test("an activity that cannot be saved leaves the follower running", async () => {
    mkdirSync(join(directory, "cmux", "activity.json"), { recursive: true });
    await connected();
    await nextUpdate(() => cmux.hook("a", "UserPromptSubmit"));
    await waitFor(() => logs.some((line) => line.includes("could not save what it sent")), "the failure in the log");
    assert.equal((await nextUpdate(() => cmux.notify("a", "Permission"))).counts.blocked, 1);
  });

  test("cmux-next panes are sent the same way", async () => {
    const tab = { kind: "pty", terminal_id: "term_1", surface: 1, agent: "claude", cwd: "/work/app", title: TITLE, program_status: "working" };
    const answers = {
      identify: { app: "cmux-tui", session_id: "s1", generation: 1 },
      "list-workspaces": { workspaces: [{ title: "Private workspace", screens: [{ panes: [{ tabs: [tab] }] }] }] },
      "list-notifications": { notifications: [] },
    };
    const sockets = new Set();
    const daemon = createServer((socket) => {
      sockets.add(socket);
      socket.on("error", () => {});
      let buffer = "";
      socket.setEncoding("utf8").on("data", (chunk) => {
        buffer += chunk;
        const lines = buffer.split("\n");
        buffer = lines.pop();
        for (const { id, cmd } of lines.map((line) => JSON.parse(line))) {
          socket.write(`${JSON.stringify({ id, ok: true, data: answers[cmd] ?? {} })}\n`);
        }
      });
    });
    await new Promise((done) => daemon.listen(0, "127.0.0.1", done));
    const stopping = new AbortController();
    const nothing = { refresh() {}, clear() {}, forget() {} };
    const watching = watchCmuxNext({
      directory,
      daemonConnect: () => createConnection({ port: daemon.address().port, host: "127.0.0.1" }),
      book: new PaneBook({ path: join(directory, "cmux", "panes.json"), inspectProcess: async () => null, isCoveredElsewhere: () => false }),
      notifier: cmuxNotifier({ directory, home: directory, log, sendAlert: async () => "ok" }),
      listener: cmuxLiveActivityListener({ directory, log, hostName: "studio" }),
      summaries: nothing,
      statuses: nothing,
      seeder: { read: async () => new Map(), invalidate() {} },
      userActive: async () => false,
      timings: TIMINGS,
      signal: stopping.signal,
      say: log,
      complain: log,
      health: { opened() {}, dropped() {} },
      onSettled() {},
    }).catch((error) => log(error.message));
    try {
      await waitFor(() => updates().length > 0, "a Live Activity update");
      const pane = cmuxNextUUID("term", "term_1");
      assert.deepEqual(agentsIn(updates()[0]), [{ kind: "claude", pane, status: "working", title: TITLE }]);
      answers["list-notifications"].notifications.push({
        id: "n1", terminal_id: "term_1", subtitle: "needs approval", created_at_ms: Date.now(),
      });
      await waitFor(() => updates().at(-1).counts.blocked === 1, "the Blocked update");
      assert.equal(updates().at(-1).priority, 10);
    } finally {
      stopping.abort();
      await watching;
      for (const socket of sockets) socket.destroy();
      await new Promise((done) => daemon.close(done));
    }
  });
});
