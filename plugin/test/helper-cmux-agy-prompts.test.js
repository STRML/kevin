// Antigravity (agy) proactive prompt detection, screen confirmation, parallel
// tool calls, subagent PreInvocation isolation, read-notice handling, and
// Approve plan preservation.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { createDecipheriv, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { agyPromptProbe, detectAgyScreenPrompt, openAgyToolCalls, questionIndexIn } from "../helper/cmux/agy-prompt.js";
import { CmuxRequestError } from "../helper/cmux/socket.js";
import { cmuxDetail } from "../helper/cmux/detail.js";
import { start } from "../helper/cmux/follower.js";
import { PaneBook } from "../helper/cmux/panes.js";
import { agentKindNamed, holdsDialog, paneSignal } from "../helper/cmux/signals.js";
import { CmuxTurnState } from "../helper/cmux/turn-state.js";
import { agentIn, normalizedProgramState } from "../helper/core/agent-rule.js";
import { continueHeelerStatus, readHeelerStatus, wordForTmuxAgent } from "../helper/tmux/status.js";
import { FakeCmux, surfaceId } from "./support/fake-cmux.js";

const KEY = randomBytes(32);
const TOKEN = "b1".repeat(32);
const DEBOUNCE_MS = 15;
const PARENT_SESSION = "0199c1de-aaaa-7222-8333-444455550001";
const SUBAGENT_SESSION = "0199c1de-bbbb-7222-8333-444455550002";
const NEW_SESSION = "0199c1de-cccc-7222-8333-444455550003";
const START = Date.parse("2026-12-01T18:00:00.000Z");

const atIso = (seconds) => new Date(START + seconds * 1000).toISOString();
const workstream = (id, source = "antigravity") =>
  `cmux-feed-v1:${Buffer.from(source).toString("base64url")}:${Buffer.from(id).toString("base64url")}`;
const jsonl = (entries) => `${entries.map((entry) => JSON.stringify(entry)).join("\n")}\n`;

const TIMINGS = {
  pollMs: 12,
  reconcileMs: 20,
  retryDelayMs: 20,
  retryCeilingMs: 200,
  refreshGapMs: 5,
  resubscribeMs: 15,
  catchUpMs: 2,
  steadyMs: 150,
  stallSkipMs: 400,
  agyPromptGraceMs: 20,
  agyScreenPollMs: 15,
  agyUnboundScreenPollMs: 15,
  agyMissingTranscriptMs: 20,
};

function openEnvelope(envelope) {
  const wire = JSON.parse(envelope);
  const nonce = Buffer.from(wire.n, "base64url");
  const sealed = Buffer.from(wire.ct, "base64url");
  const decipher = createDecipheriv("aes-256-gcm", KEY, nonce);
  decipher.setAAD(Buffer.from("HERDR-NOTIFY:1", "utf8"));
  decipher.setAuthTag(sealed.subarray(sealed.length - 16));
  return JSON.parse(
    Buffer.concat([decipher.update(sealed.subarray(0, sealed.length - 16)), decipher.final()]).toString("utf8"),
  );
}

suite("AGENT_KINDS and Approve plan normalization", () => {
  test("recognizes agy alongside antigravity in AGENT_KINDS and signals", () => {
    assert.equal(agentKindNamed("agy"), "agy");
    assert.equal(agentKindNamed("antigravity"), "agy");
    const hook = paneSignal({
      name: "agent.hook.PreInvocation",
      occurred_at: atIso(1),
      payload: { _source: "agy", _ppid: 400, surface_id: "abc", hook_event_name: "PreInvocation" },
    });
    assert.equal(hook.kind, "agy");
    assert.equal(hook.hookEvent, "PreInvocation");
    const sidebar = paneSignal({
      name: "sidebar.metadata.updated",
      occurred_at: atIso(2),
      payload: { command: "set_status", args: "agy Running --panel=abc --pid=400 --work=running" },
    });
    assert.equal(sidebar.kind, "agy");
    assert.equal(sidebar.activity, "weak");
  });

  test("preserves Approve plan as blocked in agent-rule and tmux status", () => {
    assert.equal(normalizedProgramState("blocked", "antigravity", "permission", "Approve plan"), "blocked");
    const record = {
      address: "t1",
      state: "live",
      pid: 7,
      argv: ["/bin/zsh"],
      cwd: "/work/app",
      foreground: { pid: 400, name: "agy", argv: ["agy"], cwd: "/work/app" },
      status: { state: "blocked", app: "antigravity", kind: "permission", msg: "Approve plan" },
      reported: true,
    };
    assert.deepEqual(agentIn(record), { kind: "agy", known: true, status: "blocked" });

    const encoded = Buffer.from("Approve plan", "utf8").toString("base64");
    const next = continueHeelerStatus("state=working:app=antigravity:turn=0:blocked=0", {
      state: "blocked",
      app: "antigravity",
      kind: "permission",
      msg: encoded,
    });
    assert.equal(next, `state=blocked:app=antigravity:kind=permission:msg=${encoded}:turn=0:blocked=1`);
    assert.equal(wordForTmuxAgent(readHeelerStatus(next), "agy"), "blocked");
  });
});

suite("openAgyToolCalls and screen prompt detection", () => {
  test("handles parallel tool calls, RUNNING GENERIC steps, EPHEMERAL_MESSAGE, and AGENT_TOOLS", () => {
    const parallel = openAgyToolCalls([
      {
        type: "PLANNER_RESPONSE",
        step_index: 10,
        created_at: atIso(10),
        tool_calls: [
          { name: "run_command", args: { CommandLine: "npm test" } },
          { name: "read_file", args: { Path: "/work/a.js" } },
          { name: "invoke_subagent", args: { Role: "helper" } },
          { name: "browser_subagent", args: { Task: "check" } },
        ],
      },
      { type: "EPHEMERAL_MESSAGE", content: "note" },
      { type: "GENERIC", status: "DONE", content: "file content" },
      { type: "GENERIC", status: "RUNNING", content: "waiting" },
    ]);
    assert.equal(parallel.stepKey, 10);
    assert.deepEqual(
      parallel.openCalls.map(({ call, toolIndex }) => [call.name, toolIndex]),
      [["run_command", 0]],
    );
    assert.equal(parallel.gatedCalls.length, 1);

    const allDone = openAgyToolCalls([
      {
        type: "PLANNER_RESPONSE",
        step_index: 11,
        created_at: atIso(11),
        tool_calls: [{ name: "run_command", args: { CommandLine: "echo ok" } }],
      },
      { type: "GENERIC", status: "DONE", content: "ok" },
    ]);
    assert.equal(allDone, null);

    const nextTurn = openAgyToolCalls([
      {
        type: "PLANNER_RESPONSE",
        step_index: 12,
        created_at: atIso(12),
        tool_calls: [{ name: "edit_file", args: { Path: "/work/a.js" } }],
      },
      { type: "USER_INPUT", source: "USER_EXPLICIT", content: "cancel" },
    ]);
    assert.equal(nextTurn, null);
  });

  test("detects real agy dialogs on screen and keeps stable fingerprints across cursor movement", () => {
    const trust = detectAgyScreenPrompt(
      "Antigravity CLI\nAccessing workspace: /work/demo\nDo you trust the contents of this folder?\n> Yes, trust this folder\n  No\n↑/↓ Navigate  enter Submit",
    );
    assert.equal(trust.kind, "permission");
    assert.equal(trust.category, "trust");
    assert.deepEqual(trust.detail, { k: "permission", head: "Workspace trust", text: "/work/demo" });

    const cmdCursor1 = detectAgyScreenPrompt(
      "Requesting permission for: run_command\nRun this command?\n  npm test\n> Yes\n  No\n↑/↓ Navigate  enter Submit",
    );
    const cmdCursor2 = detectAgyScreenPrompt(
      "Requesting permission for: run_command\nRun this command?\n  npm test\n  Yes\n> No\n↑/↓ Navigate  enter Submit",
    );
    const cmdDifferent = detectAgyScreenPrompt(
      "Requesting permission for: run_command\nRun this command?\n  git push\n> Yes\n  No\n↑/↓ Navigate  enter Submit",
    );
    assert.equal(cmdCursor1.fingerprint, cmdCursor2.fingerprint);
    assert.notEqual(cmdCursor1.fingerprint, cmdDifferent.fingerprint);

    const q2 = detectAgyScreenPrompt("Question 2/3: Which environment?\n> Staging\n  Production\n↑/↓ Navigate  enter Submit");
    assert.equal(q2.kind, "question");
    assert.equal(q2.questionIndex, 1);
    assert.equal(questionIndexIn("Question (2/3)"), 1);

    const plan = detectAgyScreenPrompt("Implementation plan ready.\nApprove plan\n> Yes\n  No\n↑/↓ Navigate  enter Submit");
    assert.equal(plan.kind, "plan");
    assert.deepEqual(plan.detail, { k: "plan", text: "Approve plan" });

    const fileAccess1 = detectAgyScreenPrompt(
      [
        "File access",
        "──────────────────────────────────────────────────",
        "Read: /work/demo-repo/.git/review-gate/",
        "feat_747-phase7-estimate-sync/preflight-run.log",
        "Allow access to this file?",
        "> 1. Yes, allow access",
        "  2. No, deny access",
        "↑/↓ Navigate · ctrl+r Review",
      ].join("\n"),
    );
    const fileAccess2 = detectAgyScreenPrompt(
      [
        "File access",
        "──────────────────────────────────────────────────",
        "Read: /work/demo-repo/.git/review-gate/",
        "feat_747-phase7-estimate-sync/preflight-run.log",
        "Allow access to this file?",
        "  1. Yes, allow access",
        "> 2. No, deny access",
        "↑/↓ Navigate · ctrl+r Review",
      ].join("\n"),
    );
    const fileAccessOther = detectAgyScreenPrompt(
      [
        "File access",
        "──────────────────────────────────────────────────",
        "Read: /work/demo-repo/.env",
        "Allow access to this file?",
        "> 1. Yes, allow access",
        "  2. No, deny access",
        "↑/↓ Navigate · ctrl+r Review",
      ].join("\n"),
    );
    assert.equal(fileAccess1.kind, "permission");
    assert.equal(fileAccess1.category, "file_access");
    assert.deepEqual(fileAccess1.detail, {
      k: "permission",
      head: "File access",
      text: "Read: /work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync/preflight-run.log",
    });
    assert.equal(fileAccess1.fingerprint, fileAccess2.fingerprint);
    assert.notEqual(fileAccess1.fingerprint, fileAccessOther.fingerprint);

    const subagent = detectAgyScreenPrompt(
      [
        "│ self needs approval for Bash",
        "│ ──────────────────────────────────────────────────────────────────────",
        "│",
        "│ ● Bash(/Users/samuelreed/git/oss/local-llm/bench/studio-cluster/studio-sprint.sh sync studio2",
        "│ /Users/samuelreed/.gemini/antigravity-cli/brain/ffd98bd5/scratch/pr1574-base",
        "│ pr1574-base)",
        "│",
        "│ ctrl+k approve · alt+j manage",
        "────────────────────────────────────────────────────────────────────────",
        ">",
        "────────────────────────────────────────────────────────────────────────",
        "● Agent(self: MLX Idx NAX PR1574 Fixer) · Gemini 4 Neon  Blocked · Bash · 53m21s",
      ].join("\n"),
    );
    assert.equal(subagent.kind, "permission");
    assert.equal(subagent.category, "subagent");
    assert.equal(subagent.detail.head, "self needs approval for Bash");
    assert.match(subagent.detail.text, /studio-sprint\.sh sync studio2/);

    assert.equal(detectAgyScreenPrompt("Working on tests...\nRunning npm test (12s)\n? for shortcuts"), null);
  });
});

suite("cmuxDetail AGY_READERS.blocked fixes", () => {
  let home;

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "hh-agy-detail-"));
  });

  afterEach(() => {
    rmSync(home, { recursive: true, force: true });
  });

  function writeAgyTranscript(sessionId, entries) {
    const dir = join(home, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "transcript_full.jsonl"), jsonl(entries));
  }

  const agyPane = (extra = {}) => ({
    kind: "agy",
    strongAt: START,
    requestAt: 0,
    cwd: "/work/api",
    session: { id: PARENT_SESSION, workstream: workstream(PARENT_SESSION), cwd: "/work/api" },
    homes: {},
    ...extra,
  });

  test("extracts call_mcp_tool ServerName/ToolName and read_url_content Url across parallel calls with null notice", async () => {
    writeAgyTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: atIso(0), content: "Check docs" },
      {
        type: "PLANNER_RESPONSE",
        source: "MODEL",
        step_index: 5,
        created_at: atIso(10),
        tool_calls: [
          { name: "read_file", args: { Path: "/work/a.js" } },
          { name: "call_mcp_tool", args: { ServerName: "docs-server", ToolName: "lookup_page" } },
        ],
      },
      { type: "GENERIC", status: "DONE", content: "read ok" },
    ]);
    const mcpDetail = await cmuxDetail({
      status: "blocked",
      pane: agyPane({
        agyPrompt: { key: "transcript:5:1:call_mcp_tool", kind: "permission", questionIndex: 0, at: START + 10_000 },
      }),
      notice: null,
      home,
    });
    assert.deepEqual(mcpDetail, { k: "permission", head: "call_mcp_tool", text: "docs-server / lookup_page" });

    writeAgyTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: atIso(0), content: "Fetch spec" },
      {
        type: "PLANNER_RESPONSE",
        source: "MODEL",
        step_index: 6,
        created_at: atIso(15),
        tool_calls: [{ name: "read_url_content", args: { Url: "https://example.com/spec" } }],
      },
    ]);
    const urlDetail = await cmuxDetail({
      status: "blocked",
      pane: agyPane(),
      notice: { id: "n1", class: "permission", subtitle: "Approval", createdAt: START + 20_000, read: false, body: "Allow fetching URL?" },
      home,
    });
    assert.deepEqual(urlDetail, { k: "permission", head: "read_url_content", text: "https://example.com/spec" });
  });

  test("selects the active question index for multi-page ask_question and preserves permission kind when notice is null", async () => {
    writeAgyTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: atIso(0), content: "Deploy" },
      {
        type: "PLANNER_RESPONSE",
        source: "MODEL",
        step_index: 7,
        created_at: atIso(10),
        tool_calls: [
          {
            name: "ask_question",
            args: {
              questions: [
                { header: "Region", question: "Which region?", options: ["us-east", "eu-west"] },
                { header: "Tier", question: "Which tier?", options: ["Canary", "Full"] },
                { header: "Confirm", question: "Proceed now?", options: ["Yes", "No"] },
              ],
            },
          },
        ],
      },
    ]);
    const byScreen = await cmuxDetail({
      status: "blocked",
      pane: agyPane({
        agyPrompt: { key: "transcript:7:0:ask_question:q1", kind: "question", questionIndex: 1, at: START + 10_000 },
      }),
      notice: null,
      home,
    });
    assert.deepEqual(byScreen, { k: "question", head: "Tier", text: "Which tier?", opts: ["Canary", "Full"] });

    const byNoticeSubtitle = await cmuxDetail({
      status: "blocked",
      pane: agyPane(),
      notice: { id: "n2", class: "question", subtitle: "Question (3/3)", createdAt: START + 15_000, read: false, body: "Antigravity has a question" },
      home,
    });
    assert.deepEqual(byNoticeSubtitle, { k: "question", head: "Confirm", text: "Proceed now?", opts: ["Yes", "No"] });

    const hookPermission = await cmuxDetail({
      status: "blocked",
      pane: agyPane({
        session: { id: "missing-session", workstream: workstream("missing-session"), cwd: "/work/api" },
        entry: {
          kind: "agy",
          lifecycle: "needsInput",
          lastSubtitle: "Approval required",
          lastBody: "Allow running npm test?",
          updatedAt: START + 20_000,
        },
      }),
      notice: null,
      home,
    });
    assert.deepEqual(hookPermission, { k: "permission", text: "Allow running npm test?" });
  });
});

suite("subagent PreInvocation isolation and turn-state transitions", () => {
  test("ignores subagent PreInvocation on same PID while allowing SessionStart and UserPromptSubmit to switch", async () => {
    const dir = mkdtempSync(join(tmpdir(), "hh-agy-panes-"));
    try {
      const book = new PaneBook({
        path: join(dir, "panes.json"),
        inspectProcess: async (pid) => ({ pid, interactive: true, core: false, tmux: null }),
        isCoveredElsewhere: () => false,
      });
      book.enter("boot-1");
      await book.note({
        surface: "S1",
        kind: "agy",
        pid: 500,
        lastingProcess: false,
        activity: "strong",
        session: { id: PARENT_SESSION, workstream: workstream(PARENT_SESSION), cwd: "/work/app" },
        hookEvent: "PreInvocation",
        at: 1000,
      });
      // Subagent shares PID 500 with different session_id: must be ignored.
      await book.note({
        surface: "S1",
        kind: "agy",
        pid: 500,
        lastingProcess: false,
        activity: "strong",
        session: { id: SUBAGENT_SESSION, workstream: workstream(SUBAGENT_SESSION), cwd: "/work/app" },
        hookEvent: "PreInvocation",
        at: 2000,
      });
      assert.equal(book.paneFor("S1").session.id, PARENT_SESSION);
      assert.equal(book.paneFor("S1").strongAt, 1000);

      // Legitimate /new fires SessionStart on the same PID: switches parent session.
      await book.note({
        surface: "S1",
        kind: "agy",
        pid: 500,
        lastingProcess: false,
        activity: null,
        session: { id: NEW_SESSION, workstream: workstream(NEW_SESSION), cwd: "/work/app" },
        hookEvent: "SessionStart",
        at: 3000,
      });
      assert.equal(book.paneFor("S1").session.id, NEW_SESSION);

      // Legitimate UserPromptSubmit also switches session.
      await book.note({
        surface: "S1",
        kind: "agy",
        pid: 500,
        lastingProcess: false,
        activity: "strong",
        session: { id: PARENT_SESSION, workstream: workstream(PARENT_SESSION), cwd: "/work/app" },
        hookEvent: "UserPromptSubmit",
        at: 4000,
      });
      assert.equal(book.paneFor("S1").session.id, PARENT_SESSION);
      assert.equal(book.paneFor("S1").strongAt, 4000);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("holdsDialog treats active agy prompts, needsInput, and blocked programState as dialogs", () => {
    assert.equal(holdsDialog({ kind: "agy", agyPrompt: { key: "k1" } }), true);
    assert.equal(holdsDialog({ kind: "agy", entry: { lifecycle: "needsInput" } }), true);
    assert.equal(holdsDialog({ kind: "agy", entry: { lifecycle: "needsInput", hookEvent: "Stop" } }), false);
    assert.equal(holdsDialog({ kind: "agy", programState: "blocked" }), true);
    assert.equal(holdsDialog({ kind: "agy" }), false);
  });

  test("CmuxTurnState increments episode on back-to-back agy prompts and exits blocked when prompt clears despite stale noticeId", () => {
    const turns = new CmuxTurnState();
    const staleNotice = { id: "old-n", class: "permission", createdAt: 5000, read: true };
    turns.noteSample({
      kind: "agy",
      since: 1000,
      notice: staleNotice,
      agyPrompt: { key: "transcript:1:0:run_command", kind: "permission", at: 6000 },
    });
    assert.equal(turns.phase, "blocked");
    assert.equal(turns.episode, 1);
    assert.equal(turns.announce({ watched: false, read: false }), "blocked:1");

    // Back-to-back second prompt while still blocked increments episode.
    turns.noteSample({
      kind: "agy",
      since: 1000,
      notice: staleNotice,
      agyPrompt: { key: "transcript:2:0:edit_file", kind: "permission", at: 7000 },
    });
    assert.equal(turns.phase, "blocked");
    assert.equal(turns.episode, 2);
    assert.equal(turns.announce({ watched: false, read: false }), "blocked:2");

    // Prompt clears (GENERIC landed / screen cleared) even though staleNotice remains.
    turns.noteSample({
      kind: "agy",
      since: 1000,
      notice: staleNotice,
      agyPrompt: null,
      agyScreenClearedAt: 8000,
    });
    assert.notEqual(turns.phase, "blocked");

    // Subsequent poll with the same stale notice stays unblocked.
    turns.noteSample({
      kind: "agy",
      since: 1000,
      notice: staleNotice,
      agyPrompt: null,
      agyScreenClearedAt: 8000,
    });
    assert.notEqual(turns.phase, "blocked");
  });
});

suite("proactive agy prompt end-to-end follower", () => {
  let directory;
  let home;
  let cmux;
  let helper;
  let sent;
  let logs;

  const statusesPath = () => join(directory, "cmux", "statuses.json");
  const summariesPath = () => join(directory, "cmux", "summaries.json");
  const readJson = (path) => (existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : null);

  function writeTranscript(sessionId, entries) {
    const dir = join(home, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "transcript_full.jsonl"), jsonl(entries));
  }

  async function waitFor(condition, what, limitMs = 4000) {
    const deadline = Date.now() + limitMs;
    while (!condition()) {
      if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}\n${logs.join("\n")}`);
      await sleep(10);
    }
  }

  function startHelper(overrides = {}) {
    helper = start({
      directory,
      home,
      log: (line) => logs.push(line),
      connect: cmux.connect,
      inspectProcess: async (pid) => ({ pid, interactive: true, core: false, tmux: null }),
      userActive: async () => false,
      sendAlert: async (device, envelope) => {
        sent.push({ device, payload: openEnvelope(envelope) });
        return "ok";
      },
      timings: TIMINGS,
      ...overrides,
    });
  }

  beforeEach(async () => {
    directory = mkdtempSync(join(tmpdir(), "hh-agy-e2e-dir-"));
    home = mkdtempSync(join(tmpdir(), "hh-agy-e2e-home-"));
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ debounce_ms: DEBOUNCE_MS }));
    writeFileSync(
      join(directory, "notifications.json"),
      JSON.stringify({
        v: 1,
        devices: [{ token: TOKEN, key: KEY.toString("base64url"), env: "sandbox", session: "cmux", notify: { blocked: true, done: true } }],
      }),
    );
    cmux = new FakeCmux();
    await cmux.start();
    sent = [];
    logs = [];
    helper = null;
  });

  afterEach(async () => {
    await helper?.stop();
    await cmux.stop();
    rmSync(directory, { recursive: true, force: true });
    rmSync(home, { recursive: true, force: true });
  });

  test("detects run_command approval without hooks, survives read notice and subagent PreInvocation, handles back-to-back prompts, and exits when cleared", async () => {
    cmux.addPane("a", { source: "agy", cwd: "/work/repo" });
    cmux.setScreen("a", "Working...\n? for shortcuts");
    startHelper({ userActive: async () => false });
    await waitFor(() => cmux.streaming && cmux.snapshots >= 2, "initial sync");

    // Older read Completed notice from an earlier turn.
    cmux.hook("a", "SessionStart", 500, "agy", { session_id: workstream(PARENT_SESSION, "agy"), cwd: "/work/repo" });
    await sleep(40);
    cmux.notify("a", "Completed", { read: true, body: "Earlier turn done" });
    await sleep(60);
    assert.equal(sent.length, 0);

    // Clearly working pane with no open gated tool calls must not spam surface.read_text.
    const nowIso = new Date().toISOString();
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "<USER_REQUEST>\nRun checks\n</USER_REQUEST>" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 1, created_at: nowIso, tool_calls: [{ name: "read_file", args: { Path: "/work/repo/a.js" } }] },
    ]);
    await sleep(80);
    const readsWhileWorking = cmux.screenReads.length;
    await sleep(80);
    assert.equal(cmux.screenReads.length, readsWhileWorking);

    // Parent requests run_command approval; NO PermissionRequest or Notification hook fires.
    const prompt1At = new Date().toISOString();
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "<USER_REQUEST>\nRun checks\n</USER_REQUEST>" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 2, created_at: prompt1At, tool_calls: [{ name: "run_command", args: { CommandLine: "npm test" } }] },
    ]);
    cmux.setScreen("a", "Requesting permission for: run_command\nRun this command?\n  npm test\n> Yes\n  No\n↑/↓ Navigate  enter Submit");

    await waitFor(() => sent.length === 1, "first proactive blocked push");
    assert.equal(sent[0].payload.kind, "agy");
    assert.equal(sent[0].payload.status, "blocked");
    assert.deepEqual(sent[0].payload.detail, { k: "permission", head: "run_command", text: "npm test" });
    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status === "blocked", "blocked status");
    await waitFor(() => readJson(summariesPath())?.panes?.[surfaceId("a")]?.k === "ask", "ask summary");
    assert.equal(readJson(summariesPath()).panes[surfaceId("a")].text, "run_command: npm test");

    // Subagent on the SAME PID fires PreInvocation with subagent session_id: must NOT clobber blocked state.
    cmux.hook("a", "PreInvocation", 500, "agy", { session_id: workstream(SUBAGENT_SESSION, "agy"), cwd: "/work/repo" });
    await sleep(80);
    assert.equal(readJson(statusesPath()).panes[surfaceId("a")].status, "blocked");

    // Back-to-back second prompt (edit_file) while still blocked -> fresh APNs push!
    const prompt2At = new Date(Date.now() + 50).toISOString();
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "<USER_REQUEST>\nRun checks\n</USER_REQUEST>" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 2, created_at: prompt1At, tool_calls: [{ name: "run_command", args: { CommandLine: "npm test" } }] },
      { type: "GENERIC", status: "DONE", content: "tests ran" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 3, created_at: prompt2At, tool_calls: [{ name: "edit_file", args: { Path: "/work/repo/app.js" } }] },
    ]);
    cmux.setScreen("a", "Accept this file edit?\n  /work/repo/app.js\n> Yes\n  No\n↑/↓ Navigate  enter Submit");

    await waitFor(() => sent.length === 2, "second back-to-back blocked push");
    assert.equal(sent[1].payload.status, "blocked");
    assert.deepEqual(sent[1].payload.detail, { k: "permission", head: "edit_file", text: "/work/repo/app.js" });

    // User approves edit_file: GENERIC lands and screen clears while stale cmux notice stays in notification.list.
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "<USER_REQUEST>\nRun checks\n</USER_REQUEST>" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 3, created_at: prompt2At, tool_calls: [{ name: "edit_file", args: { Path: "/work/repo/app.js" } }] },
      { type: "GENERIC", status: "DONE", content: "edited" },
    ]);
    cmux.setScreen("a", "Applying changes...\n? for shortcuts");
    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status !== "blocked", "exit blocked after prompt clears");
    assert.equal(sent.length, 2);
  });

  test("does not false-positive when run_command is auto-approved and no dialog is on screen", async () => {
    cmux.addPane("a", { source: "antigravity", cwd: "/work/repo" });
    cmux.setScreen("a", "Running command: cargo test (15s)\n? for shortcuts");
    startHelper();
    await waitFor(() => cmux.streaming && cmux.snapshots >= 2, "initial sync");

    cmux.hook("a", "SessionStart", 500, "antigravity", { session_id: workstream(PARENT_SESSION), cwd: "/work/repo" });
    const nowIso = new Date().toISOString();
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "Run tests" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 1, created_at: nowIso, tool_calls: [{ name: "run_command", args: { CommandLine: "cargo test" } }] },
    ]);
    await sleep(140);
    assert.equal(sent.length, 0);
    assert.notEqual(readJson(statusesPath())?.panes?.[surfaceId("a")]?.status, "blocked");
  });

  test("catches unbound workspace trust dialog before any session starts and clears when accepted", async () => {
    cmux.addPane("a", { source: "antigravity", cwd: "/work/new-repo" });
    cmux.setScreen("a", "Starting Antigravity...");
    startHelper();
    await waitFor(() => cmux.streaming && cmux.snapshots >= 2, "initial sync");
    assert.equal(sent.length, 0);

    cmux.setScreen(
      "a",
      "Accessing workspace: /work/new-repo\nDo you trust the contents of this folder?\n> Yes, trust\n  No\n↑/↓ Navigate  enter Submit",
    );
    await waitFor(() => sent.length === 1, "workspace trust push");
    assert.equal(sent[0].payload.status, "blocked");
    assert.deepEqual(sent[0].payload.detail, { k: "permission", head: "Workspace trust", text: "/work/new-repo" });
    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status === "blocked", "blocked status for trust");
    await waitFor(() => readJson(summariesPath())?.panes?.[surfaceId("a")]?.text === "Workspace trust: /work/new-repo", "trust summary");

    cmux.setScreen("a", "Ready.\n? for shortcuts");
    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status !== "blocked", "trust cleared");
  });

  test("falls back gracefully to transcript-only detection when surface.read_text is unsupported", async () => {
    cmux.addPane("a", { source: "antigravity", cwd: "/work/repo" });
    // Leave cmux.screenEnabled = false so surface.read_text returns method_not_found.
    startHelper();
    await waitFor(() => cmux.streaming && cmux.snapshots >= 2, "initial sync");

    cmux.hook("a", "SessionStart", 500, "antigravity", { session_id: workstream(PARENT_SESSION), cwd: "/work/repo" });
    const nowIso = new Date().toISOString();
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "Check env" },
      {
        type: "PLANNER_RESPONSE",
        source: "MODEL",
        step_index: 4,
        created_at: nowIso,
        tool_calls: [{ name: "run_command", args: { CommandLine: "make check" } }],
      },
    ]);
    await waitFor(() => sent.length === 1, "transcript fallback push");
    assert.equal(sent[0].payload.status, "blocked");
    assert.deepEqual(sent[0].payload.detail, { k: "permission", head: "run_command", text: "make check" });

    // Once GENERIC lands, blocked clears even without surface.read_text.
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "Check env" },
      {
        type: "PLANNER_RESPONSE",
        source: "MODEL",
        step_index: 4,
        created_at: nowIso,
        tool_calls: [{ name: "run_command", args: { CommandLine: "make check" } }],
      },
      { type: "GENERIC", status: "DONE", content: "ok" },
    ]);
    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status !== "blocked", "fallback blocked cleared");
  });

  test("checks focus after probing new-tick agy dialog so focused pane does not false-push", async () => {
    cmux.addPane("a", { source: "agy", cwd: "/work/repo" });
    cmux.focused = surfaceId("a");
    cmux.frontmost = true;
    cmux.setScreen("a", "Working...\n? for shortcuts");
    startHelper({ userActive: async () => true });
    await waitFor(() => cmux.streaming && cmux.snapshots >= 2, "initial sync");
    assert.equal(sent.length, 0);

    const nowIso = new Date().toISOString();
    cmux.hook("a", "SessionStart", 500, "agy", { session_id: workstream(PARENT_SESSION, "agy"), cwd: "/work/repo" });
    writeTranscript(PARENT_SESSION, [
      { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: nowIso, content: "<USER_REQUEST>\nRun checks\n</USER_REQUEST>" },
      { type: "PLANNER_RESPONSE", source: "MODEL", step_index: 1, created_at: nowIso, tool_calls: [{ name: "run_command", args: { CommandLine: "npm test" } }] },
    ]);
    cmux.setScreen("a", "Requesting permission for: run_command\nRun this command?\n  npm test\n> Yes\n  No\n↑/↓ Navigate  enter Submit");

    await waitFor(() => readJson(statusesPath())?.panes?.[surfaceId("a")]?.status === "blocked", "blocked status while focused");
    await sleep(120);
    assert.equal(sent.length, 0);
  });
});

suite("agyPromptProbe rate-limit and idle-subagent guards", () => {
  test("ignores idle/done panes with leaked subagent listings, caps per-tick RPCs, and never synthesizes prompts on rate_limited", async () => {
    const home = mkdtempSync(join(tmpdir(), "heeler-agy-rate-"));
    try {
      const writeSession = (sid, entries) => {
        const dir = join(home, ".gemini", "antigravity-cli", "brain", sid, ".system_generated", "logs");
        mkdirSync(dir, { recursive: true });
        writeFileSync(join(dir, "transcript_full.jsonl"), jsonl(entries));
      };
      const oldIso = new Date(Date.now() - 5_000).toISOString();

      // 8 done panes with historical invoke_subagent + manage_subagents list output
      const panes = [];
      for (let i = 0; i < 8; i += 1) {
        const sid = `0199c1de-0000-7000-8000-00000000000${i}`;
        writeSession(sid, [
          { type: "PLANNER_RESPONSE", step_index: 1, created_at: oldIso, tool_calls: [{ name: "invoke_subagent" }] },
          {
            type: "GENERIC",
            status: "DONE",
            content: `You have 3 active subagent(s): [{"conversationId":"aaaaaaaa-1111-2222-3333-44444444444${i}"}]`,
          },
          { type: "PLANNER_RESPONSE", step_index: 2, created_at: oldIso, tool_calls: [] },
        ]);
        panes.push({
          kind: "agy",
          excluded: false,
          unsure: false,
          surface: `DONE-${i}`,
          terminalId: `DONE-${i}`,
          session: { id: sid },
          programState: "done",
          entry: null,
        });
      }

      // 1 active working pane running an auto-approved run_command
      const busySid = "0199c1de-ffff-7000-8000-000000000009";
      writeSession(busySid, [
        { type: "PLANNER_RESPONSE", step_index: 10, created_at: oldIso, tool_calls: [{ name: "run_command" }] },
      ]);
      panes.push({
        kind: "agy",
        excluded: false,
        unsure: false,
        surface: "BUSY-GCU",
        terminalId: "BUSY-GCU",
        session: { id: busySid },
        programState: "working",
        entry: null,
      });

      let clock = Date.now();
      const reads = [];
      let failRateLimited = false;
      const requests = {
        async request(method, params) {
          assert.equal(method, "surface.read_text");
          reads.push(params.surface_id);
          if (failRateLimited) {
            throw new CmuxRequestError("rate_limited", "cmux refused surface.read_text: rate_limited");
          }
          return { text: "────────────────────────\n> \n────────────────────────\npersonal | gcu | auto" };
        },
      };

      const prober = agyPromptProbe({ home, now: () => clock, timings: { agyPromptGraceMs: 0 } });
      const res1 = await prober.inspect(panes, requests, { boot: "b1" });
      // Done panes must produce ZERO surface.read_text RPCs; only BUSY-GCU is checked.
      assert.deepEqual(reads, ["BUSY-GCU"]);
      assert.equal(res1.get("BUSY-GCU")?.agyPrompt, null);

      // Next tick 400ms later: BUSY-GCU was already verified clear for step 10, so it backs off (1500ms) -> 0 RPCs!
      clock += 400;
      await prober.inspect(panes, requests, { boot: "b1" });
      assert.deepEqual(reads, ["BUSY-GCU"]);

      // Now simulate a new run_command + cmux rate_limited: must NOT synthesize a fake transcript prompt!
      clock += 2000;
      writeSession(busySid, [
        { type: "PLANNER_RESPONSE", step_index: 10, created_at: oldIso, tool_calls: [{ name: "run_command" }] },
        { type: "GENERIC", status: "DONE", content: "ok" },
        { type: "PLANNER_RESPONSE", step_index: 11, created_at: new Date(clock - 1000).toISOString(), tool_calls: [{ name: "run_command" }] },
      ]);
      failRateLimited = true;
      const res2 = await prober.inspect(panes, requests, { boot: "b1" });
      assert.equal(res2.get("BUSY-GCU")?.agyPrompt, null);
      assert.equal(reads.length, 2);

      // During the rate_limited cooldown (500ms later), no additional RPCs are fired.
      clock += 500;
      await prober.inspect(panes, requests, { boot: "b1" });
      assert.equal(reads.length, 2);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });
});
