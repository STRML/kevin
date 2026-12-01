// The Helper's own report of whether this Mac can send to Apple (ADR 0069). The
// app reads `apns-state.json` to show "Add an Apple push key on this Mac"
// instead of notifications on. It holds the version and one word: no key
// content, path or id.

import { afterEach, beforeEach, mock, suite, test } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { readApnsConfig } from "../src/delivery/apns-config.js";
import { apnsStateOf, keepApnsState } from "../src/delivery/apns-state.js";
import { KEY_ID, TEAM_ID, TOPIC, writeApnsConfig } from "./support/fake-apns.js";

const STATE_FILE = "apns-state.json";

let directory;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "apns-state-"));
  chmodSync(directory, 0o700);
});

afterEach(() => {
  mock.timers.reset();
  rmSync(directory, { recursive: true, force: true });
});

const reported = () => JSON.parse(readFileSync(join(directory, STATE_FILE), "utf8"));

suite("the state of this Mac's push key", () => {
  test("without apns.json it is missing", () => {
    assert.equal(apnsStateOf(readApnsConfig(directory)), "missing");
  });

  test("with apns.json naming a key file that is not there it is unreadable", () => {
    writeApnsConfig(directory, undefined, { fields: { key_path: join(directory, "AuthKey_GONE.p8") } });
    assert.equal(apnsStateOf(readApnsConfig(directory)), "unreadable");
  });

  test("with a usable file and key it is ready", () => {
    writeApnsConfig(directory, undefined);
    assert.equal(apnsStateOf(readApnsConfig(directory)), "ready");
  });

  for (const [what, setup] of [
    ["a config open to other users", () => writeApnsConfig(directory, undefined, { mode: 0o644 })],
    ["a key open to other users", () => writeApnsConfig(directory, undefined, { keyMode: 0o644 })],
    ["a config that is not JSON", () => writeFileSync(join(directory, "apns.json"), "{", { mode: 0o600 })],
    ["a config missing a field", () => writeApnsConfig(directory, undefined, { fields: { team_id: "" } })],
    ["a directory where the config belongs", () => mkdirSync(join(directory, "apns.json"), { mode: 0o700 })],
    ["a key file that holds no key", () => {
      const { keyPath } = writeApnsConfig(directory, undefined);
      writeFileSync(keyPath, "not a key", { mode: 0o600 });
    }],
  ]) {
    test(`${what} is unreadable`, () => {
      setup();
      assert.equal(apnsStateOf(readApnsConfig(directory)), "unreadable");
    });
  }
});

suite("the state file", () => {
  test("is written at once with one word and nothing else of the key", () => {
    const { keyPath } = writeApnsConfig(directory, undefined);
    const stop = keepApnsState({ directory, everyMs: 60_000 });
    try {
      assert.deepEqual(reported(), { v: 1, apns: "ready" });
      const text = readFileSync(join(directory, STATE_FILE), "utf8");
      for (const secret of [keyPath, KEY_ID, TEAM_ID, TOPIC]) assert.equal(text.includes(secret), false);
      assert.equal(statSync(join(directory, STATE_FILE)).mode & 0o777, 0o600);
    } finally {
      stop();
    }
  });

  test("says missing before a key is added and ready after, without a restart", () => {
    mock.timers.enable({ apis: ["setInterval"] });
    const stop = keepApnsState({ directory, everyMs: 30_000 });
    try {
      assert.equal(reported().apns, "missing");

      writeApnsConfig(directory, undefined);
      mock.timers.tick(30_000);
      assert.equal(reported().apns, "ready");

      chmodSync(join(directory, "apns.json"), 0o644);
      mock.timers.tick(30_000);
      assert.equal(reported().apns, "unreadable");
    } finally {
      stop();
    }
  });

  test("logs a change once and a steady state not at all", () => {
    mock.timers.enable({ apis: ["setInterval"] });
    const lines = [];
    const stop = keepApnsState({ directory, everyMs: 30_000, log: (line) => lines.push(line) });
    try {
      mock.timers.tick(90_000);
      assert.deepEqual(lines, ["APNs key: missing"]);
      writeApnsConfig(directory, undefined);
      mock.timers.tick(30_000);
      assert.deepEqual(lines, ["APNs key: missing", "APNs key: ready"]);
    } finally {
      stop();
    }
  });

  test("is not rewritten while the state holds, and comes back if it is deleted", () => {
    mock.timers.enable({ apis: ["setInterval"] });
    const stop = keepApnsState({ directory, everyMs: 30_000 });
    try {
      const path = join(directory, STATE_FILE);
      const { ino } = statSync(path);
      mock.timers.tick(60_000);
      assert.equal(statSync(path).ino, ino);

      rmSync(path);
      mock.timers.tick(30_000);
      assert.deepEqual(reported(), { v: 1, apns: "missing" });
    } finally {
      stop();
    }
  });

  test("stops looking once stopped", () => {
    mock.timers.enable({ apis: ["setInterval"] });
    keepApnsState({ directory, everyMs: 30_000 })();
    writeApnsConfig(directory, undefined);
    mock.timers.tick(60_000);
    assert.equal(reported().apns, "missing");
  });

  test("a directory that cannot be written is logged, never thrown", () => {
    const lines = [];
    const stop = keepApnsState({ directory: join(directory, "absent"), everyMs: 30_000, log: (line) => lines.push(line) });
    stop();
    assert.match(lines.join("\n"), /apns-state\.json/);
  });
});
