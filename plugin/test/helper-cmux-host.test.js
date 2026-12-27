// What the cmux watcher reads from the Mac. `ps` and `ioreg` are stood in for,
// with output in the shape macOS writes.

import { suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { followRegisteredSessions } from "../helper/core/follower.js";
import { parseProcessStarts, processInspector, processStarts, processSurface, userActivityReader } from "../helper/cmux/host.js";
import { PaneBook } from "../helper/cmux/panes.js";
import { CmuxTurnState } from "../helper/cmux/turn-state.js";
import { openRequests, resolveCmuxSocket } from "../helper/cmux/socket.js";
import { FakeCmux } from "./support/fake-cmux.js";
import { noticeClass, noticesBySurface, paneSignal } from "../helper/cmux/signals.js";

const SHELL = "  300     1 ttys004 -fish";
const SETTINGS = `--settings {"hooks":{"Stop":[{"command":"test -p /tmp/x && cmux hooks claude stop"}]}}`;

const inspect = (rows, environment = {}) =>
  processInspector({
    ps: async () => `${rows.join("\n")}\n`,
    readEnvironment: async () => environment,
  })(400);

suite("cmux process verdicts", () => {
  const interactive = [
    ["Claude Code started by cmux's wrapper", `claude ${SETTINGS} --resume abc`],
    ["Claude Code that renamed its process", "claude"],
    ["Codex with a profile", "/opt/homebrew/bin/codex -p work"],
    ["Codex run by node", "node /opt/homebrew/bin/codex"],
    ["OMP", "bun /Users/someone/.bun/bin/omp"],
    ["Antigravity", "/usr/local/bin/agy"],
    ["a prompt after the end of options", "claude -- explain the -p flag"],
    ["a prompt that mentions -p", "claude debug why mkdir -p failed"],
    ["an option value that mentions -p", "claude --append-system-prompt never use -p"],
  ];
  for (const [name, command] of interactive) {
    test(`counts ${name} as the user's Agent`, async () => {
      const verdict = await inspect([SHELL, `  400   300 ttys004 ${command}`]);
      assert.equal(verdict.interactive, true);
    });
  }

  const oneShot = [
    ["claude -p", "claude -p summarise"],
    ["claude --print behind the wrapper's settings", `claude ${SETTINGS} --print hello`],
    ["codex exec", "node /opt/homebrew/bin/codex exec --json do-it"],
    ["omp -p", "bun /Users/someone/.bun/bin/omp -p go"],
    ["agy --prompt", "agy --prompt go"],
    ["--print with its value attached", "claude --print=summarise"],
    ["--prompt with its value attached", "agy --prompt=go"],
    ["-p after an option and its value", "claude --model opus -p summarise"],
    ["-p after an unmatched brace", "claude --append-system-prompt use{ -p summarise"],
    ["codex exec after options", "codex --full-auto -m gpt exec do-it"],
  ];
  for (const [name, command] of oneShot) {
    test(`counts ${name} as a worker`, async () => {
      const verdict = await inspect([SHELL, `  400   300 ttys004 ${command}`]);
      assert.equal(verdict.interactive, false);
    });
  }

  test("counts an Agent with no terminal as a worker", async () => {
    const verdict = await inspect([SHELL, "  400   300 ??      claude"]);
    assert.equal(verdict.interactive, false);
  });

  test("counts an Agent another Agent started as a worker", async () => {
    const verdict = await inspect([
      SHELL,
      "  350   300 ttys004 claude",
      "  360   350 ttys004 /bin/bash -c run",
      "  400   360 ttys004 codex",
    ]);
    assert.equal(verdict.interactive, false);
  });

  test("counts a launcher and the program of the same name it runs as one Agent", async () => {
    const verdict = await inspect([
      SHELL,
      "  350   300 ttys004 node /opt/homebrew/bin/codex",
      "  400   350 ttys004 /opt/homebrew/lib/codex/bin/codex",
    ]);
    assert.equal(verdict.interactive, true);
  });

  test("counts codex exec behind its launcher as a worker", async () => {
    const verdict = await inspect([
      SHELL,
      "  350   300 ttys004 node /opt/homebrew/bin/codex exec go",
      "  400   350 ttys004 /opt/homebrew/lib/codex/bin/codex exec go",
    ]);
    assert.equal(verdict.interactive, false);
  });

  test("judges the Agent behind the shell that ran its hook", async () => {
    const worker = await inspect([SHELL, "  350   300 ttys004 agy --prompt go", "  400   350 ttys004 sh -c cmux hooks"]);
    const user = await inspect([SHELL, "  350   300 ttys004 agy", "  400   350 ttys004 /bin/sh -c cmux hooks"]);
    assert.deepEqual([worker.interactive, user.interactive], [false, true]);
  });

  test("counts an Agent its own kind started directly as a worker", async () => {
    const verdict = await inspect([SHELL, "  350   300 ttys004 claude", "  400   350 ttys004 claude"]);
    assert.equal(verdict.interactive, false);
  });

  test("sees an Agent behind a runtime's own options", async () => {
    const verdict = await inspect([
      SHELL,
      "  350   300 ttys004 node --no-warnings /opt/lib/claude.js",
      "  360   350 ttys004 /bin/bash -c run",
      "  400   360 ttys004 codex",
    ]);
    assert.equal(verdict.interactive, false);
  });

  test("reads the environment of the Agent behind a hook's shell, and names its process", async () => {
    const asked = [];
    const verdict = await processInspector({
      ps: async () => `${SHELL}\n  350   300 ttys004 agy\n  400   350 ttys004 sh -c cmux hooks\n`,
      readEnvironment: async (pid) => {
        asked.push(pid);
        return pid === 350 ? { HC_SCOPE: "s" } : {};
      },
    })(400);
    assert.deepEqual([asked, verdict.pid, verdict.core], [[350], 350, true]);
  });

  test("reads the process table once for events older than it", async () => {
    let reads = 0;
    let clock = 1000;
    const inspector = processInspector({
      ps: async () => {
        reads += 1;
        return `${SHELL}\n  400   300 ttys004 claude\n`;
      },
      readEnvironment: async () => ({}),
      now: () => clock,
    });
    for (let pid = 500; pid < 520; pid += 1) assert.equal(await inspector(pid, 900), null);
    assert.equal(reads, 1);
    clock = 3000;
    await inspector(400, 2000);
    assert.equal(reads, 2);
  });

  test("counts a subagent cmux manages as a worker", async () => {
    const verdict = await inspect([SHELL, "  400   300 ttys004 claude"], { CMUX_AGENT_MANAGED_SUBAGENT: "1" });
    assert.equal(verdict.interactive, false);
  });

  for (const name of ["HC_TERMINAL_ID", "HC_SCOPE"]) {
    test(`marks a process with ${name} as herdr-core's`, async () => {
      const verdict = await inspect([SHELL, "  400   300 ttys004 claude"], { [name]: "t1" });
      assert.equal(verdict.core, true);
    });
  }

  test("leaves a process whose environment cannot be read to herdr-core", async () => {
    const unreadable = processInspector({
      ps: async () => `${SHELL}\n  400   300 ttys004 claude\n`,
      readEnvironment: async () => null,
    });
    const verdict = await unreadable(400);
    assert.deepEqual([verdict.core, verdict.unreadable], [true, true]);
  });

  test("reads empty herdr-core variables as not herdr-core's", async () => {
    const verdict = await inspect([SHELL, "  400   300 ttys004 claude"], { HC_TERMINAL_ID: "", HC_SCOPE: "" });
    assert.deepEqual([verdict.core, verdict.unreadable], [false, false]);
  });

  test("names the tmux socket a process runs under", async () => {
    const verdict = await inspect([SHELL, "  400   300 ttys004 claude"], { TMUX: "/private/tmp/tmux-501/work,123,0" });
    assert.equal(verdict.tmux, "work");
  });

  test("is null for a process that is gone", async () => {
    assert.equal(await inspect([SHELL]), null);
  });

  test("rejects when ps fails, which judges nothing", async () => {
    const failing = processInspector({ ps: async () => Promise.reject(new Error("no ps")) });
    await assert.rejects(failing(400));
  });
});

suite("cmux user activity", () => {
  const read = ({ locked = false, idleNs = 1_000_000_000 } = {}) =>
    userActivityReader({
      ioreg: async (args) =>
        args.includes("Root")
          ? `  "IOConsoleLocked" = No\n  "IOConsoleUsers" = ({"kCGSSessionOnConsoleKey"=Yes${locked ? ',"CGSSessionScreenIsLocked"=Yes' : ""}})\n`
          : idleNs === null
            ? "+-o IOHIDSystem\n"
            : `    | |   "HIDIdleTime" = ${idleNs}\n`,
    })();

  test("is active with recent input and an unlocked screen", async () => {
    assert.equal(await read(), true);
  });

  test("is away once idle for two minutes", async () => {
    assert.equal(await read({ idleNs: 121_000_000_000 }), false);
  });

  test("is away with the screen locked", async () => {
    assert.equal(await read({ locked: true }), false);
  });

  test("is away when idle time cannot be read, so a push is sent", async () => {
    assert.equal(await read({ idleNs: null }), false);
    assert.equal(await userActivityReader({ ioreg: async () => Promise.reject(new Error("no")) })(), false);
  });
});

suite("cmux wire words", () => {
  const cases = [
    ["Permission", "permission"],
    ["Error", "error"],
    ["Completed", "completed"],
    ["Completed in api", "completed"],
    ["Waiting", "waiting"],
    ["Needs input", "waiting"],
    ["Attention", null],
    ["", null],
    [null, null],
  ];
  for (const [subtitle, expected] of cases) {
    test(`reads the subtitle ${JSON.stringify(subtitle)} as ${expected}`, () => {
      assert.equal(noticeClass(subtitle), expected);
    });
  }

  test("classifies OMP Turn complete, waiting for input body as completed instead of waiting", () => {
    assert.equal(noticeClass("", "Turn complete, waiting for input"), "completed");
    assert.equal(noticeClass(null, "Turn complete, waiting for input"), "completed");
    assert.equal(noticeClass("", "Task complete, waiting for input"), "completed");
  });

  const sidebar = (args) =>
    paneSignal({ name: "sidebar.metadata.updated", occurred_at: "2026-12-01T00:00:00.500Z", payload: { command: "set_status", args } });

  test("reads a running sidebar status as weak activity with its process", () => {
    assert.deepEqual(sidebar("claude_code Running --icon=bolt.fill --panel=abc --pid=42 --work=running"), {
      surface: "ABC",
      kind: "claude",
      pid: 42,
      activity: "weak",
      lastingProcess: true,
      at: Date.parse("2026-12-01T00:00:00.500Z"),
    });
  });

  test("reads Needs input as no activity", () => {
    assert.equal(sidebar("claude_code Needs input --icon=bell.fill --panel=abc").activity, null);
  });

  test("trusts only Claude Code's hook process id to outlive the hook", () => {
    const hook = (source) =>
      paneSignal({
        name: "agent.hook.UserPromptSubmit",
        occurred_at: "2026-12-01T00:00:00Z",
        payload: { _source: source, _ppid: 42, surface_id: "abc", hook_event_name: "UserPromptSubmit" },
      });
    const lasting = ["claude", "codex", "omp", "antigravity"].map((source) => hook(source).lastingProcess);
    assert.deepEqual(lasting, [true, false, false, false]);
  });

  test("ignores a status of something that is no Agent", () => {
    assert.equal(sidebar("build Running --panel=abc"), null);
  });

  test("ignores a hook's completed phase", () => {
    assert.equal(
      paneSignal({
        name: "agent.hook.UserPromptSubmit",
        occurred_at: "2026-12-01T00:00:00Z",
        payload: { _source: "claude", surface_id: "abc", phase: "completed", hook_event_name: "UserPromptSubmit" },
      }),
      null,
    );
  });

  test("keeps the newest notice it understands over a newer one it does not", () => {
    const entry = (id, subtitle, created_at) => ({ id, surface_id: "abc", subtitle, created_at, is_read: false });
    const notices = noticesBySurface([
      entry("other", "Build complete", "2026-12-01T00:00:02Z"),
      entry("asks", "Permission", "2026-12-01T00:00:01Z"),
    ]);
    assert.equal(notices.get("ABC").id, "asks");
    assert.equal(noticesBySurface([entry("other", "Build", "2026-12-01T00:00:02Z")]).get("ABC").id, "other");
  });

  test("keeps the newest notice of each surface", () => {
    const entry = (id, created_at) => ({ id, surface_id: "abc", subtitle: "Completed", created_at, is_read: false });
    const notices = noticesBySurface([entry("new", "2026-12-01T00:00:02Z"), entry("old", "2026-12-01T00:00:01Z")]);
    assert.equal(notices.get("ABC").id, "new");
  });
});

suite("cmux turn order", () => {
  test("counts a Completed written to the second as after work in that second", () => {
    const turns = new CmuxTurnState();
    const second = Date.parse("2026-12-01T00:00:10Z");
    turns.noteSample({
      strongAt: second + 200,
      weakAt: second + 500,
      notice: { id: "n", class: "completed", createdAt: second, read: false },
    });
    assert.equal(turns.agentStatus, "idle");
    assert.equal(turns.isDoneFor(), true);
  });

  test("ignores Claude idle_prompt reminders after settling idle or /compact", () => {
    const turns = new CmuxTurnState();
    const t0 = Date.parse("2026-12-10T01:00:00Z");
    // /compact fires UserPromptSubmit then SessionStart (recorded as stopAt).
    turns.noteSample({
      kind: "claude",
      strongAt: t0,
      stopAt: t0 + 1_000,
      notice: null,
    });
    assert.equal(turns.agentStatus, "idle");
    // 60s later Claude emits an idle_prompt Waiting reminder with no permission/question request.
    turns.noteSample({
      kind: "claude",
      strongAt: t0,
      stopAt: t0 + 1_000,
      requestAt: 0,
      notice: {
        id: "n-idle",
        class: "waiting",
        createdAt: t0 + 60_000,
        read: false,
        body: "Claude is waiting for your input",
      },
    });
    assert.equal(turns.agentStatus, "idle");
    // Compaction summary echo under "Needs input" is also ignored when no real request occurred.
    turns.noteSample({
      kind: "claude",
      strongAt: t0,
      stopAt: t0 + 1_000,
      requestAt: 0,
      notice: {
        id: "n-compact",
        class: "waiting",
        createdAt: t0 + 61_000,
        read: false,
        body: "Waiting on: This session is being continued from a previous conversation that ran out of context.",
      },
    });
    assert.equal(turns.agentStatus, "idle");
  });

  test("does not treat redacted agent.hook.Notification as a request, and suppresses idle_prompt even with stale requestAt", () => {
    const surface = "2977E6D7-1A6F-4078-B069-4038C3D1ABB4";
    const redacted = paneSignal({
      name: "agent.hook.Notification",
      occurred_at: "2026-12-15T20:24:26.515Z",
      surface_id: surface,
      payload: {
        _source: "claude",
        _ppid: 54267,
        hook_event_name: "Notification",
        extra_fields: null,
        redacted_fields: ["extra_fields"],
        phase: "received",
        surface_id: surface,
      },
    });
    assert.equal(redacted.activity, null);

    const explicitPermission = paneSignal({
      name: "agent.hook.Notification",
      occurred_at: "2026-12-15T20:24:26.515Z",
      surface_id: surface,
      payload: {
        _source: "claude",
        _ppid: 54267,
        hook_event_name: "Notification",
        notification_type: "permission_prompt",
        phase: "received",
        surface_id: surface,
      },
    });
    assert.equal(explicitPermission.activity, "request");

    // Even if requestAt was bumped, explicit idle reminder body never enters blocked.
    const turns = new CmuxTurnState();
    const t0 = Date.parse("2026-12-15T20:23:25Z");
    turns.noteSample({ kind: "claude", notice: { id: "done-1", class: "completed", createdAt: t0, read: false } });
    turns.noteSample({
      kind: "claude",
      strongAt: t0 - 30_000,
      stopAt: t0,
      requestAt: t0 + 60_500,
      notice: {
        id: "idle-1",
        class: "waiting",
        createdAt: t0 + 60_000,
        read: false,
        body: "Claude is waiting for your input",
      },
    });
    assert.equal(turns.agentStatus, "idle");

    // Restored stuck blocked state heals to idle when current notice is idle_prompt and pane settled idle.
    const stuck = CmuxTurnState.restore({
      phase: "blocked",
      since: t0 + 60_000,
      turn: 7,
      seen: 6,
      episode: 17,
      announced: "blocked:17",
      noticeId: "idle-1",
      asked: t0 + 60_515,
    });
    stuck.noteSample({
      kind: "claude",
      strongAt: t0 - 30_000,
      weakAt: t0 - 10_000,
      stopAt: t0,
      programState: "done",
      programAt: t0 + 500,
      entry: { lifecycle: "idle", hookEvent: "Stop", updatedAt: t0 },
      requestAt: t0 + 60_515,
      notice: {
        id: "idle-1",
        class: "waiting",
        createdAt: t0 + 60_000,
        read: false,
        body: "Claude is waiting for your input",
      },
    });
    assert.equal(stuck.agentStatus, "idle");
    assert.equal(CmuxTurnState.restore(stuck.toJSON()).isSettledIdle, true);

    // Fresh turn state after restart ignores a Needs input idle reminder carrying the last reply when Stop is newer than work.
    const fresh = new CmuxTurnState();
    fresh.noteSample({
      kind: "claude",
      strongAt: t0 - 30_000,
      weakAt: t0 - 10_000,
      stopAt: t0,
      entry: { lifecycle: "idle", hookEvent: "Stop", updatedAt: t0 },
      requestAt: t0 - 60_000,
      notice: {
        id: "needs-input-echo",
        class: "waiting",
        createdAt: t0 + 60_000,
        read: false,
        body: "move-agy-session is installed and works.",
      },
    });
    assert.equal(fresh.agentStatus, "idle");
  });
});

suite("cmux episodes", () => {
  const notice = (id, kind, createdAt) => ({ id, class: kind, createdAt, read: false });

  test("counts a Completed long after the last as another turn, work seen or not", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice: notice("a", "completed", 1_000_500) });
    turns.noteSample({ notice: notice("b", "completed", 1_005_500) });
    assert.equal(turns.turn, 1);
    turns.noteSample({ notice: notice("c", "completed", 1_300_500) });
    assert.equal(turns.turn, 2);
  });

  test("blocks on a question asked after a finished turn, work seen or not", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice: notice("a", "completed", 1_000_500) });
    turns.noteSample({ notice: notice("b", "waiting", 1_060_500) });
    assert.equal(turns.agentStatus, "idle");
    turns.noteSample({ notice: notice("c", "waiting", 1_300_500), requestAt: 1_300_400 });
    assert.equal(turns.agentStatus, "blocked");
  });

  test("leaves a notice older than a later prompt alone, though work had begun before both", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ strongAt: 5_000 });
    turns.noteSample({ strongAt: 20_400 });
    turns.noteSample({ strongAt: 20_400, notice: notice("a", "permission", 20_100) });
    assert.equal(turns.agentStatus, "working");
  });

  test("counts a Completed seen before the prompt it answers was reported", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice: notice("a", "completed", 1_000_500) });
    turns.noteSample({ notice: notice("b", "completed", 1_020_500) });
    assert.equal(turns.turn, 1);
    turns.noteSample({ strongAt: 1_010_500, notice: notice("b", "completed", 1_020_500) });
    assert.deepEqual([turns.turn, turns.agentStatus], [2, "idle"]);
    turns.noteSample({ strongAt: 1_010_500, notice: notice("b", "completed", 1_020_500) });
    assert.equal(turns.turn, 2);
  });

  test("needs new work before another notice counts as another prompt", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice: notice("a", "permission", 29_500) });
    turns.noteSample({ weakAt: 30_200, requestAt: 30_100, notice: notice("a", "permission", 29_500) });
    turns.noteSample({ weakAt: 30_200, requestAt: 30_100, notice: notice("b", "permission", 30_000) });
    const episode = turns.episode;
    turns.noteSample({ weakAt: 30_200, requestAt: 30_900, notice: notice("c", "permission", 30_950) });
    assert.equal(turns.episode, episode);
  });

  test("opens the new episode when its question is reported after its notice", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice: notice("a", "permission", 10_500) });
    turns.noteSample({ weakAt: 20_500, notice: notice("a", "permission", 10_500) });
    turns.noteSample({ weakAt: 20_500, notice: notice("b", "permission", 30_500) });
    assert.equal(turns.episode, 1);
    turns.noteSample({ weakAt: 20_500, requestAt: 30_600, notice: notice("b", "permission", 30_500) });
    assert.equal(turns.episode, 2);
  });

  test("does not call a notice written to the second old when the look began within that second", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ since: 10_850, notice: notice("a", "completed", 10_000) });
    assert.equal(turns.isDoneFor(), true);
  });
});

suite("cmux notice of a pane not yet judged", () => {
  const notice = { id: "n", class: "completed", createdAt: 10_000, read: false };

  test("is still there once the pane can be judged", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice, excluded: true, unsure: true });
    turns.noteSample({ notice });
    assert.equal(turns.isDoneFor(), true);
  });

  test("is used up on a pane judged to be a worker's", () => {
    const turns = new CmuxTurnState();
    turns.noteSample({ notice, excluded: true });
    turns.noteSample({ notice });
    assert.equal(turns.isDoneFor(), false);
  });
});

suite("cmux process verdict memory", () => {
  const signal = { surface: "ABC", kind: "claude", pid: 700, lastingProcess: true, activity: null, at: 1 };

  test("looks at a process id again after a minute, since the system reuses them", async () => {
    const directory = mkdtempSync(join(tmpdir(), "hh-cmux-book-"));
    let clock = 0;
    let interactive = false;
    const book = new PaneBook({
      path: join(directory, "panes.json"),
      inspectProcess: async () => ({ interactive, core: false, tmux: null }),
      isCoveredElsewhere: () => false,
      now: () => clock,
    });
    await book.note(signal);
    interactive = true;
    clock = 59_000;
    await book.note(signal);
    assert.equal(book.paneFor("ABC").excluded, true);
    clock = 61_000;
    await book.note(signal);
    assert.equal(book.paneFor("ABC").excluded, false);
    rmSync(directory, { recursive: true, force: true });
  });

  const book = (inspectProcess, now) => {
    const directory = mkdtempSync(join(tmpdir(), "hh-cmux-book-"));
    return new PaneBook({ path: join(directory, "panes.json"), inspectProcess, isCoveredElsewhere: () => false, now });
  };
  const readable = { interactive: true, core: false, unreadable: false, tmux: null };
  const unreadable = { interactive: true, core: true, unreadable: true, tmux: null };

  test("keeps an earlier verdict when a later read of the environment fails", async () => {
    let clock = 0;
    let verdict = readable;
    const panes = book(async () => verdict, () => clock);
    await panes.note(signal);
    verdict = unreadable;
    clock = 61_000;
    await panes.note(signal);
    assert.equal(panes.paneFor("ABC").excluded, false);
  });

  test("looks again at once at a process whose environment could not be read", async () => {
    let verdict = unreadable;
    const panes = book(async () => verdict, () => 0);
    await panes.note(signal);
    assert.deepEqual([panes.paneFor("ABC").excluded, panes.paneFor("ABC").unsure], [true, true]);
    verdict = readable;
    await panes.note(signal);
    assert.deepEqual([panes.paneFor("ABC").excluded, panes.paneFor("ABC").unsure], [false, false]);
  });

  test("remembers the Agent's own process rather than its hook's shell", async () => {
    const asked = [];
    const panes = book(async (pid) => {
      asked.push(pid);
      return pid === 800 ? { ...readable, interactive: false, pid: 800 } : { ...readable, pid: 350 };
    }, () => 0);
    await panes.note(signal);
    await panes.note({ ...signal, pid: 800 });
    assert.equal(panes.paneFor("ABC").pid, 350);
    assert.equal(asked.at(-1), 350);
  });

  test("looks once at a passing hook process that is already gone", async () => {
    let looks = 0;
    const panes = book(async () => {
      looks += 1;
      return null;
    }, () => 0);
    for (let event = 0; event < 20; event += 1) await panes.note({ ...signal, kind: "agy", lastingProcess: false });
    assert.equal(looks, 1);
  });

  test("judges nothing from a process gone before this cmux was first watched", async () => {
    const panes = book(async () => null, () => 50_000);
    panes.enter("boot");
    await panes.note({ ...signal, at: 40_000 });
    assert.equal(panes.paneFor("ABC").excluded, false);
    await panes.note({ ...signal, pid: 701, at: 60_000 });
    assert.equal(panes.paneFor("ABC").excluded, true);
    assert.equal(panes.since, 50_000);
  });

  test("lifts an earlier Agent's exclusion when another kind reports from a passing process", async () => {
    let verdict = { ...readable, interactive: false };
    const panes = book(async () => verdict, () => 0);
    await panes.note(signal);
    verdict = null;
    await panes.note({ ...signal, kind: "agy", pid: 900, lastingProcess: false });
    assert.equal(panes.paneFor("ABC").excluded, false);
  });

  test("keeps what it saw of a process that has since exited", async () => {
    const directory = mkdtempSync(join(tmpdir(), "hh-cmux-book-"));
    let clock = 0;
    let running = true;
    const book = new PaneBook({
      path: join(directory, "panes.json"),
      inspectProcess: async () => (running ? { interactive: true, core: false, tmux: null } : null),
      isCoveredElsewhere: () => false,
      now: () => clock,
    });
    await book.note(signal);
    running = false;
    clock = 61_000;
    await book.note(signal);
    assert.equal(book.paneFor("ABC").excluded, false);
    rmSync(directory, { recursive: true, force: true });
  });
});

suite("a request cmux may be slow to answer", () => {
  test("gives up alone, leaving the connection to the others", async () => {
    const cmux = new FakeCmux();
    await cmux.start();
    cmux.slow.set("feed.list", 150);
    const requests = openRequests(cmux.connect);
    await assert.rejects(requests.request("feed.list", {}, { giveUpMs: 30 }), /did not answer feed.list/);
    assert.equal(requests.isClosed, false);
    assert.ok(await requests.request("window.list"));
    requests.close();
    await cmux.stop();
  });
});

suite("cmux socket path", () => {
  test("takes CMUX_SOCKET_PATH over the default", () => {
    assert.equal(resolveCmuxSocket({ CMUX_SOCKET_PATH: "/x.sock" }, "/home/a"), "/x.sock");
    assert.equal(resolveCmuxSocket({}, "/home/a"), "/home/a/.local/state/cmux/cmux.sock");
  });
});

suite("a cmux registration", () => {
  test("starts no core follower", async () => {
    const directory = mkdtempSync(join(tmpdir(), "hh-cmux-core-"));
    const logs = [];
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [{ session: "cmux" }] }));
    const follower = followRegisteredSessions({ directory, log: (line) => logs.push(line), pollMs: 10 });
    await new Promise((done) => setTimeout(done, 60));
    await follower.stop();
    rmSync(directory, { recursive: true, force: true });
    assert.deepEqual(logs.filter((line) => line.includes('"cmux"')), []);
  });
});

suite("when processes began, and whether they hold their terminal", () => {
  const listing = "  4242  4242  4242 Tue Dec  1 17:47:47 2026\n    77    70    90 Mon Nov  2 08:05:09 2026\n   310   310    -1 Mon Nov  2 08:05:09 2026\n";

  test("reads each process's start in whole seconds, and whether its group is its terminal's foreground", () => {
    const starts = parseProcessStarts(listing);
    assert.deepEqual(starts.get(4242), { start: Date.parse("2026-12-01T17:47:47") / 1000, isForeground: true });
    assert.deepEqual(starts.get(77), { start: Date.parse("2026-11-02T08:05:09") / 1000, isForeground: false });
    assert.equal(starts.get(310).isForeground, false);
  });

  test("leaves out a line that is not a pid, its groups and a start", () => {
    assert.equal(parseProcessStarts("garbage\n  12 not a date\n  12 3 4 not a date\n").size, 0);
  });

  test("asks ps for only the pids it is given, once", async () => {
    const asked = [];
    const starts = await processStarts({ ps: async (args) => (asked.push(args), listing) })([4242, 77, 1, 0, -3, 2.5]);
    assert.deepEqual(asked, [["-o", "pid=,pgid=,tpgid=,lstart=", "-p", "4242,77"]]);
    assert.equal(starts.size, 3);
  });

  test("asks nothing for no pids", async () => {
    let calls = 0;
    await processStarts({ ps: async () => (calls += 1, "") })([]);
    assert.equal(calls, 0);
  });

  test("takes ps's failure to find any process as none alive, and any other failure as a failure", async () => {
    const none = Object.assign(new Error("exit 1"), { code: 1, stdout: "" });
    assert.equal((await processStarts({ ps: async () => Promise.reject(none) })([4242])).size, 0);
    await assert.rejects(processStarts({ ps: async () => Promise.reject(new Error("timed out")) })([4242]));
  });
});

suite("which surface a process was started in", () => {
  const surface = "0BB6A771-1111-4222-8333-444455556666";

  test("is the upper-cased CMUX_SURFACE_ID of its environment", async () => {
    const of = processSurface({
      readEnvironment: async (pid, names) => (
        assert.deepEqual(names, ["CMUX_SURFACE_ID", "CMUX_TUI_TERMINAL_ID"]),
        { CMUX_SURFACE_ID: surface.toLowerCase() }
      ),
    });
    assert.equal(await of(4242), surface);
  });

  test("maps CMUX_TUI_TERMINAL_ID to a deterministic UUIDv5 on cmux-next", async () => {
    const of = processSurface({
      readEnvironment: async (pid, names) => (
        assert.deepEqual(names, ["CMUX_SURFACE_ID", "CMUX_TUI_TERMINAL_ID"]),
        { CMUX_TUI_TERMINAL_ID: "term_abc123" }
      ),
    });
    const first = await of(4242);
    const second = await of(4242);
    assert.match(first, /^[0-9A-F]{8}-[0-9A-F]{4}-5[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}$/);
    assert.equal(first, second);
  });

  test("is null for a process that does not carry one, or whose environment cannot be read", async () => {
    assert.equal(await processSurface({ readEnvironment: async () => ({}) })(4242), null);
    assert.equal(await processSurface({ readEnvironment: async () => null })(4242), null);
    assert.equal(await processSurface({ readEnvironment: async () => Promise.reject(new Error("no")) })(4242), null);
  });
});
