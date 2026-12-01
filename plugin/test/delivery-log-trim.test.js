// The Helper's log stays bounded while a service holds it open (ADR 0069).

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { keepLogBounded, trimLog } from "../src/delivery/log-trim.js";

const LIMITS = { maxBytes: 1000, keepBytes: 200 };
let directory;
let log;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "log-trim-"));
  log = join(directory, "helper.log");
});

afterEach(() => rmSync(directory, { recursive: true, force: true }));

const lines = (count) => Array.from({ length: count }, (_, i) => `line ${String(i).padStart(4, "0")}\n`).join("");

suite("helper.log", () => {
  test("under the limit it is left as it is", () => {
    writeFileSync(log, lines(50));
    trimLog(log, LIMITS);
    assert.equal(readFileSync(log, "utf8"), lines(50));
  });

  test("over the limit it keeps its newest whole lines", () => {
    writeFileSync(log, lines(500));
    trimLog(log, LIMITS);
    const kept = readFileSync(log, "utf8");
    assert.ok(kept.length <= LIMITS.keepBytes);
    assert.ok(lines(500).endsWith(kept));
    assert.match(kept, /^line \d{4}\n/);
    assert.ok(kept.endsWith("line 0499\n"));
  });

  test("an absent log is no error and is not created", () => {
    assert.doesNotThrow(() => trimLog(log, LIMITS));
    assert.throws(() => statSync(log), { code: "ENOENT" });
  });

  test("a process appending to it, as under launchd, carries on without a hole", () => {
    writeFileSync(log, lines(500));
    const module = new URL("../src/delivery/log-trim.js", import.meta.url).href;
    const script = `
      import { trimLog } from ${JSON.stringify(module)};
      process.stdout.write("before\\n");
      trimLog(${JSON.stringify(log)}, ${JSON.stringify(LIMITS)});
      process.stdout.write("after\\n");
    `;
    const fd = openSync(log, "a");
    try {
      execFileSync(process.execPath, ["--input-type=module", "-e", script], { stdio: ["ignore", fd, "inherit"] });
    } finally {
      closeSync(fd);
    }
    const text = readFileSync(log, "utf8");
    assert.equal(text.includes("\0"), false);
    assert.ok(text.endsWith("before\nafter\n"), text);
    assert.ok(text.length <= LIMITS.keepBytes + "after\n".length);
  });

  test("is trimmed at once and again as it grows", async () => {
    writeFileSync(log, lines(500));
    const stop = keepLogBounded(directory, { ...LIMITS, everyMs: 5 });
    try {
      assert.ok(statSync(log).size <= LIMITS.keepBytes);
      writeFileSync(log, lines(500));
      await new Promise((done) => setTimeout(done, 40));
      assert.ok(statSync(log).size <= LIMITS.keepBytes);
    } finally {
      stop();
    }
  });
});
