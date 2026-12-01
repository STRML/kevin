// Build 46's preview fixes: what a person typed against what the harness wrote
// into the transcript, and a last message for every idle pane. Shapes are copied
// from real transcripts with the words replaced.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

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
