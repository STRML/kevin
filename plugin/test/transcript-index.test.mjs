import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import {
  appendFileSync,
  cpSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import http from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { performance } from "node:perf_hooks";
import { DatabaseSync } from "node:sqlite";
import { suite, test } from "node:test";
import { fileURLToPath } from "node:url";
import { gunzipSync } from "node:zlib";

import { startTranscriptIndexServer } from "../helper/transcript-index/index.js";

const HELPER_DIR = fileURLToPath(new URL("../helper", import.meta.url));

function makeTempDir(prefix = "kevin-index-test-") {
  // Keep path short so <dir>/transcript-index.sock stays well below macOS 104-byte sun_path limit.
  return mkdtempSync(join("/tmp", prefix));
}

function httpGet({ socketPath, port, path, headers = {} }) {
  return new Promise((resolve, reject) => {
    const opts = socketPath
      ? { socketPath, path, method: "GET", headers }
      : { host: "127.0.0.1", port, path, method: "GET", headers };
    const req = http.request(opts, (res) => {
      const chunks = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => {
        const rawBody = Buffer.concat(chunks);
        const encoding = res.headers["content-encoding"];
        const body = encoding === "gzip" ? gunzipSync(rawBody) : rawBody;
        resolve({
          status: res.statusCode,
          headers: res.headers,
          rawBytes: rawBody.length,
          body,
          json() {
            return JSON.parse(body.toString("utf8"));
          },
        });
      });
    });
    req.on("error", reject);
    req.end();
  });
}

function claudeUserLine(text, ts = "2026-12-03T06:00:00Z", uuid = "u-1") {
  return JSON.stringify({
    type: "user",
    uuid,
    parentUuid: null,
    timestamp: ts,
    message: { role: "user", content: text },
  });
}

function claudeAssistantToolLine({ text = "Working...", toolName = "Bash", input = { command: "ls" }, ts = "2026-12-03T06:00:01Z", uuid = "a-1" }) {
  return JSON.stringify({
    type: "assistant",
    uuid,
    parentUuid: "u-1",
    timestamp: ts,
    message: {
      role: "assistant",
      content: [
        { type: "text", text },
        { type: "tool_use", id: "toolu_1", name: toolName, input },
      ],
    },
  });
}

function claudeImageLine(base64Payload, ts = "2026-12-03T06:00:02Z", uuid = "u-img") {
  return JSON.stringify({
    type: "user",
    uuid,
    parentUuid: "a-1",
    timestamp: ts,
    message: {
      role: "user",
      content: [
        { type: "text", text: "See screenshot" },
        {
          type: "image",
          source: { type: "base64", media_type: "image/png", data: base64Payload },
        },
      ],
    },
  });
}

function agyStepLine({ stepIndex, type, status = "DONE", content = "", toolCalls = [], createdAt = "2026-12-03T06:01:00Z" }) {
  const obj = {
    step_index: stepIndex,
    source: type === "USER_INPUT" ? "USER_EXPLICIT" : "MODEL",
    type,
    status,
    created_at: createdAt,
    content,
  };
  if (toolCalls.length > 0) obj.tool_calls = toolCalls;
  return JSON.stringify(obj);
}

suite("transcript-index HTTP + SQLite WAL server", () => {
  test("health, Unix socket 0600 + stale unlink, and loopback TCP", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const sockPath = join(helperDir, "transcript-index.sock");
    writeFileSync(sockPath, "stale-socket-placeholder");

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const bound = await srv.ready;
      assert.equal(bound.socketPath, sockPath);
      assert.ok(bound.port > 0);
      assert.equal(statSync(sockPath).mode & 0o777, 0o600);

      const resUnix = await httpGet({ socketPath: sockPath, path: "/v1/health" });
      assert.equal(resUnix.status, 200);
      assert.deepEqual(resUnix.json(), { ok: true, version: 1, pid: process.pid });

      const resTcp = await httpGet({ port: bound.port, path: "/v1/health" });
      assert.equal(resTcp.status, 200);
      assert.deepEqual(resTcp.json(), { ok: true, version: 1, pid: process.pid });
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("compact row stripping, SQLite WAL schema, incremental append, pagination, and blob hydration", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "session.jsonl");
    const hugeOutput = "X".repeat(12_000);
    const fakeBase64 = "A".repeat(32_000);

    const initialLines = [
      claudeUserLine("Hello Claude", "2026-12-03T06:00:00Z", "u-0"),
      claudeAssistantToolLine({
        text: "Running build",
        toolName: "Write",
        input: { file_path: "/tmp/out.txt", content: hugeOutput },
        ts: "2026-12-03T06:00:01Z",
        uuid: "a-1",
      }),
      claudeImageLine(fakeBase64, "2026-12-03T06:00:02Z", "u-2"),
      agyStepLine({
        stepIndex: 0,
        type: "USER_INPUT",
        content: "<USER_REQUEST>\nCheck logs\n</USER_REQUEST>",
        createdAt: "2026-12-03T06:00:03Z",
      }),
      agyStepLine({
        stepIndex: 1,
        type: "GENERIC",
        content: `Created At: 2026-12-03\n${"Y".repeat(8000)}`,
        createdAt: "2026-12-03T06:00:04Z",
      }),
    ];
    writeFileSync(transcriptPath, `${initialLines.join("\n")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;

      // 1. /v1/tail
      const tailRes = await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=3`,
      });
      assert.equal(tailRes.status, 200);
      const tail = tailRes.json();
      assert.equal(tail.totalRows, 5);
      assert.equal(tail.nextSeq, 5);
      assert.equal(tail.rows.length, 3);
      assert.deepEqual(
        tail.rows.map((r) => r.seq),
        [2, 3, 4],
      );

      // Verify image stripped + blob ref points to exact JSONL line.
      const imgRow = tail.rows[0];
      assert.equal(imgRow.images.length, 1);
      assert.equal(imgRow.images[0].blob.offset, imgRow.byteOff);
      assert.equal(imgRow.images[0].blob.length, imgRow.byteLen);
      assert.ok(imgRow.images[0].blob.bytes >= 32_000);

      // Verify Antigravity USER_INPUT extraction and GENERIC >2KB blob stripping.
      assert.equal(tail.rows[1].role, "user");
      assert.equal(tail.rows[1].text, "Check logs");
      assert.equal(tail.rows[2].role, "tool");
      assert.equal(tail.rows[2].tools.length, 1);
      assert.ok(tail.rows[2].tools[0].blob.bytes > 2048);

      // Verify SQLite WAL table schema & stripped row_json directly.
      const cacheDir = join(helperDir, "transcript-index-cache");
      const sqliteFiles = readdirSync(cacheDir).filter(
        (name) => name.endsWith(".sqlite") && name !== "unread-watermarks.sqlite",
      );
      assert.equal(sqliteFiles.length, 1);
      const inspectDb = new DatabaseSync(join(cacheDir, sqliteFiles[0]));
      try {
        const jm = inspectDb.prepare("PRAGMA journal_mode").get();
        assert.equal(jm.journal_mode.toLowerCase(), "wal");
        const cols = inspectDb.prepare("PRAGMA table_info(rows)").all().map((c) => c.name);
        assert.deepEqual(cols, ["seq", "byte_off", "byte_len", "role", "ts", "row_json"]);
        const storedImgRow = inspectDb.prepare("SELECT row_json FROM rows WHERE seq = 2").get();
        assert.ok(Buffer.byteLength(storedImgRow.row_json, "utf8") < 1024);
      } finally {
        inspectDb.close();
      }

      // 2. /v1/page backward cursor pagination
      const page1 = (
        await httpGet({
          port,
          path: `/v1/page?path=${encodeURIComponent(transcriptPath)}&before=3&limit=2`,
        })
      ).json();
      assert.equal(page1.hasMore, true);
      assert.deepEqual(
        page1.rows.map((r) => r.seq),
        [1, 2],
      );
      assert.equal(page1.rows[0].tools[0].name, "Write");
      assert.ok(page1.rows[0].tools[0].blob.bytes > 12_000);
      assert.equal(JSON.stringify(page1.rows[0]).includes("XXXX"), false);

      const page0 = (
        await httpGet({
          port,
          path: `/v1/page?path=${encodeURIComponent(transcriptPath)}&before=1&limit=2`,
        })
      ).json();
      assert.equal(page0.hasMore, false);
      assert.deepEqual(
        page0.rows.map((r) => r.seq),
        [0],
      );

      // 3. /v1/blob hydration returns exact byte range matching original line (and supports gzip).
      const writeBlob = page1.rows[0].tools[0].blob;
      const blobRes = await httpGet({
        port,
        path: `/v1/blob?path=${encodeURIComponent(transcriptPath)}&offset=${writeBlob.offset}&length=${writeBlob.length}`,
        headers: { "Accept-Encoding": "gzip" },
      });
      assert.equal(blobRes.status, 200);
      assert.equal(blobRes.headers["content-encoding"], "gzip");
      assert.ok(blobRes.rawBytes < blobRes.body.length);
      const hydrated = JSON.parse(blobRes.body.toString("utf8"));
      assert.equal(hydrated.message.content[1].input.content, hugeOutput);

      // 4. Incremental /v1/since (including partial line waiting for newline).
      const partialLine = claudeUserLine("Partial then complete", "2026-12-03T06:00:05Z", "u-5");
      appendFileSync(transcriptPath, partialLine.slice(0, 20));
      const sincePartial = (
        await httpGet({
          port,
          path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=4&limit=50`,
        })
      ).json();
      assert.equal(sincePartial.reset, false);
      assert.equal(sincePartial.totalRows, 5);
      assert.equal(sincePartial.rows.length, 0);

      appendFileSync(transcriptPath, `${partialLine.slice(20)}\n`);
      const sinceComplete = (
        await httpGet({
          port,
          path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=4&limit=50`,
        })
      ).json();
      assert.equal(sinceComplete.reset, false);
      assert.equal(sinceComplete.totalRows, 6);
      assert.equal(sinceComplete.rows.length, 1);
      assert.equal(sinceComplete.rows[0].seq, 5);
      assert.equal(sinceComplete.rows[0].text, "Partial then complete");
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("handles file truncation and same-size 4KB anchor replacement cleanly", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "rotated.jsonl");
    const pad = "p".repeat(500);
    const lines = [];
    for (let i = 0; i < 12; i += 1) {
      lines.push(claudeUserLine(`orig-${i}-${pad}`, "2026-12-03T06:00:00Z", `orig-${i}`));
    }
    const origContent = `${lines.join("\n")}\n`;
    writeFileSync(transcriptPath, origContent);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const first = (
        await httpGet({ port, path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=50` })
      ).json();
      assert.equal(first.totalRows, 12);

      // Replace with exact same byte length, differing in first 4 KB.
      const replacementLines = [];
      for (let i = 0; i < 12; i += 1) {
        replacementLines.push(claudeUserLine(`new!-${i}-${pad}`, "2026-12-03T06:00:00Z", `new!-${i}`));
      }
      const replContent = `${replacementLines.join("\n")}\n`;
      assert.equal(Buffer.byteLength(replContent), Buffer.byteLength(origContent));
      writeFileSync(transcriptPath, replContent);

      const afterReplace = (
        await httpGet({ port, path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=11` })
      ).json();
      assert.equal(afterReplace.reset, true);
      assert.equal(afterReplace.totalRows, 12);
      assert.ok(afterReplace.rows[0].text.startsWith("new!-0-"));

      // Truncate to 2 lines.
      const shortContent = `${[
        claudeUserLine("short-0", "2026-12-03T06:01:00Z", "s-0"),
        claudeUserLine("short-1", "2026-12-03T06:01:01Z", "s-1"),
      ].join("\n")}\n`;
      writeFileSync(transcriptPath, shortContent);

      const afterTrunc = (
        await httpGet({ port, path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=11` })
      ).json();
      assert.equal(afterTrunc.reset, true);
      assert.equal(afterTrunc.totalRows, 2);
      assert.deepEqual(
        afterTrunc.rows.map((r) => r.text),
        ["short-0", "short-1"],
      );
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("ignores in-place Pi/OMP session line-0 title rewrites without resetting the index", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "omp-session.jsonl");
    const header1 = JSON.stringify({
      type: "session",
      version: 3,
      id: "omp-1",
      cwd: "/work/repo",
      title: "Draft title         ",
    });
    const header2 = JSON.stringify({
      type: "session",
      version: 3,
      id: "omp-1",
      cwd: "/work/repo",
      title: "Renamed title       ",
    });
    assert.equal(Buffer.byteLength(header1), Buffer.byteLength(header2));
    const msg1 = JSON.stringify({
      type: "message",
      id: "u1",
      parentId: null,
      timestamp: "2026-12-09T00:00:01Z",
      message: { role: "user", content: "hello" },
    });
    const msg2 = JSON.stringify({
      type: "message",
      id: "a1",
      parentId: "u1",
      timestamp: "2026-12-09T00:00:02Z",
      message: { role: "assistant", content: [{ type: "text", text: "world" }], stopReason: "stop" },
    });
    writeFileSync(transcriptPath, `${header1}\n${msg1}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const first = (
        await httpGet({ port, path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=50` })
      ).json();
      assert.ok(first.totalRows >= 1);
      const afterSeq = first.nextSeq - 1;

      // Rewrite line 0 title in place and append a new assistant message.
      writeFileSync(transcriptPath, `${header2}\n${msg1}\n${msg2}\n`);
      const delta = (
        await httpGet({ port, path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=${afterSeq}` })
      ).json();
      assert.equal(delta.reset, false);
      assert.equal(delta.rows.length, 1);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("rejects path traversal, symlinks outside allowed roots, and oversized blobs; supports default ~/.agy* roots", async () => {
    const root = makeTempDir();
    const fakeHome = join(root, "home");
    const helperDir = join(root, "helper");
    const outsideDir = join(root, "outside");
    const agyDir = join(fakeHome, ".agy-work", "brain", "conv-1");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(outsideDir, { recursive: true });
    mkdirSync(agyDir, { recursive: true });

    const outsideSecret = join(outsideDir, "secret.jsonl");
    writeFileSync(outsideSecret, `${claudeUserLine("secret")}\n`);
    const validAgy = join(agyDir, "transcript.jsonl");
    writeFileSync(validAgy, `${agyStepLine({ stepIndex: 0, type: "USER_INPUT", content: "hi" })}\n`);

    const symlinkEscape = join(agyDir, "escape.jsonl");
    symlinkSync(outsideSecret, symlinkEscape);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      home: fakeHome,
    });
    try {
      const { port } = await srv.ready;

      // Default ~/.agy* allowed without KEVIN_INDEX_ALLOW_ROOTS.
      const okRes = await httpGet({ port, path: `/v1/tail?path=${encodeURIComponent(validAgy)}` });
      assert.equal(okRes.status, 200);
      assert.equal(okRes.json().rows[0].text, "hi");

      // Traversal / outside paths rejected on tail and blob.
      for (const badPath of [
        "/etc/passwd",
        join(agyDir, "..", "..", "..", "..", "outside", "secret.jsonl"),
        outsideSecret,
        symlinkEscape,
      ]) {
        const resTail = await httpGet({ port, path: `/v1/tail?path=${encodeURIComponent(badPath)}` });
        assert.equal(resTail.status, 403, `tail should reject ${badPath}`);
        const resBlob = await httpGet({
          port,
          path: `/v1/blob?path=${encodeURIComponent(badPath)}&offset=0&length=10`,
        });
        assert.equal(resBlob.status, 403, `blob should reject ${badPath}`);
      }

      // Relative path rejected with 400.
      const relRes = await httpGet({ port, path: "/v1/tail?path=relative/transcript.jsonl" });
      assert.equal(relRes.status, 400);

      // Blob > 16 MiB cap rejected with 400.
      const overCap = await httpGet({
        port,
        path: `/v1/blob?path=${encodeURIComponent(validAgy)}&offset=0&length=${16 * 1024 * 1024 + 1}`,
      });
      assert.equal(overCap.status, 400);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("gzip compresses >= 1 KB payloads when Accept-Encoding: gzip and leaves < 1 KB uncompressed", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "gzip.jsonl");
    const lines = [];
    for (let i = 0; i < 30; i += 1) {
      lines.push(claudeUserLine(`message-${i}-${"z".repeat(80)}`, "2026-12-03T06:00:00Z", `u-${i}`));
    }
    writeFileSync(transcriptPath, `${lines.join("\n")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;

      const smallRes = await httpGet({
        port,
        path: "/v1/health",
        headers: { "Accept-Encoding": "gzip" },
      });
      assert.equal(smallRes.headers["content-encoding"], undefined);

      const gzipRes = await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=30`,
        headers: { "Accept-Encoding": "gzip" },
      });
      assert.equal(gzipRes.headers["content-encoding"], "gzip");
      assert.ok(gzipRes.rawBytes < gzipRes.body.length);
      assert.equal(gzipRes.json().rows.length, 30);

      const plainRes = await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=30`,
      });
      assert.equal(plainRes.headers["content-encoding"], undefined);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("swarm summary delta reads members.json, tails board.jsonl, and summarizes 60 member transcripts incrementally", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const agyRoot = join(root, "agy");
    const brainBase = join(agyRoot, "brain");
    const coordDir = join(brainBase, "coord-uuid");
    const swarmDir = join(coordDir, ".system_generated", "swarm");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(swarmDir, { recursive: true });

    const membersObj = {
      coordinator: {
        conversation_id: "coord-uuid",
        role: "coordinator",
        model: "gemini-4-neon-high",
        workspace_mode: "inherit",
        wake_mode: "anything",
        last_read_seq: 2,
      },
    };

    // Create 60 workers with compact transcripts containing multi-KB tool outputs.
    for (let i = 1; i <= 60; i += 1) {
      const name = `worker-${String(i).padStart(2, "0")}`;
      const convId = `conv-${String(i).padStart(2, "0")}`;
      membersObj[name] = {
        conversation_id: convId,
        role: "worker",
        model: "gemini-4-hydrogen-high",
        workspace_mode: "branch",
        wake_mode: "mentions",
        last_read_seq: 1,
      };
      const logDir = join(brainBase, convId, ".system_generated", "logs");
      mkdirSync(logDir, { recursive: true });
      const steps = [
        agyStepLine({ stepIndex: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nDo work\n</USER_REQUEST>" }),
        agyStepLine({
          stepIndex: 1,
          type: "PLANNER_RESPONSE",
          toolCalls:
            i <= 30
              ? [{ name: "edit_file", args: { Path: `"/repo/file-${i}.js"` } }]
              : [{ name: "swarm_wait", args: {} }],
        }),
      ];
      if (i > 30) {
        steps.push(agyStepLine({ stepIndex: 2, type: "GENERIC", status: "DONE", content: "ok" }));
      }
      writeFileSync(join(logDir, "transcript.jsonl"), `${steps.join("\n")}\n`);
    }

    writeFileSync(join(swarmDir, "members.json"), JSON.stringify({ title: "10x swarm", members: membersObj }));
    writeFileSync(
      join(swarmDir, "board.jsonl"),
      `${[
        JSON.stringify({ seq: 1, agent: "coordinator", text: "@all start", time: "2026-12-03 01:00:00", kind: "brief" }),
        JSON.stringify({ seq: 2, agent: "worker-01", text: "on it", time: "2026-12-03 01:00:05" }),
      ].join("\n")}\n`,
    );

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [agyRoot],
    });
    try {
      const { port } = await srv.ready;

      const first = (
        await httpGet({
          port,
          path: `/v1/swarm?brain=${encodeURIComponent(coordDir)}&afterRev=0`,
        })
      ).json();
      assert.equal(first.title, "10x swarm");
      assert.equal(first.members.length, 61);
      assert.equal(first.posts.length, 2);
      assert.equal(first.rev, 2);
      const w1 = first.members.find((m) => m.name === "worker-01");
      const w31 = first.members.find((m) => m.name === "worker-31");
      assert.equal(w1.status, "working");
      assert.equal(w1.activity, "Edit file-1.js");
      assert.equal(w1.steps, 2);
      assert.equal(w31.status, "waiting");
      assert.equal(w31.activity, null);
      assert.equal(w31.steps, 3);

      // No new posts -> empty delta.
      const unchanged = (
        await httpGet({
          port,
          path: `/v1/swarm?brain=${encodeURIComponent(coordDir)}&afterRev=${first.rev}`,
        })
      ).json();
      assert.equal(unchanged.posts.length, 0);
      assert.equal(unchanged.rev, first.rev);

      // Append 1 board post + 1 member completion -> only 1 new post returned.
      appendFileSync(
        join(swarmDir, "board.jsonl"),
        `${JSON.stringify({ seq: 3, agent: "worker-01", text: "done", time: "2026-12-03 01:01:00" })}\n`,
      );
      appendFileSync(
        join(brainBase, "conv-01", ".system_generated", "logs", "transcript.jsonl"),
        `${agyStepLine({ stepIndex: 2, type: "PLANNER_RESPONSE", content: "Finished!" })}\n`,
      );

      const delta = (
        await httpGet({
          port,
          path: `/v1/swarm?brain=${encodeURIComponent(coordDir)}&afterRev=${first.rev}`,
        })
      ).json();
      assert.equal(delta.reset, false);
      assert.equal(delta.posts.length, 1);
      assert.equal(delta.posts[0].seq, 3);
      assert.equal(delta.posts[0].agent, "worker-01");
      const w1After = delta.members.find((m) => m.name === "worker-01");
      assert.equal(w1After.status, "waiting");
      assert.equal(w1After.steps, 3);
      assert.equal(w1After.posts, 2);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("Host Helper main.js starts transcript-index.sock, honors KEVIN_INDEX_PORT & KEVIN_INDEX_ALLOW_ROOTS, and exits 0 on SIGTERM", async () => {
    const root = makeTempDir();
    const copy = join(root, "app");
    const envAllowed = join(root, "env-allowed");
    cpSync(HELPER_DIR, copy, { recursive: true });
    mkdirSync(envAllowed, { recursive: true });
    const transcriptPath = join(envAllowed, "sample.jsonl");
    writeFileSync(transcriptPath, `${claudeUserLine("via env port")}\n`);
    const sockPath = join(root, "transcript-index.sock");
    const tcpPort = 39000 + Math.floor(Math.random() * 10000);

    const child = spawn(process.execPath, [join(copy, "main.js")], {
      env: {
        ...process.env,
        KEVIN_INDEX_PORT: String(tcpPort),
        KEVIN_INDEX_ALLOW_ROOTS: envAllowed,
      },
      stdio: ["ignore", "pipe", "inherit"],
    });
    try {
      await new Promise((resolve, reject) => {
        let out = "";
        child.stdout.on("data", (chunk) => {
          out += chunk.toString("utf8");
          if (out.includes("\n")) resolve();
        });
        child.once("exit", (code) => reject(new Error(`helper exited early: ${code}`)));
      });

      // Wait briefly for socket listen binding.
      let health = null;
      for (let i = 0; i < 40; i += 1) {
        try {
          health = await httpGet({ socketPath: sockPath, path: "/v1/health" });
          if (health.status === 200) break;
        } catch {
          await new Promise((r) => setTimeout(r, 25));
        }
      }
      assert.ok(health && health.status === 200);
      assert.equal(health.json().ok, true);
      assert.equal(statSync(sockPath).mode & 0o777, 0o600);

      const tcpTail = await httpGet({
        port: tcpPort,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=10`,
      });
      assert.equal(tcpTail.status, 200);
      assert.equal(tcpTail.json().rows[0].text, "via env port");

      const exited = new Promise((resolve) => child.once("exit", (code, signal) => resolve({ code, signal })));
      child.kill("SIGTERM");
      assert.deepEqual(await exited, { code: 0, signal: null });
    } finally {
      if (child.exitCode === null) child.kill("SIGKILL");
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("50 MB synthetic JSONL benchmark: >=20x wire reduction, <5ms tail/page, <1ms incremental append", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "bench-50mb.jsonl");
    const bigToolOutput = "L".repeat(1_300_000);
    const bigImageBase64 = "B".repeat(1_300_000);
    const mediumTool = "M".repeat(25_000);
    const lines = [];
    let totalBytes = 0;
    let seq = 0;

    // Generate >= 50 MB JSONL including 1.3 MB records in the recent 500-row tail window.
    while (totalBytes < 43 * 1024 * 1024) {
      const line =
        seq % 20 === 0
          ? claudeAssistantToolLine({
              text: `Step ${seq}`,
              toolName: "Bash",
              input: { command: "cat big.log", payload: mediumTool },
              uuid: `a-${seq}`,
            })
          : claudeUserLine(`Turn ${seq}: short prompt text for benchmark`, "2026-12-03T06:00:00Z", `u-${seq}`);
      lines.push(line);
      totalBytes += Buffer.byteLength(line, "utf8") + 1;
      seq += 1;
    }

    // Recent 500 rows include multiple 1.3 MB image and huge tool output records.
    for (let i = 0; i < 500; i += 1) {
      let line;
      if (i % 100 === 10) {
        line = claudeImageLine(bigImageBase64, "2026-12-03T06:10:00Z", `u-big-img-${i}`);
      } else if (i % 100 === 50) {
        line = claudeAssistantToolLine({
          text: `Big output ${i}`,
          toolName: "Read",
          input: { file_path: "/repo/huge.bin", content: bigToolOutput },
          uuid: `a-big-tool-${i}`,
        });
      } else if (i % 5 === 0) {
        line = claudeAssistantToolLine({
          text: `Tool ${i}`,
          toolName: "Bash",
          input: { command: `echo ${i}`, result: mediumTool },
          uuid: `a-med-${i}`,
        });
      } else {
        line = claudeUserLine(`Recent message ${i}`, "2026-12-03T06:10:01Z", `u-recent-${i}`);
      }
      lines.push(line);
      totalBytes += Buffer.byteLength(line, "utf8") + 1;
      seq += 1;
    }

    assert.ok(totalBytes >= 50 * 1024 * 1024, `expected >= 50 MB fixture, got ${totalBytes}`);
    writeFileSync(transcriptPath, `${lines.join("\n")}\n`);
    const rawTail500Bytes = lines
      .slice(-500)
      .reduce((sum, l) => sum + Buffer.byteLength(l, "utf8") + 1, 0);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;

      // Cold index.
      const tCold0 = performance.now();
      const coldRes = await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=500`,
        headers: { "Accept-Encoding": "gzip" },
      });
      const coldMs = performance.now() - tCold0;
      assert.equal(coldRes.status, 200);
      const coldJson = coldRes.json();
      assert.equal(coldJson.rows.length, 500);

      const wireBytesGzip = coldRes.rawBytes;
      const wireBytesJson = coldRes.body.length;
      const reductionGzip = rawTail500Bytes / wireBytesGzip;
      const reductionJson = rawTail500Bytes / wireBytesJson;
      assert.ok(
        reductionJson >= 20,
        `expected >= 20x wire byte reduction (uncompressed JSON), got ${reductionJson.toFixed(1)}x`,
      );
      assert.ok(
        reductionGzip >= 20,
        `expected >= 20x wire byte reduction (gzip), got ${reductionGzip.toFixed(1)}x`,
      );

      // Warm /v1/tail (50 rows) and /v1/page (50 rows) latency after cold index.
      const tailLatencies = [];
      const pageLatencies = [];
      for (let i = 0; i < 20; i += 1) {
        const t0 = performance.now();
        const rTail = await httpGet({
          port,
          path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=50`,
        });
        tailLatencies.push(performance.now() - t0);
        assert.equal(rTail.status, 200);

        const p0 = performance.now();
        const rPage = await httpGet({
          port,
          path: `/v1/page?path=${encodeURIComponent(transcriptPath)}&before=${coldJson.totalRows - 50}&limit=50`,
        });
        pageLatencies.push(performance.now() - p0);
        assert.equal(rPage.status, 200);
      }

      tailLatencies.sort((a, b) => a - b);
      pageLatencies.sort((a, b) => a - b);
      const medianTailMs = tailLatencies[Math.floor(tailLatencies.length / 2)];
      const medianPageMs = pageLatencies[Math.floor(pageLatencies.length / 2)];
      assert.ok(medianTailMs < 5, `expected /v1/tail median < 5 ms, got ${medianTailMs.toFixed(2)} ms`);
      assert.ok(medianPageMs < 5, `expected /v1/page median < 5 ms, got ${medianPageMs.toFixed(2)} ms`);

      // Incremental 1-record append latency.
      const appendLatencies = [];
      let nextAfter = coldJson.totalRows - 1;
      for (let i = 0; i < 20; i += 1) {
        appendFileSync(
          transcriptPath,
          `${claudeUserLine(`Incremental ${i}`, "2026-12-03T06:20:00Z", `inc-${i}`)}\n`,
        );
        const a0 = performance.now();
        const rSince = await httpGet({
          port,
          path: `/v1/since?path=${encodeURIComponent(transcriptPath)}&after=${nextAfter}&limit=200`,
        });
        appendLatencies.push(performance.now() - a0);
        assert.equal(rSince.status, 200);
        const body = rSince.json();
        assert.equal(body.rows.length, 1);
        nextAfter = body.nextSeq - 1;
      }
      appendLatencies.sort((a, b) => a - b);
      const medianAppendMs = appendLatencies[Math.floor(appendLatencies.length / 2)];
      assert.ok(medianAppendMs < 1, `expected /v1/since 1-record append median < 1 ms, got ${medianAppendMs.toFixed(2)} ms`);

      console.log(
        `[bench] file=${(totalBytes / (1024 * 1024)).toFixed(1)}MB rows=${coldJson.totalRows} cold=${coldMs.toFixed(1)}ms ` +
          `raw500=${rawTail500Bytes}B json500=${wireBytesJson}B (${reductionJson.toFixed(1)}x) ` +
          `gzip500=${wireBytesGzip}B (${reductionGzip.toFixed(1)}x) ` +
          `tail_p50=${medianTailMs.toFixed(3)}ms page_p50=${medianPageMs.toFixed(3)}ms append_p50=${medianAppendMs.toFixed(3)}ms`,
      );
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("preserves long user and assistant messages (>4KB) and rebuilds stale schema_version 1 caches", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const transcriptPath = join(allowedDir, "long-messages.jsonl");
    const longAgyReply = `${"Section A ".repeat(450)}And for alt-screen TUIs, full tail preserved!`;
    const longClaudeReply = `${"Claude detail ".repeat(420)}End of long Claude reply.`;
    assert.ok(longAgyReply.length > 4500);
    assert.ok(longClaudeReply.length > 4500);

    const lines = [
      agyStepLine({ stepIndex: 1, type: "PLANNER_RESPONSE", content: longAgyReply }),
      claudeAssistantToolLine({ text: longClaudeReply, uuid: "a-long" }),
    ];
    writeFileSync(transcriptPath, `${lines.join("\n")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const first = (await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=10`,
      })).json();
      assert.equal(first.rows.length, 2);
      assert.equal(first.rows[0].text, longAgyReply);
      assert.equal(first.rows[1].text, longClaudeReply);
    } finally {
      srv.close();
    }

    // Downgrade cached DB to stale schema_version "1" with truncated text, restart, and verify rebuild.
    const cacheDir = join(helperDir, "transcript-index-cache");
    const sqliteFile = readdirSync(cacheDir).find((name) => name.endsWith(".sqlite"));
    assert.ok(sqliteFile);
    const db = new DatabaseSync(join(cacheDir, sqliteFile));
    try {
      db.prepare("UPDATE meta SET value = '1' WHERE key = 'schema_version'").run();
      const staleRow = JSON.stringify({ seq: 0, byteOff: 0, byteLen: 100, role: "assistant", text: "And fo…" });
      db.prepare("UPDATE rows SET row_json = ? WHERE seq = 0").run(staleRow);
    } finally {
      db.close();
    }

    const srv2 = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv2.ready;
      const rebuilt = (await httpGet({
        port,
        path: `/v1/tail?path=${encodeURIComponent(transcriptPath)}&limit=10`,
      })).json();
      assert.equal(rebuilt.rows[0].text, longAgyReply);
      assert.equal(rebuilt.rows[1].text, longClaudeReply);
    } finally {
      srv2.close();
      rmSync(root, { recursive: true, force: true });
    }
  });
});
