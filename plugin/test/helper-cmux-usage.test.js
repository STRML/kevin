// Usage on a cmux Host: the record the app's query reads, kept with no core and
// no Notification Registration.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";

import { cmuxUsage } from "../helper/usage/cmux.js";
import { readUsageRuntime, writeUsageRuntime } from "../helper/shared/usage/runtime-record.js";

const HELPER = fileURLToPath(new URL("../helper", import.meta.url));
const GONE_NODE = "/gone/bin/node";

let directory;
let folder;
let agents;
let reads;
let logs;
let isCmuxHere;
let usage;

const seeder = {
  listed: async () => [...agents.keys()],
  read: async (surfaces) => new Map(surfaces.map((surface) => [surface, agents.get(surface)])),
};
const runtime = () => readUsageRuntime(folder);
const askForUsage = () => mkdirSync(folder, { recursive: true });

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "hh-cmux-usage-"));
  folder = join(directory, "sessions", "default");
  agents = new Map();
  reads = [];
  logs = [];
  isCmuxHere = true;
});

afterEach(async () => {
  await usage?.stop();
  usage = null;
  rmSync(directory, { recursive: true, force: true });
});

function startUsage(options = {}) {
  usage = cmuxUsage({
    directory,
    log: (line) => logs.push(line),
    hasCmux: () => isCmuxHere,
    seeder,
    readEnvironment: async (pid) => {
      reads.push(pid);
      return [...agents.values()].find((agent) => agent.pid === pid)?.env ?? null;
    },
    pollMs: 5,
    agentPollMs: 5,
    ...options,
  });
}

const addAgent = (pid, env, kind = "claude") => agents.set(`S${pid}`, { kind, pid, env });

async function waitFor(condition, what, limitMs = 4000) {
  const deadline = Date.now() + limitMs;
  while (!condition()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}`);
    await sleep(5);
  }
}

suite("cmux Usage", () => {
  test("serves from the Helper's own environment while no Agent runs", async () => {
    askForUsage();
    startUsage();
    await waitFor(runtime, "the record");
    assert.equal(runtime().node, process.execPath);
    assert.equal(runtime().env.HOME, process.env.HOME);
    assert.equal(runtime().stateDir, join(directory, "state"));
  });

  test("takes an Agent's environment once one runs, then stops looking", async () => {
    askForUsage();
    startUsage();
    await waitFor(runtime, "the first record");
    addAgent(41, { HOME: "/Users/kim", PATH: "/work/bin", HTTPS_PROXY: "http://proxy" });
    await waitFor(() => runtime().env.PATH === "/work/bin", "the Agent's environment");
    assert.equal(runtime().env.HTTPS_PROXY, "http://proxy");
    const seen = reads.length;
    await sleep(40);
    assert.equal(reads.length, seen);
  });

  test("writes nothing until the app asks for Usage", async () => {
    addAgent(41, { HOME: "/Users/kim", PATH: "/work/bin" });
    startUsage();
    await sleep(40);
    assert.equal(existsSync(folder), false);
    askForUsage();
    await waitFor(() => runtime()?.env.PATH === "/work/bin", "the record");
  });

  test("writes nothing on a Mac without cmux", async () => {
    isCmuxHere = false;
    askForUsage();
    startUsage();
    await sleep(40);
    assert.equal(runtime(), null);
  });

  test("moves the last record to this Helper's Node.js and keeps its environment", async () => {
    writeUsageRuntime(
      { HOME: "/Users/kim", PATH: "/work/bin", CLAUDE_CONFIG_DIR: "/Users/kim/.claude-work" },
      { configDir: folder, stateDir: join(directory, "state"), node: GONE_NODE, herdr: null },
    );
    assert.equal(runtime().node, GONE_NODE);
    startUsage();
    await waitFor(() => runtime()?.node === process.execPath, "the new Node.js");
    assert.equal(runtime().env.CLAUDE_CONFIG_DIR, "/Users/kim/.claude-work");
  });

  test("takes nothing from an Agent that says whose the Default Account is", async () => {
    askForUsage();
    addAgent(41, {
      HOME: "/Users/second",
      USER: "second",
      PATH: "/work/bin",
      CLAUDE_CONFIG_DIR: "/Users/kim/.claude-second",
      CODEX_HOME: "/Users/kim/.codex-second",
      XDG_CONFIG_HOME: "/Users/kim/.config-second",
    });
    startUsage();
    const names = ["HOME", "USER", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME"];
    const before = names.map((name) => runtime().env[name]);
    await waitFor(() => runtime().env.PATH === "/work/bin", "the Agent's environment");
    assert.deepEqual(names.map((name) => runtime().env[name]), before);
    assert.equal(runtime().env.HOME, process.env.HOME);
  });

  test("brings a last record's programs up to date and keeps its Accounts", async () => {
    const bin = join(directory, "bin");
    mkdirSync(bin);
    writeFileSync(join(bin, "codex"), "#!/bin/sh\n");
    chmodSync(join(bin, "codex"), 0o755);
    const old = { HOME: "/Users/kim", PATH: "/gone/node-22/bin", CLAUDE_CONFIG_DIR: "/Users/kim/.claude-core", HTTPS_PROXY: "http://gone" };
    writeUsageRuntime(old, { configDir: folder, stateDir: join(directory, "state"), node: GONE_NODE, herdr: null });
    addAgent(41, { HOME: "/Users/kim", PATH: bin });
    startUsage();
    await waitFor(() => runtime().env.PATH === bin, "the Agent's PATH");
    assert.equal(runtime().codex, join(bin, "codex"));
    assert.equal(runtime().env.HTTPS_PROXY, null);
    assert.equal(runtime().env.HOME, "/Users/kim");
    assert.equal(runtime().env.CLAUDE_CONFIG_DIR, "/Users/kim/.claude-core");
  });

  test("still looks for an Agent after a restart", async () => {
    askForUsage();
    startUsage();
    await waitFor(runtime, "the record");
    await usage.stop();
    addAgent(41, { HOME: "/Users/kim", PATH: "/work/bin" });
    startUsage();
    await waitFor(() => runtime().env.PATH === "/work/bin", "the Agent's environment");
  });

  test("does not record cmux's wrapper for one surface as the program", async () => {
    const shims = join(directory, "cmux-cli-shims", "SURFACE");
    const bin = join(directory, "bin");
    for (const path of [shims, bin]) {
      mkdirSync(path, { recursive: true });
      writeFileSync(join(path, "claude"), "#!/bin/sh\n");
      chmodSync(join(path, "claude"), 0o755);
    }
    askForUsage();
    addAgent(41, { HOME: "/Users/kim", PATH: `${shims}:${bin}` });
    startUsage();
    await waitFor(() => runtime()?.env.PATH === bin, "the PATH");
    assert.equal(runtime().claude, join(bin, "claude"));
  });

  test("does not write over a core that connects during a look", async () => {
    askForUsage();
    addAgent(41, { HOME: "/Users/kim", PATH: "/work/bin" });
    let release;
    const held = new Promise((resolve) => { release = resolve; });
    let isReading = false;
    startUsage({ readEnvironment: async () => { isReading = true; await held; return agents.get("S41").env; } });
    await waitFor(() => isReading, "the read");
    writeUsageRuntime(
      { HOME: "/Users/kim", PATH: "/core/bin" },
      { configDir: folder, stateDir: join(directory, "state"), node: process.execPath, herdr: null },
    );
    release();
    await sleep(40);
    assert.equal(runtime().env.PATH, "/core/bin");
  });

  test("goes on after a failed look and says so once", async () => {
    askForUsage();
    let fails = true;
    startUsage({ seeder: { ...seeder, listed: async () => { if (fails) throw new Error("no table"); return seeder.listed(); } } });
    await waitFor(() => logs.some((line) => line.includes("no table")), "the complaint");
    await sleep(40);
    assert.equal(logs.filter((line) => line.includes("no table")).length, 1);
    fails = false;
    addAgent(41, { HOME: "/Users/kim", PATH: "/work/bin" });
    await waitFor(() => runtime()?.env.PATH === "/work/bin", "the Agent's environment");
  });

  test("is kept by the Helper's process", { skip: process.platform !== "darwin" }, async () => {
    const home = join(directory, "home");
    const socket = join(home, "cmux.sock");
    mkdirSync(home);
    writeFileSync(socket, "");
    cpSync(HELPER, join(directory, "app"), { recursive: true });
    askForUsage();
    const child = spawn(process.execPath, [join(directory, "app", "main.js")], {
      stdio: "ignore",
      env: { HOME: home, PATH: "/usr/bin:/bin", CMUX_SOCKET_PATH: socket },
    });
    const exited = new Promise((resolve) => child.once("exit", resolve));
    try {
      await waitFor(runtime, "the record", 10_000);
      assert.equal(runtime().env.HOME, home);
    } finally {
      child.kill("SIGTERM");
      await exited;
    }
  });
});
