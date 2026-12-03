// Build 46's preview fixes: what a person typed against what the harness wrote
// into the transcript, and a last message for every idle pane. Shapes are copied
// from real transcripts with the words replaced.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { fitLine } from "../helper/shared/notification-detail.js";
import { cmuxSummaries } from "../helper/cmux/summaries.js";

const SESSION = "0199c1de-1111-7222-8333-444455556666";
const BOOT = "boot-1";
const PID = 4242;
const START = Date.parse("2026-12-01T18:00:00.000Z");
const at = (seconds) => new Date(START + seconds * 1000).toISOString();

let directory;
let home;
let clock;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "hh-preview-dir-"));
  home = mkdtempSync(join(tmpdir(), "hh-preview-home-"));
  clock = START + 600_000;
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({
      v: 1,
      devices: [{ token: "a0".repeat(32), key: Buffer.alloc(32, 1).toString("base64url"), env: "sandbox", session: "cmux", notify: { blocked: true, done: true } }],
    }),
  );
});

afterEach(() => {
  rmSync(directory, { recursive: true, force: true });
  rmSync(home, { recursive: true, force: true });
});

const summaries = () => cmuxSummaries({ directory, home, now: () => clock });
const written = () => JSON.parse(readFileSync(join(directory, "cmux", "summaries.json"), "utf8"));
const lines = (entries) => `${entries.map((entry) => JSON.stringify(entry)).join("\n")}\n`;

function transcript(entries, id = SESSION) {
  const folder = join(home, ".claude", "projects", "-work-api");
  mkdirSync(folder, { recursive: true });
  const path = join(folder, `${id}.jsonl`);
  writeFileSync(path, lines(entries.map((entry) => ({ sessionId: id, ...entry }))));
  return path;
}

const prompt = (seconds, text, extra = {}) => ({ type: "user", timestamp: at(seconds), message: { role: "user", content: text }, ...extra });
const human = (seconds, text) => prompt(seconds, text, { origin: { kind: "human" } });
const harness = (seconds, text, kind = "task-notification") => prompt(seconds, text, { origin: { kind } });
const said = (seconds, text) => ({
  type: "assistant",
  timestamp: at(seconds),
  message: { id: `m${seconds}`, role: "assistant", content: [{ type: "text", text }] },
});

const item = (status, extra = {}) => {
  const pane = {
    kind: "claude",
    strongAt: START,
    requestAt: 0,
    cwd: "/work/api",
    session: { id: SESSION, workstream: null, cwd: "/work/api" },
    homes: {},
    sessionPid: PID,
    notice: null,
    feed: async () => ({ items: [] }),
    ...extra,
  };
  pane.current ??= () => pane;
  return { surface: "ABC", status, counters: [1, 1], pane };
};

const lineOf = async (status, entries, extra) => {
  transcript(entries);
  await summaries().refresh(BOOT, [item(status, extra)]);
  return written().panes.ABC;
};

suite("text the harness wrote is never a prompt", () => {
  const NOTIFICATION = "<task-notification>\n<task-id>bli2rrsep</task-id>\n<tool-use-id>toolu_1</tool-use-id>\n</task-notification>";

  for (const tag of ["command-name", "system-reminder", "local-command-stdout"]) {
    test("keeps " + tag + " out of Claude harness previews but preserves a literal mention", async () => {
      assert.equal(await lineOf("working", [human(0, "<" + tag + ">private</" + tag + ">")]), undefined);
      const literal = "Document <" + tag + "> in the guide";
      assert.equal((await lineOf("working", [human(1, literal)]))?.text, literal);
    });
  }

  test("a task notification does not stand for the prompt of a working pane", async () => {
    const line = await lineOf("working", [human(0, "fix the importer"), harness(10, NOTIFICATION)]);
    assert.equal(line.k, "prompt");
    assert.equal(line.text, "fix the importer");
  });

  test("with no one's prompt in the tail, a harness prompt shows nothing", async () => {
    transcript([harness(10, NOTIFICATION)]);
    await summaries().refresh(BOOT, [item("working", { strongAt: 0 })]);
    assert.deepEqual(written().panes, {});
  });

  for (const [name, entry] of [
    ["a task notification with an origin", harness(10, NOTIFICATION)],
    ["a peer's message", harness(10, "hello from another session", "peer")],
    ["a task notification with no origin", prompt(10, NOTIFICATION)],
    ["a queued event", prompt(10, '<event kind="queued">go on</event>')],
    ["a message from another session", prompt(10, "<cross-session-message from='x'>hi</cross-session-message>")],
    ["an interruption", prompt(10, "[Request interrupted by user]")],
    ["a continued session's summary", prompt(10, "This session is being continued from a previous conversation that ran out of context.")],
  ]) {
    test(`${name} does not move the turn: the words after the last person's prompt show`, async () => {
      const line = await lineOf("working", [human(0, "fix the importer"), said(5, "Reading the file."), entry, said(20, "Handled it.")]);
      assert.equal(line.k, "said");
      assert.equal(line.text, "Handled it.");
    });
  }

  test("a person's prompt with no origin still counts", async () => {
    const line = await lineOf("working", [said(1, "Old words."), prompt(2, "now do the second thing")]);
    assert.equal(line.k, "prompt");
    assert.equal(line.text, "now do the second thing");
  });

  test("a turn the harness started shows the newest words since the last person's prompt", async () => {
    const line = await lineOf("working", [human(0, "go"), said(5, "First part."), harness(30, NOTIFICATION), said(40, "Second part.")], { strongAt: START + 30_000 });
    assert.equal(line.text, "Second part.");
  });

  test("a hook that reports a harness turn does not read as a prompt the transcript lacks", async () => {
    const line = await lineOf("working", [human(0, "go"), said(5, "Part one."), harness(30, NOTIFICATION)], { strongAt: START + 30_000 });
    assert.equal(line.text, "Part one.");
  });

  test("with no person's prompt in the tail, a working pane shows the newest words in it", async () => {
    transcript([said(1, "Earlier thought."), harness(10, NOTIFICATION), said(20, "Latest thought.")]);
    await summaries().refresh(BOOT, [item("working", { strongAt: 0 })]);
    assert.equal(written().panes.ABC.text, "Latest thought.");
  });
});

const result = (seconds, bytes) => ({
  type: "user",
  timestamp: at(seconds),
  message: { role: "user", content: [{ type: "tool_result", tool_use_id: `t${seconds}`, content: "x".repeat(bytes) }] },
});
const padding = (from, count, bytes = 100_000) => Array.from({ length: count }, (_, index) => result(from + index, bytes));

suite("an idle pane's last message, however far back", () => {
  test("is found past the last 512 KB of its transcript", async () => {
    const line = await lineOf("idle", [human(0, "go"), said(5, "Buried words."), ...padding(10, 14)]);
    assert.equal(line.text, "Buried words.");
    assert.equal(line.k, "said");
  });

  test("is found up to 4 MB back", async () => {
    const line = await lineOf("idle", [human(0, "go"), said(5, "Deep words."), ...padding(10, 36)]);
    assert.equal(line.text, "Deep words.");
  });

  test("is not looked for beyond 4 MB", async () => {
    transcript([human(0, "go"), said(5, "Too deep."), ...padding(10, 45)]);
    await summaries().refresh(BOOT, [item("idle")]);
    assert.deepEqual(written().panes, {});
  });

  test("is not stepped back for in a working pane, which shows its prompt or nothing", async () => {
    transcript([human(0, "go"), said(5, "Buried words."), ...padding(10, 14)]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.deepEqual(written().panes, {});
  });

  test("is the last words in the tail when the last prompt has none after it", async () => {
    const line = await lineOf("idle", [human(0, "first"), said(5, "Answer to the first."), human(20, "second, which was interrupted")]);
    assert.equal(line.text, "Answer to the first.");
  });
});

suite("a blocked pane with no question or request found", () => {
  const notice = { id: "n1", class: "waiting", createdAt: START + 30_000, read: false, body: "Claude needs your attention" };

  test("shows the last message of its transcript, never the notification's words", async () => {
    transcript([human(0, "go"), said(10, "Which of the two should I keep?")]);
    await summaries().refresh(BOOT, [item("blocked", { notice })]);
    assert.deepEqual(written().panes.ABC, { session: SESSION, pid: PID, k: "said", text: "Which of the two should I keep?", at: START + 10_000 });
  });

  test("shows nothing when the transcript has no words either", async () => {
    transcript([human(0, "go")]);
    await summaries().refresh(BOOT, [item("blocked", { notice })]);
    assert.deepEqual(written().panes, {});
  });
});

suite("a last resort for an idle pane whose transcript holds no words", () => {
  const deep = () => [human(0, "go"), said(5, "Too deep."), ...padding(10, 45)];
  const entry = (extra = {}) => ({ lastBody: "The final message, as cmux kept it.", lastSubtitle: "Completed in api", updatedAt: Date.now() + 60_000, ...extra });

  test("is the body cmux kept with its completed notification", async () => {
    const kept = entry();
    const line = await lineOf("idle", deep(), { entry: kept });
    assert.deepEqual(line, { session: SESSION, pid: PID, k: "said", text: "The final message, as cmux kept it.", at: kept.updatedAt });
  });

  test("is not used when the transcript was written after the entry", async () => {
    const path = transcript(deep());
    utimesSync(path, new Date(), new Date(Date.now() + 120_000));
    await summaries().refresh(BOOT, [item("idle", { entry: entry({ updatedAt: Date.now() }) })]);
    assert.deepEqual(written().panes, {});
  });

  test("is not used for words that are not a finished turn's", async () => {
    const line = await lineOf("idle", deep(), { entry: entry({ lastSubtitle: "Permission" }) });
    assert.equal(line, undefined);
  });

  test("is not used for an Agent whose body is only a word", async () => {
    const line = await lineOf("idle", deep(), { kind: "codex", entry: entry() });
    assert.equal(line, undefined);
  });

  test("is not used when the transcript has the words", async () => {
    const line = await lineOf("idle", [human(0, "go"), said(5, "From the file.")], { entry: entry() });
    assert.equal(line.text, "From the file.");
  });

  test("is not used for a pane that is working", async () => {
    transcript(deep());
    await summaries().refresh(BOOT, [item("working", { entry: entry() })]);
    assert.deepEqual(written().panes, {});
  });
});

suite("an Antigravity pane's preview", () => {
  const AGY = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeeffff";
  const brain = () => join(home, ".gemini", "antigravity-cli", "brain", AGY, ".system_generated", "logs");
  const record = (seconds, type, source, content, extra = {}) => ({ type, source, content, created_at: at(seconds).slice(0, 19) + "Z", status: "DONE", step_index: seconds, ...extra });
  const typed = (seconds, text) => record(seconds, "USER_INPUT", "USER_EXPLICIT", text);
  const planned = (seconds, text, extra) => record(seconds, "PLANNER_RESPONSE", "MODEL", text, extra);
  const step = (seconds) => record(seconds, "GENERIC", "MODEL", "ran a tool");
  const reminder = (seconds) => record(seconds, "SYSTEM_MESSAGE", "SYSTEM", "A system reminder.");

  const agy = async (status, records, extra = {}) => {
    mkdirSync(brain(), { recursive: true });
    writeFileSync(join(brain(), "transcript_full.jsonl"), lines(records));
    await summaries().refresh(BOOT, [item(status, { kind: "agy", session: { id: AGY, workstream: null, cwd: "/work/api" }, strongAt: 0, ...extra })]);
    return written().panes.ABC;
  };

  test("records the actual legacy fitLine cut inside the closing delimiter", () => {
    const cases = JSON.parse(readFileSync(new URL("../test-vectors/cmux-wire-v1.json", import.meta.url))).legacyAgyPreviewCuts;
    for (const { bodyCount, suffix } of cases) {
      const body = "x".repeat(bodyCount);
      assert.equal(fitLine("<USER_REQUEST>\n" + body + "\n</USER_REQUEST> metadata"), "<USER_REQUEST> " + body + suffix);
    }
  });

  const vectors = JSON.parse(readFileSync(new URL("../test-vectors/cmux-wire-v1.json", import.meta.url))).agyPromptPreviews;
  for (const { name, raw, text } of vectors) {
    test("shows only user words in the " + name + " prompt", async () => {
      const line = await agy("working", [typed(0, raw)]);
      assert.equal(line?.text, text || undefined);
    });
  }

  test("is the newest thing the model said since the last prompt", async () => {
    const line = await agy("working", [typed(0, "plan the move"), planned(5, "First I will read the **config**."), step(6), planned(10, "Now the router."), step(11)]);
    assert.deepEqual(line, { session: AGY, pid: PID, k: "said", text: "Now the router.", at: START + 10_000 });
  });

  test("is the prompt when the model has said nothing yet", async () => {
    const line = await agy("working", [typed(0, "plan the move"), step(2)]);
    assert.deepEqual(line, { session: AGY, pid: PID, k: "prompt", text: "plan the move", at: START });
  });

  test("is the last message of an idle pane, and never a system message or a tool step", async () => {
    const line = await agy("idle", [typed(0, "go"), planned(5, "All moved."), step(6), reminder(7)]);
    assert.equal(line.text, "All moved.");
  });

  test("skips a model response that holds only tool calls", async () => {
    const line = await agy("idle", [typed(0, "go"), planned(5, "The answer."), planned(6, "", { tool_calls: [{ name: "x" }] })]);
    assert.equal(line.text, "The answer.");
  });

  test("shows nothing of an earlier prompt's words while the new prompt has none", async () => {
    const line = await agy("working", [typed(0, "first"), planned(5, "Answer to the first."), typed(20, "second")]);
    assert.deepEqual(line, { session: AGY, pid: PID, k: "prompt", text: "second", at: START + 20_000 });
  });

  test("is the error the session reported", async () => {
    const line = await agy("error", [typed(0, "go"), record(5, "ERROR_MESSAGE", "SYSTEM", "Quota exceeded.")]);
    assert.deepEqual(line, { session: AGY, pid: PID, k: "error", text: "Quota exceeded.", at: START + 5000 });
  });

  test("is nothing for a session id that is a path", async () => {
    mkdirSync(brain(), { recursive: true });
    await summaries().refresh(BOOT, [item("idle", { kind: "agy", session: { id: "../x", workstream: null, cwd: null } })]);
    assert.deepEqual(written().panes, {});
  });

  test("reads an Antigravity pane with unknown lifecycle status and strips <USER_REQUEST>", async () => {
    const line = await agy("unknown", [typed(12, "<USER_REQUEST>\nResume review README\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>")]);
    assert.deepEqual(line, { session: AGY, pid: PID, k: "prompt", text: "Resume review README", at: START + 12_000 });
    assert.ok(!line.text.includes("<USER_REQUEST>"));
  });

  test("reads an Antigravity transcript from entry.transcript outside default home", async () => {
    const customDir = join(home, ".agy-work", ".gemini", "antigravity-cli", "brain", AGY, ".system_generated", "logs");
    const customPath = join(customDir, "transcript_full.jsonl");
    mkdirSync(customDir, { recursive: true });
    writeFileSync(customPath, lines([
      typed(0, "<USER_REQUEST>\nFix agents list\n</USER_REQUEST>"),
      planned(15, "Updated the layout and sorting."),
    ]));
    await summaries().refresh(BOOT, [item("unknown", {
      kind: "agy",
      session: { id: AGY, workstream: null, cwd: "/work/api" },
      entry: { lastBody: "", lastSubtitle: "", lifecycle: "unknown", updatedAt: START + 15_000, transcript: customPath },
      strongAt: 0,
    })]);
    assert.deepEqual(written().panes.ABC, {
      session: AGY,
      pid: PID,
      k: "said",
      text: "Updated the layout and sorting.",
      at: START + 15_000,
    });
  });
});

suite("a prompt is the last resort for an idle or Antigravity pane", () => {
  test("an idle Claude pane whose prompt is in the shallow tail still shows the reply before it", async () => {
    const line = await lineOf("idle", [human(0, "first"), said(5, "The earlier answer."), ...padding(10, 14), human(60, "second, interrupted")]);
    assert.deepEqual([line.k, line.text], ["said", "The earlier answer."]);
  });

  test("the prompt stands when no reply is found anywhere in the bounded window", async () => {
    const line = await lineOf("idle", [human(0, "first"), ...padding(10, 14), human(60, "second, interrupted")]);
    assert.deepEqual([line.k, line.text], ["prompt", "second, interrupted"]);
  });

  test("what cmux kept is better than a prompt", async () => {
    const kept = { lastBody: "Kept words.", lastSubtitle: "Completed in api", lifecycle: "idle", updatedAt: Date.now() + 60_000 };
    const line = await lineOf("idle", [human(0, "first"), ...padding(10, 14), human(60, "second")], { entry: kept });
    assert.deepEqual([line.k, line.text], ["said", "Kept words."]);
  });

  test("a missing transcript is no reason to show what cmux kept", async () => {
    const kept = { lastBody: "Kept words.", lastSubtitle: "Completed in api", lifecycle: "idle", updatedAt: Date.now() + 60_000 };
    await summaries().refresh(BOOT, [item("idle", { entry: kept })]);
    assert.deepEqual(written().panes, {});
  });
});

suite("a working Antigravity pane", () => {
  const AGY = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeeffff";
  const brain = () => join(home, ".gemini", "antigravity-cli", "brain", AGY, ".system_generated", "logs");
  const record = (seconds, type, source, content) => ({ type, source, content, created_at: at(seconds).slice(0, 19) + "Z", status: "DONE" });
  const bulk = (from, count) => Array.from({ length: count }, (_, i) => record(from + i, "GENERIC", "MODEL", "x".repeat(100_000)));

  const agy = async (records) => {
    mkdirSync(brain(), { recursive: true });
    writeFileSync(join(brain(), "transcript_full.jsonl"), lines(records));
    await summaries().refresh(BOOT, [item("working", { kind: "agy", session: { id: AGY, workstream: null, cwd: "/work/api" }, strongAt: 0 })]);
    return written().panes.ABC;
  };

  test("shows its prompt when the prompt lies before the last 512 KB and nothing was said", async () => {
    const line = await agy([record(0, "USER_INPUT", "USER_EXPLICIT", "plan the move"), ...bulk(1, 8)]);
    assert.deepEqual([line.k, line.text], ["prompt", "plan the move"]);
  });

  test("shows the reply that follows a prompt which lies before the last 512 KB", async () => {
    const line = await agy([record(0, "USER_INPUT", "USER_EXPLICIT", "plan the move"), record(1, "PLANNER_RESPONSE", "MODEL", "Reading the config."), ...bulk(2, 8)]);
    assert.deepEqual([line.k, line.text], ["said", "Reading the config."]);
  });
});
