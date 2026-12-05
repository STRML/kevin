// A cmux socket over loopback TCP, with the request, response and event shapes
// measured on cmux 0.65.2.

import { createConnection, createServer } from "node:net";
import { randomUUID } from "node:crypto";

export const surfaceId = (name) => `00000000-0000-4000-8000-0000000000${name.charCodeAt(0).toString(16)}`;

export class FakeCmux {
  bootId = randomUUID();
  seq = 100;
  notifications = [];
  panes = new Map();
  focused = null;
  frontmost = true;
  snapshots = 0;
  connections = 0;
  requests = [];
  streamParams = [];
  gapNext = false;
  refusal = null;
  failing = new Set();
  failureCode = "method_not_found";
  /** How many replayed events fit before cmux finds the socket full and closes it. */
  replayLimit = Infinity;
  /** Closes a subscription before it is acknowledged. */
  rejectStreams = false;
  afterAck = () => {};
  answerDelayMs = 0;
  slow = new Map();
  /** Events are retained and counted but not yet written to subscribers. */
  holding = false;
  feedItems = [];
  screens = new Map();
  screenEnabled = false;
  screenReads = [];
  #requestSockets = new Set();
  #retained = [];
  #sockets = new Set();
  #streams = new Map();
  #server = null;
  #clock = Date.now();
  port = null;

  addPane(name, { source = "claude_code", cwd = `/Users/someone/work/${name}`, title = "" } = {}) {
    this.panes.set(surfaceId(name), { source, cwd, title });
  }

  rename(name, title) {
    this.panes.get(surfaceId(name)).title = title;
  }

  setScreen(name, text) {
    this.screenEnabled = true;
    this.screens.set(surfaceId(name), text);
  }

  clearScreen(name) {
    this.screens.set(surfaceId(name), "");
  }

  async start() {
    this.#server = createServer((socket) => this.#serve(socket));
    await new Promise((done) => this.#server.listen(this.port ?? 0, "127.0.0.1", done));
    this.port = this.#server.address().port;
  }

  async stop() {
    for (const socket of this.#sockets) socket.destroy();
    this.#sockets.clear();
    this.#streams.clear();
    await new Promise((done) => this.#server.close(done));
  }

  connect = () => createConnection({ port: this.port, host: "127.0.0.1" });

  now() {
    this.#clock = Math.max(Date.now(), this.#clock + 1);
    return new Date(this.#clock).toISOString();
  }

  notify(pane, subtitle, { read = false, body = "secret transcript text" } = {}) {
    const surface = surfaceId(pane);
    const created = this.now();
    this.remove(pane);
    const entry = {
      id: randomUUID(),
      workspace_id: surfaceId("w"),
      surface_id: surface,
      title: "private title",
      subtitle,
      body,
      created_at: created,
      is_read: read,
    };
    this.notifications.unshift(entry);
    this.event("notification.created", "notification", surface, { notification_id: entry.id });
  }

  read(pane) {
    for (const entry of this.notifications) {
      if (entry.surface_id === surfaceId(pane)) entry.is_read = true;
    }
  }

  remove(pane) {
    this.notifications = this.notifications.filter((entry) => entry.surface_id !== surfaceId(pane));
  }

  hook(pane, name, pid = 100, source = "claude", extra = {}) {
    this.event(`agent.hook.${name}`, "agent", surfaceId(pane), {
      _source: source,
      _ppid: pid,
      hook_event_name: name,
      surface_id: surfaceId(pane),
      phase: "received",
      ...extra,
    });
  }

  running(pane, pid = 100) {
    this.event("sidebar.metadata.updated", "sidebar", null, {
      command: "set_status",
      args: `claude_code Running --icon=bolt.fill --tab=${surfaceId("w")} --panel=${surfaceId(pane)} --pid=${pid} --work=running`,
    });
  }

  program(pane, state, id = "") {
    const record = state === "clear" ? null : { id, kind: "none", progress: null, state, updated_seq: this.seq };
    const root = { id: "", kind: "none", progress: null, state: "working", updated_seq: this.seq };
    // A child is listed first, so only its missing id can pick out the root.
    const records = [...(record === null ? [] : [record]), ...(id === "" ? [] : [root])];
    this.event("program_status.changed", "terminal", surfaceId(pane), {
      event: state === "clear" ? "clear" : "report",
      id,
      record,
      records,
      records_total: records.length,
      snapshot_count: 1,
      snapshot_index: 0,
    });
  }

  event(name, category, surface, payload) {
    this.seq += 1;
    const frame = {
      type: "event",
      protocol: "cmux-events",
      version: 1,
      boot_id: this.bootId,
      seq: this.seq,
      id: `${this.bootId}-${this.seq}`,
      name,
      category,
      source: "test",
      occurred_at: this.now(),
      surface_id: surface,
      workspace_id: surfaceId("w"),
      pane_id: null,
      window_id: null,
      payload,
    };
    this.#retained.push(frame);
    for (const [stream, accepts] of this.#streams) {
      if (!this.holding && accepts(frame)) stream.write(`${JSON.stringify(frame)}\n`);
    }
  }

  async restart() {
    await this.stop();
    this.bootId = randomUUID();
    this.seq = 0;
    this.#retained = [];
    await this.start();
  }

  /** A new cmux behind the same socket: new boot, new sequence, streams cut. */
  reboot() {
    this.bootId = randomUUID();
    this.seq = 0;
    this.#retained = [];
    this.cutStreams();
  }

  dropStreams() {
    this.gapNext = true;
    for (const stream of this.#streams.keys()) stream.destroy();
    this.#streams.clear();
  }

  /** Closes every event stream, losing nothing it retains. */
  cutStreams() {
    for (const stream of this.#streams.keys()) stream.destroy();
    this.#streams.clear();
  }

  /** What cmux does to a request connection left idle. */
  cutRequests() {
    for (const socket of this.#requestSockets) socket.destroy();
    this.#requestSockets.clear();
  }

  heartbeat() {
    this.sendRaw(
      `${JSON.stringify({ type: "heartbeat", protocol: "cmux-events", version: 1, boot_id: this.bootId, latest_seq: this.seq })}\n`,
    );
  }

  sendRaw(line) {
    for (const stream of this.#streams.keys()) stream.write(line);
  }

  get streaming() {
    return this.#streams.size > 0;
  }

  #serve(socket) {
    this.connections += 1;
    this.#sockets.add(socket);
    socket.on("error", () => {});
    socket.on("close", () => {
      this.#sockets.delete(socket);
      this.#streams.delete(socket);
    });
    let buffer = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffer += chunk;
      let end;
      while ((end = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, end);
        buffer = buffer.slice(end + 1);
        this.#answer(socket, JSON.parse(line));
      }
    });
  }

  #answer(socket, { id, method, params }) {
    this.requests.push(method);
    if (this.refusal !== null) {
      socket.write(`${this.refusal}\n`);
      return;
    }
    if (method === "events.stream") {
      this.streamParams.push(params);
      if (this.rejectStreams) {
        socket.destroy();
        return;
      }
      // cmux's rule: a name filter and a category filter both narrow, replay included.
      const names = params.names ?? [];
      const categories = params.categories ?? [];
      const accepts = (frame) =>
        (names.length === 0 || names.includes(frame.name)) &&
        (categories.length === 0 || categories.includes(frame.category));
      const after = params.after_seq;
      // A gap has lost what would have been replayed.
      const gapNow = this.gapNext;
      const replayed =
        gapNow || after === undefined ? [] : this.#retained.filter((frame) => frame.seq > after && accepts(frame));
      this.gapNext = false;
      socket.write(
        `${JSON.stringify({
          type: "ack",
          protocol: "cmux-events",
          version: 1,
          boot_id: this.bootId,
          replay_count: replayed.length,
          heartbeat_interval_seconds: 15,
          resume: { after_seq: after ?? null, gap: gapNow, latest_seq: this.seq, oldest_seq: 1, next_seq: this.seq + 1 },
        })}\n`,
      );
      const fits = replayed.slice(0, this.replayLimit);
      const lines = fits.map((frame) => `${JSON.stringify(frame)}\n`).join("");
      if (fits.length < replayed.length) {
        socket.end(lines);
        return;
      }
      socket.write(lines);
      this.#streams.set(socket, accepts);
      this.afterAck();
      return;
    }
    this.#requestSockets.add(socket);
    const results = {
      "mobile.workspace.list": () => {
        this.snapshots += 1;
        return {
          groups: [],
          workspaces: [
            {
              id: surfaceId("w"),
              terminals: [...this.panes].map(([surface, pane]) => ({
                id: surface,
                agent_source: pane.source,
                agent_state: null,
                current_directory: pane.cwd,
                title: pane.title,
                is_focused: this.focused === surface,
              })),
            },
          ],
        };
      },
      "notification.list": () => ({ notifications: this.notifications }),
      "feed.list": () => ({ items: this.feedItems }),
      "window.list": () => ({ windows: [{ id: surfaceId("x"), key: this.frontmost, visible: true }] }),
      "system.identify": () => ({ focused: this.focused === null ? null : { surface_id: this.focused } }),
      ...(this.screenEnabled || this.screens.size > 0
        ? {
            "surface.read_text": () => {
              const surface = params?.surface_id;
              this.screenReads.push(surface);
              return { surface_id: surface, text: this.screens.get(surface) ?? "" };
            },
          }
        : {}),
    };
    const delayMs = this.slow.get(method) ?? this.answerDelayMs;
    if (delayMs > 0) {
      setTimeout(() => this.#reply(socket, id, method, results), delayMs);
      return;
    }
    this.#reply(socket, id, method, results);
  }

  #reply(socket, id, method, results) {
    if (socket.destroyed) return;
    const result = this.failing.has(method) ? undefined : results[method];
    socket.write(
      `${JSON.stringify(
        result ? { id, ok: true, result: result() } : { id, ok: false, error: { code: this.failureCode } },
      )}\n`,
    );
  }
}
