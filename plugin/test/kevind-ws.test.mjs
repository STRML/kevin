import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { EventEmitter } from "node:events";
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import http from "node:http";
import net from "node:net";
import { join } from "node:path";
import { performance } from "node:perf_hooks";
import { DatabaseSync } from "node:sqlite";
import { suite, test } from "node:test";
import { constants as zlibConstants, deflateRawSync, inflateRawSync } from "node:zlib";

import { createFrameDecoder, createWebSocketServer, encodeWebSocketFrame } from "../helper/kevind/ws.js";
import { startTranscriptIndexServer } from "../helper/transcript-index/index.js";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

function makeTempDir(prefix = "kevin-ws-test-") {
  return mkdtempSync(join("/tmp", prefix));
}

function httpRequest({ socketPath, port, method = "GET", path, headers = {}, body = null }) {
  return new Promise((resolve, reject) => {
    const reqHeaders = { ...headers };
    let payload = null;
    if (body !== null) {
      payload = typeof body === "string" ? Buffer.from(body, "utf8") : Buffer.from(JSON.stringify(body), "utf8");
      reqHeaders["Content-Type"] ??= "application/json";
      reqHeaders["Content-Length"] = payload.length;
    }
    const opts = socketPath
      ? { socketPath, path, method, headers: reqHeaders }
      : { host: "127.0.0.1", port, path, method, headers: reqHeaders };
    const req = http.request(opts, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => {
        const buf = Buffer.concat(chunks);
        resolve({
          status: res.statusCode,
          headers: res.headers,
          body: buf,
          json() {
            return JSON.parse(buf.toString("utf8"));
          },
        });
      });
    });
    req.on("error", reject);
    if (payload) req.write(payload);
    req.end();
  });
}

function createServerFrameReader(onFrame) {
  let buf = Buffer.alloc(0);
  return (chunk) => {
    buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
    while (buf.length >= 2) {
      const b0 = buf[0];
      const b1 = buf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let offset = 2;
      if (len === 126) {
        if (buf.length < 4) return;
        len = buf.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (buf.length < 10) return;
        len = Number(buf.readBigUInt64BE(2));
        offset = 10;
      }
      const total = offset + (masked ? 4 : 0) + len;
      if (buf.length < total) return;
      const payload = Buffer.from(buf.subarray(offset + (masked ? 4 : 0), total));
      buf = total === buf.length ? Buffer.alloc(0) : Buffer.from(buf.subarray(total));
      onFrame({ fin, opcode, masked, payload });
    }
  };
}

function connectRawWebSocket({ socketPath, port, path = "/v1/ws", headers = {} }) {
  return new Promise((resolve, reject) => {
    const key = randomBytes(16).toString("base64");
    const expectedAccept = createHash("sha1").update(`${key}${WS_GUID}`).digest("base64");
    const socket = socketPath ? net.createConnection(socketPath) : net.createConnection(port, "127.0.0.1");
    socket.setNoDelay(true);

    let handshakeBuf = Buffer.alloc(0);
    let handshakeDone = false;
    const frames = [];
    const frameWaiters = [];
    let closedInfo = null;

    const pushFrame = (frame) => {
      if (frameWaiters.length > 0) {
        const waiter = frameWaiters.shift();
        if (waiter.predicate(frame)) {
          waiter.resolve(frame);
          return;
        }
        // Put unmatched waiter back in order.
        frameWaiters.unshift(waiter);
      }
      frames.push(frame);
    };

    const reader = createServerFrameReader(pushFrame);

    const onData = (chunk) => {
      if (handshakeDone) {
        reader(chunk);
        return;
      }
      handshakeBuf = Buffer.concat([handshakeBuf, chunk]);
      const headerEnd = handshakeBuf.indexOf("\r\n\r\n");
      if (headerEnd < 0) return;

      const headStr = handshakeBuf.subarray(0, headerEnd).toString("utf8");
      const trailing = handshakeBuf.subarray(headerEnd + 4);
      const statusLine = headStr.split("\r\n")[0];
      const statusMatch = /^HTTP\/1\.1\s+(\d+)/.exec(statusLine);
      const status = statusMatch ? Number(statusMatch[1]) : 0;

      if (status !== 101) {
        socket.destroy();
        reject(Object.assign(new Error(`WS upgrade failed: ${statusLine}`), { status, head: headStr }));
        return;
      }

      const headerMap = new Map();
      for (const line of headStr.split("\r\n").slice(1)) {
        const idx = line.indexOf(":");
        if (idx > 0) headerMap.set(line.slice(0, idx).trim().toLowerCase(), line.slice(idx + 1).trim());
      }
      if (headerMap.get("sec-websocket-accept") !== expectedAccept) {
        socket.destroy();
        reject(new Error("Invalid Sec-WebSocket-Accept"));
        return;
      }

      handshakeDone = true;
      if (trailing.length > 0) reader(trailing);

      let nextReqId = 1;
      const client = {
        socket,
        sendMaskedFrame(opcode, payload, { fin = true } = {}) {
          socket.write(encodeWebSocketFrame(opcode, payload, { fin, mask: true }));
        },
        sendJson(obj) {
          client.sendMaskedFrame(0x1, Buffer.from(JSON.stringify(obj), "utf8"));
        },
        nextFrame(predicate = () => true, timeoutMs = 3000) {
          const idx = frames.findIndex(predicate);
          if (idx >= 0) {
            return Promise.resolve(frames.splice(idx, 1)[0]);
          }
          const timeoutErr = new Error(
            `Timed out waiting for WS frame after ${timeoutMs}ms (buffered=${frames.length}: ${frames.map((f) => f.payload.toString("utf8").slice(0, 80)).join(" | ")})`,
          );
          return new Promise((res, rej) => {
            const timer = setTimeout(() => {
              const i = frameWaiters.findIndex((w) => w.resolve === wrappedResolve);
              if (i >= 0) frameWaiters.splice(i, 1);
              rej(timeoutErr);
            }, timeoutMs);
            const wrappedResolve = (f) => {
              clearTimeout(timer);
              res(f);
            };
            frameWaiters.push({ predicate, resolve: wrappedResolve });
          });
        },
        nextJson(predicate = () => true, timeoutMs = 3000) {
          return client
            .nextFrame((f) => {
              if (f.opcode !== 0x1) return false;
              try {
                const obj = JSON.parse(f.payload.toString("utf8"));
                return Boolean(predicate(obj));
              } catch {
                return false;
              }
            }, timeoutMs)
            .then((f) => JSON.parse(f.payload.toString("utf8")));
        },
        async request(ch, op, data = {}, timeoutMs = 3000) {
          const id = `r-${nextReqId++}`;
          client.sendJson({ id, ch, op, data });
          const res = await client.nextJson((m) => m.id === id, timeoutMs);
          return res;
        },
        close(code = 1000) {
          if (!socket.destroyed && socket.writable) {
            const p = Buffer.allocUnsafe(2);
            p.writeUInt16BE(code, 0);
            client.sendMaskedFrame(0x8, p);
          }
          socket.end();
        },
        get closed() {
          return closedInfo;
        },
      };
      resolve(client);
    };

    socket.on("data", onData);
    socket.on("close", (hadError) => {
      closedInfo = { hadError };
    });
    socket.on("error", (err) => {
      if (!handshakeDone) reject(err);
    });
    socket.on("connect", () => {
      const lines = [
        `GET ${path} HTTP/1.1`,
        "Host: 127.0.0.1",
        "Upgrade: websocket",
        "Connection: Upgrade",
        `Sec-WebSocket-Key: ${key}`,
        "Sec-WebSocket-Version: 13",
      ];
      for (const [k, v] of Object.entries(headers)) {
        lines.push(`${k}: ${v}`);
      }
      lines.push("", "");
      socket.write(lines.join("\r\n"));
    });
  });
}

function claudeLine(text, uuid = "u-1") {
  return JSON.stringify({
    type: "user",
    uuid,
    parentUuid: null,
    timestamp: "2026-12-03T10:00:00Z",
    message: { role: "user", content: text },
  });
}

suite("kevind RFC 6455 WebSocket + unread watermarks + live streams", () => {
  test("RFC 6455 handshake, 16-bit extended masked frames, fragmented frames, ping/pong, and close", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });
    const txPath = join(allowedDir, "chat.jsonl");
    const longText = "word ".repeat(500).trim();
    writeFileSync(txPath, `${claudeLine(longText, "u-long")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { socketPath, port } = await srv.ready;

      // Reject non-WS endpoint upgrade with 404.
      await assert.rejects(
        () => connectRawWebSocket({ port, path: "/v1/nope" }),
        (err) => err.status === 404,
      );

      // Connect over Unix domain socket.
      const ws = await connectRawWebSocket({ socketPath });

      // 1. Control-frame Ping (0x9) -> Pong (0xA) with exact payload.
      ws.sendMaskedFrame(0x9, Buffer.from("hello-ping"));
      const pongCtrl = await ws.nextFrame((f) => f.opcode === 0xA);
      assert.equal(pongCtrl.masked, false);
      assert.equal(pongCtrl.payload.toString("utf8"), "hello-ping");

      // 2. 16-bit extended masked frame (>= 126 bytes).
      const bigReq = JSON.stringify({
        id: "ext-1",
        ch: "ping",
        op: "ping",
        data: { pad: "P".repeat(2500) },
      });
      assert.ok(Buffer.byteLength(bigReq) > 2000);
      ws.sendMaskedFrame(0x1, Buffer.from(bigReq, "utf8"));
      const extPong = await ws.nextJson((m) => m.id === "ext-1");
      assert.equal(extPong.ok, true);
      assert.equal(extPong.ev, "pong");
      assert.equal(extPong.data.pad.length, 2500);

      // 3. Fragmented text message across 3 frames with an interleaved Ping control frame.
      const fragReq = JSON.stringify({ id: "frag-1", ch: "chat", op: "tail", data: { path: txPath, limit: 10 } });
      const fragBuf = Buffer.from(fragReq, "utf8");
      const mid1 = Math.floor(fragBuf.length / 3);
      const mid2 = Math.floor((fragBuf.length * 2) / 3);
      ws.sendMaskedFrame(0x1, fragBuf.subarray(0, mid1), { fin: false });
      ws.sendMaskedFrame(0x9, Buffer.from("mid-frag"));
      ws.sendMaskedFrame(0x0, fragBuf.subarray(mid1, mid2), { fin: false });
      ws.sendMaskedFrame(0x0, fragBuf.subarray(mid2), { fin: true });

      const midPong = await ws.nextFrame((f) => f.opcode === 0xA);
      assert.equal(midPong.payload.toString("utf8"), "mid-frag");
      const tailRes = await ws.nextJson((m) => m.id === "frag-1");
      assert.equal(tailRes.ok, true);
      assert.equal(tailRes.data.rows.length, 1);
      assert.equal(tailRes.data.rows[0].text, longText);

      // 4. Clean close frame echo.
      ws.close(1000);
      const closeFrame = await ws.nextFrame((f) => f.opcode === 0x8);
      assert.equal(closeFrame.payload.readUInt16BE(0), 1000);

      // 5. Reject unmasked client frame with 1002 close code.
      const wsBad = await connectRawWebSocket({ port });
      wsBad.socket.write(encodeWebSocketFrame(0x1, Buffer.from('{"id":"x","ch":"ping"}'), { mask: false }));
      const errClose = await wsBad.nextFrame((f) => f.opcode === 0x8);
      assert.equal(errClose.payload.readUInt16BE(0), 1002);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("multi-channel concurrency: 20 simultaneous logical requests over 1 WS", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const txPath = join(allowedDir, "concurrent.jsonl");
    const lines = [];
    for (let i = 0; i < 40; i += 1) {
      lines.push(claudeLine(`Row ${i} ${"x".repeat(60)}`, `u-${i}`));
    }
    writeFileSync(txPath, `${lines.join("\n")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const ws = await connectRawWebSocket({ port });

      const pending = [];
      for (let i = 0; i < 20; i += 1) {
        const id = `c-${i}`;
        const op = i % 4 === 0 ? "tail" : i % 4 === 1 ? "page" : i % 4 === 2 ? "since" : "ping";
        if (op === "ping") {
          ws.sendJson({ id, ch: "ping", op: "ping", data: { n: i } });
        } else if (op === "tail") {
          ws.sendJson({ id, ch: "chat", op: "tail", data: { path: txPath, limit: 10 } });
        } else if (op === "page") {
          ws.sendJson({ id, ch: "chat", op: "page", data: { path: txPath, before: 30, limit: 10 } });
        } else {
          ws.sendJson({ id, ch: "chat", op: "since", data: { path: txPath, after: 29, limit: 20 } });
        }
        pending.push(id);
      }

      const seen = new Map();
      while (seen.size < pending.length) {
        const msg = await ws.nextJson((m) => typeof m.id === "string" && m.id.startsWith("c-"));
        assert.equal(msg.ok, true);
        seen.set(msg.id, msg);
      }
      assert.equal(seen.size, 20);
      assert.equal(seen.get("c-0").data.rows.length, 10);
      assert.equal(seen.get("c-1").data.hasMore, true);
      assert.equal(seen.get("c-2").data.rows.length, 10);
      assert.equal(seen.get("c-3").data.n, 3);

      ws.close();
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("live file-append chat.subscribe push latency < 50 ms + swarm.subscribe + inventory.subscribe", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    const cmuxDir = join(helperDir, "cmux");
    const brainDir = join(allowedDir, "brain", "coord-1");
    const swarmDir = join(brainDir, ".system_generated", "swarm");
    mkdirSync(cmuxDir, { recursive: true });
    mkdirSync(swarmDir, { recursive: true });

    const txPath = join(allowedDir, "live.jsonl");
    writeFileSync(txPath, `${claudeLine("Initial line", "u-0")}\n`);
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "ws swarm",
        members: {
          coordinator: { conversation_id: "coord-1", role: "coordinator", wake_mode: "anything", last_read_seq: 1 },
        },
      }),
    );
    writeFileSync(
      join(swarmDir, "board.jsonl"),
      `${JSON.stringify({ seq: 1, agent: "coordinator", text: "hi", time: "2026-12-03 10:00:00" })}\n`,
    );
    writeFileSync(join(cmuxDir, "summaries.json"), JSON.stringify({ v: 1, panes: { S1: { k: "said", text: "init", at: 1 } } }));
    writeFileSync(join(cmuxDir, "statuses.json"), JSON.stringify({ v: 1, panes: { S1: { status: "idle" } } }));

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const ws = await connectRawWebSocket({ port });

      // 1. chat.subscribe
      const subChat = await ws.request("chat", "subscribe", { path: txPath, limit: 10 });
      assert.equal(subChat.ok, true);
      assert.equal(subChat.data.rows.length, 1);

      // Measure live append -> WS push latency.
      const t0 = performance.now();
      appendFileSync(txPath, `${claudeLine("Live pushed row", "u-1")}\n`);
      const pushed = await ws.nextJson((m) => m.ev === "chat.rows");
      const latencyMs = performance.now() - t0;
      assert.ok(latencyMs < 50, `expected live chat.subscribe push < 50 ms, got ${latencyMs.toFixed(2)} ms`);
      assert.equal(pushed.ch, "chat");
      assert.equal(pushed.data.rows.length, 1);
      assert.equal(pushed.data.rows[0].text, "Live pushed row");

      // Unsubscribe stops further pushes.
      const unsubChat = await ws.request("chat", "unsubscribe", { path: txPath });
      assert.equal(unsubChat.data.unsubscribed, true);

      // 2. swarm.subscribe
      const subSwarm = await ws.request("swarm", "subscribe", { brain: brainDir, afterRev: 0 });
      assert.equal(subSwarm.ok, true);
      assert.equal(subSwarm.data.posts.length, 1);

      appendFileSync(
        join(swarmDir, "board.jsonl"),
        `${JSON.stringify({ seq: 2, agent: "coordinator", text: "delta post", time: "2026-12-03 10:00:05" })}\n`,
      );
      const swarmPush = await ws.nextJson((m) => m.ev === "swarm.delta");
      assert.equal(swarmPush.ch, "swarm");
      assert.equal(swarmPush.data.posts.length, 1);
      assert.equal(swarmPush.data.posts[0].text, "delta post");

      // 3. inventory.subscribe (watches atomic rename of cmux summaries/statuses).
      const subInv = await ws.request("inventory", "subscribe", {});
      assert.equal(subInv.ok, true);
      assert.equal(subInv.data.summaries.panes.S1.text, "init");

      const tmpSumm = join(cmuxDir, "summaries.json.tmp");
      writeFileSync(tmpSumm, JSON.stringify({ v: 1, panes: { S1: { k: "said", text: "updated!", at: 2 } } }));
      renameSync(tmpSumm, join(cmuxDir, "summaries.json"));

      const invPush = await ws.nextJson((m) => m.ev === "inventory.delta");
      assert.equal(invPush.ch, "inventory");
      assert.equal(invPush.data.summaries.panes.S1.text, "updated!");

      ws.close();
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("unread SQLite WAL persistence, REST parity, and multi-client WS broadcast sync", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    mkdirSync(helperDir, { recursive: true });

    let srv = startTranscriptIndexServer({ directory: helperDir, port: 0 });
    try {
      let { port } = await srv.ready;
      const ws1 = await connectRawWebSocket({ port });
      const ws2 = await connectRawWebSocket({ port });

      // WS client 1 marks agent unread -> WS client 2 receives unread.delta.
      const setRes = await ws1.request("unread", "set", {
        op: "markUnread",
        agentId: "host-a:%1",
        status: "done",
        at: 1000,
      });
      assert.equal(setRes.ok, true);
      assert.equal(setRes.data.watermarks["host-a:%1"].unread, true);

      const deltaOn1 = await ws1.nextJson((m) => m.ev === "unread.delta");
      const deltaOn2 = await ws2.nextJson((m) => m.ev === "unread.delta");
      assert.equal(deltaOn1.data.changed[0].agentId, "host-a:%1");
      assert.equal(deltaOn2.data.changed[0].unread, true);

      // HTTP REST POST /v1/unread broadcasts unread.delta to both WS clients.
      const restPost = await httpRequest({
        port,
        method: "POST",
        path: "/v1/unread",
        body: { op: "markRead", agentId: "host-a:%1", at: 2000 },
      });
      assert.equal(restPost.status, 200);
      assert.equal(restPost.json().watermarks["host-a:%1"].unread, false);

      const readDelta2 = await ws2.nextJson((m) => m.ev === "unread.delta" && m.data.op === "markRead");
      assert.equal(readDelta2.data.changed[0].readAt, 2000);

      // Support unread.subscribe / unread.unsubscribe and { agentId, isUnread, at } compatibility alias.
      const subUnread = await ws1.request("unread", "subscribe", {});
      assert.equal(subUnread.ok, true);
      assert.equal(subUnread.data.subscribed, true);

      const aliasSet = await ws1.request("unread", "set", { agentId: "host-a:%4", isUnread: true, at: 3500 });
      assert.equal(aliasSet.ok, true);
      assert.equal(aliasSet.data.watermarks["host-a:%4"].unread, true);
      const aliasDelta = await ws2.nextJson(
        (m) => m.ev === "unread.delta" && m.data.changed?.some((c) => c.agentId === "host-a:%4"),
      );
      assert.equal(aliasDelta.data.changed[0].unread, true);

      const unsubUnread = await ws1.request("unread", "unsubscribe", {});
      assert.equal(unsubUnread.ok, true);
      assert.equal(unsubUnread.data.unsubscribed, true);

      // Mark two unread then markAllRead via WS.
      await ws1.request("unread", "set", { op: "markUnread", agentId: "host-a:%2", at: 3000 });
      await ws1.request("unread", "set", { op: "markUnread", agentId: "host-a:%3", at: 3000 });
      const markAll = await ws1.request("unread", "markAll", { at: 4000 });
      assert.equal(markAll.ok, true);
      assert.equal(markAll.data.markAllReadAt, 4000);

      const restGet = await httpRequest({ port, path: "/v1/unread" });
      assert.equal(restGet.status, 200);
      assert.equal(restGet.json().watermarks["host-a:%2"].unread, false);
      assert.equal(restGet.json().watermarks["host-a:%3"].unread, false);

      // Verify SQLite WAL table `unread_watermarks` directly.
      const db = new DatabaseSync(join(helperDir, "transcript-index-cache", "unread-watermarks.sqlite"));
      try {
        const jm = db.prepare("PRAGMA journal_mode").get();
        assert.equal(jm.journal_mode.toLowerCase(), "wal");
        const count = db.prepare("SELECT COUNT(*) AS n FROM unread_watermarks").get().n;
        assert.equal(count, 4);
      } finally {
        db.close();
      }

      ws1.close();
      ws2.close();
      srv.close();

      // Restart server on same cacheDir and verify watermarks persist across restarts.
      srv = startTranscriptIndexServer({ directory: helperDir, port: 0 });
      ({ port } = await srv.ready);
      const wsRestart = await connectRawWebSocket({ port });
      const afterRestart = await wsRestart.request("unread", "get", {});
      assert.equal(afterRestart.data.markAllReadAt, 4000);
      assert.equal(afterRestart.data.watermarks["host-a:%1"].readAt, 4000);
      wsRestart.close();
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("enforces bearer token on TCP HTTP and WS while allowing 0600 Unix socket", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    mkdirSync(helperDir, { recursive: true });
    const secret = "test-secret-token-xyz";

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      token: secret,
    });
    try {
      const { socketPath, port } = await srv.ready;

      // Health stays reachable; protected endpoints reject missing/wrong token with 401.
      const health = await httpRequest({ port, path: "/v1/health" });
      assert.equal(health.status, 200);

      const unauthHttp = await httpRequest({ port, path: "/v1/unread" });
      assert.equal(unauthHttp.status, 401);

      const wrongHttp = await httpRequest({
        port,
        path: "/v1/unread",
        headers: { Authorization: "Bearer wrong" },
      });
      assert.equal(wrongHttp.status, 401);

      const okHttp = await httpRequest({
        port,
        path: "/v1/unread",
        headers: { Authorization: `Bearer ${secret}` },
      });
      assert.equal(okHttp.status, 200);

      await assert.rejects(
        () => connectRawWebSocket({ port }),
        (err) => err.status === 401,
      );
      await assert.rejects(
        () => connectRawWebSocket({ port, headers: { Authorization: "Bearer nope" } }),
        (err) => err.status === 401,
      );

      const okWs = await connectRawWebSocket({
        port,
        headers: { Authorization: `Bearer ${secret}` },
      });
      const pong = await okWs.request("ping", "ping", { auth: "ok" });
      assert.equal(pong.data.auth, "ok");
      okWs.close();

      // Unix socket works without bearer token (0600 filesystem ACL).
      const unixWs = await connectRawWebSocket({ socketPath });
      const unixPong = await unixWs.request("ping", "ping", { local: true });
      assert.equal(unixPong.data.local, true);
      unixWs.close();
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("coalesces push events under slow-client socket backpressure", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    mkdirSync(helperDir, { recursive: true });

    // Force backpressure immediately with a tiny highWaterBytes threshold.
    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      highWaterBytes: 1,
    });
    try {
      const { port } = await srv.ready;
      const ws = await connectRawWebSocket({ port });
      ws.socket.pause();

      // Emit 10 unread mutations rapidly for the same agent while socket is backpressured/paused.
      for (let i = 1; i <= 10; i += 1) {
        srv.unread.applyMutation({ op: "markUnread", agentId: "slow-agent", at: i * 100 });
      }
      ws.socket.resume();

      const firstDelta = await ws.nextJson((m) => m.ev === "unread.delta");
      assert.equal(firstDelta.ch, "unread");
      assert.ok(firstDelta.data.revision >= 1);
      ws.close();

      // Deterministic backpressure verification with mock socket: verifies coalescedEvents & latest-only drain.
      const mockWrites = [];
      let attachedClient = null;
      const wsServer = createWebSocketServer({
        highWaterBytes: 128,
        heartbeatMs: 0,
        onClient(client) {
          attachedClient = client;
        },
      });
      const mockSocket = new EventEmitter();
      mockSocket.destroyed = false;
      mockSocket.writable = true;
      mockSocket.writableLength = 0;
      mockSocket.write = (buf) => {
        mockWrites.push(Buffer.from(buf));
        return true;
      };
      mockSocket.end = () => {};
      mockSocket.destroy = () => {
        mockSocket.destroyed = true;
      };

      wsServer.handleUpgrade(
        {
          method: "GET",
          headers: {
            upgrade: "websocket",
            connection: "Upgrade",
            "sec-websocket-key": randomBytes(16).toString("base64"),
            "sec-websocket-version": "13",
          },
        },
        mockSocket,
        Buffer.alloc(0),
      );
      assert.ok(attachedClient);
      mockWrites.length = 0; // discard 101 handshake
      mockSocket.writableLength = 256; // >= highWaterBytes (128)
      for (let seq = 1; seq <= 10; seq += 1) {
        attachedClient.sendEvent("unread", "unread.delta", { seq }, "unread:slow");
      }
      assert.equal(mockWrites.length, 0);
      assert.equal(attachedClient.stats.coalescedEvents, 10);
      assert.equal(attachedClient.stats.queuedCoalesced, 1);

      mockSocket.writableLength = 0;
      mockSocket.emit("drain");
      assert.equal(mockWrites.length, 1);
      const decoded = [];
      const dec = createFrameDecoder({
        requireMask: false,
        onMessage: (_op, payload) => decoded.push(JSON.parse(payload.toString("utf8"))),
        onControl: () => {},
        onError: () => {},
      });
      dec.push(mockWrites[0]);
      assert.equal(decoded.length, 1);
      assert.equal(decoded[0].data.seq, 10);
      attachedClient.close(1000);
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("benchmark: WS frame RTT and throughput", async () => {
    const root = makeTempDir();
    const helperDir = join(root, "helper");
    const allowedDir = join(root, "allowed");
    mkdirSync(helperDir, { recursive: true });
    mkdirSync(allowedDir, { recursive: true });

    const txPath = join(allowedDir, "ws-bench.jsonl");
    const lines = [];
    for (let i = 0; i < 200; i += 1) {
      lines.push(claudeLine(`Bench line ${i} ${"d".repeat(120)}`, `ub-${i}`));
    }
    writeFileSync(txPath, `${lines.join("\n")}\n`);

    const srv = startTranscriptIndexServer({
      directory: helperDir,
      port: 0,
      allowRoots: [allowedDir],
    });
    try {
      const { port } = await srv.ready;
      const ws = await connectRawWebSocket({ port });

      // Warm up index.
      const warm = await ws.request("chat", "tail", { path: txPath, limit: 50 });
      assert.equal(warm.data.rows.length, 50);

      // Measure 100 sequential ping RTTs and 100 sequential chat.tail(50) RTTs.
      const pingRtts = [];
      for (let i = 0; i < 100; i += 1) {
        const t0 = performance.now();
        await ws.request("ping", "ping", { i });
        pingRtts.push(performance.now() - t0);
      }
      pingRtts.sort((a, b) => a - b);

      const tailRtts = [];
      let totalBytes = 0;
      const tBatch0 = performance.now();
      for (let i = 0; i < 100; i += 1) {
        const t0 = performance.now();
        const res = await ws.request("chat", "tail", { path: txPath, limit: 50 });
        tailRtts.push(performance.now() - t0);
        totalBytes += Buffer.byteLength(JSON.stringify(res), "utf8");
      }
      const batchMs = performance.now() - tBatch0;
      tailRtts.sort((a, b) => a - b);

      // Measure pipelined concurrent throughput (200 frames).
      const tPipe0 = performance.now();
      const pipeIds = [];
      for (let i = 0; i < 200; i += 1) {
        const id = `p-${i}`;
        pipeIds.push(id);
        ws.sendJson({ id, ch: "chat", op: "tail", data: { path: txPath, limit: 20 } });
      }
      let got = 0;
      while (got < pipeIds.length) {
        const msg = await ws.nextJson((m) => typeof m.id === "string" && m.id.startsWith("p-"));
        assert.equal(msg.ok, true);
        got += 1;
      }
      const pipeMs = performance.now() - tPipe0;
      const pipeFramesPerSec = (200 / pipeMs) * 1000;
      const seqMBps = totalBytes / (1024 * 1024) / (batchMs / 1000);

      const pingP50 = pingRtts[50];
      const pingP95 = pingRtts[95];
      const tailP50 = tailRtts[50];
      const tailP95 = tailRtts[95];
      assert.ok(pingP50 < 5, `expected WS ping p50 < 5 ms, got ${pingP50.toFixed(3)} ms`);
      assert.ok(tailP50 < 5, `expected WS chat.tail p50 < 5 ms, got ${tailP50.toFixed(3)} ms`);

      console.log(
        `[ws-bench] ping_p50=${pingP50.toFixed(3)}ms ping_p95=${pingP95.toFixed(3)}ms ` +
          `tail50_p50=${tailP50.toFixed(3)}ms tail50_p95=${tailP95.toFixed(3)}ms ` +
          `seq=${seqMBps.toFixed(1)}MB/s pipe=${pipeFramesPerSec.toFixed(0)}req/s`,
      );
      ws.close();
    } finally {
      srv.close();
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("negotiates RFC 7692 permessage-deflate and compresses/decompresses frames", async () => {
    const wss = createWebSocketServer({
      heartbeatMs: 0,
      onClient(client) {
        return {
          onText(text) {
            client.sendJson({ echo: text, pad: "hello-kevind-ws-".repeat(80) });
          },
        };
      },
    });
    const httpServer = http.createServer();
    httpServer.on("upgrade", (req, socket, head) => wss.handleUpgrade(req, socket, head));
    await new Promise((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
    const { port } = httpServer.address();

    try {
      const result = await new Promise((resolve, reject) => {
        const socket = net.createConnection({ host: "127.0.0.1", port });
        let headersDone = false;
        let rawBuf = Buffer.alloc(0);
        let responseHeaders = "";

        socket.once("connect", () => {
          const key = Buffer.from("0123456789abcdef").toString("base64");
          socket.write(
            "GET /v1/ws HTTP/1.1\r\n" +
              `Host: 127.0.0.1:${port}\r\n` +
              "Upgrade: websocket\r\n" +
              "Connection: Upgrade\r\n" +
              `Sec-WebSocket-Key: ${key}\r\n` +
              "Sec-WebSocket-Version: 13\r\n" +
              "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n\r\n",
          );
        });

        socket.on("data", (chunk) => {
          rawBuf = Buffer.concat([rawBuf, chunk]);
          if (!headersDone) {
            const idx = rawBuf.indexOf("\r\n\r\n");
            if (idx < 0) return;
            responseHeaders = rawBuf.subarray(0, idx).toString("utf8");
            rawBuf = rawBuf.subarray(idx + 4);
            headersDone = true;

            const rawIn = Buffer.from("compressed-client-hello-" + "z".repeat(600), "utf8");
            const deflated = deflateRawSync(rawIn, { level: 1, finishFlush: zlibConstants.Z_SYNC_FLUSH });
            const stripped = deflated.subarray(0, deflated.length - 4);
            socket.write(encodeWebSocketFrame(0x1, stripped, { mask: true, rsv1: true }));
          }

          if (headersDone && rawBuf.length >= 2) {
            const b0 = rawBuf[0];
            const b1 = rawBuf[1];
            const rsv1 = (b0 & 0x40) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (rawBuf.length < 4) return;
              len = rawBuf.readUInt16BE(2);
              off = 4;
            }
            if (rawBuf.length < off + len) return;
            const payload = rawBuf.subarray(off, off + len);
            const inflated = rsv1
              ? inflateRawSync(Buffer.concat([payload, Buffer.from([0x00, 0x00, 0xff, 0xff])]), {
                  finishFlush: zlibConstants.Z_SYNC_FLUSH,
                })
              : payload;
            socket.end();
            resolve({
              responseHeaders,
              rsv1,
              wireLen: payload.length,
              decoded: JSON.parse(inflated.toString("utf8")),
            });
          }
        });
        socket.once("error", reject);
      });

      assert.match(result.responseHeaders, /Sec-WebSocket-Extensions:\s*permessage-deflate/i);
      assert.equal(result.rsv1, true);
      assert.ok(result.wireLen < 200, `expected compressed frame < 200B, got ${result.wireLen}B`);
      assert.equal(result.decoded.echo, "compressed-client-hello-" + "z".repeat(600));
    } finally {
      wss.closeAll();
      httpServer.close();
    }
  });
});
