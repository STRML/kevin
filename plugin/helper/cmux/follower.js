// Watches cmux for Agent Notifications while no phone is connected (ADR 0070).
// Events only say when to look: what is sent comes from cmux's own list of
// unread notifications, so a restart or a lost event replays nothing.

import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

import { registeredSessions } from "../shared/delivery/registrations.js";
import { normalizeTmuxSocketName } from "../tmux/socket-name.js";
import { processInspector, userActivityReader } from "./host.js";
import { CMUX_SESSION, cmuxNotifier, wantsCmuxFollower } from "./notifier.js";
import { PaneBook } from "./panes.js";
import { agentKindNamed, noticesBySurface, paneSignal } from "./signals.js";
import { CmuxRefusedError, CmuxRequestError, openEventStream, openRequests, socketConnector } from "./socket.js";

const TIMINGS = {
  pollMs: 2000,
  reconcileMs: 3000,
  retryDelayMs: 3000,
  retryCeilingMs: 60_000,
  refreshGapMs: 250,
};
const EVENT_CATEGORIES = ["agent", "sidebar", "notification", "surface", "terminal"];
const NO_SERVER_CODES = new Set(["ENOENT", "ENOTDIR", "ECONNREFUSED", "ENOTSOCK"]);

const coveredByTmux = (directory) => (verdict) =>
  verdict.tmux !== null &&
  registeredSessions(directory).some(
    (name) => name.startsWith("tmux/") && normalizeTmuxSocketName(name.slice("tmux/".length)) === verdict.tmux,
  );

const wakesALook = (event, signal) =>
  event.name?.startsWith("notification.") ||
  event.name?.startsWith("surface.") ||
  signal?.activity === "strong" ||
  signal?.programState === "blocked";

async function snapshot(requests, { userActive, complain, book }) {
  // Focus only holds a push back, so a cmux that will not say counts nothing as seen.
  const focusRead = (method) =>
    requests.request(method).catch((error) => {
      if (!(error instanceof CmuxRequestError)) throw error;
      complain(error.message);
      return null;
    });
  const [inventory, list, windows, identity] = await Promise.all([
    requests.request("mobile.workspace.list"),
    requests.request("notification.list"),
    focusRead("window.list"),
    focusRead("system.identify"),
  ]);
  const frontmost = windows?.windows?.some((window) => window.key === true) === true;
  const focused = frontmost ? (identity?.focused?.surface_id?.toUpperCase() ?? null) : null;
  const terminals = (inventory?.workspaces ?? [])
    .flatMap((workspace) => workspace.terminals ?? [])
    .filter((terminal) => typeof terminal.id === "string");
  const notices = noticesBySurface(list?.notifications);
  // Presence only matters to a notice nobody has read, or an open dialog.
  const isInView = terminals.some((terminal) => terminal.id.toUpperCase() === focused);
  const isWaiting = notices.get(focused)?.read === false || book.paneFor(focused).programState === "blocked";
  const watched = isInView && isWaiting && (await userActive()) ? focused : null;
  return { terminals, notices, watched };
}

function paneRecords({ terminals, notices, watched }, book) {
  const records = new Map();
  for (const terminal of terminals) {
    const surface = terminal.id.toUpperCase();
    const pane = book.paneFor(surface);
    records.set(terminal.id, {
      ...pane,
      kind: agentKindNamed(terminal.agent_source) ?? pane.kind,
      cwd: terminal.current_directory || null,
      notice: notices.get(surface) ?? null,
      watched: surface === watched,
      since: book.since,
    });
  }
  return records;
}

/** One connection to cmux, from its ack until either side drops it. */
async function watch({ directory, connect, book, notifier, userActive, timings, signal, say, complain, onSettled }) {
  const kicked = { wake: () => {} };
  let queue = Promise.resolve();
  const early = [];
  let take = (event) => early.push(event);

  const resumeAfter = book.seq === null ? {} : { after_seq: book.seq };
  const stream = openEventStream(
    connect,
    { categories: EVENT_CATEGORIES, include_heartbeats: true, ...resumeAfter },
    (event) => take(event),
  );
  let requests = null;
  const end = () => {
    stream.close();
    requests?.close();
  };
  signal.addEventListener("abort", end, { once: true });
  let ended = null;
  try {
    const ack = await stream.acknowledged;
    book.enter(ack.boot_id);
    if (ack.resume?.gap === true) book.forgetProgramStates();
    say(`connected to cmux ${ack.boot_id}`);
    take = (event) => {
      if (event.boot_id !== ack.boot_id) return;
      queue = queue
        .then(async () => {
          const news = paneSignal(event);
          if (news !== null) await book.note(news);
          book.noteSequence(event.seq);
          if (wakesALook(event, news)) kicked.wake();
        })
        .catch((error) => say(`could not read an event: ${error.message}`));
    };
    early.splice(0).forEach(take);
    stream.closed.then((reason) => {
      ended = reason;
      kicked.wake();
    });

    requests = openRequests(connect);
    let isFirst = true;
    while (!signal.aborted && ended === null && wantsCmuxFollower(directory)) {
      await queue;
      const state = await snapshot(requests, { userActive, complain, book });
      await queue;
      if (signal.aborted) break;
      book.keepOnly(new Set(state.terminals.map((terminal) => terminal.id.toUpperCase())));
      const records = paneRecords(state, book);
      if (isFirst) notifier.noteConnected(CMUX_SESSION, ack.boot_id, records);
      else notifier.foldSnapshot(CMUX_SESSION, notifier.sessionNamed(CMUX_SESSION), records, { settled: false, armUnchanged: false });
      isFirst = false;
      book.save();
      onSettled();
      await delay(timings.refreshGapMs, undefined, { signal }).catch(() => {});
      await new Promise((resolve) => {
        const timer = setTimeout(resolve, timings.pollMs);
        kicked.wake = () => {
          clearTimeout(timer);
          resolve();
        };
        if (signal.aborted || ended !== null) kicked.wake();
      });
    }
    if (ended !== null) throw ended;
  } finally {
    signal.removeEventListener("abort", end);
    end();
    await queue;
    notifier.noteEnded(CMUX_SESSION);
  }
}

/**
 * Follows cmux while a device is registered for it, sending through the Helper's
 * delivery. Everything but `directory` and `log` has the Mac's own default.
 */
export function start({
  directory,
  log = () => {},
  socketPath,
  connect = socketConnector(socketPath),
  inspectProcess = processInspector(),
  userActive = userActivityReader(),
  sendAlert,
  retryTimers,
  timings = {},
}) {
  const pace = { ...TIMINGS, ...timings };
  const stopping = new AbortController();
  const { signal } = stopping;
  let said = null;
  const say = (line) => {
    if (line === said) return;
    said = line;
    log(`cmux: ${line}`);
  };
  const complained = new Set();
  const complain = (line) => {
    if (complained.has(line)) return;
    complained.add(line);
    log(`cmux: ${line}`);
  };
  const book = new PaneBook({
    path: join(directory, "cmux", "panes.json"),
    inspectProcess: async (pid) => {
      const verdict = await inspectProcess(pid);
      if (verdict?.unreadable) complain("cannot read a pane process's environment, so its pane is left to herdr-core");
      return verdict;
    },
    isCoveredElsewhere: coveredByTmux(directory),
  });
  const notifier = cmuxNotifier({ directory, log, retryTimers, sendAlert });

  const describe = (error) => {
    if (error instanceof CmuxRefusedError) {
      return "cmux refused the connection. Set cmux Settings > Automation > Socket Control Mode to Automation; nothing here changes it";
    }
    if (NO_SERVER_CODES.has(error.code)) return "waiting for cmux to run";
    return `lost cmux: ${error.message}`;
  };

  const run = async () => {
    let wait = pace.retryDelayMs;
    while (!signal.aborted) {
      if (!wantsCmuxFollower(directory)) {
        await delay(pace.reconcileMs, undefined, { signal }).catch(() => {});
        continue;
      }
      try {
        await watch({
          directory,
          connect,
          book,
          notifier,
          userActive,
          timings: pace,
          signal,
          say,
          complain,
          onSettled: () => {
            wait = pace.retryDelayMs;
          },
        });
      } catch (error) {
        if (signal.aborted) break;
        say(describe(error));
        await delay(wait, undefined, { signal }).catch(() => {});
        wait = Math.min(wait * 2, pace.retryCeilingMs);
      }
    }
  };
  const done = run();

  return {
    stop() {
      stopping.abort();
      return done;
    },
  };
}
