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

const file = () => join(directory, "cmux", "summaries.json");

beforeEach(async () => {
  directory = mkdtempSync(join(tmpdir(), "hh-summary-follow-"));
  home = mkdtempSync(join(tmpdir(), "hh-summary-follow-home-"));
  headless = new Set();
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
    inspectProcess: async (pid) => ({ interactive: !headless.has(pid), core: false, tmux: null }),
    userActive: async () => false,
    sendAlert: async () => ({ ok: true }),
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
