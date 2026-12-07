// What a cmux alert says beyond the status: read from cmux's feed, the Agent's
// own transcript or the notice, and only for the turn the alert is about.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

import { cmuxDetail } from "../helper/cmux/detail.js";
import { paneSignal } from "../helper/cmux/signals.js";
import { tailOf } from "../helper/cmux/transcript.js";

const SESSION = "0199c1de-1111-7222-8333-444455556666";
const CODEX_ID = "019f6a3c-0c00-7000-8000-000000000001";
const START = Date.parse("2026-12-01T18:00:00.000Z");
const at = (seconds) => new Date(START + seconds * 1000).toISOString();
const workstream = (id, source = "claude") =>
  `cmux-feed-v1:${Buffer.from(source).toString("base64url")}:${Buffer.from(id).toString("base64url")}`;

let home;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "hh-detail-"));
});

afterEach(() => rmSync(home, { recursive: true, force: true }));

const lines = (entries) => `${entries.map((entry) => JSON.stringify(entry)).join("\n")}\n`;

function claudeTranscript(entries, { config = join(home, ".claude"), id = SESSION, folder = "-work-api" } = {}) {
  const directory = join(config, "projects", folder);
  mkdirSync(directory, { recursive: true });
  const path = join(directory, `${id}.jsonl`);
  writeFileSync(path, lines(entries.map((entry) => ({ sessionId: id, ...entry }))));
  return path;
}

const prompt = (seconds, text) => ({ type: "user", timestamp: at(seconds), message: { role: "user", content: text } });
const said = (seconds, text, extra = {}) => ({
  type: "assistant",
  timestamp: at(seconds),
  message: { id: `m${seconds}`, role: "assistant", content: [{ type: "text", text }] },
  ...extra,
});
const used = (seconds, id, name, input, extra = {}) => ({
  type: "assistant",
  timestamp: at(seconds),
  message: { id: `m${seconds}`, role: "assistant", content: [{ type: "tool_use", id, name, input }] },
  ...extra,
});
const answered = (seconds, id) => ({
  type: "user",
  timestamp: at(seconds),
  message: { role: "user", content: [{ type: "tool_result", tool_use_id: id, content: "ok" }] },
});

/** A Codex pane whose rollout holds `entries`. */
function codexRollout(entries) {
  const day = new Date(Number.parseInt(CODEX_ID.replaceAll("-", "").slice(0, 12), 16));
  const two = (value) => String(value).padStart(2, "0");
  const directory = join(home, ".codex", "sessions", String(day.getFullYear()), two(day.getMonth() + 1), two(day.getDate()));
  mkdirSync(directory, { recursive: true });
  writeFileSync(join(directory, `rollout-2026-07-16T00-00-00-${CODEX_ID}.jsonl`), lines(entries));
  return pane({ kind: "codex", session: { id: CODEX_ID, workstream: workstream(CODEX_ID, "codex") } });
}

const notice = (kind, seconds, body = "Claude needs your attention") => ({
  id: "n",
  class: kind,
  createdAt: START + seconds * 1000,
  read: false,
  body,
});

const pane = (extra = {}) => ({
  kind: "claude",
  strongAt: START,
  requestAt: 0,
  cwd: "/work/api",
  session: { id: SESSION, workstream: workstream(SESSION), cwd: "/work/api" },
  homes: {},
  ...extra,
});

const detail = (overrides) =>
  cmuxDetail({ status: "done", pane: pane(), notice: notice("completed", 252), feed: async () => ({ items: [] }), home, ...overrides });

const item = (kind, seconds, extra = {}) => ({
  id: `item-${seconds}`,
  workstream_id: workstream(SESSION),
  status: "pending",
  kind,
  created_at: `${at(seconds).slice(0, 19)}Z`,
  ...extra,
});

const blocked = (items, extra = {}) =>
  detail({ status: "blocked", notice: notice("permission", 30), feed: async () => ({ items }), ...extra });

suite("a hook's session", () => {
  const hook = (session_id) =>
    paneSignal({
      name: "agent.hook.UserPromptSubmit",
      occurred_at: at(0),
      payload: { _source: "claude", surface_id: "abc", session_id, cwd: "/work/api", hook_event_name: "UserPromptSubmit" },
    }).session;

  test("is read out of cmux's workstream id", () => {
    assert.deepEqual(hook(workstream(SESSION)), { id: SESSION, workstream: workstream(SESSION), cwd: "/work/api" });
  });

  for (const [name, value] of [
    ["a path", workstream("../../etc/passwd")],
    ["no id", "cmux-feed-v1:Y2xhdWRl:"],
    ["another shape", "something-else"],
    ["nothing", undefined],
  ]) {
    test(`names no file for ${name}`, () => {
      assert.equal(hook(value)?.id ?? null, null);
    });
  }
});

suite("a blocked pane's detail", () => {
  test("takes a question and its options from cmux's feed", async () => {
    const question = item("question", 30, {
      questions: [{ header: "Database", prompt: "Which store?", options: [{ label: "Postgres" }, { label: "SQLite" }] }],
    });
    assert.deepEqual(await blocked([question]), {
      k: "question",
      head: "Database",
      text: "Which store?",
      opts: ["Postgres", "SQLite"],
    });
  });

  test("takes a permission's tool, command and description", async () => {
    const permission = item("permissionRequest", 30, {
      tool_name: "Bash",
      tool_input: JSON.stringify({ command: "rm -rf build && make", description: "Clean build" }),
    });
    assert.deepEqual(await blocked([permission]), { k: "permission", head: "Bash", text: "rm -rf build && make\nClean build" });
  });

  test("takes a plan's summary as plain text", async () => {
    const plan = item("exitPlan", 30, { plan_summary: "## Move the **importer** to `Postgres`", plan: "x" });
    assert.deepEqual(await blocked([plan]), { k: "plan", text: "Move the importer to Postgres" });
  });

  suite("from a feed list cmux 0.65.2 returned", () => {
    const { items } = JSON.parse(readFileSync(new URL("./fixtures/cmux-feed-list-v1.json", import.meta.url), "utf8"));
    const captured = (kind) => items.find((entry) => entry.kind === kind);
    const fromCapture = (entry) =>
      cmuxDetail({
        status: "blocked",
        pane: pane({ session: { id: "captured", workstream: entry.workstream_id, cwd: entry.cwd } }),
        notice: { id: "n", class: "waiting", createdAt: Date.parse(entry.created_at), read: false, body: "NOTICE" },
        // The capture holds all three at once, which a pane never does.
        feed: async () => ({ items: [entry] }),
        home,
      });

    test("reads a question with its header and options", async () => {
      assert.deepEqual(await fromCapture(captured("question")), {
        k: "question",
        head: "DB",
        text: "Which database?",
        opts: ["Postgres", "SQLite"],
      });
    });

    test("reads a permission's command and description", async () => {
      assert.deepEqual(await fromCapture(captured("permissionRequest")), {
        k: "permission",
        head: "Bash",
        text: "rm -rf build && make\nClean build",
      });
    });

    test("reads a plan out of the tool input cmux wraps it in", async () => {
      assert.deepEqual(await fromCapture(captured("exitPlan")), { k: "plan", text: "Plan\n1. Do it" });
    });

    test("takes a wrapped plan whose summary alone is wrapped", async () => {
      const wrapped = { ...captured("exitPlan"), plan: "x", plan_summary: JSON.stringify({ plan: "Ship it" }) };
      assert.deepEqual(await fromCapture(wrapped), { k: "plan", text: "Ship it" });
    });
  });

  for (const [name, summary] of [
    ["an object with no plan", '{"allowedPrompts":[]}'],
    ["a plan that is not text", '{"plan":7}'],
  ]) {
    test(`shows ${name} as the summary's own text`, async () => {
      assert.deepEqual(await blocked([item("exitPlan", 30, { plan_summary: summary })]), { k: "plan", text: summary });
    });
  }

  for (const [name, change] of [
    ["another session's", { workstream_id: workstream("other-session") }],
    ["expired", { status: "expired" }],
    ["from the turn before", { created_at: `${at(-300).slice(0, 19)}Z` }],
    ["long before the notice", { created_at: `${at(2).slice(0, 19)}Z` }],
    ["after the notice", { created_at: `${at(90).slice(0, 19)}Z` }],
    ["made seconds after the notice", { created_at: `${at(32).slice(0, 19)}Z` }],
  ]) {
    test(`ignores a feed item that is ${name}, leaving the notice's words`, async () => {
      const found = await blocked([item("permissionRequest", 30, { tool_name: "Bash", tool_input: "{}", ...change })]);
      assert.deepEqual(found, { k: "permission", text: "Claude needs your attention" });
    });
  }

  test("takes neither of two requests that both fit the notice", async () => {
    const items = [29, 30].map((seconds) =>
      item("permissionRequest", seconds, { tool_name: "Bash", tool_input: JSON.stringify({ command: `n${seconds}` }) }),
    );
    assert.deepEqual(await blocked(items), { k: "permission", text: "Claude needs your attention" });
  });

  test("reads the open question from Claude Code's transcript when the feed has none", async () => {
    claudeTranscript([
      prompt(0, "go"),
      used(10, "t1", "Bash", { command: "ls" }),
      answered(11, "t1"),
      used(29, "t2", "AskUserQuestion", {
        questions: [{ header: "Store", question: "Which store?", options: [{ label: "Postgres" }] }],
      }),
    ]);
    assert.deepEqual(await blocked([]), { k: "question", head: "Store", text: "Which store?", opts: ["Postgres"] });
  });

  const asking = (body) => ({ notice: notice("permission", 30, body) });

  test("reads the one open tool as the permission the notice names", async () => {
    claudeTranscript([prompt(0, "go"), used(29, "t1", "WebFetch", { url: "https://example.com/a" })]);
    assert.deepEqual(await blocked([], asking("WebFetch needs approval")), {
      k: "permission",
      head: "WebFetch",
      text: "https://example.com/a",
    });
  });

  for (const [name, tool, body] of [
    ["a tool the notice does not name", "Bash", "Claude needs your permission"],
    ["a tool whose name only begins another's", "Web", "WebFetch needs approval"],
    ["a Task, whose subagent may be the one asking", "Task", "Task needs approval"],
    ["an Agent, whose subagent may be the one asking", "Agent", "Agent needs approval"],
  ]) {
    test(`takes the notice's words rather than ${name}`, async () => {
      claudeTranscript([prompt(0, "go"), used(29, "t1", tool, { command: "sleep 9" })]);
      assert.deepEqual(await blocked([], asking(body)), { k: "permission", text: body });
    });
  }

  test("does not guess between two open tools", async () => {
    claudeTranscript([prompt(0, "go"), used(28, "t1", "Bash", { command: "a" }), used(29, "t2", "Bash", { command: "b" })]);
    assert.deepEqual(await blocked([]), { k: "permission", text: "Claude needs your attention" });
  });

  test("ignores a subagent's open tool", async () => {
    claudeTranscript([prompt(0, "go"), used(29, "t1", "Bash", { command: "a" }, { isSidechain: true })]);
    const body = "Bash needs approval";
    assert.deepEqual(await blocked([], asking(body)), { k: "permission", text: body });
  });

  // The notice at 30 s; the next turn begins a second later and asks at 32 s.
  const nextQuestion = used(32, "t9", "AskUserQuestion", { questions: [{ question: "Next turn's?" }] });

  test("says nothing once a prompt is newer than the notice, however little", async () => {
    claudeTranscript([prompt(0, "a"), prompt(31, "b"), nextQuestion]);
    const feedItem = item("question", 31, { questions: [{ prompt: "Next turn's?" }] });
    assert.equal(await blocked([feedItem], { pane: pane({ strongAt: START + 31_000 }) }), null);
    assert.equal(await blocked([], { current: () => ({ strongAt: START + 30_001 }) }), null);
  });

  test("reads nothing of a turn the transcript shows began after the notice", async () => {
    claudeTranscript([prompt(0, "a"), prompt(30.5, "b"), used(30.8, "t9", "AskUserQuestion", { questions: [{ question: "Next?" }] })]);
    assert.deepEqual(await blocked([]), { k: "permission", text: "Claude needs your attention" });
  });

  test("says nothing once the pane holds another session, also one that arrives during the lookup", async () => {
    const other = { id: "other", workstream: workstream("other") };
    const question = item("question", 30, { questions: [{ prompt: "Old session's?" }] });
    assert.equal(await blocked([question], { current: () => ({ ...pane(), session: other }) }), null);
    let now = pane();
    const during = await blocked([], {
      feed: async () => {
        now = { ...pane(), session: other };
        return { items: [question] };
      },
      current: () => now,
    });
    assert.equal(during, null);
  });

  // cmux writes a notification's time to the second, so only that second is its own.
  for (const [name, noticeAt, recordAt] of [
    ["400 ms after a notice timed to the millisecond", 30.2, 30.6],
    ["in the second after a notice timed to the second", 30, 31],
  ]) {
    test(`takes no question stamped ${name}`, async () => {
      claudeTranscript([prompt(0, "a"), used(recordAt, "t9", "AskUserQuestion", { questions: [{ question: "Another?" }] })]);
      const found = await blocked([], { notice: notice("permission", noticeAt) });
      assert.deepEqual(found, { k: "permission", text: "Claude needs your attention" });
    });
  }

  test("takes a question stamped within the second its notice is timed to", async () => {
    claudeTranscript([prompt(0, "a"), used(30.4, "t1", "AskUserQuestion", { questions: [{ question: "Mine?" }] })]);
    assert.equal((await blocked([])).text, "Mine?");
  });

  test("says nothing once the pane's session goes by another workstream", async () => {
    const renamed = { ...pane().session, workstream: workstream("other") };
    assert.equal(await blocked([], { current: () => ({ ...pane(), session: renamed }) }), null);
  });

  test("calls a waiting notice a question", async () => {
    const found = await blocked([], { notice: notice("waiting", 30, "Pick one") });
    assert.deepEqual(found, { k: "question", text: "Pick one" });
  });

  test("says nothing without a notice that asks", async () => {
    assert.equal(await blocked([], { notice: notice("completed", 30) }), null);
    assert.equal(await blocked([], { notice: null }), null);
  });
});

suite("a finished turn's detail", () => {
  test("opens the last answer of this turn as plain text, with how long it took", async () => {
    claudeTranscript([
      prompt(-200, "earlier"),
      said(-190, "Old answer."),
      prompt(0, "ship it"),
      said(5, "Working."),
      said(250, "## Done\n**Shipped** the [importer](https://x). `make test` passes."),
    ]);
    assert.deepEqual(await detail({}), {
      k: "done",
      head: "Finished in 4m 12s",
      text: "Done\nShipped the importer. make test passes.",
    });
  });

  test("says no duration when the transcript shows a later start than the last prompt heard of", async () => {
    claudeTranscript([prompt(0, "a"), said(20, "First."), prompt(200, "woken"), said(250, "Second.")]);
    assert.deepEqual(await detail({}), { k: "done", text: "Second." });
  });

  test("times the turn from the transcript's prompt when none was heard of", async () => {
    claudeTranscript([prompt(240, "a"), said(250, "Quick.")]);
    assert.deepEqual(await detail({ pane: pane({ strongAt: 0 }) }), { k: "done", head: "Finished in 12s", text: "Quick." });
  });

  test("keeps to its own turn when the next has begun", async () => {
    claudeTranscript([prompt(0, "a"), said(250, "First."), prompt(300, "b"), said(310, "Second.")]);
    assert.equal((await detail({})).text, "First.");
  });

  test("keeps to its own turn when the next begins within the second after", async () => {
    claudeTranscript([prompt(0, "a"), said(251, "Mine."), prompt(252.4, "b"), said(252.8, "Theirs.")]);
    assert.equal((await detail({})).text, "Mine.");
  });

  test("reads nothing of a Codex turn that began after the notice", async () => {
    const codex = codexRollout([
      { timestamp: at(250), type: "event_msg", payload: { type: "task_complete", last_agent_message: "Mine." } },
      { timestamp: at(252.3), type: "event_msg", payload: { type: "task_started" } },
      { timestamp: at(252.6), type: "event_msg", payload: { type: "task_complete", last_agent_message: "Theirs." } },
    ]);
    assert.equal((await detail({ pane: codex })).text, "Mine.");
  });

  test("says nothing of a turn once a newer prompt is known", async () => {
    claudeTranscript([prompt(0, "a"), said(250, "First.")]);
    assert.equal(await detail({ current: () => ({ strongAt: START + 300_000 }) }), null);
  });

  test("falls back to the notice rather than an earlier turn's answer", async () => {
    claudeTranscript([prompt(-200, "earlier"), said(-190, "Old answer."), prompt(0, "ship it")]);
    assert.deepEqual(await detail({ notice: notice("completed", 252, "Task completed") }), {
      k: "done",
      head: "Finished in 4m 12s",
      text: "Task completed",
    });
  });

  test("reads the transcript under the Agent's own config folder", async () => {
    const config = join(home, "elsewhere");
    claudeTranscript([prompt(0, "a"), said(250, "From elsewhere.")], { config, folder: "-another-place" });
    assert.equal((await detail({ pane: pane({ homes: { claude: config } }) })).text, "From elsewhere.");
  });

  test("reads only the end of a long transcript", async () => {
    const filler = said(1, "x".repeat(4000));
    claudeTranscript([prompt(0, "a"), ...Array(400).fill(filler), said(250, "The end.")]);
    assert.equal((await detail({})).text, "The end.");
  });

  test("follows no link to a transcript", async () => {
    const elsewhere = claudeTranscript([prompt(0, "a"), said(250, "Linked.")], { config: join(home, "other") });
    const directory = join(home, ".claude", "projects", "-work-api");
    mkdirSync(directory, { recursive: true });
    symlinkSync(elsewhere, join(directory, `${SESSION}.jsonl`));
    assert.equal((await detail({})).text, "Claude needs your attention");
  });

  test("goes without a transcript it cannot read", async () => {
    chmodSync(claudeTranscript([prompt(0, "a"), said(250, "Hidden.")]), 0o000);
    assert.equal((await detail({})).text, "Claude needs your attention");
  });

  test("reads Codex's own account of the turn", async () => {
    const codex = codexRollout([
      { timestamp: at(250), type: "event_msg", payload: { type: "task_complete", last_agent_message: "Merged.", duration_ms: 65_000 } },
    ]);
    assert.deepEqual(await detail({ pane: codex }), { k: "done", head: "Finished in 1m 5s", text: "Merged." });
  });

  test("reads nothing through a folder swapped for a link after it was checked", async () => {
    claudeTranscript([prompt(0, "a"), said(250, "Mine.")]);
    const outside = claudeTranscript([prompt(0, "a"), said(250, "Elsewhere.")], { config: join(home, "outside") });
    const folder = join(home, ".claude", "projects", "-work-api");
    const entries = await tailOf(join(home, ".claude", "projects"), join(folder, `${SESSION}.jsonl`), {
      beforeOpen() {
        renameSync(folder, `${folder}.was`);
        symlinkSync(dirname(outside), folder);
      },
    });
    assert.equal(entries, null);
  });

  test("gives an error its words", async () => {
    claudeTranscript([prompt(0, "a"), said(20, "API Error: overloaded", { isApiErrorMessage: true })]);
    assert.deepEqual(await detail({ status: "error", notice: notice("error", 21) }), {
      k: "error",
      text: "API Error: overloaded",
    });
  });

  test("reads an Antigravity ask_question and string options from transcript_full.jsonl", async () => {
    const agyId = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeeffff";
    const transcriptDir = join(home, ".gemini", "antigravity-cli", "brain", agyId, ".system_generated", "logs");
    mkdirSync(transcriptDir, { recursive: true });
    writeFileSync(
      join(transcriptDir, "transcript_full.jsonl"),
      lines([
        { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: at(0), content: "<USER_REQUEST>\nDeploy now?\n</USER_REQUEST>" },
        {
          type: "PLANNER_RESPONSE",
          source: "MODEL",
          status: "DONE",
          created_at: at(25),
          tool_calls: [{ name: "ask_question", args: { questions: [{ question: "Which target?", options: ["Prod (Recommended)", "Staging"] }] } }],
        },
      ]),
    );
    const agyPane = pane({
      kind: "agy",
      session: { id: agyId, workstream: workstream(agyId, "antigravity"), cwd: "/work/api" },
    });
    assert.deepEqual(
      await detail({ status: "blocked", pane: agyPane, notice: notice("question", 30, "Antigravity has a question for you") }),
      { k: "question", head: undefined, text: "Which target?", opts: ["Prod (Recommended)", "Staging"] },
    );
  });

  test("falls back to question notice body when Antigravity ask_question is already answered or absent", async () => {
    const agyPane = pane({
      kind: "agy",
      session: { id: "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeee9999", workstream: workstream(SESSION, "antigravity"), cwd: "/work/api" },
    });
    assert.deepEqual(
      await detail({ status: "blocked", pane: agyPane, notice: notice("question", 30, "Approve migration?") }),
      { k: "question", text: "Approve migration?" },
    );
  });

  test("reads an OMP done excerpt and error from ~/.omp/agent/sessions", async () => {
    const ompId = "11111111-2222-4333-8444-555555555555";
    const ompDir = join(home, ".omp", "agent", "sessions", "--work-api--");
    mkdirSync(ompDir, { recursive: true });
    writeFileSync(
      join(ompDir, `2026-12-06T00-00-00_${ompId}.jsonl`),
      lines([
        { type: "session", version: 3, id: ompId, timestamp: at(0), cwd: "/work/api" },
        { type: "message", id: "u1", parentId: null, timestamp: at(10), message: { role: "user", content: [{ type: "text", text: "Ship it" }] } },
        { type: "message", id: "a1", parentId: "u1", timestamp: at(25), message: { role: "assistant", content: [{ type: "text", text: "Deployed cleanly." }], stopReason: "stop" } },
      ]),
    );
    const ompPane = pane({
      kind: "omp",
      cwd: "/work/api",
      strongAt: START + 10_000,
      session: { id: ompId, workstream: workstream(ompId, "omp"), cwd: "/work/api" },
    });
    assert.deepEqual(
      await detail({ status: "done", pane: ompPane, notice: notice("completed", 30, "Done") }),
      { k: "done", head: "Finished in 20s", text: "Deployed cleanly." },
    );
  });

  test("requires session.id for OMP notification excerpts to prevent cross-session bleed", async () => {
    const ompId = "22222222-3333-4444-8555-666666666666";
    const ompDir = join(home, ".omp", "agent", "sessions", "--work-api--");
    mkdirSync(ompDir, { recursive: true });
    writeFileSync(
      join(ompDir, `2026-12-06T00-00-00_${ompId}.jsonl`),
      lines([
        { type: "session", version: 3, id: ompId, timestamp: at(0), cwd: "/work/api" },
        { type: "message", id: "u1", parentId: null, timestamp: at(10), message: { role: "user", content: "Other pane" } },
        { type: "message", id: "a1", parentId: "u1", timestamp: at(25), message: { role: "assistant", content: [{ type: "text", text: "Secret from pane B" }], stopReason: "stop" } },
      ]),
    );
    const unboundOmpPane = pane({
      kind: "omp",
      cwd: "/work/api",
      strongAt: START + 10_000,
      session: null,
    });
    assert.deepEqual(
      await detail({ status: "done", pane: unboundOmpPane, notice: notice("completed", 30, "Completed") }),
      { k: "done", head: "Finished in 20s", text: "Completed" },
    );
  });
});
