import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { suite, test } from "node:test";

import { cmuxDetail } from "../helper/cmux/detail.js";
import { hookSessions } from "../helper/cmux/hook-sessions.js";
import { noticeClass } from "../helper/cmux/signals.js";
import {
  cmuxNextUUID,
  detectCmuxBackend,
  hasAnyCmuxSocket,
  openCmuxTuiRequests,
  resolveCmuxNextAppSockets,
  socketConnector,
} from "../helper/cmux/socket.js";

function listenUnix(path, onLine) {
  const server = createServer((socket) => {
    let buf = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buf += chunk;
      let idx;
      while ((idx = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, idx);
        buf = buf.slice(idx + 1);
        let frame;
        try {
          frame = JSON.parse(line);
        } catch {
          continue;
        }
        const reply = onLine(frame, socket);
        if (reply) socket.write(`${JSON.stringify(reply)}\n`);
      }
    });
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(path, () => resolve(server));
  });
}

suite("cmux-next (v2) Host Helper support", () => {
  test("cmuxNextUUID matches the exact RFC 4122 UUIDv5 vector used by Swift and Python", () => {
    // uuid.uuid5(uuid.NAMESPACE_DNS, "cmux-next:term:term_abc123").upper()
    assert.equal(cmuxNextUUID("term", "term_abc123"), "37B5070B-676D-5BB3-BFE6-A6D2F17FF17E");
    assert.equal(
      cmuxNextUUID("term", "11111111-2222-3333-4444-555555555555"),
      "11111111-2222-3333-4444-555555555555",
    );
  });

  test("noticeClass recognizes cmux-next OSC 7501 notification phrasing", () => {
    assert.equal(noticeClass("needs approval"), "permission");
    assert.equal(noticeClass("needs sign-in"), "permission");
    assert.equal(noticeClass("asks a question"), "question");
    assert.equal(noticeClass("failed"), "error");
    assert.equal(noticeClass("is done"), "completed");
  });

  test("cmuxDetail parses cmux-next AgentDialogDesk feed.list items for questions and permissions", async () => {
    const now = Date.now();
    const nextFeed = async () => ({
      items: [
        {
          id: "dlg-1",
          request_id: "req-1",
          status: "pending",
          source: "acpmux",
          session_id: "acp-sess-1",
          kind: "question",
          created_at: new Date(now - 500).toISOString(),
          questions: [{ id: "q1", prompt: "Deploy to staging?", options: [{ id: "o1", label: "Yes" }] }],
        },
        {
          id: "dlg-2",
          request_id: "req-2",
          status: "pending",
          source: "cmux",
          session_id: "term_abc123",
          kind: "permissionRequest",
          created_at: new Date(now - 500).toISOString(),
          tool: "Bash",
          command: "git status",
        },
      ],
    });
    const q = await cmuxDetail({
      status: "blocked",
      pane: { kind: "claude", session: { id: "acp-sess-1", workstream: null }, strongAt: now - 5000, requestAt: now - 500 },
      notice: { id: "n1", class: "question", createdAt: now, read: false, subtitle: "asks a question", body: "" },
      feed: nextFeed,
    });
    assert.equal(q?.k, "question");
    assert.equal(q?.text, "Deploy to staging?");
    const p = await cmuxDetail({
      status: "blocked",
      pane: { kind: "claude", session: { id: "term_abc123", workstream: null }, strongAt: now - 5000, requestAt: now - 500 },
      notice: { id: "n2", class: "permission", createdAt: now, read: false, subtitle: "needs approval", body: "" },
      feed: nextFeed,
    });
    assert.equal(p?.k, "permission");
    assert.equal(p?.head, "Bash");
    assert.equal(p?.text, "git status");
  });

  test("detectCmuxBackend discovers cmux-next app + cmux-tui daemon sockets and runs v12 requests", async () => {
    const dir = mkdtempSync(join(tmpdir(), "kevin-cmux-next-"));
    const stateDir = join(dir, ".local", "state", "cmux-next");
    mkdirSync(stateDir, { recursive: true });
    const appSock = join(stateDir, "cmux.sock");
    const daemonSock = join(dir, "cmux-app.sock");
    const appServer = await listenUnix(appSock, (frame) => {
      if (frame.method === "agent.acpmux") {
        return { id: frame.id, ok: true, result: { socket_path: join(dir, "acpmux.sock"), daemon_socket_path: daemonSock } };
      }
      return { id: frame.id, ok: false, error: { code: "unknown" } };
    });
    const daemonServer = await listenUnix(daemonSock, (frame) => {
      if (frame.cmd === "identify") {
        return { id: frame.id, ok: true, data: { app: "cmux-tui", protocol: 12, session: "cmux-app", generation: 2 } };
      }
      if (frame.cmd === "list-workspaces") {
        return { id: frame.id, ok: true, data: { workspaces: [] } };
      }
      return { id: frame.id, ok: true, data: {} };
    });
    try {
      const env = { HOME: dir };
      assert.deepEqual(resolveCmuxNextAppSockets(env, dir), [appSock]);
      assert.equal(hasAnyCmuxSocket(env, dir), true);
      const detected = await detectCmuxBackend(env, dir);
      assert.equal(detected?.kind, "cmux-next");
      assert.equal(detected?.daemonSocket, daemonSock);
      assert.equal(detected?.appSocket, appSock);

      const req = openCmuxTuiRequests(socketConnector(daemonSock));
      const ws = await req.request("list-workspaces");
      assert.deepEqual(ws, { workspaces: [] });
      req.close();
    } finally {
      appServer.close();
      daemonServer.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("detectCmuxBackend prefers live classic cmux over a side-by-side cmux-next debug build, falling back when classic stops", async () => {
    const dir = mkdtempSync(join(tmpdir(), "kevin-cmux-sidebyside-"));
    const classicDir = join(dir, ".local", "state", "cmux");
    const nextDir = join(dir, ".local", "state", "cmux-next");
    mkdirSync(classicDir, { recursive: true });
    mkdirSync(nextDir, { recursive: true });
    const classicSock = join(classicDir, "cmux.sock");
    const debugAppSock = join(nextDir, "cmux-debug-next.sock");
    const daemonSock = join(dir, "cmux-app-next.sock");
    const classicServer = await listenUnix(classicSock, () => null);
    const appServer = await listenUnix(debugAppSock, (frame) =>
      frame.method === "agent.acpmux"
        ? { id: frame.id, ok: true, result: { daemon_socket_path: daemonSock } }
        : { id: frame.id, ok: false },
    );
    const daemonServer = await listenUnix(daemonSock, (frame) =>
      frame.cmd === "identify"
        ? { id: frame.id, ok: true, data: { app: "cmux-tui", protocol: 12, session: "cmux-app-next", generation: 1 } }
        : { id: frame.id, ok: true, data: {} },
    );
    try {
      const env = { HOME: dir };
      const whileClassicLive = await detectCmuxBackend(env, dir);
      assert.equal(whileClassicLive?.kind, "classic");
      assert.equal(whileClassicLive?.socket, classicSock);

      await new Promise((resolve) => classicServer.close(resolve));
      const afterClassicStops = await detectCmuxBackend(env, dir);
      assert.equal(afterClassicStops?.kind, "cmux-next");
      assert.equal(afterClassicStops?.daemonSocket, daemonSock);
      assert.equal(afterClassicStops?.appSocket, debugAppSock);
    } finally {
      appServer.close();
      daemonServer.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("hookSessions reads ~/.cmux/sessions/<machine>.jsonl ledger and respects end & non-interactive entries", async () => {
    const home = mkdtempSync(join(tmpdir(), "kevin-cmux-ledger-"));
    const ledgerDir = join(home, ".cmux", "sessions");
    mkdirSync(ledgerDir, { recursive: true });
    const termSurface = cmuxNextUUID("term", "term_abc123");
    const endedSurface = cmuxNextUUID("term", "term_ended");
    const lines = [
      JSON.stringify({
        v: 1,
        event: "start",
        harness: "claude",
        session: "11111111-2222-4333-8444-555555555555",
        at_ms: 1700000000000,
        pid: 4242,
        cwd: "/tmp/kevin",
        cmux: { terminal: "term_abc123" },
        transcript: "/tmp/claude.jsonl",
        interactive: true,
      }),
      JSON.stringify({
        v: 1,
        event: "start",
        harness: "codex",
        session: "22222222-2222-4333-8444-555555555555",
        at_ms: 1700000001000,
        pid: 4243,
        cmux: { terminal: "term_ended" },
        interactive: true,
      }),
      JSON.stringify({
        v: 1,
        event: "end",
        harness: "codex",
        session: "22222222-2222-4333-8444-555555555555",
        at_ms: 1700000002000,
        pid: 4243,
        cmux: { terminal: "term_ended" },
        interactive: true,
      }),
    ];
    writeFileSync(join(ledgerDir, "Dunkin.jsonl"), `${lines.join("\n")}\n`, "utf8");
    const prevEnv = process.env.CMUX_SESSIONS_DIR;
    delete process.env.CMUX_SESSIONS_DIR;
    try {
      const seeder = hookSessions({
        home,
        starts: async (pids) => new Map(pids.map((p) => [p, { start: 1700000000, isForeground: true }])),
        surfaceOf: async (pid) => (pid === 4242 ? termSurface : endedSurface),
      });
      const listed = await seeder.listed();
      assert.ok(listed.includes(termSurface));
      const seeds = await seeder.read([termSurface, endedSurface]);
      assert.equal(seeds.get(termSurface)?.kind, "claude");
      assert.equal(seeds.get(termSurface)?.id, "11111111-2222-4333-8444-555555555555");
      assert.equal(seeds.get(endedSurface), undefined);
    } finally {
      if (prevEnv !== undefined) process.env.CMUX_SESSIONS_DIR = prevEnv;
      rmSync(home, { recursive: true, force: true });
    }
  });
});
