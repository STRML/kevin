// The one line each cmux pane shows under its title: what it asks, said or was
// asked, written for the loop to relay. Read from the Agent's own transcript.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { cmuxSummaries } from "../helper/cmux/summaries.js";

const SESSION = "0199c1de-1111-7222-8333-444455556666";
const BOOT = "boot-1";
const PID = 4242;
const START = Date.parse("2026-12-01T18:00:00.000Z");
const at = (seconds) => new Date(START + seconds * 1000).toISOString();
const workstream = (id) => `cmux-feed-v1:${Buffer.from("claude").toString("base64url")}:${Buffer.from(id).toString("base64url")}`;

let directory;
let home;
let clock;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "hh-summary-dir-"));
  home = mkdtempSync(join(tmpdir(), "hh-summary-home-"));
  clock = START + 600_000;
  register(true);
});

afterEach(() => {
  rmSync(directory, { recursive: true, force: true });
  rmSync(home, { recursive: true, force: true });
});

const register = (isOn) =>
  writeFileSync(
    join(directory, "notifications.json"),
    JSON.stringify({
      v: 1,
      devices: isOn ? [{ token: "a0".repeat(32), key: Buffer.alloc(32, 1).toString("base64url"), env: "sandbox", session: "cmux", notify: { blocked: true, done: true } }] : [],
    }),
  );

const gate = () => {
  let release;
  const opened = new Promise((resolve) => {
    release = resolve;
  });
  return { opened, release };
};

const summaries = () => cmuxSummaries({ directory, home, now: () => clock });
const file = () => join(directory, "cmux", "summaries.json");
const written = () => JSON.parse(readFileSync(file(), "utf8"));

const lines = (entries) => `${entries.map((entry) => JSON.stringify(entry)).join("\n")}\n`;

function transcript(entries, id = SESSION) {
  const folder = join(home, ".claude", "projects", "-work-api");
  mkdirSync(folder, { recursive: true });
  const path = join(folder, `${id}.jsonl`);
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
const used = (seconds, id, name, input) => ({
  type: "assistant",
  timestamp: at(seconds),
  message: { id: `m${seconds}`, role: "assistant", content: [{ type: "tool_use", id, name, input }] },
});

const paneOf = (extra = {}) => {
  const pane = {
    kind: "claude",
    strongAt: START,
    requestAt: 0,
    cwd: "/work/api",
    session: { id: SESSION, workstream: workstream(SESSION), cwd: "/work/api" },
    homes: {},
    sessionPid: PID,
    notice: null,
    feed: async () => ({ items: [] }),
    ...extra,
  };
  pane.current ??= () => pane;
  return pane;
};

const item = (status, extra = {}, counters = [1, 1]) => ({ surface: "ABC", status, counters, pane: paneOf(extra) });

suite("a working pane's summary", () => {
  test("is the newest thing the Agent said this turn", async () => {
    transcript([prompt(0, "fix it"), said(10, "First I read the file."), used(20, "t1", "Read", {}), said(30, "Now the **importer** changes.")]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.deepEqual(written(), {
      v: 1,
      boot: BOOT,
      wrote: clock,
      panes: { ABC: { session: SESSION, pid: PID, k: "said", text: "Now the importer changes.", at: START + 30_000 } },
    });
  });

  test("is the prompt when the Agent has said nothing yet", async () => {
    transcript([prompt(0, "fix the importer\nand its tests")]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.deepEqual(written().panes.ABC, { session: SESSION, pid: PID, k: "prompt", text: "fix the importer and its tests", at: START });
  });

  test("shows nothing of an earlier turn while a newer prompt is not yet in the transcript", async () => {
    transcript([prompt(0, "first"), said(10, "Done with the first.")]);
    await summaries().refresh(BOOT, [item("working", { strongAt: START + 120_000 })]);
    assert.deepEqual(written().panes, {});
  });

  test("shows no prompt that is a command or injected reminder", async () => {
    transcript([prompt(0, "<command-name>/clear</command-name>")]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.deepEqual(written().panes, {});
  });

  test("leaves out words from a sidechain or a meta entry", async () => {
    transcript([prompt(0, "go"), said(10, "from a subagent", { isSidechain: true }), said(11, "hidden", { isMeta: true })]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.k, "prompt");
  });
});

suite("an idle pane's summary", () => {
  test("is the opening of its last message, on one line", async () => {
    const long = `${"word ".repeat(100)}\n\nsecond paragraph`;
    transcript([prompt(0, "go"), said(5, "early note"), said(40, long)]);
    await summaries().refresh(BOOT, [item("idle")]);
    const entry = written().panes.ABC;
    assert.equal(entry.k, "said");
    assert.equal(entry.at, START + 40_000);
    assert.ok(!entry.text.includes("\n"));
    assert.ok(entry.text.startsWith("word word word"));
    assert.ok([...entry.text].length <= 240);
    assert.ok(entry.text.endsWith("…"));
  });

  test("is the prompt for a pane that has not said anything", async () => {
    transcript([prompt(0, "go")]);
    await summaries().refresh(BOOT, [item("idle")]);
    assert.deepEqual(written().panes.ABC, { session: SESSION, pid: PID, k: "prompt", text: "go", at: START });
  });

  test("is nothing for a pane with neither a prompt nor words", async () => {
    transcript([prompt(0, "<command-name>/clear</command-name>")]);
    await summaries().refresh(BOOT, [item("idle")]);
    assert.deepEqual(written().panes, {});
  });

  test("is read for a pane whose prompt no hook has reported", async () => {
    transcript([prompt(0, "go"), said(40, "All done.")]);
    await summaries().refresh(BOOT, [item("idle", { strongAt: 0 })]);
    assert.equal(written().panes.ABC.text, "All done.");
  });
});

suite("an error pane's summary", () => {
  test("is the error the Agent printed", async () => {
    transcript([prompt(0, "go"), said(20, "API Error: 529 overloaded", { isApiErrorMessage: true })]);
    await summaries().refresh(BOOT, [item("error")]);
    assert.deepEqual(written().panes.ABC, { session: SESSION, pid: PID, k: "error", text: "API Error: 529 overloaded", at: START + 20_000 });
  });
});

suite("a blocked pane's summary", () => {
  const notice = (class_) => ({ id: "n1", class: class_, createdAt: START + 30_000, read: false, body: "Claude needs your attention" });
  const pending = (kind, extra) => ({
    id: "r1",
    workstream_id: workstream(SESSION),
    status: "pending",
    kind,
    created_at: at(30).slice(0, 19) + "Z",
    ...extra,
  });

  test("is the question being asked", async () => {
    const feed = async () => ({
      items: [pending("question", { questions: [{ header: "DB", prompt: "Which database?", options: [{ label: "Postgres" }] }] })],
    });
    await summaries().refresh(BOOT, [item("blocked", { notice: notice("waiting"), feed })]);
    assert.deepEqual(written().panes.ABC, { session: SESSION, pid: PID, k: "ask", text: "Which database?", at: START + 30_000 });
  });

  test("is the tool and command waiting for approval", async () => {
    const feed = async () => ({
      items: [pending("permissionRequest", { tool_name: "Bash", tool_input: JSON.stringify({ command: "rm -rf build && make", description: "Clean" }) })],
    });
    await summaries().refresh(BOOT, [item("blocked", { notice: notice("permission"), feed })]);
    assert.equal(written().panes.ABC.text, "Bash: rm -rf build && make");
  });

  test("is nothing where only the notification's generic words are known", async () => {
    await summaries().refresh(BOOT, [item("blocked", { notice: notice("waiting") })]);
    assert.deepEqual(written().panes, {});
  });

  test("asks cmux once for a request that stands, not at every look", async () => {
    let asked = 0;
    const feed = async () => {
      asked += 1;
      return { items: [pending("question", { questions: [{ prompt: "Which?" }] })] };
    };
    const writer = summaries();
    for (let look = 0; look < 4; look += 1) {
      await writer.refresh(BOOT, [item("blocked", { notice: notice("waiting"), feed })]);
      clock += 2000;
    }
    assert.equal(asked, 1);
  });

  test("summarizes a blocked Antigravity pane from ask_question in transcript_full.jsonl", async () => {
    const agyId = "7c1e5d0a-aaaa-4bbb-8ccc-ddddeeeefff1";
    const transcriptDir = join(home, ".gemini", "antigravity-cli", "brain", agyId, ".system_generated", "logs");
    mkdirSync(transcriptDir, { recursive: true });
    writeFileSync(
      join(transcriptDir, "transcript_full.jsonl"),
      lines([
        { type: "USER_INPUT", source: "USER_EXPLICIT", created_at: at(0), content: "<USER_REQUEST>\nShip release\n</USER_REQUEST>" },
        {
          type: "PLANNER_RESPONSE",
          source: "MODEL",
          status: "DONE",
          created_at: at(25),
          tool_calls: [{ name: "ask_question", args: { questions: [{ question: "Deploy to prod now?", options: ["Yes", "No"] }] } }],
        },
      ]),
    );
    const agyBlocked = {
      surface: "ABC",
      status: "blocked",
      counters: [1, 1],
      pane: paneOf({
        kind: "agy",
        session: { id: agyId, workstream: `cmux-feed-v1:${Buffer.from("antigravity").toString("base64url")}:${Buffer.from(agyId).toString("base64url")}`, cwd: "/work/api" },
        notice: { id: "n1", class: "question", createdAt: START + 30_000, read: false, body: "Deploy to prod now?" },
      }),
    };
    await summaries().refresh(BOOT, [agyBlocked]);
    assert.deepEqual(written().panes.ABC, {
      session: agyId,
      pid: PID,
      k: "ask",
      text: "Deploy to prod now?",
      at: START + 30_000,
    });
  });
});

suite("how often a transcript is read", () => {
  const touch = (path, seconds) => utimesSync(path, START / 1000 + seconds, START / 1000 + seconds);

  test("waits five seconds between reads of a working pane", async () => {
    const path = transcript([prompt(0, "go"), said(10, "one")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    transcript([prompt(0, "go"), said(10, "one"), said(11, "two and more")]);
    clock += 4000;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.text, "one");
    clock += 1500;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.text, "two and more");
    assert.ok(path);
  });

  test("does not read a file whose size and time are the same", async () => {
    const path = transcript([prompt(0, "go"), said(10, "aaa")]);
    touch(path, 1);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    transcript([prompt(0, "go"), said(10, "bbb")]);
    touch(path, 1);
    clock += 6000;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.text, "aaa");
  });

  test("reads an idle pane once until a hook or notification changes what it is", async () => {
    transcript([prompt(0, "go"), said(10, "first")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("idle", {}, [1, 0])]);
    transcript([prompt(0, "go"), said(10, "first"), said(11, "later")]);
    clock += 20_000;
    await writer.refresh(BOOT, [item("idle", {}, [1, 0])]);
    assert.equal(written().panes.ABC.text, "first");
    await writer.refresh(BOOT, [item("idle", {}, [2, 0])]);
    assert.equal(written().panes.ABC.text, "later");
  });

  test("tries an idle pane again for a while when its message is not written yet", async () => {
    transcript([prompt(0, "go")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("idle")]);
    transcript([prompt(0, "go"), said(10, "now there")]);
    clock += 5500;
    await writer.refresh(BOOT, [item("idle")]);
    assert.equal(written().panes.ABC.text, "now there");
  });
});

suite("which pane's words they are", () => {
  test("drops the words when the pane holds another session by the time they are read", async () => {
    transcript([prompt(0, "go"), said(10, "mine")]);
    const pane = paneOf();
    const other = { id: "another", workstream: workstream("another"), cwd: "/work/api" };
    pane.current = () => ({ ...pane, session: other });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("drops the words when a prompt comes while the transcript is read", async () => {
    transcript([prompt(0, "go"), said(10, "old turn")]);
    const pane = paneOf();
    let looks = 0;
    pane.current = () => ({ ...pane, strongAt: looks++ < 1 ? pane.strongAt : pane.strongAt + 60_000 });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("drops words that a prompt outdated by the time the file is written", async () => {
    transcript([prompt(0, "go"), said(10, "old turn")]);
    const pane = paneOf();
    let looks = 0;
    pane.current = () => ({ ...pane, strongAt: looks++ < 2 ? pane.strongAt : pane.strongAt + 60_000 });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("does not bring back an old question when a pane is blocked again", async () => {
    const notice = { id: "n1", class: "waiting", createdAt: START + 30_000, read: false, body: "x" };
    const asks = (text) => async () => ({
      items: [{ id: "r", workstream_id: workstream(SESSION), status: "pending", kind: "question", created_at: at(30).slice(0, 19) + "Z", questions: [{ prompt: text }] }],
    });
    const writer = summaries();
    await writer.refresh(BOOT, [item("blocked", { notice, feed: asks("First?") }, [1, 1])]);
    transcript([prompt(0, "go"), said(10, "carrying on")]);
    await writer.refresh(BOOT, [item("working", {}, [1, 1])]);
    await writer.refresh(BOOT, [item("blocked", { notice: { ...notice, id: "n2" }, feed: asks("Second?") }, [1, 2])]);
    assert.equal(written().panes.ABC.text, "Second?");
  });

  test("names no file for a session id that is a path", async () => {
    const pane = paneOf({ session: { id: "../../etc/passwd", workstream: workstream("x"), cwd: "/work/api" } });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("reads Codex's rollout for a Codex pane", async () => {
    const id = "019f6a3c-0c00-7000-8000-000000000001";
    const day = new Date(Number.parseInt(id.replaceAll("-", "").slice(0, 12), 16));
    const two = (value) => String(value).padStart(2, "0");
    const folder = join(home, ".codex", "sessions", String(day.getFullYear()), two(day.getMonth() + 1), two(day.getDate()));
    mkdirSync(folder, { recursive: true });
    writeFileSync(
      join(folder, `rollout-2026-07-16T00-00-00-${id}.jsonl`),
      lines([
        { timestamp: at(0), type: "event_msg", payload: { type: "task_started" } },
        { timestamp: at(0), type: "event_msg", payload: { type: "user_message", message: "ship it" } },
        { timestamp: at(9), type: "response_item", payload: { type: "message", role: "assistant", content: [{ type: "output_text", text: "Reading the diff." }] } },
      ]),
    );
    const pane = paneOf({ kind: "codex", session: { id, workstream: workstream(id), cwd: "/work/api" } });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes.ABC, { session: id, pid: PID, k: "said", text: "Reading the diff.", at: START + 9000 });
  });

  test("shows nothing for an Agent whose words are not on disk", async () => {
    await summaries().refresh(BOOT, [item("working", { kind: "omp" })]);
    assert.deepEqual(written().panes, {});
  });
});

suite("the summaries file", () => {
  test("is private to the owner", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.equal(statSync(file()).mode & 0o777, 0o600);
  });

  test("is not rewritten when nothing in it changed", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    const first = statSync(file());
    clock += 10_000;
    await writer.refresh(BOOT, [item("working")]);
    const second = statSync(file());
    assert.equal(second.ino, first.ino);
    assert.equal(second.mtimeMs, first.mtimeMs);
  });

  test("is written again every 30 seconds with the time, so a Helper that is gone shows", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    const first = written();
    clock += 31_000;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().wrote, first.wrote + 31_000);
    assert.deepEqual(written().panes, first.panes);
  });

  test("names the process whose hook reported the session", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    await summaries().refresh(BOOT, [item("working", { sessionPid: 777 })]);
    assert.equal(written().panes.ABC.pid, 777);
  });

  test("names no process for a session none is known to have reported, and still shows its line", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    await summaries().refresh(BOOT, [item("working", { sessionPid: null })]);
    assert.equal(written().panes.ABC.text, "hello");
    assert.equal("pid" in written().panes.ABC, false);
  });

  test("drops the words when the process that reported the session changes while they are read", async () => {
    transcript([prompt(0, "go"), said(10, "mine")]);
    const pane = paneOf();
    pane.current = () => ({ ...pane, sessionPid: 9999 });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("lets a pane that is gone from cmux leave it", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    await writer.refresh(BOOT, []);
    assert.deepEqual(written().panes, {});
  });

  test("starts over for another cmux process", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    await writer.refresh("boot-2", []);
    assert.deepEqual(written(), { v: 1, boot: "boot-2", wrote: clock, panes: {} });
  });

  test("is removed when the owner turns text off, even a file left from before", async () => {
    mkdirSync(join(directory, "cmux"), { recursive: true });
    writeFileSync(file(), '{"v":1,"boot":"old","panes":{}}');
    writeFileSync(join(directory, "cmux-notify.json"), '{"include_text": false}');
    transcript([prompt(0, "go"), said(10, "hello")]);
    await summaries().refresh(BOOT, [item("working")]);
    assert.equal(existsSync(file()), false);
  });

  test("is removed when asked to clear", async () => {
    transcript([prompt(0, "go"), said(10, "hello")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    writer.clear();
    assert.equal(existsSync(file()), false);
  });

  test("stays under 256 KB, keeping the newest", async () => {
    const items = [];
    for (let index = 0; index < 400; index += 1) {
      const id = `0199c1de-1111-7222-8333-${String(index).padStart(12, "0")}`;
      transcript([prompt(0, "go"), said(10 + index, "界".repeat(500))], id);
      const pane = paneOf({ session: { id, workstream: workstream(id), cwd: "/work/api" } });
      items.push({ surface: `P${String(index).padStart(3, "0")}`, status: "idle", counters: [1, 0], pane });
    }
    await summaries().refresh(BOOT, items);
    assert.ok(statSync(file()).size <= 240 * 1024);
    const panes = written().panes;
    assert.ok(Object.keys(panes).length > 100);
    assert.ok(panes.P399 !== undefined);
    assert.equal(panes.P000, undefined);
  });

  test("holds a line of at most 240 graphemes and 700 bytes", async () => {
    transcript([prompt(0, "go"), said(10, "界".repeat(500))]);
    await summaries().refresh(BOOT, [item("idle")]);
    const { text } = written().panes.ABC;
    assert.ok([...text].length <= 240);
    assert.ok(Buffer.byteLength(text) <= 700);
  });

  test("strips controls and bidi marks from the line", async () => {
    transcript([prompt(0, "go"), said(10, "safe‮text\u0007 here​")]);
    await summaries().refresh(BOOT, [item("idle")]);
    assert.equal(written().panes.ABC.text, "safetext here");
  });
});

suite("a summary that must not outlive what it was read for", () => {
  const notice = (id) => ({ id, class: "waiting", createdAt: START + 30_000, read: false, body: "x" });
  const asking = (text, held) => async () => {
    await held?.opened;
    return {
      items: [{ id: "r", workstream_id: workstream(SESSION), status: "pending", kind: "question", created_at: at(30).slice(0, 19) + "Z", questions: [{ prompt: text }] }],
    };
  };

  test("is not written when the owner turns text off while it is read", async () => {
    const held = gate();
    const reading = summaries().refresh(BOOT, [item("blocked", { notice: notice("n1"), feed: asking("Which?", held) })]);
    await sleep(5);
    writeFileSync(join(directory, "cmux-notify.json"), '{"include_text": false}');
    held.release();
    await reading;
    assert.equal(existsSync(file()), false);
  });

  test("is not written when the last device is removed while it is read", async () => {
    const held = gate();
    const reading = summaries().refresh(BOOT, [item("blocked", { notice: notice("n1"), feed: asking("Which?", held) })]);
    await sleep(5);
    register(false);
    held.release();
    await reading;
    assert.equal(existsSync(file()), false);
  });

  test("is not written for a pane a newer snapshot has already moved on", async () => {
    const writer = summaries();
    const first = gate();
    const second = gate();
    const older = writer.refresh(BOOT, [item("blocked", { notice: notice("n1"), feed: asking("Old question?", first) }, [1, 1])]);
    await sleep(5);
    const newer = writer.refresh(BOOT, [item("blocked", { notice: notice("n2"), feed: asking("New question?", second) }, [1, 2])]);
    first.release();
    await sleep(20);
    const seen = existsSync(file()) ? readFileSync(file(), "utf8") : "";
    assert.ok(!seen.includes("Old question?"), seen);
    second.release();
    await Promise.all([older, newer]);
    assert.equal(written().panes.ABC.text, "New question?");
  });

  test("is not written for a pane a newer snapshot no longer lists", async () => {
    const writer = summaries();
    const held = gate();
    const older = writer.refresh(BOOT, [item("blocked", { notice: notice("n1"), feed: asking("Gone?", held) })]);
    await sleep(5);
    const newer = writer.refresh(BOOT, []);
    held.release();
    await Promise.all([older, newer]);
    assert.deepEqual(written().panes, {});
  });

  test("is not written by a read that was under way when events were lost", async () => {
    const writer = summaries();
    const held = gate();
    const reading = writer.refresh(BOOT, [item("blocked", { notice: notice("n1"), feed: asking("Before the gap?", held) })]);
    await sleep(5);
    writer.forget();
    held.release();
    await reading;
    assert.ok(!existsSync(file()) || !readFileSync(file(), "utf8").includes("Before the gap?"));
  });

  test("takes the file away at a gap, and brings a line back only after news of its pane", async () => {
    transcript([prompt(0, "go"), said(10, "first")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("idle")]);
    assert.equal(written().panes.ABC.text, "first");
    writer.forget();
    assert.equal(existsSync(file()), false);
    transcript([prompt(0, "go"), said(10, "first"), said(11, "second")]);
    await writer.refresh(BOOT, [item("idle")]);
    assert.deepEqual(written().panes, {});
    await writer.refresh(BOOT, [item("idle", { sessionAt: START + 5000 })]);
    assert.equal(written().panes.ABC.text, "second");
  });

  test("shows a pane that was not there before the gap", async () => {
    const writer = summaries();
    await writer.refresh(BOOT, []);
    writer.forget();
    transcript([prompt(0, "go"), said(10, "fresh")]);
    await writer.refresh(BOOT, [item("idle")]);
    assert.equal(written().panes.ABC.text, "fresh");
  });

  test("holds every pane the first snapshot lists when events were lost before it", async () => {
    transcript([prompt(0, "go"), said(10, "saved before the gap")]);
    const writer = summaries();
    writer.forget();
    await writer.refresh(BOOT, [item("idle")]);
    assert.deepEqual(written().panes, {});
    await writer.refresh(BOOT, [item("idle", { sessionAt: START + 5000 })]);
    assert.equal(written().panes.ABC.text, "saved before the gap");
  });

  test("does not take a report that names no session for news of the saved one", async () => {
    transcript([prompt(0, "go"), said(10, "saved before the gap")]);
    const writer = summaries();
    writer.forget();
    await writer.refresh(BOOT, [item("idle")]);
    const sessionless = { weakAt: START + 5000, requestAt: START + 5000, strongAt: START + 5000, programAt: START + 5000, pid: 200 };
    await writer.refresh(BOOT, [item("idle", sessionless)]);
    assert.deepEqual(written().panes, {});
  });

  test("does not take a change of status alone for news of a session", async () => {
    transcript([prompt(0, "go"), said(10, "old")]);
    const writer = summaries();
    await writer.refresh(BOOT, [item("idle")]);
    writer.forget();
    await writer.refresh(BOOT, [item("working")]);
    assert.deepEqual(written().panes, {});
  });
});

suite("a working pane that starts with nothing to read", () => {
  test("is read again on the five-second beat once its transcript exists", async () => {
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    for (let beat = 0; beat < 8; beat += 1) {
      clock += 5000;
      await writer.refresh(BOOT, [item("working")]);
    }
    transcript([prompt(0, "go"), said(10, "now it is there")]);
    clock += 35_000;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.text, "now it is there");
  });

  test("does not look for a missing transcript at every snapshot", async () => {
    const writer = summaries();
    await writer.refresh(BOOT, [item("working")]);
    transcript([prompt(0, "go"), said(10, "appears")]);
    clock += 6000;
    await writer.refresh(BOOT, [item("working")]);
    assert.deepEqual(written().panes, {});
    clock += 30_000;
    await writer.refresh(BOOT, [item("working")]);
    assert.equal(written().panes.ABC.text, "appears");
  });
});

suite("a Codex pane's second turn", () => {
  const id = "019f6a3c-0c00-7000-8000-000000000001";
  const rollout = (records) => {
    const day = new Date(Number.parseInt(id.replaceAll("-", "").slice(0, 12), 16));
    const two = (value) => String(value).padStart(2, "0");
    const folder = join(home, ".codex", "sessions", String(day.getFullYear()), two(day.getMonth() + 1), two(day.getDate()));
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, `rollout-2026-07-16T00-00-00-${id}.jsonl`), lines(records));
  };
  const event = (seconds, type, extra = {}) => ({ timestamp: at(seconds), type: "event_msg", payload: { type, ...extra } });
  const answer = (seconds, text) => ({
    timestamp: at(seconds),
    type: "response_item",
    payload: { type: "message", role: "assistant", content: [{ type: "output_text", text }] },
  });
  const firstTurn = [event(0, "task_started"), event(0, "user_message", { message: "first prompt" }), answer(9, "First answer."), event(20, "task_complete", { last_agent_message: "First answer." })];
  const codex = (extra = {}) => ({ surface: "ABC", status: "working", counters: [2, 1], pane: paneOf({ kind: "codex", session: { id, workstream: workstream(id), cwd: "/work/api" }, strongAt: 0, ...extra }) });

  test("shows nothing of the first turn once the second has started", async () => {
    rollout([...firstTurn, event(60, "task_started")]);
    await summaries().refresh(BOOT, [codex()]);
    assert.deepEqual(written().panes, {});
  });

  test("shows the second turn's prompt once it is written", async () => {
    rollout([...firstTurn, event(60, "task_started"), event(60, "user_message", { message: "second prompt" })]);
    await summaries().refresh(BOOT, [codex()]);
    assert.deepEqual(written().panes.ABC, { session: id, pid: PID, k: "prompt", text: "second prompt", at: START + 60_000 });
  });

  test("shows nothing of an earlier turn when the tail holds no start but a hook names a later one", async () => {
    rollout([answer(1, "Earlier turn's words.")]);
    await summaries().refresh(BOOT, [codex({ strongAt: START + 2000 })]);
    assert.deepEqual(written().panes, {});
  });

  test("shows no words for a working pane whose turn the tail cannot place", async () => {
    rollout([answer(1, "Whose words?")]);
    await summaries().refresh(BOOT, [codex()]);
    assert.deepEqual(written().panes, {});
  });

  test("shows words after the hook's own turn start when the tail holds no marker", async () => {
    rollout([answer(1, "Earlier."), answer(3, "This turn.")]);
    await summaries().refresh(BOOT, [codex({ strongAt: START + 2000 })]);
    assert.equal(written().panes.ABC.text, "This turn.");
  });

  test("shows no earlier prompt when a hook names a newer one the rollout does not hold yet", async () => {
    rollout([event(0.5, "task_started"), event(0.7, "user_message", { message: "earlier prompt" })]);
    await summaries().refresh(BOOT, [codex({ strongAt: START + 2000 })]);
    assert.deepEqual(written().panes, {});
  });

  test("shows nothing when a hook reports a prompt the rollout does not hold yet", async () => {
    rollout(firstTurn);
    await summaries().refresh(BOOT, [codex({ strongAt: START + 120_000 })]);
    assert.deepEqual(written().panes, {});
  });
});

suite("an OMP pane", () => {
  const sessionId = "2026-12-06T12-00-00-11111111-2222-4333-8444-555555555555";
  const cwd = "/work/api";
  const projectFolder = () => join(home, ".omp", "agent", "sessions", "--work-api--");
  const writeOmp = (name, records) => {
    mkdirSync(projectFolder(), { recursive: true });
    writeFileSync(join(projectFolder(), name), lines(records));
  };

  test("reads OMP's session by sessionId and shows latest assistant reply", async () => {
    writeOmp(`${sessionId}.jsonl`, [
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(1), message: { role: "user", content: [{ type: "text", text: "check tests" }] } },
      { type: "message", id: "m2", parentId: "m1", timestamp: at(5), message: { role: "assistant", content: [{ type: "text", text: "All 42 tests pass." }], stopReason: "stop" } },
    ]);
    const pane = paneOf({ kind: "omp", cwd, session: { id: sessionId, workstream: workstream(sessionId), cwd } });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "idle", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes.ABC, { session: sessionId, pid: PID, k: "said", text: "All 42 tests pass.", at: START + 5000 });
  });

  test("shows nothing when session.id is absent even if OMP session files exist in cwd", async () => {
    writeOmp("2026-12-06T12-00-00_aaa.jsonl", [
      { type: "session", version: 3, id: "aaa", timestamp: at(0), cwd },
      { type: "message", id: "u1", parentId: null, timestamp: at(1), message: { role: "user", content: "fix the build" } },
    ]);
    const pane = paneOf({ kind: "omp", cwd, session: null });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("shows OMP error message when status is error", async () => {
    writeOmp(`${sessionId}.jsonl`, [
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(1), message: { role: "user", content: "run build" } },
      { type: "message", id: "m2", parentId: "m1", timestamp: at(4), message: { role: "assistant", content: [], stopReason: "error", errorMessage: "rate limit exceeded" } },
    ]);
    const pane = paneOf({ kind: "omp", cwd, session: { id: sessionId, workstream: workstream(sessionId), cwd } });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "error", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes.ABC, { session: sessionId, pid: PID, k: "error", text: "rate limit exceeded", at: START + 4000 });
  });

  test("shows nothing when session.id is absent and multiple OMP sessions exist in cwd", async () => {
    writeOmp("2026-12-06T12-00-00_aaa.jsonl", [
      { type: "session", version: 3, id: "aaa", timestamp: at(0), cwd },
      { type: "message", id: "u1", parentId: null, timestamp: at(1), message: { role: "user", content: "pane A" } },
    ]);
    writeOmp("2026-12-06T12-00-05_bbb.jsonl", [
      { type: "session", version: 3, id: "bbb", timestamp: at(5), cwd },
      { type: "message", id: "u1", parentId: null, timestamp: at(6), message: { role: "user", content: "pane B" } },
    ]);
    const pane = paneOf({ kind: "omp", cwd, session: null });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "working", counters: [1, 1], pane }]);
    assert.deepEqual(written().panes, {});
  });

  test("reads OMP transcript directly via pane.entry.transcript under a profile directory", async () => {
    const profileFolder = join(home, ".omp", "profiles", "work", "agent", "sessions", "--work-api--");
    mkdirSync(profileFolder, { recursive: true });
    const file = join(profileFolder, `${sessionId}.jsonl`);
    writeFileSync(file, lines([
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(1), message: { role: "user", content: "audit perf" } },
      { type: "message", id: "m2", parentId: "m1", timestamp: at(6), message: { role: "assistant", content: [{ type: "text", text: "Cut latency by 40%." }], stopReason: "stop" } },
    ]));
    const pane = paneOf({
      kind: "omp",
      cwd,
      session: { id: sessionId, workstream: workstream(sessionId), cwd },
      entry: { transcript: file },
    });
    await summaries().refresh(BOOT, [{ surface: "ABC", status: "unknown", counters: [0, 0], pane }]);
    assert.deepEqual(written().panes.ABC, { session: sessionId, pid: PID, k: "said", text: "Cut latency by 40%.", at: START + 6000 });
  });

  test("shows OMP prompt when status is unknown, updates on programAt, and shows ask when blocked via OSC 7501", async () => {
    const writer = summaries();
    writeOmp(`${sessionId}.jsonl`, [
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(1), message: { role: "user", content: "first prompt" } },
    ]);
    const pane = paneOf({ kind: "omp", cwd, session: { id: sessionId, workstream: workstream(sessionId), cwd }, programAt: START + 1000 });
    await writer.refresh(BOOT, [{ surface: "ABC", status: "unknown", counters: [0, 0], pane }]);
    assert.deepEqual(written().panes.ABC, { session: sessionId, pid: PID, k: "prompt", text: "first prompt", at: START + 1000 });

    // Assistant asks a question and signals OSC 7501 blocked (no cmux notice).
    writeOmp(`${sessionId}.jsonl`, [
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(1), message: { role: "user", content: "first prompt" } },
      {
        type: "message",
        id: "m2",
        parentId: "m1",
        timestamp: at(4),
        message: {
          role: "assistant",
          content: [{ type: "toolCall", id: "tc-1", name: "ask", arguments: { questions: [{ question: "Deploy to staging?" }] } }],
          stopReason: "toolUse",
        },
      },
    ]);
    const blockedPane = paneOf({ kind: "omp", cwd, session: { id: sessionId, workstream: workstream(sessionId), cwd }, programState: "blocked", programAt: START + 4000 });
    await writer.refresh(BOOT, [{ surface: "ABC", status: "blocked", counters: [0, 0], pane: blockedPane }]);
    assert.deepEqual(written().panes.ABC, { session: sessionId, pid: PID, k: "ask", text: "Deploy to staging?", at: START + 4000 });
  });

  test("re-checks an initially empty OMP session after OMP_RECHECK_MS once the first turn lands", async () => {
    const writer = summaries();
    const pane = paneOf({ kind: "omp", cwd, session: { id: sessionId, workstream: workstream(sessionId), cwd } });
    // Session file exists with header only (no turns yet).
    writeOmp(`${sessionId}.jsonl`, [{ type: "session", version: 3, id: sessionId, timestamp: at(0), cwd }]);
    for (let i = 0; i < 5; i += 1) {
      clock += 2000;
      await writer.refresh(BOOT, [{ surface: "ABC", status: "unknown", counters: [0, 0], pane }]);
    }
    assert.deepEqual(written().panes, {});

    // Turn 1 arrives later without a cmux counter bump.
    writeOmp(`${sessionId}.jsonl`, [
      { type: "session", version: 3, id: sessionId, timestamp: at(0), cwd },
      { type: "message", id: "m1", parentId: null, timestamp: at(20), message: { role: "user", content: "hello omp" } },
      { type: "message", id: "m2", parentId: "m1", timestamp: at(25), message: { role: "assistant", content: [{ type: "text", text: "Ready to help." }], stopReason: "stop" } },
    ]);
    clock += 11_000;
    await writer.refresh(BOOT, [{ surface: "ABC", status: "unknown", counters: [0, 0], pane }]);
    assert.equal(written().panes.ABC?.text, "Ready to help.");
  });
});
