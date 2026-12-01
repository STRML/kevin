// The Helper's real process, from a bare copy of its files as a Host holds them,
// with `hc` and `herdr-core` on its PATH as tripwires: it never runs them, so it
// never brings back a core the user stopped (ADR 0033).

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join, sep } from "node:path";
import { fileURLToPath } from "node:url";

import { notificationKeyId } from "../src/notification-envelope.js";
import { FakeCore, exchange, waitFor } from "./support/fake-core.js";
import { startFakeApns, writeApnsConfig } from "./support/fake-apns.js";

const HELPER = fileURLToPath(new URL("../helper", import.meta.url));
const STATUS = exchange("server-status").result;
// Node's own start can take a moment on a busy machine.
const PATIENCE_MS = 15_000;

let root;
let home;
let tripwire;
let child;
let stdout;
const cores = [];

beforeEach(() => {
  root = mkdtempSync("/tmp/hh-");
  home = join(root, "home");
  tripwire = join(root, "tripwire");
  stdout = "";
  const bin = join(root, "bin");
  mkdirSync(bin);
  mkdirSync(home);
  for (const name of ["hc", "herdr-core", "herdr"]) {
    const path = join(bin, name);
    writeFileSync(path, `#!/bin/sh\necho "${name} $*" >> "${tripwire}"\n`);
    chmodSync(path, 0o755);
  }
});

afterEach(async () => {
  child?.kill("SIGKILL");
  child = undefined;
  while (cores.length > 0) await cores.pop().stop().catch(() => {});
  rmSync(root, { recursive: true, force: true });
});

const working = {
  address: "t1", state: "live", pid: 7, argv: ["/bin/zsh"], cwd: "/work/app", turn: 0, reported: true,
  foreground: { pid: 8, name: "claude", argv: ["claude"], cwd: "/work/app" },
  status: { state: "working", app: "claude-code" },
};

function block(fake) {
  const data = { status: { state: "blocked", app: "claude-code" }, records: {}, reported: true };
  fake.last.sendEvents(`${JSON.stringify({ jsonrpc: "2.0", method: "event", params: { seq: 2, type: "status", terminal: "t1", data } })}\n`);
}

/** Preloaded into the Helper: prints every TCP connection it opens, by `net`, `tls`, `http2` or `fetch`. */
const recordConnections = `data:text/javascript,${encodeURIComponent(`
  import net from "node:net";
  const connect = net.Socket.prototype.connect;
  net.Socket.prototype.connect = function (...args) {
    const options = Array.isArray(args[0]) ? args[0][0] : args[0];
    if (!(options?.path ?? (typeof options === "string" ? options : null))) {
      process.stdout.write("network connection to " + JSON.stringify(options?.host ?? options) + "\\n");
    }
    return connect.apply(this, args);
  };
`)}`;

function startHelper(sessions, { devices = sessions.map((session) => ({ session })), config = null, apns = null, preload = null } = {}) {
  const directory = join(root, "helper");
  cpSync(HELPER, join(directory, "app"), { recursive: true });
  if (apns !== null) writeApnsConfig(directory, apns);
  writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices }));
  if (config !== null) writeFileSync(join(directory, "notify.json"), JSON.stringify(config));
  const helper = spawn(process.execPath, [...(preload === null ? [] : ["--import", preload]), join(directory, "app", "main.js")], {
    env: { HOME: home, XDG_RUNTIME_DIR: join(root, "r"), PATH: join(root, "bin") },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child = helper;
  // A killed test's Helper can still deliver output after the next test
  // starts, so only the current Helper's output counts.
  const keep = (chunk) => {
    if (child === helper) stdout += chunk;
  };
  helper.stdout.on("data", keep);
  helper.stderr.on("data", keep);
}

const socketFor = (session) => join(root, "r", "herdr-core", `${session}.sock`);

async function core(session, options) {
  const fake = await FakeCore.start(socketFor(session), options);
  cores.push(fake);
  return fake;
}

function filesUnder(path) {
  return existsSync(path)
    ? readdirSync(path, { recursive: true }).map((entry) => join(path, entry).split(sep).join("/"))
    : [];
}

suite("the Helper's process", () => {
  test("sends a core's Blocked to APNs, from a bare copy of its files", async () => {
    const apns = await startFakeApns();
    try {
      const key = Buffer.alloc(32, 7);
      startHelper(["work"], {
        devices: [{ token: "a".repeat(64), key: key.toString("base64url"), env: "sandbox", session: "work", notify: { blocked: true, done: true } }],
        config: { debounce_ms: 10, retry_delay_ms: 1 },
        apns,
      });
      const fake = await core("work", { snapshot: { seq: 1, channel: exchange("events-subscribe").result.channel, terminals: [working] } });
      await waitFor(() => stdout.includes("connected to core pid"), "the connection", PATIENCE_MS);

      block(fake);
      await waitFor(() => apns.requests.length > 0, "the notification", PATIENCE_MS);

      assert.equal(apns.requests[0].path, `/3/device/${"a".repeat(64)}`);
      assert.equal(JSON.parse(apns.requests[0].body.envelope).kid, notificationKeyId(key));
      assert.equal(existsSync(tripwire), false);
    } finally {
      await apns.close();
    }
  });

  test("sends a core's Live Activity update to APNs, from a bare copy of its files", async () => {
    const apns = await startFakeApns();
    try {
      const token = "c0".repeat(32);
      const key = Buffer.alloc(32, 7);
      startHelper(["work"], {
        devices: [{
          token: "a".repeat(64), key: key.toString("base64url"), env: "sandbox", session: "work",
          notify: { blocked: true, done: true }, live_activity: { token },
        }],
        config: { debounce_ms: 10, activity_debounce_ms: 10, retry_delay_ms: 1 },
        apns,
      });
      const failed = { ...working, status: { state: "error", app: "claude-code" } };
      await core("work", { snapshot: { seq: 1, channel: exchange("events-subscribe").result.channel, terminals: [failed] } });
      const received = () => apns.requests.map((request) => request.body);
      await waitFor(() => received().some((body) => body.token === token), "the update", PATIENCE_MS);

      const update = received().find((body) => body.token === token);
      assert.equal(update.kind, "liveactivity");
      assert.deepEqual(update.counts, { working: 0, blocked: 1, done: 0 });
      assert.equal(JSON.parse(update.envelope).kid, notificationKeyId(key));
      assert.equal(existsSync(tripwire), false);
    } finally {
      await apns.close();
    }
  });

  for (const [name, config] of [
    ["a fresh Host", null],
    ["a Host that stored a relay URL", { relay_url: "https://heeler-apns.bybee.dev" }],
  ]) {
    test(`opens no network connection without apns.json on ${name}`, async () => {
      const token = "c0".repeat(32);
      startHelper(["work"], {
        devices: [{
          token: "a".repeat(64), key: Buffer.alloc(32, 7).toString("base64url"), env: "sandbox", session: "work",
          notify: { blocked: true, done: true }, live_activity: { token },
        }],
        config,
        preload: recordConnections,
      });
      const fake = await core("work", { snapshot: { seq: 1, channel: exchange("events-subscribe").result.channel, terminals: [working] } });
      await waitFor(() => stdout.includes("connected to core pid"), "the connection", PATIENCE_MS);

      block(fake);
      // Past the default notification debounce, which a fresh Host runs with.
      await new Promise((done) => setTimeout(done, 6500));

      assert.match(stdout, /no apns\.json/);
      assert.equal(stdout.includes("network connection"), false, stdout);
    });
  }

  test("waits with no core, then connects and follows a restart, running no program", async () => {
    startHelper(["work"]);
    await waitFor(() => stdout.includes("waiting for a core"), "the waiting line", PATIENCE_MS);
    assert.match(stdout, /^Heeler Host Helper \S+ started\n/);
    assert.match(stdout, new RegExp(`core session "work": waiting for a core at ${socketFor("work")}`));
    // Nothing started a core: no socket, no core state, in its environment's places.
    assert.equal(existsSync(socketFor("work")), false);
    assert.deepEqual(filesUnder(home), []);

    const first = await core("work");
    await waitFor(() => stdout.includes(`connected to core pid ${STATUS.pid}`), "the connection", PATIENCE_MS);
    assert.deepEqual(first.last.methods, ["hello", "server.status", "events.subscribe"]);
    assert.equal(first.connections.length, 1);

    await first.stop();
    cores.pop();
    const second = await core("work", { status: { ...STATUS, pid: 4242 } });
    await waitFor(() => stdout.includes("connected to core pid 4242"), "the reconnection", PATIENCE_MS);
    assert.deepEqual(second.last.methods, ["hello", "server.status", "events.subscribe"]);

    assert.equal(existsSync(tripwire), false, existsSync(tripwire) ? readFileSync(tripwire, "utf8") : "");
    assert.equal(child.exitCode, null);

    const exit = new Promise((done) => child.on("exit", (code, signal) => done({ code, signal })));
    child.kill("SIGTERM");
    assert.deepEqual(await exit, { code: 0, signal: null });
  });

  test("records the core's named variables for Usage, at the pid server.status reported", async () => {
    const process_ = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
      env: { HOME: home, CLAUDE_CONFIG_DIR: "/core/claude", ANTHROPIC_API_KEY: "outside-the-list" },
      stdio: "ignore",
    });
    try {
      await core("work", { status: { ...STATUS, pid: process_.pid } });
      startHelper(["work"]);
      const path = join(root, "helper", "sessions", "work", "runtime.json");
      await waitFor(() => existsSync(path), "the record", PATIENCE_MS);
      const text = readFileSync(path, "utf8");
      assert.equal(JSON.parse(text).env.CLAUDE_CONFIG_DIR, "/core/claude");
      assert.equal(text.includes("outside-the-list"), false);
      assert.equal(existsSync(tripwire), false, existsSync(tripwire) ? readFileSync(tripwire, "utf8") : "");
    } finally {
      process_.kill("SIGKILL");
    }
  });

  test("connects only to the sessions its registrations name", async () => {
    const work = await core("work");
    const other = await core("other");
    startHelper(["work"]);
    await waitFor(() => stdout.includes("connected to core pid"), "the connection", PATIENCE_MS);
    assert.equal(work.connections.length, 1);
    assert.equal(other.connections.length, 0);
  });
});
