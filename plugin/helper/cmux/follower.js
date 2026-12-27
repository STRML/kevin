// Watches cmux for Agent Notifications while no phone is connected (ADR 0070).
// Events only say when to look: what is sent comes from cmux's own list of
// unread notifications, so a restart or a lost event replays nothing.

import { homedir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

import { registeredSessions } from "../shared/delivery/registrations.js";
import { normalizeTmuxSocketName } from "../tmux/socket-name.js";
import { agyPromptProbe } from "./agy-prompt.js";
import { hookSessions, statusOfEntry, takesSeed, withSeed } from "./hook-sessions.js";
import { processInspector, processStarts, processSurface, userActivityReader } from "./host.js";
import { CMUX_SESSION, cmuxNotifier, includesText, wantsCmuxFollower } from "./notifier.js";
import { PaneBook } from "./panes.js";
import { agentKindNamed, holdsDialog, isDialog, isOmpTitle, noticesBySurface, paneSignal } from "./signals.js";
import { detectCmuxBackend, isRefusal, openEventStream, openRequests, socketConnector } from "./socket.js";
import { cmuxStatuses, cmuxSummaries } from "./summaries.js";
import { watchCmuxNext } from "./next-follower.js";

const TIMINGS = {
  pollMs: 2000,
  reconcileMs: 3000,
  retryDelayMs: 3000,
  retryCeilingMs: 60_000,
  refreshGapMs: 50,
  resubscribeMs: 250,
  catchUpMs: 20,
  steadyMs: 60_000,
  // How long a replay may go nowhere before it is given up.
  stallSkipMs: 60_000,
  agyPromptGraceMs: 250,
  agyScreenPollMs: 350,
  agyUnboundScreenPollMs: 750,
};
// Only what `paneSignal` reads, and the events that bring prompt detection/clearing forward.
// cmux closes a subscriber it cannot write to at once, so less is safer.
const EVENT_NAMES = [
  ...[
    "SessionStart",
    "UserPromptSubmit",
    "PreInvocation",
    "PreToolUse",
    "PostToolUse",
    "Notification",
    "Stop",
    "PermissionRequest",
    "AskUserQuestion",
    "ExitPlanMode",
  ].map((hook) => `agent.hook.${hook}`),
  "sidebar.metadata.updated",
  "program_status.changed",
  "notification.created",
];
// The longest wait between tries at a replay that gets nowhere.
const STALL_WAIT_CEILING_MS = 5000;
const NO_SERVER_CODES = new Set(["ENOENT", "ENOTDIR", "ECONNREFUSED", "ENOTSOCK"]);

const coveredByTmux = (directory) => (verdict) =>
  verdict.tmux !== null &&
  registeredSessions(directory).some(
    (name) => name.startsWith("tmux/") && normalizeTmuxSocketName(name.slice("tmux/".length)) === verdict.tmux,
  );

const wakesALook = (event, signal, priorProgramState, wasWaitingDialog = false) =>
  event.name === "notification.created" ||
  event.name === "agent.hook.PostToolUse" ||
  signal?.activity === "strong" ||
  signal?.activity === "request" ||
  signal?.hookEvent === "Stop" ||
  signal?.hookEvent === "StopFailure" ||
  signal?.hookEvent === "SessionStart" ||
  (wasWaitingDialog && event.name === "sidebar.metadata.updated") ||
  (signal?.programState !== undefined && (signal.programState === "blocked" || signal.programState !== priorProgramState));

async function snapshot(requests) {
  const [inventory, list] = await Promise.all([
    requests.request("mobile.workspace.list"),
    requests.request("notification.list"),
  ]);
  const terminals = (inventory?.workspaces ?? [])
    .flatMap((workspace) => workspace.terminals ?? [])
    .filter((terminal) => typeof terminal.id === "string");
  const notices = noticesBySurface(list?.notifications);
  return { terminals, notices };
}

/**
 * The session each wanted pane holds by cmux's own hook files, with each process
 * the book has not judged yet judged as a report of it would be.
 */
export async function seedsFor(terminals, { directory, seeder }) {
  if (!includesText(directory)) return new Map();
  return seeder.read(terminals.map((terminal) => terminal.id.toUpperCase()));
}

/**
 * Judges the process of each seed that names its pane's session, as a hook's
 * would be. Run in turn with the events, so a hook that comes meanwhile is not
 * written over, and asked again of the book: a hook that came after the seed
 * leaves the pane to itself. Seeds read under one boot are judged only while the
 * book is still on it.
 */
export async function adoptSeeds(seeds, { book, judged, boot }) {
  for (const [surface, seed] of seeds) {
    if (book.boot !== boot || !takesSeed(book.paneFor(surface), seed)) continue;
    const key = `${boot}\u0000${seed.kind}\u0000${seed.pid}`;
    if (judged.get(surface) === key) continue;
    judged.set(surface, key);
    await book.note({ surface, kind: seed.kind, pid: seed.pid, lastingProcess: true, activity: null, session: null, at: seed.updatedAt });
  }
}

export function resolvedKind(pane, terminal) {
  const explicit = pane.session
    ? (pane.kind ?? agentKindNamed(terminal.agent_source))
    : (agentKindNamed(terminal.agent_source) ?? pane.kind);
  if (explicit !== null) return explicit;
  if (pane.programState != null && pane.programState !== "clear" && isOmpTitle(terminal.title)) {
    return "omp";
  }
  return null;
}

function paneRecords({ terminals, notices, userPresent }, book, requests, seedOf, agyStateOf) {
  // A detail is worth no more than the alert's one second, and no connection.
  const feed = () => requests.request("feed.list", { pending_only: true }, { giveUpMs: 1000 });
  const records = new Map();
  for (const terminal of terminals) {
    const surface = terminal.id.toUpperCase();
    const pane = withSeed(book.paneFor(surface), seedOf(surface));
    const agy = agyStateOf(surface);
    records.set(terminal.id, {
      ...pane,
      // The Agent goes with the session in force, a hook's or a live entry's, whatever cmux's own label says.
      kind: resolvedKind(pane, terminal),
      cwd: terminal.current_directory || null,
      title: terminal.title,
      notice: notices.get(surface) ?? null,
      agyPrompt: agy?.agyPrompt ?? null,
      agyScreenClearedAt: agy?.agyScreenClearedAt ?? 0,
      watched: userPresent === true,
      since: book.since,
      surface,
      feed,
      current: () => {
        const live = withSeed(book.paneFor(surface), seedOf(surface));
        const liveAgy = agyStateOf(surface);
        return { ...live, agyPrompt: liveAgy?.agyPrompt ?? null, agyScreenClearedAt: liveAgy?.agyScreenClearedAt ?? 0 };
      },
    });
  }
  return records;
}

function fallbackStatusFor(pane) {
  if (pane.kind === "agy") {
    if (pane.programState === "working" && pane.entry?.hookEvent !== "Stop") return "working";
    return statusOfEntry(pane.entry);
  }
  if (pane.kind === "omp" || pane.kind === null) {
    if (pane.programState === "working") return "working";
    if (isDialog(pane.programState)) return "blocked";
    if (pane.programState === "error" || pane.programState === "failed") return "error";
    if (pane.programState === "idle" || pane.programState === "done") return "idle";
  }
  const programAt = pane.programAt ?? 0;
  const entryAt = pane.entry?.updatedAt ?? 0;
  const stopAt = pane.stopAt ?? 0;
  if (pane.programState === "working" && programAt >= Math.max(entryAt, stopAt)) return "working";
  if ((pane.programState === "idle" || pane.programState === "done") && programAt >= entryAt) return "idle";
  return statusOfEntry(pane.entry);
}

/** The panes whose resolved status is mirrored to cmux/statuses.json. */
export function statusItems(notifier, records) {
  const { terminals } = notifier.sessionNamed(CMUX_SESSION);
  return [...records].flatMap(([address, pane]) => {
    const turns = terminals.get(address)?.turns;
    const hasProgram = pane.programState !== null && pane.programState !== undefined && pane.programState !== "clear";
    if (turns === undefined || pane.excluded || pane.unsure || (pane.kind === null && !hasProgram)) return [];
    const status = turns.agentStatus === "unknown" ? fallbackStatusFor(pane) : turns.agentStatus;
    return [{ surface: pane.surface, status, counters: [turns.turn, turns.episode], pane }];
  });
}

/** A wait that a wake ends early, one asked for before the wait began included. */
export function alarm() {
  let isDue = false;
  let ring = null;
  return {
    wake() {
      isDue = true;
      ring?.();
    },
    async wait(limitMs) {
      if (!isDue) {
        await new Promise((resolve) => {
          const timer = setTimeout(resolve, limitMs);
          ring = () => {
            clearTimeout(timer);
            resolve();
          };
        });
      }
      isDue = false;
      ring = null;
    },
  };
}

/**
 * A replay that delivers nothing, tried again with a growing wait. It may hold a
 * dialog only an event reports, so it is given up only after a long while.
 */
function replayStall({ timings }) {
  let cmuxBoot = null;
  let since = null;
  let tries = 0;
  const startOver = () => {
    since = null;
    tries = 0;
  };
  return {
    /** The wait before the next try, or "skip" once this cmux's replay has been stuck too long. */
    note(isStuck, boot) {
      if (boot !== cmuxBoot) startOver();
      cmuxBoot = boot;
      if (!isStuck) {
        startOver();
        return null;
      }
      since ??= Date.now();
      if (Date.now() - since >= timings.stallSkipMs) {
        startOver();
        return "skip";
      }
      tries += 1;
      return Math.min(timings.resubscribeMs * 2 ** (tries - 1), STALL_WAIT_CEILING_MS);
    },
  };
}

/**
 * The event stream, subscribed again whenever it closes, from the last event
 * received. Throws when cmux is gone or will not serve this process.
 */
async function keepSubscribed({ connect, book, timings, signal, onAck, onEvent, health }) {
  // Past what the book has saved, by the events still waiting to be read.
  let received = { boot: book.boot, seq: book.seq ?? 0 };
  let failureWait = timings.retryDelayMs;
  const stall = replayStall({ timings });
  const pause = (ms) => delay(ms, undefined, { signal }).catch(() => {});
  // A replay read through covers every event up to the sequence its ack named,
  // those not asked for included. A heartbeat's sequence covers no such thing:
  // it counts events still waiting to be written here.
  const advanceTo = (seq) => {
    if (seq <= received.seq) return;
    received.seq = seq;
    health.covered(seq);
  };
  while (!signal.aborted) {
    const after = received.seq;
    let ack = null;
    let delivered = 0;
    let isOutdated = false;
    const finishReplay = () => {
      if (delivered === (ack.replay_count ?? 0)) advanceTo(ack.resume?.latest_seq ?? 0);
    };
    const stream = openEventStream(
      connect,
      { names: EVENT_NAMES, include_heartbeats: true, after_seq: after },
      {
        onAck(frame) {
          // A cursor from another cmux says nothing here: read this one from its start.
          if (after > 0 && frame.boot_id !== received.boot) {
            isOutdated = true;
            received = { boot: frame.boot_id, seq: 0 };
            stream.close();
            return;
          }
          ack = frame;
          received = { boot: frame.boot_id, seq: after };
          health.opened();
          onAck(frame);
          finishReplay();
        },
        onEvent(event) {
          if (ack === null || event.boot_id !== ack.boot_id) return;
          delivered += 1;
          received.seq = Math.max(received.seq, event.seq);
          onEvent(event);
          finishReplay();
        },
      },
    );
    signal.addEventListener("abort", stream.close, { once: true });
    const { reason, isAcknowledged } = await stream.closed;
    signal.removeEventListener("abort", stream.close);
    if (signal.aborted) return;
    if (isOutdated) continue;
    if (!isAcknowledged) {
      if (isRefusal(reason) || NO_SERVER_CODES.has(reason.code)) throw reason;
      health.failed(reason);
      await pause(failureWait);
      failureWait = Math.min(failureWait * 2, timings.retryCeilingMs);
      continue;
    }
    failureWait = timings.retryDelayMs;
    health.dropped();
    const replayCount = ack.replay_count ?? 0;
    const stuck = stall.note(delivered === 0 && replayCount > 0, ack.boot_id);
    if (stuck === "skip") {
      received.seq = ack.resume?.latest_seq ?? received.seq;
      health.skipped(received.seq);
    } else if (stuck !== null) {
      await pause(stuck);
      continue;
    }
    await pause(delivered > 0 && delivered < replayCount ? timings.catchUpMs : timings.resubscribeMs);
  }
}

/** Says when the stream starts dropping and when it has settled, not each time. */
function streamHealth({ steadyMs, log }) {
  let isDropping = false;
  let steady = null;
  return {
    opened() {
      clearTimeout(steady);
      if (!isDropping) return;
      steady = setTimeout(() => {
        isDropping = false;
        log("cmux: the event stream is steady again");
      }, steadyMs);
      steady.unref?.();
    },
    dropped() {
      clearTimeout(steady);
      if (isDropping) return;
      isDropping = true;
      log("cmux: the event stream dropped and is being reopened; cmux's notification list is still read while it answers");
    },
    stop: () => clearTimeout(steady),
  };
}

/**
 * One cmux, for as long as it answers: snapshots on a request connection, woken
 * by an event stream that may close and reopen under them without ending this.
 */
async function watch({ directory, home, connect, book, notifier, summaries, statuses, seeder, userActive, timings, signal, say, complain, health, onSettled }) {
  const due = alarm();
  let seeds = new Map();
  let agyStates = new Map();
  const agyProber = agyPromptProbe({ home, timings });
  const judged = new Map();
  const forget = () => {
    summaries.forget();
    seeder.invalidate();
    agyProber.reset();
  };
  const ending = new AbortController();
  const end = () => ending.abort();
  signal.addEventListener("abort", end, { once: true });
  let queue = Promise.resolve();
  const enqueue = (work) => {
    queue = queue
      .then(() => (ending.signal.aborted ? undefined : work()))
      .catch((error) => say(`could not read an event: ${error.message}`));
    return queue;
  };
  // A request connection serves the cmux whose stream was live while it was open.
  let requests = null;
  let isStreamLive = false;
  const openConnection = () => {
    requests?.connection.close();
    requests = { connection: openRequests(connect), boot: null };
  };

  let failure = null;
  const subscribed = keepSubscribed({
    connect: () => {
      const socket = connect();
      socket.once("close", () => {
        isStreamLive = false;
      });
      return socket;
    },
    book,
    timings,
    signal: ending.signal,
    health: {
      opened: health.opened,
      dropped: health.dropped,
      failed: (reason) => complain(`cannot subscribe to cmux's events: ${reason.message}`),
      covered(seq) {
        const boot = book.boot;
        enqueue(() => book.noteSequence(seq, boot));
      },
      skipped(seq) {
        say(`events up to ${seq} could not be replayed and were skipped`);
        const boot = book.boot;
        enqueue(() => {
          book.noteSequence(seq, boot);
          book.forgetProgramStates(boot);
          forget();
        });
      },
    },
    onAck(ack) {
      isStreamLive = true;
      complain(`connected to cmux ${ack.boot_id}`);
      book.enter(ack.boot_id);
      // In turn, so what an earlier event said cannot return after a gap.
      if (ack.resume?.gap === true) {
        enqueue(() => {
          book.forgetProgramStates(ack.boot_id);
          forget();
        });
      }
      const isUsable = requests !== null && !requests.connection.isClosed;
      if (!isUsable || (requests.boot !== null && requests.boot !== ack.boot_id)) openConnection();
      requests.boot = ack.boot_id;
      due.wake();
    },
    onEvent(event) {
      enqueue(async () => {
        // What an earlier cmux sent says nothing of this one.
        if (event.boot_id !== book.boot) return;
        const news = paneSignal(event);
        const priorPane = news !== null ? book.paneFor(news.surface) : null;
        const priorProgramState = priorPane?.programState;
        const wasWaitingDialog = priorPane !== null && holdsDialog(priorPane);
        if (news !== null) await book.note({ ...news, seededSession: seeds.get(news.surface) ?? null });
        book.noteSequence(event.seq, event.boot_id);
        if (wakesALook(event, news, priorProgramState, wasWaitingDialog)) due.wake();
      });
    },
  }).catch((error) => {
    failure = error;
    due.wake();
  });

  /** The connection to take a snapshot on, once it is known whose it is. */
  const trusted = () => {
    if (requests === null) return null;
    // cmux closes an idle connection; the stream says the next one is the same cmux.
    if (requests.connection.isClosed) openConnection();
    if (requests.boot === null && isStreamLive) requests.boot = book.boot;
    return requests.boot === book.boot ? requests.connection : null;
  };

  try {
    let isFirst = true;
    while (!ending.signal.aborted && failure === null && wantsCmuxFollower(directory)) {
      const connection = trusted();
      if (connection === null) {
        await due.wait(timings.pollMs);
        continue;
      }
      await queue;
      const boot = book.boot;
      let state;
      try {
        state = await snapshot(connection);
      } catch (error) {
        if (isRefusal(error)) throw error;
        complain(error.message);
        // A closed connection is reopened at once; an answer that is an error waits.
        const wait = connection.isClosed ? timings.refreshGapMs : timings.pollMs;
        await delay(wait, undefined, { signal: ending.signal }).catch(() => {});
        continue;
      }
      await queue;
      if (ending.signal.aborted) break;
      if (book.boot !== boot) continue;
      book.keepOnly(new Set(state.terminals.map((terminal) => terminal.id.toUpperCase())));
      const read = await seedsFor(state.terminals, { directory, seeder }).catch(() => new Map());
      if (book.boot !== boot) continue;
      await enqueue(() => adoptSeeds(read, { book, judged, boot }));
      if (book.boot !== boot) continue;
      seeds = read;
      const activeTerminals = notifier.sessionNamed(CMUX_SESSION).terminals;
      const activeBlocked = new Set();
      const agyCandidates = [];
      for (const terminal of state.terminals) {
        const surface = terminal.id.toUpperCase();
        const pane = withSeed(book.paneFor(surface), seeds.get(surface));
        const kind = resolvedKind(pane, terminal);
        if (activeTerminals.get(terminal.id)?.turns?.phase === "blocked") activeBlocked.add(surface);
        if (kind === "agy") agyCandidates.push({ ...pane, kind, surface, terminalId: terminal.id });
      }
      const probedAgy = await agyProber
        .inspect(agyCandidates, connection, { boot, bookSince: book.since, isFirst, activeBlocked })
        .catch(() => new Map());
      if (book.boot !== boot) continue;
      agyStates = probedAgy;
      const hasUnreadNotice = [...state.notices.values()].some((notice) => notice.read === false);
      const hasOpenDialog = state.terminals.some((terminal) => {
        if (activeTerminals.get(terminal.id)?.turns?.phase === "blocked") return true;
        const surface = terminal.id.toUpperCase();
        if (agyStates.get(surface)?.agyPrompt != null) return true;
        const pane = withSeed(book.paneFor(surface), seeds.get(surface));
        const kind = resolvedKind(pane, terminal);
        return holdsDialog({ ...pane, kind });
      });
      const hasPendingDone = state.terminals.some((terminal) => {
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
      // Suppress phone pushes for all cmux panes while the user is physically
      // active at the unlocked Mac (HIDIdleTime < idleLimitMs and unlocked).
      // Only query Mac presence when a pane actually has an alert to decide.
      const userPresent = hasUnreadNotice || hasOpenDialog || hasPendingDone ? await userActive() : false;
      const records = paneRecords(
        { ...state, userPresent },
        book,
        connection,
        (surface) => seeds.get(surface),
        (surface) => agyStates.get(surface),
      );
      report(notifier, book, records, isFirst);
      // Off the path of an alert: it is read when it is read.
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
    end();
    requests?.connection.close();
    await subscribed;
    await queue;
    summaries.clear();
    statuses.clear();
    notifier.noteEnded(CMUX_SESSION);
  }
}

// The panes' own times say what is old news, so a cmux seen for the first time is
// not settled wholesale: that would swallow a turn finished since the first look.
// Only a notifier that has lost what it said of this cmux is settled.
export function report(notifier, book, records, isFirst) {
  const known = notifier.sessionNamed(CMUX_SESSION).core;
  if (known !== book.boot) notifier.noteConnected(CMUX_SESSION, book.boot, book.isNotified ? records : new Map());
  notifier.foldSnapshot(CMUX_SESSION, notifier.sessionNamed(CMUX_SESSION), records, {
    settled: false,
    armUnchanged: isFirst,
  });
  book.noteNotified();
}

/**
 * Follows cmux while a device is registered for it, sending through the Helper's
 * delivery. Everything but `directory` and `log` has the Mac's own default.
 */
export function start({
  directory,
  log = () => {},
  socketPath,
  connect,
  inspectProcess = processInspector(),
  userActive = userActivityReader(),
  sendAlert,
  retryTimers,
  home = homedir(),
  startsOf = processStarts(),
  surfaceOf = processSurface(),
  timings = {},
}) {
  const hasExplicitConnect = connect !== undefined || socketPath !== undefined;
  const resolvedConnect = connect ?? socketConnector(socketPath);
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
    inspectProcess: async (pid, since) => {
      const verdict = await inspectProcess(pid, since);
      if (verdict?.unreadable) complain("cannot read a pane process's environment, so its pane is left to herdr-core");
      return verdict;
    },
    isCoveredElsewhere: coveredByTmux(directory),
  });
  const notifier = cmuxNotifier({ directory, home, log, retryTimers, sendAlert, userActive });
  const summaries = cmuxSummaries({ directory, home });
  const statuses = cmuxStatuses({ directory });
  const seeder = hookSessions({ home, starts: startsOf, surfaceOf });
  const health = streamHealth({ steadyMs: pace.steadyMs, log });

  const describe = (error) => {
    if (isRefusal(error)) {
      return "cmux refused the connection. Set cmux Settings > Automation > Socket Control Mode to Automation; nothing here changes it";
    }
    if (NO_SERVER_CODES.has(error.code)) return "waiting for cmux to run";
    return `lost cmux: ${error.message}`;
  };

  const run = async () => {
    let wait = pace.retryDelayMs;
    while (!signal.aborted) {
      if (!wantsCmuxFollower(directory)) {
        summaries.clear();
        statuses.clear();
        await delay(pace.reconcileMs, undefined, { signal }).catch(() => {});
        continue;
      }
      try {
        if (!hasExplicitConnect) {
          const backend = await detectCmuxBackend(process.env, home);
          if (backend === null) {
            say("waiting for cmux to run");
            await delay(wait, undefined, { signal }).catch(() => {});
            wait = Math.min(wait * 2, pace.retryCeilingMs);
            continue;
          }
          if (backend.kind === "cmux-next") {
            await watchCmuxNext({
              directory,
              home,
              daemonConnect: socketConnector(backend.daemonSocket),
              appConnect: backend.appSocket ? socketConnector(backend.appSocket) : null,
              book,
              notifier,
              summaries,
              statuses,
              seeder,
              userActive,
              timings: pace,
              signal,
              say,
              complain,
              health,
              onSettled: () => {
                wait = pace.retryDelayMs;
              },
            });
            continue;
          }
          await watch({
            directory,
            home,
            connect: socketConnector(backend.socket),
            book,
            notifier,
            summaries,
            statuses,
            seeder,
            userActive,
            timings: pace,
            signal,
            say,
            complain,
            health,
            onSettled: () => {
              wait = pace.retryDelayMs;
            },
          });
          continue;
        }
        await watch({
          directory,
          home,
          connect: resolvedConnect,
          book,
          notifier,
          summaries,
          statuses,
          seeder,
          userActive,
          timings: pace,
          signal,
          say,
          complain,
          health,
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
    async stop() {
      stopping.abort();
      health.stop();
      await done;
      summaries.clear();
      statuses.clear();
    },
  };
}
