// What a notification says beyond the Agent's status, and the limits that keep it
// inside one push.

import { suite, test } from "node:test";
import assert from "node:assert/strict";
import { createDecipheriv, randomBytes } from "node:crypto";

import { fitDetail, fitLine } from "../src/notification-detail.js";
import { forDisplay } from "../src/display-text.js";
import { encryptNotificationEnvelope } from "../src/notification-envelope.js";

const graphemes = (text) => [...new Intl.Segmenter("en", { granularity: "grapheme" }).segment(text)].length;
const bytes = (text) => Buffer.byteLength(text, "utf8");
const FAMILY = "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}";

function opened(envelope, key) {
  const wire = JSON.parse(envelope);
  const nonce = Buffer.from(wire.n, "base64url");
  const sealed = Buffer.from(wire.ct, "base64url");
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAAD(Buffer.from("HERDR-NOTIFY:1", "utf8"));
  decipher.setAuthTag(sealed.subarray(sealed.length - 16));
  return JSON.parse(Buffer.concat([decipher.update(sealed.subarray(0, sealed.length - 16)), decipher.final()]));
}

suite("notification detail", () => {
  test("keeps a detail within its limits as it is, in the wire's order", () => {
    const detail = fitDetail({ opts: ["Postgres", "SQLite"], text: "Which store?", head: "Database", k: "question" });
    assert.equal(
      JSON.stringify(detail),
      '{"k":"question","head":"Database","text":"Which store?","opts":["Postgres","SQLite"]}',
    );
  });

  test("keeps only the members that say something", () => {
    assert.deepEqual(fitDetail({ k: "done", head: "  ", text: "", opts: ["", " "], extra: 1 }), { k: "done" });
  });

  for (const [name, value] of [
    ["no detail", null],
    ["an unknown kind", { k: "gossip", text: "x" }],
    ["a detail that is no object", "question"],
  ]) {
    test(`is nothing for ${name}`, () => {
      assert.equal(fitDetail(value), null);
    });
  }

  test("drops members of the wrong type", () => {
    assert.deepEqual(fitDetail({ k: "plan", head: 4, text: ["a"], opts: "a" }), { k: "plan" });
  });

  test("strips controls, bidi marks and invisible characters, keeping what joins emoji and Persian", () => {
    const detail = fitDetail({
      k: "permission",
      head: "Ba\u202Esh\u0007\nnow",
      text: `rm\u200B -rf\u2066\r\nnext\u2028last\tend \u{1F469}\u200D\u{1F4BB} می\u200Cشود\uFEFF`,
    });
    assert.equal(detail.head, "Bash now");
    assert.equal(detail.text, "rm -rf\nnext\nlast end \u{1F469}\u200D\u{1F4BB} می\u200Cشود");
  });

  test("removes half a surrogate pair", () => {
    assert.equal(fitDetail({ k: "done", text: "ok\uD800!" }).text.isWellFormed?.() ?? true, true);
  });

  test("cuts each member on a grapheme boundary and marks the cut", () => {
    const detail = fitDetail({
      k: "question",
      head: "h".repeat(300),
      text: FAMILY.repeat(100),
      opts: ["o".repeat(200), "b", "c", "d", "e"],
    });
    assert.equal(graphemes(detail.head), 100);
    assert.ok(detail.head.endsWith("…"));
    assert.ok(bytes(detail.text) <= 700);
    assert.equal(detail.text, `${FAMILY.repeat(graphemes(detail.text) - 1)}…`);
    assert.equal(detail.opts.length, 4);
    assert.equal(graphemes(detail.opts[0]), 60);
  });

  test("holds a grapheme longer than the limit to the byte limit", () => {
    const zalgo = `a${"\u0301".repeat(2000)}`;
    const detail = fitDetail({ k: "done", head: zalgo, text: zalgo, opts: [zalgo] });
    assert.ok(bytes(detail.head ?? "") <= 400);
    assert.ok(bytes(detail.text ?? "") <= 700);
    assert.ok(bytes(detail.opts?.[0] ?? "") <= 240);
  });

  test("gives up text before anything else to stay under 1500 bytes", () => {
    const wide = (count) => "\u{1F600}".repeat(count);
    const detail = fitDetail({ k: "question", head: wide(100), text: "t".repeat(700), opts: Array(4).fill(wide(60)) });
    assert.ok(bytes(JSON.stringify(detail)) <= 1500);
    assert.ok(detail.text.length < 200 && detail.text.endsWith("…"), detail.text);
    assert.deepEqual([graphemes(detail.head), detail.opts.length, graphemes(detail.opts[3])], [100, 4, 60]);
  });

  test("counts what JSON escaping adds", () => {
    const detail = fitDetail({ k: "permission", text: '"\\\n'.repeat(400), opts: Array(4).fill('"'.repeat(60)) });
    assert.ok(bytes(JSON.stringify(detail)) <= 1500);
  });

  test("reads no more options than it takes to find four", () => {
    const many = ["", "a", "b", "c", "d", "e"];
    let read = 0;
    const options = new Proxy(Array(100_000).fill("x".repeat(8000)), {
      get(target, key) {
        if (/^\d+$/.test(String(key))) {
          read += 1;
          return many[key] ?? target[key];
        }
        return Reflect.get(target, key);
      },
    });
    assert.deepEqual(fitDetail({ k: "question", opts: options }).opts, ["a", "b", "c", "d"]);
    assert.ok(read <= 5, `read ${read} options`);
  });

  test("gives up on options after many that say nothing", () => {
    const began = Date.now();
    assert.deepEqual(fitDetail({ k: "question", opts: Array(1_000_000).fill(" ") }), { k: "question" });
    assert.ok(Date.now() - began < 200, `${Date.now() - began} ms`);
  });

  test("returns promptly for a very long text", () => {
    const began = Date.now();
    fitDetail({ k: "done", text: "word ".repeat(400_000) });
    assert.ok(Date.now() - began < 200, `${Date.now() - began} ms`);
  });
});

suite("a notification envelope with a detail", () => {
  const key = randomBytes(32);

  test("carries the detail after the title, fitted", () => {
    const envelope = encryptNotificationEnvelope(
      { paneId: "p", agentKind: "claude", status: "blocked", timestamp: 1, title: "Claude", detail: { k: "plan", text: "a\u202Eb" } },
      key,
    );
    assert.deepEqual(Object.entries(opened(envelope, key)).slice(-2), [
      ["title", "Claude"],
      ["detail", { k: "plan", text: "ab" }],
    ]);
  });

  test("leaves an unusable detail out rather than failing", () => {
    const envelope = encryptNotificationEnvelope(
      { paneId: "p", agentKind: "claude", status: "blocked", timestamp: 1, detail: { k: "nonsense" } },
      key,
    );
    assert.equal("detail" in opened(envelope, key), false);
  });

  test("fits one push at its very largest", () => {
    const wide = "\u{1F600}".repeat(3000);
    const envelope = encryptNotificationEnvelope(
      {
        paneId: "00000000-0000-4000-8000-000000000000",
        agentKind: "claude",
        status: "blocked",
        timestamp: 4_102_444_800,
        project: forDisplay(wide),
        title: forDisplay(wide),
        detail: { k: "permission", head: '"'.repeat(500), text: '"'.repeat(3000), opts: Array(9).fill(wide) },
      },
      key,
    );
    const push = JSON.stringify({
      aps: { alert: { title: "Kevin", body: "Agent update" }, sound: "default", "mutable-content": 1 },
      envelope,
    });
    assert.ok(Buffer.byteLength(push) < 4096, `${Buffer.byteLength(push)} bytes`);
  });
});

suite("a one-line summary", () => {
  test("is one line with controls and bidi marks stripped", () => {
    assert.equal(fitLine("first\n\nsecond\u202E \u0007third\u200B"), "first second third");
  });

  test("holds 240 graphemes and 700 bytes, marking a cut", () => {
    const long = fitLine("a".repeat(1000));
    assert.equal(graphemes(long), 240);
    assert.ok(long.endsWith("…"));
    const wide = fitLine("界".repeat(1000));
    assert.ok(bytes(wide) <= 700);
    assert.ok(wide.endsWith("…"));
  });

  test("is empty for what is not text", () => {
    assert.equal(fitLine(undefined), "");
    assert.equal(fitLine({}), "");
  });
});
