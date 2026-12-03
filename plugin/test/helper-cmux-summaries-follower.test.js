// The follower keeps cmux/summaries.json for the panes it follows, and only
// those, while a device is registered for cmux.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { start } from "../helper/cmux/follower.js";
import { FakeCmux, surfaceId } from "./support/fake-cmux.js";

const SESSION = "0199c1de-1111-7222-8333-444455556666";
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
const workstream = `cmux-feed-v1:${Buffer.from("claude").toString("base64url")}:${Buffer.from(SESSION).toString("base64url")}`;

let directory;
let home;
let cmux;
let helper;
let headless;
let running;
let backgrounded;
let surfaces;
let holds;
let reads;
let inspections;

const file = () => join(directory, "cmux", "summaries.json");

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-summary-follow-"));
  home = mkdtempSync(join(tmpdir(), "hh-summary-follow-home-"));
  headless = new Set();
  running = new Map();
  backgrounded = new Set();
  surfaces = new Map();
  holds = new Map();
  reads = new Map();
  inspections = [];
  cmux = new FakeCmux();
  await cmux.start();
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({
      v: 1,
      devices: [{ token: "a0".repeat(32), key: Buffer.alloc(32, 1).toString("base64url"), env: "sandbox", session: "cmux", notify: { blocked: true, done: true } }],
    }),
  );
  helper = null;
});

afterEach(async () => {
  await helper?.stop();
  await cmux.stop();
  rmSync(directory, { recursive: true, force: true });
  rmSync(home, { recursive: true, force: true });
});

function startHelper() {
  helper = start({
    directory,
    home,
    connect: cmux.connect,
    inspectProcess: async (pid) => {
      inspections.push(pid);
      await holds.get(pid);
      return { interactive: !headless.has(pid), core: false, tmux: null };
    },
    userActive: async () => false,
    sendAlert: async () => ({ ok: true }),
    surfaceOf: async (pid) => {
      await reads.get(pid)?.();
      return surfaces.get(pid) ?? null;
    },
    startsOf: async (pids) => new Map([...running].filter(([pid]) => pids.includes(pid)).map(([pid, start]) => [pid, { start, isForeground: !backgrounded.has(pid) }])),
    timings: TIMINGS,
  });
}

function transcript(session, lines) {
  const folder = join(home, ".claude", "projects", "-work-api");
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, `${session}.jsonl`), `${lines.map((line) => JSON.stringify({ sessionId: session, ...line })).join("\n")}\n`);
}

async function waitFor(condition, what, limitMs = 4000) {
  const deadline = Date.now() + limitMs;
  while (!condition()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}`);
    await sleep(5);
  }
}

const prompting = (pane, pid = 100, session = workstream) =>
  cmux.hook(pane, "UserPromptSubmit", pid, "claude", { session_id: session, cwd: "/work/api" });

suite("the follower's summaries", () => {
  test("holds a followed pane's latest words under the pane's surface", async () => {
    cmux.addPane("work");
    prompting("work");
    const now = Date.now();
    transcript(SESSION, [
      { type: "user", timestamp: new Date(now).toISOString(), message: { role: "user", content: "go" } },
      { type: "assistant", timestamp: new Date(now + 10).toISOString(), message: { id: "m", role: "assistant", content: [{ type: "text", text: "Reading the importer." }] } },
    ]);
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    const written = JSON.parse(readFileSync(file(), "utf8"));
    assert.equal(written.v, 1);
    assert.equal(written.panes[surfaceId("work")].text, "Reading the importer.");
    assert.equal(written.panes[surfaceId("work")].session, SESSION);
    assert.equal(statSync(file()).mode & 0o777, 0o600);
  });

  test("names the process that reported the session, not one that reported later", async () => {
    cmux.addPane("work");
    prompting("work", 100);
    transcript(SESSION, [{ type: "user", timestamp: new Date().toISOString(), message: { role: "user", content: "go" } }]);
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    cmux.running("work", 200);
    await sleep(80);
    assert.equal(JSON.parse(readFileSync(file(), "utf8")).panes[surfaceId("work")].pid, 100);
  });

  test("leaves out a pane whose process is a one-shot run", async () => {
    cmux.addPane("batch");
    headless.add(300);
    prompting("batch", 300);
    const now = Date.now();
    transcript(SESSION, [{ type: "user", timestamp: new Date(now).toISOString(), message: { role: "user", content: "go" } }]);
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await sleep(60);
    assert.deepEqual(JSON.parse(readFileSync(file(), "utf8")).panes, {});
  });

  test("is gone when the Helper stops", async () => {
    cmux.addPane("work");
    prompting("work");
    transcript(SESSION, [{ type: "user", timestamp: new Date().toISOString(), message: { role: "user", content: "go" } }]);
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await helper.stop();
    helper = null;
    assert.equal(existsSync(file()), false);
  });

  test("is gone once no device is registered for cmux", async () => {
    cmux.addPane("work");
    prompting("work");
    transcript(SESSION, [{ type: "user", timestamp: new Date().toISOString(), message: { role: "user", content: "go" } }]);
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [] }));
    await waitFor(() => !existsSync(file()), "the file to go");
  });
});

suite("a pane known from cmux's own hook file", () => {
  const STARTED = 1_796_100_000;
  const entry = (name, extra = {}) => ({
    surfaceId: surfaceId(name),
    sessionId: SESSION,
    pid: 4242,
    pidStartSeconds: STARTED,
    updatedAt: Date.now() / 1000,
    cwd: "/work/api",
    agentLifecycle: "idle",
    ...extra,
  });
  const keep = (entries, file = "claude-hook-sessions.json") => {
    for (const e of entries) surfaces.set(e.pid, e.surfaceId.toUpperCase());
    mkdirSync(join(home, ".cmuxterm"), { recursive: true });
    writeFileSync(join(home, ".cmuxterm", file), JSON.stringify({ version: 1, sessions: Object.fromEntries(entries.map((e, i) => [`s${i}`, e])) }));
  };
  const words = (text) => {
    const now = Date.now();
    transcript(SESSION, [
      { type: "user", origin: { kind: "human" }, timestamp: new Date(now - 5000).toISOString(), message: { role: "user", content: "go" } },
      { type: "assistant", timestamp: new Date(now - 4000).toISOString(), message: { id: "m", role: "assistant", content: [{ type: "text", text }] } },
    ]);
  };

  test("shows its line with no hook reported since the Helper started", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    running.set(4242, STARTED);
    words("The importer is ready.");
    startHelper();
    await waitFor(() => existsSync(file()) && Object.keys(JSON.parse(readFileSync(file(), "utf8")).panes).length > 0, "a line");
    const line = JSON.parse(readFileSync(file(), "utf8")).panes[surfaceId("work")];
    assert.equal(line.text, "The importer is ready.");
    assert.equal(line.session, SESSION);
    assert.equal(line.pid, 4242);
  });

  test("shows no line when the entry's process is gone", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    words("Old words.");
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await sleep(80);
    assert.deepEqual(JSON.parse(readFileSync(file(), "utf8")).panes, {});
  });

  test("shows no line for an entry whose process is in the background of its terminal", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    running.set(4242, STARTED);
    backgrounded.add(4242);
    words("Words of an Agent another has replaced.");
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await sleep(80);
    assert.deepEqual(JSON.parse(readFileSync(file(), "utf8")).panes, {});
  });

  test("reads the Agent the live entry names, whatever cmux labels the pane", async () => {
    cmux.addPane("work", { source: "antigravity" });
    keep([entry("work")]);
    running.set(4242, STARTED);
    words("Claude's words.");
    startHelper();
    await waitFor(() => existsSync(file()) && Object.keys(JSON.parse(readFileSync(file(), "utf8")).panes).length > 0, "a line");
    assert.equal(JSON.parse(readFileSync(file(), "utf8")).panes[surfaceId("work")].text, "Claude's words.");
  });

  test("shows no line for an entry whose process stands in the foreground of another pane", async () => {
    cmux.addPane("work");
    cmux.addPane("other");
    keep([entry("work")]);
    surfaces.set(4242, surfaceId("other").toUpperCase());
    running.set(4242, STARTED);
    words("Words of an Agent in another pane.");
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await sleep(80);
    assert.deepEqual(JSON.parse(readFileSync(file(), "utf8")).panes, {});
  });

  test("keeps a newer hook's session and Agent when an older entry names another", async () => {
    cmux.addPane("work", { source: "mystery" });
    prompting("work", 100);
    keep([entry("work", { sessionId: "0199c1de-9999-7222-8333-444455556666", updatedAt: Date.now() / 1000 - 600 })], "codex-hook-sessions.json");
    running.set(4242, STARTED);
    const now = Date.now();
    transcript(SESSION, [
      { type: "user", origin: { kind: "human" }, timestamp: new Date(now).toISOString(), message: { role: "user", content: "go" } },
      { type: "assistant", timestamp: new Date(now + 10).toISOString(), message: { id: "m", role: "assistant", content: [{ type: "text", text: "The hook's own session." }] } },
    ]);
    startHelper();
    await waitFor(() => existsSync(file()) && Object.keys(JSON.parse(readFileSync(file(), "utf8")).panes).length > 0, "a line");
    const line = JSON.parse(readFileSync(file(), "utf8")).panes[surfaceId("work")];
    assert.deepEqual([line.session, line.text], [SESSION, "The hook's own session."]);
  });

  const hookWords = () => {
    const now = Date.now();
    transcript(SESSION, [
      { type: "user", origin: { kind: "human" }, timestamp: new Date(now).toISOString(), message: { role: "user", content: "go" } },
      { type: "assistant", timestamp: new Date(now + 10).toISOString(), message: { id: "m", role: "assistant", content: [{ type: "text", text: "The hook's own session." }] } },
    ]);
  };
  const lineFor = (name) => JSON.parse(readFileSync(file(), "utf8")).panes[surfaceId(name)];
  const OTHER = "0199c1de-9999-7222-8333-444455556666";

  test("keeps a newer hook's Agent when cmux's own label names another recognized Agent", async () => {
    cmux.addPane("work", { source: "codex" });
    prompting("work", 100);
    keep([entry("work", { sessionId: OTHER, updatedAt: Date.now() / 1000 - 600 })], "codex-hook-sessions.json");
    running.set(4242, STARTED);
    hookWords();
    startHelper();
    await waitFor(() => existsSync(file()) && lineFor("work") !== undefined, "a line");
    assert.deepEqual([lineFor("work").session, lineFor("work").text], [SESSION, "The hook's own session."]);
  });

  test("lets a hook that arrives while a seed's process is being judged stand", async () => {
    cmux.addPane("work", { source: "mystery" });
    keep([entry("work", { sessionId: OTHER, updatedAt: Date.now() / 1000 - 600 })], "codex-hook-sessions.json");
    running.set(4242, STARTED);
    let release;
    holds.set(4242, new Promise((resolve) => (release = resolve)));
    hookWords();
    startHelper();
    await waitFor(() => inspections.includes(4242), "the seed's process to be looked at");
    prompting("work", 100);
    await sleep(80);
    release();
    await waitFor(() => existsSync(file()) && lineFor("work") !== undefined, "a line");
    assert.deepEqual([lineFor("work").session, lineFor("work").text], [SESSION, "The hook's own session."]);
  });

  test("writes nothing of a seed read under a boot cmux has since left", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    running.set(4242, STARTED);
    words("The old cmux's words.");
    let release;
    const gate = new Promise((resolve) => (release = resolve));
    let isAsked = false;
    reads.set(4242, () => {
      isAsked = true;
      return gate;
    });
    startHelper();
    await waitFor(() => isAsked, "the seed's terminal to be asked after");
    cmux.reboot();
    await sleep(150);
    keep([]);
    release();
    await sleep(200);
    assert.equal(inspections.includes(4242), false);
    assert.deepEqual(existsSync(file()) ? JSON.parse(readFileSync(file(), "utf8")).panes : {}, {});
  });

  test("takes the line away when the process ends", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    running.set(4242, STARTED);
    words("Still here.");
    startHelper();
    await waitFor(() => existsSync(file()) && Object.keys(JSON.parse(readFileSync(file(), "utf8")).panes).length > 0, "a line");
    running.clear();
    await waitFor(() => Object.keys(JSON.parse(readFileSync(file(), "utf8")).panes).length === 0, "the line to go", 15_000);
  });

  test("is not read at all while the owner has text turned off", async () => {
    cmux.addPane("work");
    keep([entry("work")]);
    running.set(4242, STARTED);
    words("Private.");
    writeFileSync(join(directory, "cmux-notify.json"), JSON.stringify({ include_text: false }));
    startHelper();
    await sleep(120);
    assert.equal(existsSync(file()), false);
  });

  test("leaves out a pane whose process is a one-shot run", async () => {
    cmux.addPane("batch");
    keep([entry("batch", { pid: 300 })]);
    running.set(300, STARTED);
    headless.add(300);
    words("A one-shot run.");
    startHelper();
    await waitFor(() => existsSync(file()), "the summaries file");
    await sleep(80);
    assert.deepEqual(JSON.parse(readFileSync(file(), "utf8")).panes, {});
  });

  test("summarizes an Antigravity pane with unknown lifecycle and custom transcriptPath", async () => {
    const agySession = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeeffff";
    const transcriptPath = join(home, ".agy-work", ".gemini", "antigravity-cli", "brain", agySession, ".system_generated", "logs", "transcript_full.jsonl");
    mkdirSync(join(transcriptPath, ".."), { recursive: true });
    const stepAt = new Date(Date.now() - 120_000).toISOString().slice(0, 19) + "Z";
    writeFileSync(
      transcriptPath,
      `${JSON.stringify({ type: "USER_INPUT", source: "USER_EXPLICIT", content: "<USER_REQUEST>\nResume Review README Markdown\n</USER_REQUEST>", created_at: stepAt })}\n`,
    );
    cmux.addPane("agy-pane", { source: "antigravity" });
    keep([entry("agy-pane", { sessionId: agySession, agentLifecycle: "unknown", transcriptPath })], "antigravity-hook-sessions.json");
    running.set(4242, STARTED);
    startHelper();
    await waitFor(() => existsSync(file()) && lineFor("agy-pane") !== undefined, "an agy summary");
    const line = lineFor("agy-pane");
    assert.equal(line.session, agySession);
    assert.equal(line.k, "prompt");
    assert.equal(line.text, "Resume Review README Markdown");
    assert.equal(line.at, Date.parse(stepAt));
    assert.ok(!line.text.includes("<USER_REQUEST>"));
  });

  test("marks Antigravity needsInput as blocked in statuses.json and Stop/stuck-running as idle", async () => {
    const agySession = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeefff0";
    const transcriptPath = join(home, ".agy-work", ".gemini", "antigravity-cli", "brain", agySession, ".system_generated", "logs", "transcript_full.jsonl");
    mkdirSync(join(transcriptPath, ".."), { recursive: true });
    const askAt = new Date(Date.now() - 10_000).toISOString().slice(0, 19) + "Z";
    writeFileSync(
      transcriptPath,
      `${JSON.stringify({ type: "USER_INPUT", source: "USER_EXPLICIT", content: "<USER_REQUEST>\nFix CI\n</USER_REQUEST>", created_at: askAt })}\n${JSON.stringify({ type: "PLANNER_RESPONSE", source: "MODEL", status: "DONE", created_at: askAt, tool_calls: [{ name: "ask_question", args: { questions: [{ question: "Retry deploy?", options: ["Yes", "No"] }] } }] })}\n`,
    );
    cmux.addPane("ask-agy", { source: "antigravity" });
    cmux.addPane("done-agy", { source: "antigravity" });
    keep([
      entry("ask-agy", { sessionId: agySession, pid: 4242, agentLifecycle: "needsInput", transcriptPath }),
      entry("done-agy", { sessionId: OTHER, pid: 4243, agentLifecycle: "running", hookEventName: "Stop", activePromptDepth: 267, turnSettled: false }),
    ], "antigravity-hook-sessions.json");
    surfaces.set(4242, surfaceId("ask-agy").toUpperCase());
    surfaces.set(4243, surfaceId("done-agy").toUpperCase());
    running.set(4242, STARTED);
    running.set(4243, STARTED);
    startHelper();
    const statusesPath = join(directory, "cmux", "statuses.json");
    await waitFor(() => existsSync(statusesPath) && JSON.parse(readFileSync(statusesPath, "utf8")).panes[surfaceId("ask-agy")]?.status === "blocked", "agy blocked status");
    const statuses = JSON.parse(readFileSync(statusesPath, "utf8")).panes;
    assert.equal(statuses[surfaceId("ask-agy")].status, "blocked");
    assert.equal(statuses[surfaceId("done-agy")].status, "idle");
  });
});
