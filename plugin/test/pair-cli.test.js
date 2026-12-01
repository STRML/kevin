// `kevin-pair` is Kevin's own pairing command (ADR 0057): run from the checkout
// or a symlink, state under kevin/, text that names Kevin. Every run here gets
// a temporary HOME, so nothing reads or writes the real ~/.ssh.

import { suite, test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const ENTRY = fileURLToPath(new URL("../src/pair-cli.js", import.meta.url));

let home;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "kevin-pair-home-"));
});

afterEach(() => {
  rmSync(home, { recursive: true, force: true });
});

function run(args, { env = {}, entry = ENTRY } = {}) {
  const base = { PATH: process.env.PATH, HOME: home, ...env };
  return spawnSync(process.execPath, [entry, ...args], { env: base, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
}

suite("kevin-pair", () => {
  test("help names Kevin and kevin-pair, and no stock name or npx line", () => {
    const result = run(["--help"]);
    assert.equal(result.status, 0);
    assert.match(result.stdout, /^Usage: kevin-pair /);
    assert.match(result.stdout, /Kevin app/);
    assert.doesNotMatch(result.stdout, /heeler|npx|npm/i);
  });

  test("a symlink named kevin-pair starts the command", () => {
    const link = join(home, "kevin-pair");
    symlinkSync(ENTRY, link);
    const result = run(["--help"], { entry: link });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /^Usage: kevin-pair /);
  });

  test("a bad option fails under the kevin-pair name", () => {
    const result = run(["--port", "70000"]);
    assert.equal(result.status, 2);
    assert.match(result.stderr, /^kevin-pair: --port "70000" is not a port from 1 to 65535/);
    assert.doesNotMatch(result.stderr, /heeler/i);
  });

  test("without a terminal it keeps state under kevin/pairing and writes no ssh files", () => {
    const result = run([]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /^kevin-pair shows a QR code, so it needs a terminal to run in\./);
    assert.ok(existsSync(join(home, ".local", "state", "kevin", "pairing")));
    assert.ok(!existsSync(join(home, ".local", "state", "heeler")));
    assert.ok(!existsSync(join(home, ".ssh")));
  });

  test("an absolute XDG_STATE_HOME moves the state directory", () => {
    const state = join(home, "xdg");
    const result = run([], { env: { XDG_STATE_HOME: state } });
    assert.equal(result.status, 1);
    assert.ok(existsSync(join(state, "kevin", "pairing")));
    assert.ok(!existsSync(join(home, ".local")));
  });

  test("a relative XDG_STATE_HOME counts as unset", () => {
    const result = run([], { env: { XDG_STATE_HOME: "relative/state" } });
    assert.equal(result.status, 1);
    assert.ok(existsSync(join(home, ".local", "state", "kevin", "pairing")));
  });
});
