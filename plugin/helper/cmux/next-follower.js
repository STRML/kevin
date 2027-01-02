// Watches cmux-next (`cmux-tui` daemon v12 + optional macOS app socket) for Agent
// Notifications, Statuses, and Summaries while no phone is connected.
// Feeds the exact same PaneBook, cmuxNotifier, cmuxStatuses, and cmuxSummaries
// pipeline as classic cmux (`follower.js`).

import { setTimeout as delay } from "node:timers/promises";

import { withSeed } from "./hook-sessions.js";
import { CMUX_SESSION } from "./notifier.js";
import { agentKindNamed, holdsDialog, isDialog, noticeClass } from "./signals.js";
import { cmuxNextUUID, isRefusal, openCmuxTuiRequests, openRequests } from "./socket.js";
import { adoptSeeds, alarm, report, resolvedKind, seedsFor, statusItems } from "./follower.js";

function mapAgentState(raw) {
  const state = typeof raw === "string" ? raw.trim().toLowerCase() : "";
  if (state === "running" || state === "working" || state === "thinking" || state === "active") {
    return { programState: "working", activity: "strong", hookEvent: null };
  }
  if (
    state === "blocked" ||
    state === "waiting" ||
    state === "needs_input" ||
    state === "needs-input" ||
    state === "question" ||
    state === "permission" ||
    state === "approval"
  ) {
    return { programState: "blocked", activity: "request", hookEvent: null };
  }
  if (state === "error" || state === "failed") {
    return { programState: "error", activity: null, hookEvent: "StopFailure" };
  }
  if (state === "idle" || state === "done" || state === "completed" || state === "stopped") {
    return { programState: "idle", activity: null, hookEvent: "Stop" };
  }
  return { programState: undefined, activity: null, hookEvent: null };
}

function normalizeProgramStatus(ps) {
  if (ps === null) return "clear";
  if (typeof ps === "string" && ps !== "") return ps.toLowerCase();
  if (typeof ps === "object" && typeof ps.state === "string" && ps.state !== "") {
    return ps.state.toLowerCase();
  }
  return undefined;
}

function surfaceIdForTab(tab) {
  if (typeof tab?.terminal_id === "string" && tab.terminal_id !== "") {
    return cmuxNextUUID("term", tab.terminal_id);
  }
  const acpSession = tab?.conversation?.agent_session?.session;
  if (typeof acpSession === "string" && acpSession !== "") {
    return cmuxNextUUID("acpmux", acpSession);
  }
  if (typeof tab?.tab_resource_id === "string" && tab.tab_resource_id !== "") {
    return cmuxNextUUID("tab", tab.tab_resource_id);
  }
  if (Number.isSafeInteger(tab?.surface)) {
    return cmuxNextUUID("surface", String(tab.surface));
  }
  return null;
}

function flattenWorkspaces(data) {
  const terminals = [];
  const surfaceNumToUuid = new Map();
  const workspaces = Array.isArray(data?.workspaces) ? data.workspaces : [];
  for (const workspace of workspaces) {
    const screens = Array.isArray(workspace?.screens) ? workspace.screens : [];
    for (const screen of screens) {
      const panes = Array.isArray(screen?.panes) ? screen.panes : [];
      for (const pane of panes) {
        const tabs = Array.isArray(pane?.tabs) ? pane.tabs : [];
        for (const tab of tabs) {
          if (tab?.dead === true) continue;
          const kind = typeof tab?.kind === "string" ? tab.kind : "pty";
          if (kind !== "pty" && kind !== "conversation" && kind !== "remote-terminal") continue;
          const id = surfaceIdForTab(tab);
          if (!id) continue;
          if (Number.isSafeInteger(tab.surface)) surfaceNumToUuid.set(tab.surface, id);
          const acp = tab?.conversation?.agent_session;
          const agentSource =
            (typeof acp?.harness === "string" && acp.harness) ||
            (typeof tab?.agent === "string" && tab.agent) ||
            null;
          terminals.push({
            id,
            surfaceNum: Number.isSafeInteger(tab.surface) ? tab.surface : null,
            terminalId: typeof tab.terminal_id === "string" ? tab.terminal_id : null,
            tabKind: kind,
            acpmuxSession: typeof acp?.session === "string" ? acp.session : null,
            agent_source: agentSource,
            current_directory: typeof tab.cwd === "string" ? tab.cwd : "",
            title: typeof tab.title === "string" && tab.title !== "" ? tab.title : (typeof tab.name === "string" ? tab.name : ""),
            programStatus: normalizeProgramStatus(tab.program_status),
          });
        }
      }
    }
  }
  return { terminals, surfaceNumToUuid };
}

function noticesFromNext(list, surfaceNumToUuid) {
  const notices = new Map();
  const outranks = (notice, other) => {
    if (other === undefined) return true;
    const isClear = notice.class !== null;
    if (isClear !== (other.class !== null)) return isClear;
    return notice.createdAt > other.createdAt;
  };
  for (const entry of Array.isArray(list?.notifications) ? list.notifications : []) {
    if (typeof entry?.id !== "string") continue;
    let surface = null;
    if (typeof entry.terminal_id === "string" && entry.terminal_id !== "") {
      surface = cmuxNextUUID("term", entry.terminal_id);
    } else if (Number.isSafeInteger(entry.surface)) {
      surface = surfaceNumToUuid.get(entry.surface) ?? null;
    }
    if (!surface) continue;
    const createdAt = Number.isFinite(entry.created_at_ms) ? entry.created_at_ms : Date.now();
    const subtitle = typeof entry.subtitle === "string" ? entry.subtitle : null;
    const body = typeof entry.body === "string" ? entry.body : null;
    let cls = noticeClass(subtitle, body);
    if (cls === null) {
      if (entry.question != null) cls = "question";
      else if (entry.approval != null) cls = "permission";
      else if (entry.level === "error") cls = "error";
    }
    const notice = {
      id: entry.id,
      class: cls,
      subtitle,
      createdAt,
      read: entry.acknowledged === true,
      body,
    };
    if (outranks(notice, notices.get(surface))) notices.set(surface, notice);
  }
  return notices;
}

/**
 * Watches one live `cmux-next` (`cmux-tui` daemon v12 + optional macOS app socket)
 * until disconnected or aborted.
 */
export async function watchCmuxNext({
  directory,
  daemonConnect,
  appConnect = null,
  book,
  notifier,
  listener,
  summaries,
  statuses,
  seeder,
  userActive,
  timings,
  signal,
  say,
  complain,
  health,
  onSettled,
}) {
  const due = alarm();
  let seeds = new Map();
  const judged = new Map();
  let surfaceNumToUuid = new Map();
  const ending = new AbortController();
  const end = () => ending.abort();
  signal.addEventListener("abort", end, { once: true });

  let queue = Promise.resolve();
  const enqueue = (work) => {
    queue = queue
      .then(() => (ending.signal.aborted ? undefined : work()))
      .catch((error) => say(`could not process cmux-next event: ${error.message}`));
    return queue;
  };

  let appRequests = null;
  const fetchFeed = () => {
    if (!appConnect) return Promise.resolve({ items: [] });
    if (appRequests === null || appRequests.isClosed) {
      appRequests = openRequests(appConnect);
    }
    return appRequests.request("feed.list", { pending_only: true }, { giveUpMs: 1000 }).catch(() => ({ items: [] }));
  };

  const resolveEventSurface = (frame) => {
    if (typeof frame?.terminal_id === "string" && frame.terminal_id !== "") {
      return cmuxNextUUID("term", frame.terminal_id);
    }
    if (Number.isSafeInteger(frame?.surface)) {
      return surfaceNumToUuid.get(frame.surface) ?? null;
    }
    return null;
  };

  const handleEvent = (frame) => {
    const ev = frame?.event;
    if (ev === "agent-changed") {
      enqueue(async () => {
        const surface = resolveEventSurface(frame);
        if (!surface) {
          due.wake();
          return;
        }
        const mapped = mapAgentState(frame.state);
        const kind = agentKindNamed(frame.agent) ?? agentKindNamed(frame.source);
        const sessionId = typeof frame.agent_session_id === "string" && frame.agent_session_id !== ""
          ? frame.agent_session_id
          : (typeof frame.session === "string" && frame.session !== "" ? frame.session : null);
        const at = Number.isFinite(frame.updated_at_ms) ? frame.updated_at_ms : Date.now();
        await book.note({
          surface,
          kind,
          pid: null,
          lastingProcess: false,
          activity: mapped.activity,
          programState: mapped.programState,
          session: sessionId ? { id: sessionId, workstream: null, cwd: null } : null,
          hookEvent: mapped.hookEvent,
          seededSession: seeds.get(surface) ?? null,
          at,
        });
        due.wake();
      });
    } else if (ev === "program-status-changed") {
      enqueue(async () => {
        const surface = resolveEventSurface(frame);
        if (!surface) return;
        const programState = normalizeProgramStatus(frame.program_status);
        if (programState === undefined) return;
        await book.note({
          surface,
          kind: null,
          pid: null,
          lastingProcess: true,
          activity: null,
          programState,
          session: null,
          at: Date.now(),
        });
        due.wake();
      });
    } else if (ev === "notification" || ev === "surface-exited" || ev === "workspace-changed") {
      due.wake();
    }
  };

  const conn = openCmuxTuiRequests(daemonConnect, { onEvent: handleEvent });
  signal.addEventListener("abort", conn.close, { once: true });

  let failure = null;
  conn.closed.then((reason) => {
    if (!ending.signal.aborted) {
      failure = reason;
      health.dropped();
      due.wake();
    }
  });

  try {
    const info = await conn.request("identify");
    if (info?.app !== "cmux-tui") {
      throw new Error("socket is not a cmux-tui daemon");
    }
    const bootId = `cmux-next:${info.session_id || info.session || "default"}:${info.generation ?? info.pid ?? 0}`;
    complain(`connected to cmux-next ${bootId}`);
    book.enter(bootId);
    health.opened();

    await conn.request("set-client-info", {
      name: "kevin-helper",
      kind: "mobile",
      capabilities: ["conversation-tabs-v1", "agent-session-tabs-v1"],
    }).catch(() => {});

    await conn.request("subscribe", { tree_events: "coarse" }).catch(() => {});

    let isFirst = true;
    while (!ending.signal.aborted && failure === null) {
      await queue;
      const boot = book.boot;
      let wsData;
      let notifData;
      try {
        [wsData, notifData] = await Promise.all([
          conn.request("list-workspaces"),
          conn.request("list-notifications", { limit: 256 }).catch(() => ({ notifications: [] })),
        ]);
      } catch (error) {
        if (isRefusal(error) || conn.isClosed) throw error;
        complain(error.message);
        await delay(timings.pollMs, undefined, { signal: ending.signal }).catch(() => {});
        continue;
      }
      await queue;
      if (ending.signal.aborted || failure !== null) break;
      if (book.boot !== boot) continue;

      const flattened = flattenWorkspaces(wsData);
      surfaceNumToUuid = flattened.surfaceNumToUuid;
      const terminals = flattened.terminals;
      const notices = noticesFromNext(notifData, surfaceNumToUuid);

      // Sync any daemon-reported program_status into PaneBook.
      for (const terminal of terminals) {
        if (terminal.programStatus !== undefined) {
          const prior = book.paneFor(terminal.id);
          if (prior.programState !== terminal.programStatus) {
            await book.note({
              surface: terminal.id,
              kind: agentKindNamed(terminal.agent_source),
              pid: null,
              lastingProcess: true,
              activity: null,
              programState: terminal.programStatus,
              session: null,
              at: Date.now(),
            });
          }
        }
      }

      book.keepOnly(new Set(terminals.map((terminal) => terminal.id.toUpperCase())));
      const read = await seedsFor(terminals, { directory, seeder }).catch(() => new Map());
      if (book.boot !== boot) continue;
      await enqueue(() => adoptSeeds(read, { book, judged, boot }));
      if (book.boot !== boot) continue;
      seeds = read;

      const activeTerminals = notifier.sessionNamed(CMUX_SESSION).terminals;
      const hasUnreadNotice = [...notices.values()].some((notice) => notice.read === false);
      const hasOpenDialog = terminals.some((terminal) => {
        if (activeTerminals.get(terminal.id)?.turns?.phase === "blocked") return true;
        const surface = terminal.id.toUpperCase();
        const pane = withSeed(book.paneFor(surface), seeds.get(surface));
        const kind = resolvedKind(pane, terminal);
        return holdsDialog({ ...pane, kind });
      });
      const hasPendingDone = terminals.some((terminal) => {
        const turns = activeTerminals.get(terminal.id)?.turns;
        if (turns?.phase === "done" && turns.seen < turns.turn) return true;
        const surface = terminal.id.toUpperCase();
        const pane = withSeed(book.paneFor(surface), seeds.get(surface));
        const since = turns?.since ?? 0;
        if (pane.stopAt > since) return true;
        if ((pane.programState === "idle" || pane.programState === "done") && (pane.programAt ?? 0) > since) return true;
        if (pane.entry?.hookEvent === "Stop" && (pane.entry?.updatedAt ?? 0) > since) return true;
        return false;
      });
      const userPresent = hasUnreadNotice || hasOpenDialog || hasPendingDone ? await userActive() : false;

      const records = new Map();
      for (const terminal of terminals) {
        const surface = terminal.id.toUpperCase();
        const pane = withSeed(book.paneFor(surface), seeds.get(surface));
        records.set(terminal.id, {
          ...pane,
          kind: resolvedKind(pane, terminal),
          cwd: terminal.current_directory || null,
          title: terminal.title,
          notice: notices.get(surface) ?? null,
          agyPrompt: null,
          agyScreenClearedAt: 0,
          watched: userPresent === true,
          since: book.since,
          surface,
          feed: fetchFeed,
          current: () => {
            const live = withSeed(book.paneFor(surface), seeds.get(surface));
            return { ...live, agyPrompt: null, agyScreenClearedAt: 0 };
          },
        });
      }

      report(notifier, book, records, isFirst);
      listener?.updated({ boot: book.boot, inventory: records });
      const items = statusItems(notifier, records);
      statuses.refresh(book.boot, items);
      summaries.refresh(book.boot, items.filter(({ pane }) => pane.kind !== null));
      isFirst = false;
      book.save();
      onSettled();

      await delay(timings.refreshGapMs, undefined, { signal: ending.signal }).catch(() => {});
      if (!ending.signal.aborted && failure === null) await due.wait(timings.pollMs);
    }
    if (failure !== null) throw failure;
  } finally {
    signal.removeEventListener("abort", end);
    signal.removeEventListener("abort", conn.close);
    end();
    conn.close();
    appRequests?.close();
    await queue;
    summaries.clear();
    statuses.clear();
    notifier.noteEnded(CMUX_SESSION);
    listener?.ended();
  }
}
