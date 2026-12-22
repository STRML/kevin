import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { createDecipheriv, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { start } from "../helper/cmux/follower.js";
import { CmuxTurnState } from "../helper/cmux/turn-state.js";
import { startApnsFor } from "./support/fake-apns.js";
import { FakeCmux, surfaceId } from "./support/fake-cmux.js";

const vectors = JSON.parse(readFileSync(new URL("../test-vectors/cmux-notify-v1.json", import.meta.url), "utf8"));
const KEY = randomBytes(32);
const TOKEN = "a0".repeat(32);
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

let directory;
let cmux;
let sent;
let logs;
let helper;
let present;
let processes;
let sendResult;

function open(envelope) {
  const wire = JSON.parse(envelope);
  const nonce = Buffer.from(wire.n, "base64url");
  const sealed = Buffer.from(wire.ct, "base64url");
  const decipher = createDecipheriv("aes-256-gcm", KEY, nonce);
  decipher.setAAD(Buffer.from("HERDR-NOTIFY:1", "utf8"));
  decipher.setAuthTag(sealed.subarray(sealed.length - 16));
  return JSON.parse(Buffer.concat([decipher.update(sealed.subarray(0, sealed.length - 16)), decipher.final()]).toString("utf8"));
}

function register({ session = "cmux", notify = { blocked: true, done: true } } = {}) {
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({ v: 1, devices: [{ token: TOKEN, key: KEY.toString("base64url"), env: "sandbox", session, notify }] }),
  );
}

const processVerdict = (pid) => {
  const verdict = processes[pid] ?? "interactive";
  if (verdict === "gone") return null;
  return { interactive: verdict !== "headless", core: verdict === "core", tmux: null };
};

function startHelper() {
  helper = start({
    directory,
    log: (line) => logs.push(line),
    connect: cmux.connect,
    inspectProcess: async (pid) => processVerdict(pid),
    userActive: async () => present,
    sendAlert: async (device, envelope) => {
      sent.push({ device, payload: open(envelope) });
      return sendResult(sent.length);
    },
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

async function settle() {
  if (helper !== null) {
    await waitFor(() => cmux.streaming, "the event stream");
    const seen = cmux.snapshots;
    await waitFor(() => cmux.snapshots >= seen + 3, "three snapshots");
  }
  await sleep(DEBOUNCE_MS * 4);
}

const STEPS = {
  prompt: (step, pane) => cmux.hook(pane, "UserPromptSubmit", step.pid),
  hook: (step, pane) => cmux.hook(pane, step.hook, step.pid),
  running: (step, pane) => cmux.running(pane, step.pid),
  notify: (step, pane) => cmux.notify(pane, step.notify, { read: step.read === true }),
  remove: (_step, pane) => cmux.remove(pane),
  watch: (step, pane) => {
    cmux.focused = step.watch ? surfaceId(pane) : null;
  },
  frontmost: (step) => {
    cmux.frontmost = step.frontmost;
  },
  present: (step) => {
    present = step.present;
  },
  restartCmux: () => cmux.restart(),
  gap: (step, pane) => {
    cmux.dropStreams();
    if (step.notify) cmux.notify(pane, step.notify);
  },
  stopHelper: async () => {
    await helper.stop();
    helper = null;
  },
  startHelper: () => startHelper(),
  list: (step) => cmux.addPane(step.list),
  program: (step, pane) => {
    for (const state of [step.program].flat()) cmux.program(pane, state, step.record);
  },
};
const ORDER = ["gap", "prompt", "hook", "running", "notify", "remove", "watch", "frontmost", "present", "restartCmux", "stopHelper", "startHelper", "list", "program"];

async function apply(step) {
  const kind = ORDER.find((name) => name in step);
  assert.ok(kind, `unknown step ${JSON.stringify(step)}`);
  await STEPS[kind](step, step.pane ?? "a");
  await settle();
}

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-cmux-"));
  writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: DEBOUNCE_MS }));
  cmux = new FakeCmux();
  cmux.addPane("a");
  cmux.addPane("b", { source: "codex" });
  await cmux.start();
  sent = [];
  logs = [];
  helper = null;
  present = false;
  processes = {};
  sendResult = () => "ok";
  register();
});

afterEach(async () => {
  await helper?.stop();
  await cmux.stop();
  rmSync(directory, { recursive: true, force: true });
});

suite("cmux notification vectors", () => {
  for (const scenario of vectors.scenarios) {
    test(scenario.name, async () => {
      processes = scenario.processes ?? {};
      if ("agent" in scenario) cmux.addPane("a", { source: scenario.agent });
      for (const step of scenario.before ?? []) STEPS.notify(step, step.pane ?? "a");
      // "Before" means an earlier millisecond than the watcher's first look.
      await sleep(5);
      startHelper();
      await settle();
      let from = 0;
      for (const step of scenario.steps) {
        if (!("expect" in step)) {
          await apply(step);
          continue;
        }
        await settle();
        const pushed = sent.slice(from).map(({ payload }) => payload);
        const context = [JSON.stringify(pushed), ...logs].join("\n");
        assert.deepEqual(pushed.map((payload) => payload.status), step.expect, context);
        from = sent.length;
      }
    });
  }
});

suite("cmux push contents", () => {
  const finishTurn = async () => {
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
  };

  test("carries the surface, kind, folder and what the notice says", async () => {
    startHelper();
    await finishTurn();
    assert.equal(sent.length, 1);
    const { ts, detail, ...payload } = sent[0].payload;
    assert.ok(Number.isInteger(ts));
    assert.deepEqual(payload, { pane: surfaceId("a"), kind: "claude", status: "done", project: "a", title: "Claude" });
    assert.ok(!("named" in payload));
    assert.deepEqual([detail.k, detail.text], ["done", "secret transcript text"]);
  });

  const session = "0199c1de-1111-7222-8333-444455556666";
  const workstream = `cmux-feed-v1:${Buffer.from("claude").toString("base64url")}:${Buffer.from(session).toString("base64url")}`;
  const ask = async () => {
    await settle();
    cmux.hook("a", "UserPromptSubmit", 100, "claude", { session_id: workstream });
    await settle();
    cmux.feedItems = [
      {
        id: "item",
        workstream_id: workstream,
        status: "pending",
        kind: "question",
        created_at: new Date().toISOString(),
        questions: [{ header: "Database", prompt: "Which store?", options: [{ label: "Postgres" }] }],
      },
    ];
    cmux.notify("a", "Permission");
  };

  test("carries the question and its options from cmux's feed", async () => {
    startHelper();
    await ask();
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.detail), [
      { k: "question", head: "Database", text: "Which store?", opts: ["Postgres"] },
    ]);
    assert.ok(!logs.join("\n").includes("Which store"));
  });

  const titled = async (title, extra = {}) => {
    cmux.addPane("a", { title, ...extra });
    startHelper();
    await finishTurn();
    return sent.map(({ payload }) => payload.title);
  };

  test("names the pane by the title the app's row shows, glyphs stripped", async () => {
    assert.deepEqual(await titled("\u280B  kevin"), ["kevin"]);
  });

  for (const [name, title] of [
    ["empty", ""],
    ["only glyphs", "\u280B\u2733 "],
    ["the agent's own label", "Claude"],
    ["the folder", "a"],
  ]) {
    test(`keeps the agent label for a title that is ${name}`, async () => {
      assert.deepEqual(await titled(title), ["Claude"]);
    });
  }

  test("keeps the agent label for a title equal to a folder longer than 80 graphemes", async () => {
    const folder = "f".repeat(120);
    assert.deepEqual(await titled(folder, { cwd: `/work/${folder}` }), ["Claude"]);
  });

  test("keeps the agent label for a title equal to the folder but for controls and glyphs", async () => {
    assert.deepEqual(await titled("⠋ a​", { cwd: "/work/a" }), ["Claude"]);
  });

  test("says the title is the pane's own name, and only then", async () => {
    cmux.addPane("a", { title: "\u280B kevin" });
    startHelper();
    await finishTurn();
    assert.equal(sent[0].payload.title, "kevin");
    assert.equal(sent[0].payload.named, true);
  });

  for (const [name, title] of [["empty", ""], ["the agent's label", "Claude"], ["the folder", "a"]]) {
    test(`does not say named for a title that is ${name}`, async () => {
      cmux.addPane("a", { title });
      startHelper();
      await finishTurn();
      assert.equal(sent[0].payload.title, "Claude");
      assert.ok(!("named" in sent[0].payload));
    });
  }

  test("strips controls and bidi marks, and keeps one line of at most 80 graphemes", async () => {
    const [name] = await titled(`first\nsecond\u202E ${"x".repeat(200)}`);
    assert.ok(!/[\n\u202E]/.test(name));
    assert.ok([...name].length <= 80);
    assert.ok(name.startsWith("first second"));
  });

  test("takes the title when the alert is decided, not an earlier one", async () => {
    cmux.addPane("a", { title: "old name" });
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.rename("a", "new name");
    cmux.hook("a", "Stop");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.title), ["new name"]);
  });

  test("gives two panes of one workspace their own names", async () => {
    cmux.addPane("a", { title: "first agent" });
    cmux.addPane("b", { title: "second agent" });
    startHelper();
    await finishTurn();
    cmux.hook("b", "UserPromptSubmit", 101);
    await settle();
    cmux.hook("b", "Stop", 101);
    await settle();
    cmux.notify("b", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => [payload.pane, payload.title]), [
      [surfaceId("a"), "first agent"],
      [surfaceId("b"), "second agent"],
    ]);
  });

  test("keeps the agent label with include_text false", async () => {
    writeFileSync(join(directory, "cmux-notify.json"), JSON.stringify({ include_text: false }));
    assert.deepEqual(await titled("kevin"), ["Claude"]);
    assert.ok(sent.every(({ payload }) => !("named" in payload)));
  });

  test("says nothing beyond the status, and looks nothing up, with include_text false", async () => {
    writeFileSync(join(directory, "cmux-notify.json"), JSON.stringify({ include_text: false }));
    startHelper();
    await ask();
    await settle();
    assert.deepEqual(sent.map(({ payload }) => [payload.title, payload.detail]), [["Claude", undefined]]);
    assert.ok(!cmux.requests.includes("feed.list"));
  });

  test("says nothing beyond the status when the options file cannot be read as JSON", async () => {
    writeFileSync(join(directory, "cmux-notify.json"), "{include_text: false");
    startHelper();
    await finishTurn();
    assert.deepEqual(sent.map(({ payload }) => payload.detail), [undefined]);
  });

  test("sends without a detail that takes more than a second to find", async () => {
    startHelper();
    await settle();
    cmux.slow.set("feed.list", 4000);
    const began = Date.now();
    await ask();
    await waitFor(() => sent.length === 1, "the push", 2500);
    assert.ok(Date.now() - began < 2200, `${Date.now() - began} ms`);
    assert.equal(sent[0].payload.detail, undefined);
  });

  test("sends the plain alert when the one with a detail is too large", async () => {
    sendResult = (count) => {
      if (count === 1) throw Object.assign(new Error("payload too large"), { code: "too_large" });
      return "ok";
    };
    startHelper();
    await finishTurn();
    assert.deepEqual(sent.map(({ payload }) => payload.detail?.k), ["done", undefined]);
  });

  for (const [source, kind] of [["codex", "codex"], ["omp", "omp"], ["antigravity", "agy"]]) {
    test(`names a ${source} pane ${kind}`, async () => {
      cmux.addPane("a", { source });
      startHelper();
      await finishTurn();
      assert.deepEqual(sent.map(({ payload }) => payload.kind), [kind]);
    });
  }

  test("takes the kind from hooks where cmux's list names none", async () => {
    cmux.addPane("a", { source: null });
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit", 100, "omp");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.kind), ["omp"]);
  });

  test("logs nothing the alert says", async () => {
    cmux.addPane("a", { title: "private title" });
    startHelper();
    await finishTurn();
    assert.ok(!logs.join("\n").includes("secret transcript text"));
    assert.ok(!logs.join("\n").includes("private title"));
  });

  test("pushes for an Antigravity pane whose hook process is already gone", async () => {
    cmux.addPane("a", { source: "antigravity" });
    processes = { 700: "gone" };
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit", 700, "antigravity");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.kind), ["agy"]);
  });

  test("names the surface exactly as cmux's list does", async () => {
    cmux.panes.set("ab12cd34-0000-4000-8000-000000000000", { source: "codex", cwd: "/w/api" });
    startHelper();
    await settle();
    const surface = "ab12cd34-0000-4000-8000-000000000000";
    cmux.notifications.unshift({
      id: "n1",
      surface_id: surface,
      subtitle: "Permission",
      body: "",
      created_at: cmux.now(),
      is_read: false,
    });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.pane), [surface]);
  });

  test("sends through the Helper's configured APNs when none is injected", async (context) => {
    const apns = await startApnsFor(directory);
    context.after(() => apns.close());
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      userActive: async () => false,
      timings: TIMINGS,
    });
    await finishTurn();
    await waitFor(() => apns.requests.length > 0, "the APNs delivery");
    assert.deepEqual(apns.requests.map(({ body }) => [body.token, open(body.envelope).status]), [[TOKEN, "done"]]);
  });

  test("asks whether the user is away only when a pane has a pending alert", async () => {
    let asked = 0;
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      userActive: async () => {
        asked += 1;
        return true;
      },
      sendAlert: async () => "ok",
      timings: TIMINGS,
    });
    cmux.focused = surfaceId("a");
    await settle();
    assert.equal(asked, 0);
    cmux.notify("a", "Permission");
    await settle();
    assert.ok(asked > 0);
  });

  test("suppresses both blocked and done across unfocused panes while Mac is active and drops them on lock", async () => {
    present = true;
    cmux.frontmost = false;
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Permission");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent, []);
    // Walking away / locking the screen must not dump stale suppressed alerts.
    present = false;
    await settle();
    assert.deepEqual(sent, []);
    // A fresh prompt after walking away notifies normally.
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Permission");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["blocked"]);
  });

  test("honours a device that turned Done off", async () => {
    register({ notify: { blocked: true, done: false } });
    startHelper();
    await finishTurn();
    assert.deepEqual(sent, []);
  });

  test("drops the registration APNs says is gone, then leaves the socket", async () => {
    sendResult = () => "pruned";
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Completed");
    await waitFor(() => !cmux.streaming && sent.length === 1, "the pruned device's stream to close");
    assert.deepEqual(JSON.parse(readFileSync(join(directory, "notifications.json"), "utf8")).devices, []);
  });

  test("does not mark an episode sent when the send throws", async () => {
    sendResult = (count) => {
      if (count === 1) throw new Error("offline");
      return "ok";
    };
    startHelper();
    await finishTurn();
    cmux.running("b");
    await helper.stop();
    startHelper();
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done", "done"]);
  });
});

suite("cmux review cases", () => {
  const statuses = () => sent.map(({ payload }) => payload.status);

  test("reads a restarted cmux's own events from the start", async () => {
    processes = { 700: "headless" };
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    await cmux.restart();
    cmux.hook("a", "UserPromptSubmit", 700);
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(statuses(), []);
    assert.equal(cmux.streamParams.at(-1).after_seq, 0);
  });

  test("learns which panes are workers' from events sent before it first connected", async () => {
    processes = { 700: "headless" };
    cmux.hook("a", "UserPromptSubmit", 700);
    startHelper();
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(statuses(), []);
  });

  test("is not silenced about a prompt by a newer notice it does not understand", async () => {
    cmux.focused = surfaceId("a");
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Permission");
    await settle();
    cmux.notify("a", "Build finished", { read: true });
    await settle();
    assert.deepEqual(statuses(), ["blocked"]);
  });

  test("keeps pushing when cmux denies a focus read", async () => {
    cmux.failing.add("window.list");
    cmux.failureCode = "forbidden";
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(statuses(), ["done"]);
  });

  test("names the socket mode when cmux denies a read it cannot do without", async () => {
    cmux.failing.add("notification.list");
    cmux.failureCode = "auth_required";
    startHelper();
    await waitFor(() => logs.some((line) => line.includes("Automation")), "the refusal to be named");
  });

  test("tells the process reader when the event was sent", async () => {
    const asked = [];
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid, since) => {
        asked.push([pid, since]);
        return processVerdict(pid);
      },
      timings: TIMINGS,
    });
    await settle();
    const before = Date.now();
    cmux.hook("a", "UserPromptSubmit", 100);
    await settle();
    assert.equal(asked[0][0], 100);
    assert.ok(asked[0][1] >= before, `${asked[0][1]}`);
  });

  test("looks again at once for a notification that arrived during a look", async () => {
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      sendAlert: async () => "ok",
      timings: { ...TIMINGS, pollMs: 60_000, refreshGapMs: 200 },
    });
    await waitFor(() => cmux.snapshots === 1 && cmux.streaming, "the first snapshot");
    await sleep(30);
    cmux.notify("a", "Completed");
    await waitFor(() => cmux.snapshots === 2, "a second snapshot", 1000);
  });

  test("stops promptly with events still queued", async () => {
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async () => {
        await sleep(40);
        return { interactive: true, core: false, tmux: null };
      },
      timings: TIMINGS,
    });
    await settle();
    for (let pid = 100; pid < 200; pid += 1) cmux.hook("a", "PreToolUse", pid);
    await sleep(60);
    const began = Date.now();
    await helper.stop();
    helper = null;
    assert.ok(Date.now() - began < 500, `${Date.now() - began} ms`);
  });

  for (const [name, text] of [
    ["null panes", '{"v":1,"boot":null,"panes":null}'],
    ["a list for panes", '{"v":1,"panes":[]}'],
    ["a sequence that is no number", '{"v":1,"panes":{},"seq":"7"}'],
  ]) {
    test(`starts over from a panes file with ${name}`, async () => {
      mkdirSync(join(directory, "cmux"), { recursive: true });
      writeFileSync(join(directory, "cmux", "panes.json"), text);
      startHelper();
      await settle();
      assert.equal(cmux.streamParams[0].after_seq, 0);
      cmux.hook("a", "UserPromptSubmit");
      await settle();
      cmux.notify("a", "Completed");
      await settle();
      assert.deepEqual(statuses(), ["done"]);
    });
  }
});

suite("cmux event stream drops", () => {
  const statuses = () => sent.map(({ payload }) => payload.status);
  const lines = (text) => logs.filter((line) => line.includes(text)).length;
  const slowRetries = { ...TIMINGS, retryDelayMs: 5000, retryCeilingMs: 5000 };
  const launch = (options = {}) => {
    helper = start({
      directory,
      log: (line) => logs.push(line),
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      userActive: async () => present,
      sendAlert: async (device, envelope) => {
        sent.push({ device, payload: open(envelope) });
        return "ok";
      },
      timings: slowRetries,
      ...options,
    });
  };

  test("asks only for the events it reads, by name", async () => {
    launch();
    await settle();
    const params = cmux.streamParams[0];
    assert.equal(params.categories, undefined);
    assert.deepEqual([...params.names].sort(), [
      "agent.hook.AskUserQuestion",
      "agent.hook.ExitPlanMode",
      "agent.hook.Notification",
      "agent.hook.PermissionRequest",
      "agent.hook.PostToolUse",
      "agent.hook.PreInvocation",
      "agent.hook.PreToolUse",
      "agent.hook.SessionStart",
      "agent.hook.Stop",
      "agent.hook.UserPromptSubmit",
      "notification.created",
      "program_status.changed",
      "sidebar.metadata.updated",
    ]);
  });

  test("pushes a Done that lands while the stream is down, exactly once", async () => {
    launch();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.cutStreams();
    cmux.notify("a", "Completed");
    await waitFor(() => cmux.streaming, "a new subscription", 1000);
    await settle();
    cmux.cutStreams();
    await waitFor(() => cmux.streaming, "another subscription", 1000);
    await settle();
    assert.deepEqual(statuses(), ["done"]);
  });

  test("pushes a Done that lands before the first look at this cmux could finish", async () => {
    let cut = false;
    cmux.afterAck = () => {
      if (cut) return;
      cut = true;
      setTimeout(() => {
        cmux.notify("a", "Completed");
        cmux.cutStreams();
        cmux.cutRequests();
      }, 2);
    };
    // Nothing is answered until the stream that acknowledged has gone.
    cmux.answerDelayMs = 40;
    launch();
    await waitFor(() => sent.length > 0, "the Done push");
    await sleep(100);
    assert.deepEqual(statuses(), ["done"]);
  });

  test("keeps pushing once while the stream drops over and over, and says so once", async () => {
    launch();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    for (let drop = 0; drop < 8; drop += 1) {
      cmux.cutStreams();
      if (drop === 3) cmux.notify("a", "Completed");
      await waitFor(() => cmux.streaming, "a new subscription", 1000);
      await sleep(20);
    }
    await settle();
    assert.deepEqual(statuses(), ["done"]);
    assert.equal(lines("stream dropped"), 1);
    assert.equal(lines("connected to cmux"), 1);
    await waitFor(() => lines("steady again") === 1, "the steady line");
    cmux.cutStreams();
    await waitFor(() => lines("stream dropped") === 2, "the next drop to be said");
  });

  test("keeps a pending push through a drop", async () => {
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: 120 }));
    launch();
    await settle();
    cmux.notify("a", "Permission");
    await sleep(40);
    cmux.cutStreams();
    const began = Date.now();
    await waitFor(() => sent.length === 1, "the push", 1000);
    assert.ok(Date.now() - began < 400, `${Date.now() - began} ms`);
  });

  test("backs off while subscriptions fail before they are acknowledged", async () => {
    cmux.rejectStreams = true;
    launch({ timings: TIMINGS });
    await sleep(600);
    assert.ok(cmux.streamParams.length <= 8, `${cmux.streamParams.length} subscriptions in 600 ms`);
    assert.equal(lines("cannot subscribe"), 1);
  });

  test("works through a replay cmux keeps cutting off, from where it got to", async () => {
    processes = { 700: "headless" };
    for (let prompt = 0; prompt < 40; prompt += 1) cmux.hook("b", "UserPromptSubmit");
    cmux.hook("a", "UserPromptSubmit", 700);
    cmux.replayLimit = 4;
    launch();
    await waitFor(() => cmux.streaming, "the replay to be read through", 2000);
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(statuses(), []);
    const cursors = cmux.streamParams.map((params) => params.after_seq);
    assert.deepEqual(cursors, [...cursors].sort((left, right) => left - right));
  });

  test("gives up a replay only after it has gone nowhere for a long while, and says so", async () => {
    for (let prompt = 0; prompt < 5; prompt += 1) cmux.hook("a", "UserPromptSubmit");
    cmux.replayLimit = 0;
    const began = Date.now();
    launch();
    await waitFor(() => cmux.streaming, "a live subscription", 3000);
    assert.ok(Date.now() - began >= slowRetries.stallSkipMs, `${Date.now() - began} ms`);
    assert.equal(cmux.streamParams.at(-1).after_seq, cmux.seq);
    assert.equal(lines("could not be replayed"), 1);
  });

  test("gives a new cmux's replay its own time before skipping it", async () => {
    for (let prompt = 0; prompt < 5; prompt += 1) cmux.hook("a", "UserPromptSubmit");
    cmux.replayLimit = 0;
    launch();
    await sleep(300);
    cmux.reboot();
    for (let prompt = 0; prompt < 5; prompt += 1) cmux.hook("a", "UserPromptSubmit");
    await sleep(250);
    assert.equal(lines("could not be replayed"), 0);
    assert.equal(cmux.streamParams.at(-1).after_seq, 0);
  });

  test("waits longer between tries at a replay that gets nowhere", async () => {
    for (let prompt = 0; prompt < 5; prompt += 1) cmux.hook("a", "UserPromptSubmit");
    cmux.replayLimit = 0;
    launch();
    await sleep(350);
    assert.ok(cmux.streamParams.length <= 6, `${cmux.streamParams.length} subscriptions in 350 ms`);
  });

  test("pushes an OMP dialog whose replay got nowhere for a while", async () => {
    cmux.addPane("a", { source: "omp" });
    launch();
    await settle();
    cmux.hook("a", "UserPromptSubmit", 100, "omp");
    await settle();
    cmux.replayLimit = 0;
    const before = cmux.streamParams.length;
    cmux.cutStreams();
    cmux.program("a", "blocked");
    await waitFor(() => cmux.streamParams.length >= before + 3, "three more subscriptions", 2000);
    cmux.replayLimit = Infinity;
    await waitFor(() => sent.length === 1, "the push", 2000);
    assert.deepEqual(statuses(), ["blocked"]);
  });

  test("does not pass an unwritten event because a heartbeat counted it", async () => {
    cmux.addPane("a", { source: "omp" });
    launch();
    await settle();
    cmux.hook("a", "UserPromptSubmit", 100, "omp");
    await settle();
    cmux.holding = true;
    cmux.program("a", "blocked");
    cmux.heartbeat();
    await sleep(30);
    cmux.holding = false;
    cmux.cutStreams();
    await waitFor(() => sent.length === 1, "the push", 2000);
    assert.deepEqual(statuses(), ["blocked"]);
  });

  test("moves a quiet cursor up to what a finished replay covered", async () => {
    launch();
    await settle();
    // Events the helper does not ask for still move cmux's sequence.
    for (let tool = 0; tool < 5; tool += 1) cmux.hook("a", "PreToolUse");
    cmux.cutStreams();
    await waitFor(() => cmux.streaming, "a new subscription", 1000);
    cmux.cutStreams();
    await waitFor(() => cmux.streaming, "another subscription", 1000);
    assert.equal(cmux.streamParams.at(-1).after_seq, cmux.seq);
  });

  test("resumes after the last event received, though its process is still being read", async () => {
    let release;
    const read = new Promise((done) => (release = done));
    launch({ inspectProcess: () => read });
    await settle();
    cmux.hook("a", "UserPromptSubmit", 101);
    cmux.hook("a", "UserPromptSubmit", 102);
    await sleep(30);
    const last = cmux.seq;
    cmux.cutStreams();
    try {
      await waitFor(() => cmux.streaming, "a new subscription", 1000);
      assert.equal(cmux.streamParams.at(-1).after_seq, last);
    } finally {
      release(null);
    }
  });

  test("reopens a request connection cmux closed, without starting over", async () => {
    launch();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    const subscriptions = cmux.streamParams.length;
    cmux.cutRequests();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(statuses(), ["done"]);
    assert.equal(cmux.streamParams.length, subscriptions);
    assert.equal(lines("lost cmux"), 0);
  });

  test("keeps nothing from a process read that outlasted its cmux", async () => {
    let release;
    const read = new Promise((done) => (release = done));
    let isHeld = false;
    launch({
      inspectProcess: async (pid) => {
        if (pid !== 900) return processVerdict(pid);
        isHeld = true;
        await read;
        return { interactive: false, core: false, tmux: null };
      },
    });
    await settle();
    for (let prompt = 0; prompt < 20; prompt += 1) cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.hook("a", "UserPromptSubmit", 900);
    await waitFor(() => isHeld, "the held read");
    const former = cmux.seq;
    cmux.reboot();
    await waitFor(() => cmux.streaming, "the new cmux's stream", 1000);
    release();
    await settle();
    const saved = JSON.parse(readFileSync(join(directory, "cmux", "panes.json"), "utf8"));
    assert.equal(saved.boot, cmux.bootId);
    assert.ok(saved.seq === null || saved.seq < former, `saved sequence ${saved.seq}`);
    assert.deepEqual(saved.panes, {});
  });

  test("repeats nothing for a device that registers again", async () => {
    launch();
    await settle();
    cmux.notify("a", "Permission");
    await settle();
    register({ session: "rex" });
    await waitFor(() => !cmux.streaming, "the stream to close");
    register();
    await waitFor(() => cmux.streaming, "a new subscription", 1000);
    await settle();
    assert.deepEqual(statuses(), ["blocked"]);
  });
});

suite("cmux connection", () => {
  test("stays off the socket until a device registers for cmux", async () => {
    register({ session: "tmux/work" });
    startHelper();
    await sleep(100);
    assert.equal(cmux.connections, 0);
    register();
    await waitFor(() => cmux.streaming, "a connection after registering");
  });

  test("leaves the socket when the last cmux registration goes", async () => {
    startHelper();
    await waitFor(() => cmux.streaming, "a connection");
    register({ session: "rex" });
    await waitFor(() => !cmux.streaming, "the stream to close");
  });

  test("waits with a growing delay while cmux is not running, and says so once", async () => {
    await cmux.stop();
    let attempts = 0;
    helper = start({
      directory,
      log: (line) => logs.push(line),
      connect: () => {
        attempts += 1;
        return cmux.connect();
      },
      timings: TIMINGS,
    });
    await sleep(600);
    assert.ok(attempts <= 8, `${attempts} attempts in 600 ms`);
    assert.equal(logs.filter((line) => line.includes("waiting for cmux")).length, 1);
    await cmux.start();
    await waitFor(() => cmux.streaming, "a connection once cmux runs");
  });

  test("names the socket mode when cmux refuses it, without retrying hard", async () => {
    cmux.refusal = "ERROR: Access denied - only processes started inside cmux can connect";
    startHelper();
    await sleep(600);
    assert.equal(logs.filter((line) => line.includes("Automation")).length, 1);
    assert.ok(cmux.connections <= 16, `${cmux.connections} connections in 600 ms`);
  });

  test("resumes the event stream after the last sequence it read", async () => {
    startHelper();
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    const last = cmux.seq;
    cmux.dropStreams();
    await settle();
    assert.equal(cmux.streamParams.at(-1).after_seq, last);
  });

  test("survives a line that is not JSON", async () => {
    startHelper();
    await settle();
    cmux.sendRaw("{half\n");
    await settle();
    cmux.hook("a", "UserPromptSubmit");
    await settle();
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
  });

  for (const method of ["window.list", "system.identify"]) {
    test(`keeps pushing without calling ${method} when ${method} would fail`, async () => {
      cmux.failing.add(method);
      cmux.focused = surfaceId("a");
      startHelper();
      await settle();
      cmux.hook("a", "UserPromptSubmit");
      await settle();
      cmux.notify("a", "Completed");
      await settle();
      assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
      assert.equal(cmux.requests.includes(method), false);
    });
  }

  test("looks again for a notification or a prompt, not for every tool", async () => {
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      timings: { ...TIMINGS, pollMs: 60_000 },
    });
    await waitFor(() => cmux.snapshots === 1, "the first snapshot");
    for (let tool = 0; tool < 5; tool += 1) {
      cmux.hook("a", "PreToolUse");
      cmux.running("a");
      await sleep(20);
    }
    assert.equal(cmux.snapshots, 1);
    cmux.notify("a", "Completed");
    await waitFor(() => cmux.snapshots === 2, "a snapshot for the notification");
  });

  test("says once that an unreadable process is left to herdr-core", async () => {
    helper = start({
      directory,
      log: (line) => logs.push(line),
      connect: cmux.connect,
      inspectProcess: async () => ({ interactive: true, core: true, unreadable: true, tmux: null }),
      timings: TIMINGS,
    });
    await settle();
    cmux.hook("a", "UserPromptSubmit", 100);
    cmux.hook("b", "UserPromptSubmit", 101);
    await settle();
    assert.equal(logs.filter((line) => line.includes("environment")).length, 1);
  });

  test("asks cmux for nothing but reads", async () => {
    startHelper();
    await settle();
    assert.deepEqual([...new Set(cmux.requests)].sort(), [
      "events.stream",
      "mobile.workspace.list",
      "notification.list",
    ]);
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual([...new Set(cmux.requests)].sort(), [
      "events.stream",
      "mobile.workspace.list",
      "notification.list",
    ]);
  });

  test("stops cleanly", async () => {
    startHelper();
    await settle();
    await helper.stop();
    helper = null;
    const seen = cmux.requests.length;
    await sleep(60);
    assert.equal(cmux.requests.length, seen);
  });
});

suite("antigravity attention and done notifications", () => {
  test("pushes Question immediately right after Done, Approval with body, and Done completions", async () => {
    cmux.addPane("a", { source: "antigravity" });
    startHelper();
    await settle();

    // First turn completes with agy-cmux-notify "Done · Fix build"
    cmux.hook("a", "PreInvocation", 100, "antigravity");
    await settle();
    cmux.notify("a", "Done · Fix build", { body: "All tests passed." });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
    assert.equal(sent[0].payload.kind, "agy");

    // Immediately after Done (without a new prompt), ask_question fires "Question (1/2)"
    // Note: no requestAt hook precedes it; must NOT be suppressed as an idle reminder!
    cmux.notify("a", "Question (1/2)", { body: "Which deployment target?" });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done", "blocked"]);
    assert.deepEqual(sent[1].payload.detail, { k: "question", text: "Which deployment target?" });

    // Next turn asks for Approval / Needs attention
    cmux.hook("a", "UserPromptSubmit", 100, "antigravity");
    await settle();
    cmux.notify("a", "Needs attention", { body: "Approve rm -rf build?" });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done", "blocked", "blocked"]);
    assert.deepEqual(sent[2].payload.detail, { k: "permission", text: "Approve rm -rf build?" });
  });

  test("does not leave agy stuck working when Stopped or programState becomes idle", async () => {
    cmux.addPane("a", { source: "antigravity" });
    startHelper();
    await settle();

    cmux.hook("a", "PreInvocation", 100, "antigravity");
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "working");

    cmux.notify("a", "Stopped", { body: "Stopped by hook" });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "idle");

    // New turn where cmux reports programState "idle" without a Done notification
    cmux.hook("a", "UserPromptSubmit", 100, "antigravity");
    await settle();
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "working");
    cmux.program("a", "idle");
    await settle();
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "idle");
  });

  test("classifies empty-subtitle permission notices from body text", async () => {
    cmux.addPane("a", { source: "claude" });
    startHelper();
    await settle();

    cmux.hook("a", "UserPromptSubmit", 100, "claude");
    await settle();
    cmux.notify("a", "", { body: "Claude needs your permission" });
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["blocked"]);
  });

  test("keeps agy working while programState is working and wakes idle agy on programState working", async () => {
    cmux.addPane("a", { source: "antigravity" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");

    // Start working via PreInvocation, then settle to idle.
    cmux.hook("a", "PreInvocation", 100, "antigravity");
    await settle();
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "working");

    cmux.program("a", "idle");
    await settle();
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "idle");

    // Background wake sets programState to "working" without UserPromptSubmit -> status must become working.
    cmux.program("a", "working");
    await settle();
    assert.equal(JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")].status, "working");
  });
});

suite("omp program status mirroring", () => {
  test("mirrors pure OSC 7501 omp working, blocked, idle, and clear states to statuses.json without spurious pushes", async () => {
    cmux.addPane("a", { source: null });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.program("a", "idle");
    await settle();
    assert.equal(statusOf(), "idle");

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "blocked");
    await settle();
    assert.equal(statusOf(), "blocked");

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "done");
    await settle();
    assert.equal(statusOf(), "idle");

    cmux.program("a", "error");
    await settle();
    assert.equal(statusOf(), "error");

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "clear");
    await settle();
    assert.equal(statusOf(), undefined);
    assert.deepEqual(sent, []);
  });

  test("mirrors source=omp working state across helper restart and keeps Completed push when programState turns idle", async () => {
    cmux.addPane("a", { source: "omp" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    // Helper restart while omp is still mid-turn keeps working status.
    await helper.stop();
    helper = null;
    startHelper();
    await settle();
    assert.equal(statusOf(), "working");

    // Completed notice followed immediately by OSC 7501 idle/done still delivers done push and settles idle.
    cmux.notify("a", "Completed");
    cmux.program("a", "idle");
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
  });

  test("delivers done push on OMP OSC 7501 working -> done without a cmux notice and deduplicates a follow-up Completed notice", async () => {
    cmux.addPane("a", { source: "omp", title: "π kevin" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");
    assert.deepEqual(sent, []);

    cmux.program("a", "done");
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);

    // A matching Completed notice arriving right after OSC 7501 done must not double-push.
    cmux.notify("a", "Completed");
    await settle();
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);
  });

  test("resolves OMP by π title when agent_source is null and pushes on OSC 7501 blocked and done", async () => {
    cmux.addPane("a", { source: null, title: "π-work kevin" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "blocked");
    await settle();
    assert.equal(statusOf(), "blocked");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["blocked"]);

    cmux.program("a", "done");
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["blocked", "done"]);
  });

  test("wakes immediately on programState transitions without waiting for pollMs", async () => {
    cmux.addPane("a", { source: null });
    helper = start({
      directory,
      connect: cmux.connect,
      inspectProcess: async (pid) => processVerdict(pid),
      userActive: async () => false,
      sendAlert: async () => "ok",
      timings: { ...TIMINGS, pollMs: 60_000 },
    });
    const statusesPath = join(directory, "cmux", "statuses.json");
    await waitFor(() => cmux.snapshots === 1, "the first snapshot");

    const readPaneStatus = () => {
      try {
        return JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status ?? null;
      } catch {
        return null;
      }
    };

    cmux.program("a", "working");
    await waitFor(
      () => readPaneStatus() === "working",
      "working status without waiting for pollMs",
      1000,
    );

    cmux.program("a", "idle");
    await waitFor(
      () => readPaneStatus() === "idle",
      "idle status without waiting for pollMs",
      1000,
    );
  });
});

suite("claude code working and idle status mirroring", () => {
  test("mirrors Claude OSC 7501 working, done, idle, and clear to statuses.json without blocking pushes", async () => {
    cmux.addPane("a", { source: "claude_code" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.program("a", "idle");
    await settle();
    assert.equal(statusOf(), "idle");

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    // Claude programStatus blocked must never trigger a push or override working.
    cmux.program("a", "blocked");
    await settle();
    assert.equal(statusOf(), "working");
    assert.deepEqual(sent, []);

    cmux.program("a", "done");
    await settle();
    assert.equal(statusOf(), "idle");

    // Next turn resumes working via OSC 7501 without UserPromptSubmit.
    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "clear");
    await settle();
    assert.equal(statusOf(), undefined);
    assert.deepEqual(sent, []);
  });

  test("settles Claude working to idle on Stop hook without Completed notice, and still pushes if Completed arrives", async () => {
    cmux.addPane("a", { source: "claude_code" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.hook("a", "UserPromptSubmit");
    await settle();
    assert.equal(statusOf(), "working");

    // Verbose sidebar working status during turn must not bounce back to working after Stop.
    cmux.event("sidebar.metadata.updated", "sidebar", surfaceId("a"), {
      command: "set_status",
      args: `claude Reading main.swift --panel=${surfaceId("a")} --pid=100`,
    });
    await settle();
    assert.equal(statusOf(), "working");

    cmux.hook("a", "Stop");
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent, []);

    // A Completed notification arriving right after Stop still delivers the Done push.
    cmux.notify("a", "Completed");
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);

    // Subsequent turn starting via OSC 7501 working moves out of phase="done" back to working.
    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.program("a", "idle");
    await settle();
    assert.equal(statusOf(), "idle");
  });

  test("ignores Claude 60s idle_prompt Notification with redacted extra_fields after Stop and Completed", async () => {
    cmux.addPane("a", { source: "claude_code" });
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    cmux.hook("a", "UserPromptSubmit");
    await settle();
    assert.equal(statusOf(), "working");

    cmux.hook("a", "Stop");
    cmux.program("a", "done");
    cmux.notify("a", "Completed", { body: "All done." });
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);

    // 60s later Claude fires idle_prompt: cmux emits redacted Notification hook plus
    // "Needs input · ..." (with last reply) and "Waiting" ("Claude is waiting for your input").
    cmux.notify("a", "Needs input · <bash-stdout>(Bash completed)</bash-stdout>", { body: "All done." });
    cmux.hook("a", "Notification", 100, "claude", { extra_fields: null, redacted_fields: ["extra_fields"] });
    cmux.notify("a", "Waiting", { body: "Claude is waiting for your input" });
    await settle();
    assert.equal(statusOf(), "idle");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done"]);

    // A genuine AskUserQuestion after Stop still transitions to blocked and pushes.
    cmux.hook("a", "AskUserQuestion", 100, "claude", { tool_name: "AskUserQuestion" });
    cmux.notify("a", "Waiting", { body: "Which option do you prefer?" });
    await settle();
    assert.equal(statusOf(), "blocked");
    assert.deepEqual(sent.map(({ payload }) => payload.status), ["done", "blocked"]);
  });

  test("heals stuck Claude Needs input waiting state when hook session is idle at Stop and suppresses post-Stop weakAt bounce", () => {
    const t0 = 1_797_462_217_568;
    const tWeakAfterStop = t0 + 21_500;
    const tStop = t0 + 20_538;
    const tReminder = tStop + 60_000;
    const idleEntry = {
      kind: "claude",
      lifecycle: "idle",
      hookEvent: "Stop",
      updatedAt: tStop,
    };
    const reminderNotice = {
      id: "notice-idle-reminder",
      class: "waiting",
      subtitle: "Needs input · Yep",
      body: "All six changes are committed and pushed.",
      createdAt: tReminder,
      read: false,
    };

    // 1. Pre-0.5.37 persisted blocked state (with stale requestAt from redacted Notification)
    // must heal immediately back to idle once hook session confirms idle + Stop.
    const stuck = CmuxTurnState.restore({
      phase: "blocked",
      since: tReminder,
      turn: 6,
      seen: 3,
      episode: 4,
      announced: "blocked:4",
      noticeId: reminderNotice.id,
      passedOver: t0 + 17_580,
      asked: tReminder + 488,
    });
    stuck.noteSample({
      kind: "claude",
      notice: reminderNotice,
      strongAt: t0,
      weakAt: t0 + 17_580,
      requestAt: tReminder + 488,
      stopAt: tStop,
      programState: "done",
      programAt: tStop + 344,
      entry: idleEntry,
      since: t0 - 10_000,
      watched: false,
    });
    assert.equal(stuck.agentStatus, "idle");
    assert.equal(stuck.announce({ watched: false, read: false }), null);

    // 2. Fresh turn where a stray sidebar weakAt arrives right after Stop:
    // Needs input with last assistant reply body must still be suppressed as an idle reminder.
    const fresh = new CmuxTurnState();
    fresh.noteSample({
      kind: "claude",
      notice: null,
      strongAt: t0,
      weakAt: tWeakAfterStop,
      requestAt: 0,
      stopAt: tStop,
      programState: "done",
      programAt: tStop + 344,
      entry: idleEntry,
      since: t0 - 10_000,
      watched: false,
    });
    fresh.noteSample({
      kind: "claude",
      notice: reminderNotice,
      strongAt: t0,
      weakAt: tWeakAfterStop,
      requestAt: 0,
      stopAt: tStop,
      programState: "done",
      programAt: tStop + 344,
      entry: idleEntry,
      since: t0 - 10_000,
      watched: false,
    });
    assert.equal(fresh.agentStatus, "idle");
    assert.equal(fresh.announce({ watched: false, read: false }), null);
  });

  test("heals stuck Claude Needs input when OSC 7501 programState is stale working from before Stop and weakAt lands milliseconds after Stop", () => {
    const requestAt = 1_797_960_647_326;
    const programAt = 1_797_969_062_883;
    const strongAt = 1_797_969_063_012;
    const stopAt = 1_797_969_959_753;
    const weakAt = 1_797_969_959_757; // 4 ms after Stop
    const noticeAt = 1_797_970_020_000;
    const notice = {
      id: "1AB58154-00C9-40DC-9A26-896519438B1A",
      class: "waiting",
      subtitle: "Needs input",
      body: "PR 179 is merged, and Hermes will load it when its current conversation ends.",
      createdAt: noticeAt,
      read: false,
    };

    // 1. Persisted blocked episode heals immediately even with stale programState="working" and no hook entry.
    const stuck = CmuxTurnState.restore({
      phase: "blocked",
      since: noticeAt,
      turn: 1,
      seen: 1,
      episode: 3,
      announced: "blocked:3",
      predating: "blocked:2",
      noticeId: notice.id,
      passedOver: 1_797_963_858_823,
      asked: requestAt,
    });
    stuck.noteSample({
      kind: "claude",
      notice,
      strongAt,
      weakAt,
      requestAt,
      stopAt,
      programState: "working",
      programAt,
      since: strongAt - 10_000,
      watched: false,
    });
    assert.equal(stuck.agentStatus, "idle");
    assert.equal(stuck.announce({ watched: false, read: false }), null);

    // 2. Fresh turn ignores the post-Stop Needs input reminder despite weakAt > stopAt and stale programState="working".
    const fresh = new CmuxTurnState();
    fresh.noteSample({
      kind: "claude",
      notice: null,
      strongAt,
      weakAt,
      requestAt,
      stopAt,
      programState: "working",
      programAt,
      since: strongAt - 10_000,
      watched: false,
    });
    fresh.noteSample({
      kind: "claude",
      notice,
      strongAt,
      weakAt,
      requestAt,
      stopAt,
      programState: "working",
      programAt,
      since: strongAt - 10_000,
      watched: false,
    });
    assert.equal(fresh.agentStatus, "idle");
    assert.equal(fresh.announce({ watched: false, read: false }), null);

    // 3. A genuinely fresh programState="working" after Stop still prevents idle healing.
    const active = new CmuxTurnState();
    active.noteSample({
      kind: "claude",
      notice: { ...notice, id: "fresh-question", class: "question", createdAt: stopAt + 5_000 },
      strongAt,
      weakAt,
      requestAt: stopAt + 4_000,
      stopAt,
      programState: "working",
      programAt: stopAt + 1_000,
      since: strongAt - 10_000,
      watched: false,
    });
    assert.equal(active.agentStatus, "blocked");
  });

  test("clears stale excluded state when an earlier excluded worker exited and a new agent emits OSC 7501", async () => {
    cmux.addPane("a", { source: null });
    processes[700] = "headless";
    startHelper();
    await settle();
    const statusesPath = join(directory, "cmux", "statuses.json");
    const statusOf = () => JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("a")]?.status;

    // Excluded headless worker runs and gets excluded.
    cmux.hook("a", "UserPromptSubmit", 700, "codex");
    await settle();
    assert.equal(statusOf(), undefined);

    // While excluded worker is still alive, program_status stays excluded.
    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), undefined);

    // Once the old excluded worker exits, a new interactive agent emitting OSC 7501 is mirrored.
    processes[700] = "gone";
    cmux.program("a", "idle");
    await settle();
    assert.equal(statusOf(), "idle");

    cmux.program("a", "working");
    await settle();
    assert.equal(statusOf(), "working");
  });
});
