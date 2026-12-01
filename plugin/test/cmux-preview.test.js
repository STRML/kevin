// The dry run over real files: one row per pane, why a pane has no line, and no
// write anywhere but a temporary folder.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { previewRows, summarize } from "../../scripts/cmux-preview.mjs";

const CLAUDE = "0199c1de-1111-7222-8333-444455556666";
const AGY = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeeffff";
const STARTED = 1_796_100_000;
const surface = (n) => `0000000${n}-1111-4222-8333-444455556666`;

let home;
let alive;
let background;
let surfaceOfPid;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "hh-preview-run-"));
  alive = new Map();
  background = new Set();
  surfaceOfPid = new Map();
  mkdirSync(join(home, ".cmuxterm"));
});
afterEach(() => rmSync(home, { recursive: true, force: true }));

const entry = (n, sessionId, pid, extra = {}) => ({
  surfaceId: surface(n),
  sessionId,
  pid,
  pidStartSeconds: STARTED,
  updatedAt: Date.now() / 1000,
  cwd: "/work/api",
  agentLifecycle: "idle",
  ...extra,
});
const keep = (file, entries) => {
  for (const e of entries) surfaceOfPid.set(e.pid, e.surfaceId.toUpperCase());
  writeFileSync(join(home, ".cmuxterm", file), JSON.stringify({ version: 1, sessions: Object.fromEntries(entries.map((e, i) => [`s${i}`, e])) }));
};
const jsonl = (path, records) => {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, `${records.map((record) => JSON.stringify(record)).join("\n")}\n`);
};
const at = (seconds) => new Date(Date.now() - seconds * 1000).toISOString();

const run = (extra = {}) =>
  previewRows({
    home,
    starts: async (pids) => new Map([...alive].filter(([pid]) => pids.includes(pid)).map(([pid, start]) => [pid, { start, isForeground: !background.has(pid) }])),
    surfaceOf: async (pid) => surfaceOfPid.get(pid) ?? null,
    inspect: async (pid) => (alive.has(pid) ? { pid, interactive: true, core: false, homes: {} } : null),
    ...extra,
  });

suite("the preview dry run", () => {
  test("gives a line to a live Claude pane and a live Antigravity pane, with no harness text", async () => {
    keep("claude-hook-sessions.json", [entry(1, CLAUDE, 4242)]);
    keep("antigravity-hook-sessions.json", [entry(2, AGY, 4343, { agentLifecycle: "running" })]);
    alive.set(4242, STARTED);
    alive.set(4343, STARTED);
    jsonl(join(home, ".claude", "projects", "-work-api", `${CLAUDE}.jsonl`), [
      { sessionId: CLAUDE, type: "user", origin: { kind: "human" }, timestamp: at(30), message: { role: "user", content: "go" } },
      { sessionId: CLAUDE, type: "assistant", timestamp: at(20), message: { id: "m", role: "assistant", content: [{ type: "text", text: "The importer is ready." }] } },
      { sessionId: CLAUDE, type: "user", origin: { kind: "task-notification" }, timestamp: at(10), message: { role: "user", content: "<task-notification><task-id>x</task-id></task-notification>" } },
    ]);
    jsonl(join(home, ".gemini", "antigravity-cli", "brain", AGY, ".system_generated", "logs", "transcript_full.jsonl"), [
      { type: "USER_INPUT", source: "USER_EXPLICIT", content: "plan the move", created_at: at(30).slice(0, 19) + "Z", status: "DONE" },
      { type: "PLANNER_RESPONSE", source: "MODEL", content: "Reading the config first.", created_at: at(20).slice(0, 19) + "Z", status: "DONE" },
    ]);
    const rows = await run();
    assert.deepEqual(rows.map(({ kind, status, k, head }) => ({ kind, status, k, head })).sort((a, b) => a.kind.localeCompare(b.kind)), [
      { kind: "agy", status: "working", k: "said", head: "Reading the config first." },
      { kind: "claude", status: "idle", k: "said", head: "The importer is ready." },
    ]);
    assert.ok(rows.every((row) => !row.head.startsWith("<")));
  });

  test("says why a pane has no line", async () => {
    keep("claude-hook-sessions.json", [
      entry(1, CLAUDE, 4242),
      entry(2, "0199c1de-2222-7222-8333-444455556666", 5, { agentLifecycle: "mystery" }),
      entry(3, "0199c1de-3333-7222-8333-444455556666", 6),
    ]);
    alive.set(4242, STARTED);
    alive.set(5, STARTED);
    const rows = await run({ terminals: [1, 2, 3, 4].map((n) => ({ surface: surface(n), kind: "claude" })) });
    const reasons = Object.fromEntries(rows.map((row) => [row.surface.slice(0, 8), row.reason]));
    assert.match(reasons["00000001"], /holds no words/);
    assert.match(reasons["00000002"], /status is unknown/);
    assert.match(reasons["00000003"], /no live hook entry/);
    assert.match(reasons["00000004"], /no live hook entry/);
  });

  test("leaves a one-shot run without a line, and says so", async () => {
    keep("claude-hook-sessions.json", [entry(1, CLAUDE, 4242)]);
    alive.set(4242, STARTED);
    const [row] = await run({ inspect: async (pid) => ({ pid, interactive: false, core: false, homes: {} }) });
    assert.match(row.reason, /one-shot/);
  });

  test("names the Agent of the live entry, even when several files list the surface", async () => {
    keep("claude-hook-sessions.json", [entry(1, CLAUDE, 4242)]);
    keep("codex-hook-sessions.json", [entry(1, "0199c1de-5555-7222-8333-444455556666", 777, { updatedAt: Date.now() / 1000 - 3600 })]);
    keep("antigravity-hook-sessions.json", [entry(1, AGY, 888, { updatedAt: Date.now() / 1000 - 7200 })]);
    alive.set(4242, STARTED);
    const rows = await run();
    assert.deepEqual(rows.map((row) => [row.surface, row.kind]), [[surface(1).toUpperCase(), "claude"]]);
  });

  test("shows no line for a process alive in the background of its terminal", async () => {
    keep("claude-hook-sessions.json", [entry(1, CLAUDE, 4242)]);
    alive.set(4242, STARTED);
    background.add(4242);
    const [row] = await run({ terminals: [{ surface: surface(1), kind: "claude" }] });
    assert.match(row.reason, /no live hook entry/);
  });

  test("writes nothing under the home it reads", async () => {
    keep("claude-hook-sessions.json", [entry(1, CLAUDE, 4242)]);
    alive.set(4242, STARTED);
    const before = readdirSync(home, { recursive: true }).sort();
    await run();
    assert.deepEqual(readdirSync(home, { recursive: true }).sort(), before);
  });

  test("counts lines and reasons by Agent", () => {
    const counts = summarize([
      { kind: "claude", k: "said", reason: null },
      { kind: "claude", k: null, reason: "its process is gone" },
      { kind: "claude", k: null, reason: "its process is gone" },
    ]);
    assert.deepEqual(counts, { "claude: line (said)": 1, "claude: no line, its process is gone": 2 });
  });
});
