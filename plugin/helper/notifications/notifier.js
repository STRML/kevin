// Agent Notifications for Blocked, Error and Done, from what a herdr-core
// session or tmux server reports (ADRs 0033 and 0046). Folds turns as the app
// does, and after a debounce sends what the current state calls for to the
// devices registered for that session or server, sealed with each device's
// Notification Key, exactly as the plugin's notify hook does on Herdr TUI.
//
// Sending decides from state, not from the event at hand, so a connection that ended
// inside the debounce, or a Helper that restarted there, loses nothing: what each
// Terminal was last notified of is kept on disk, and every connection looks again.
// A send that failed also looks again by itself, a limited number of times, since a
// quiet Terminal has no event to bring the next decision.
// A core or tmux server seen for the first time sets that memory without sending, so
// installing the Helper, or a new server instance, does not announce old state.

import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";

import { agentIn } from "../core/agent-rule.js";
import { normalizeSessionName } from "../core/session-name.js";
import { AGENT_EVENTS, decisionSignature, foldEvent, foldRecord } from "../core/turn-fold.js";
import { TurnState } from "../core/turn-state.js";
import { strippedSidebarTitle } from "../shared/activity-rows.js";
import { apnsSender } from "../shared/delivery/apns.js";
import { collapseKeyFor } from "../shared/delivery/collapse-key.js";
import { pruneAlertTokens, readAlertDevices, registeredSessions } from "../shared/delivery/registrations.js";
import { forDisplay } from "../shared/display-text.js";
import { readNotificationConfig } from "../shared/notification-config.js";
import { encryptNotificationEnvelope, notificationKeyId } from "../shared/notification-envelope.js";
import { REX_SESSION } from "../rex/socket.js";
import { RexTurnState, foldRexPane, rexDecisionSignature, rexKindLabel } from "../rex/turn-state.js";
import { normalizeTmuxSocketName } from "../tmux/socket-name.js";
import {
  TmuxTurnState,
  foldTmuxPane,
  tmuxDecisionSignature,
  tmuxKindLabel,
  tmuxPaneInventory,
} from "../tmux/turn-state.js";
import { readSeenMark, removeSeenMarks } from "./seen-marks.js";

const MEMORY_VERSION = 1;
// Error is sent under the Blocked trigger, in its own word.
const ATTENTION_STATUSES = new Set(["blocked", "error"]);
// A failed send's next tries, each wait double the last up to the ceiling. Kept in
// memory only: after them, or a restart, the next decision is what tries again.
const RETRY_FIRST_DELAY_MS = 30_000;
const RETRY_DELAY_CEILING_MS = 5 * 60_000;
const RETRY_ATTEMPT_LIMIT = 5;
// The least a send refused during a pause waits, should the pause be all but over.
const REFUSED_RETRY_FLOOR_MS = 1000;

const realRetryTimers = {
  now: Date.now,
  set(run, delayMs) {
    const timer = setTimeout(run, delayMs);
    timer.unref?.();
    return timer;
  },
  clear: clearTimeout,
};

const hasTriesLeft = (failure) => (failure?.retries ?? 0) < RETRY_ATTEMPT_LIMIT;

// A failed send's `dueAt` before a wait is armed for it, and once that wait ran out.
const NOT_SCHEDULED = null;
const DUE = 0;

const isOver = (failure, at) => failure.dueAt !== NOT_SCHEDULED && failure.dueAt <= at;

/**
 * How long after its failure one device's send is due again. A send refused
 * during a pause asked nothing of APNs, so it only waits the pause out.
 */
function waitFor(failure) {
  if (failure.isRefused) return Math.max(failure.waitMs, REFUSED_RETRY_FLOOR_MS);
  const backoffMs = Math.min(RETRY_FIRST_DELAY_MS * 2 ** failure.retries, RETRY_DELAY_CEILING_MS);
  return Math.max(backoffMs, failure.waitMs);
}

// The longest an alert waits to learn more than its status.
const DETAIL_WAIT_MS = 1000;

/** What `look` finds in time, or null: an alert is never held up or lost for it. */
async function detailFrom(look) {
  if (look === undefined) return null;
  let timer;
  const outOfTime = new Promise((resolve) => {
    timer = setTimeout(resolve, DETAIL_WAIT_MS, null);
  });
  try {
    return await Promise.race([look(), outOfTime]);
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

const sameMark = (left, right) => left?.turn === right?.turn && left?.word === right?.word;
const tokensFrom = (value) => (Array.isArray(value) ? value.filter((token) => typeof token === "string") : []);

class Terminal {
  constructor(TurnModel = TurnState) {
    this.turns = new TurnModel();
  }

  /** The attention status last notified, until the Agent is confirmed to have left it. */
  notified = null;
  /** The finished turn last decided on. */
  notifiedTurn = null;
  /** Tokens `notified` has yet to reach, because their send failed. */
  unsentStatus = [];
  /** Tokens `notifiedTurn` has yet to reach, because their send failed. */
  unsentTurn = [];
  timer = null;
  /** What the pending timer's wait is about. */
  signature = null;
  deciding = Promise.resolve();
  /** The wait before trying a failed send again, apart from the debounce. */
  retryTimer = null;
  /**
   * Each device the current state has yet to reach, by token: the retries it has
   * used, what held its last send back, and when it is due.
   */
  failures = new Map();
  /** A decision found nothing could be sent, so the next report decides again. */
  awaitsSender = false;

  toJSON() {
    return {
      turns: this.turns,
      notified: this.notified,
      notifiedTurn: this.notifiedTurn,
      unsentStatus: this.unsentStatus,
      unsentTurn: this.unsentTurn,
    };
  }

  static restore(value, TurnModel = TurnState) {
    const terminal = new Terminal(TurnModel);
    terminal.turns = TurnModel.restore(value?.turns);
    terminal.notified = typeof value?.notified === "string" ? value.notified : null;
    terminal.notifiedTurn = TurnState.restore({ ended: value?.notifiedTurn }).ended;
    terminal.unsentStatus = tokensFrom(value?.unsentStatus);
    terminal.unsentTurn = tokensFrom(value?.unsentTurn);
    return terminal;
  }
}

export function createNotifier({
  directory,
  log,
  say,
  memoryPath,
  registrationSession,
  isRegistered,
  TurnModel,
  foldItem,
  signatureOf,
  inspectItem,
  retryTimers = realRetryTimers,
  sendAlert,
  suppressWhenActive = null,
}) {
  const sessions = new Map();
  const now = retryTimers.now ?? Date.now;
  const apns = sendAlert ? { ready: () => true, sendAlert } : apnsSender({ directory, log });
  // Says at once why nothing would be sent, not at the first Agent that blocks.
  apns.ready();

  function sessionNamed(key) {
    let memory = sessions.get(key);
    if (memory !== undefined) return memory;
    memory = { core: null, inventory: null, terminals: new Map() };
    try {
      const file = JSON.parse(readFileSync(memoryPath(key), "utf8"));
      if (file?.v === MEMORY_VERSION && typeof file.core === "string") {
        memory.core = file.core;
        for (const [address, value] of Object.entries(file.terminals ?? {})) {
          memory.terminals.set(address, Terminal.restore(value, TurnModel));
        }
      }
    } catch {
      // Absent or unreadable: this instance reads as seen for the first time.
    }
    sessions.set(key, memory);
    return memory;
  }

  function remember(key, memory) {
    const path = memoryPath(key);
    const temporary = `${path}.tmp-${process.pid}`;
    try {
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
      const terminals = Object.fromEntries(memory.terminals);
      writeFileSync(temporary, JSON.stringify({ v: MEMORY_VERSION, core: memory.core, terminals }), { mode: 0o600 });
      renameSync(temporary, path);
    } catch (error) {
      say(key, `could not save what it notified: ${error.message}`);
    }
  }

  function clearRetry(terminal) {
    retryTimers.clear(terminal.retryTimer);
    terminal.retryTimer = null;
  }

  function forgetTimers(memory) {
    for (const terminal of memory.terminals.values()) {
      clearTimeout(terminal.timer);
      terminal.timer = null;
      clearRetry(terminal);
    }
  }

  /** Sends to one device, without the detail where that makes the push too large. */
  async function sendTo(device, payload, collapse) {
    const seal = (content) => encryptNotificationEnvelope(content, device.key);
    try {
      return await apns.sendAlert(device, seal(payload), collapse);
    } catch (error) {
      if (error.code !== "too_large" || !payload.detail) throw error;
      return apns.sendAlert(device, seal({ ...payload, detail: null }), collapse);
    }
  }

  /** Sends one notification to each device, and returns the tokens whose send failed. */
  async function deliver(key, address, inspected, status, flag, { wants = () => true, isRetry = false } = {}) {
    const devices = readAlertDevices(directory, flag, registrationSession(key)).filter(wants);
    if (devices.length === 0) return [];
    if (suppressWhenActive !== null && (await suppressWhenActive().catch(() => false))) {
      if (!sendAlert) say(key, `suppressed ${status} for ${address} while Mac is active`);
      return [];
    }
    const payload = {
      paneId: address,
      agentKind: inspected.kind,
      status,
      timestamp: Math.floor(Date.now() / 1000),
      project: forDisplay(inspected.project),
      title: forDisplay(inspected.title),
      named: inspected.named === true,
      // Looked for once, for every device the decision reaches.
      detail: await detailFrom(inspected.detail),
    };
    const terminal = sessions.get(key)?.terminals.get(address);
    const failures = terminal?.failures ?? new Map();
    const gone = [];
    const failed = [];
    for (const device of devices) {
      // A retry sends to those due now: the rest keep their wait, or, out of
      // tries, wait for a report.
      const earlier = failures.get(device.token);
      if (isRetry && earlier !== undefined && !(hasTriesLeft(earlier) && earlier.dueAt === DUE)) {
        failed.push(device.token);
        continue;
      }
      try {
        const outcome = await sendTo(device, payload, collapseKeyFor(device.key, address));
        if (outcome !== "ok") gone.push(device);
        else if (!sendAlert) say(key, `sent ${status} for ${address}`);
        failures.delete(device.token);
      } catch (error) {
        failed.push(device.token);
        const isRefused = error.code === "backing_off";
        // Only a retry that reached APNs uses up one of the device's tries.
        const used = isRetry && !isRefused ? 1 : 0;
        const failure = { retries: (earlier?.retries ?? 0) + used, waitMs: error.retryInMs ?? 0, isRefused };
        // A try between retries leaves a wait still under way as it was. One that
        // ran out meanwhile starts over, or the retry would follow at once.
        if (!isRetry && earlier !== undefined && !isOver(earlier, now())) Object.assign(earlier, failure);
        else failures.set(device.token, { ...failure, dueAt: NOT_SCHEDULED });
        if (error.code !== "backing_off") say(key, `could not notify about ${JSON.stringify(address)}: ${error.message}`);
      }
    }
    // Housekeeping, which says nothing of who heard this: the next 410 tries it again.
    try {
      if (gone.length > 0) {
        pruneAlertTokens(directory, new Set(gone.map((device) => device.token)));
        for (const device of gone) removeSeenMarks(directory, notificationKeyId(device.key));
      }
    } catch (error) {
      say(key, `could not remove a device APNs says is gone: ${error.message}`);
    }
    return failed;
  }

  async function decide(key, memory, address, isRetry) {
    const terminal = memory.terminals.get(address);
    const record = memory.inventory?.get(address);
    if (terminal === undefined || record === undefined) return;
    const { notified, notifiedTurn } = terminal;
    await send(key, memory, address, terminal, record, isRetry);
    // With nothing to send through, the next report decides again: a wait would have nothing to wait for.
    if (terminal.awaitsSender) return;
    // A device due now that this retry did not reach starts its wait over, never at once.
    if (isRetry) {
      for (const failure of terminal.failures.values()) {
        if (failure.dueAt === DUE) failure.dueAt = NOT_SCHEDULED;
      }
    }
    const isNewState = terminal.notified !== notified || !sameMark(terminal.notifiedTurn, notifiedTurn);
    const hasUnsent = terminal.unsentStatus.length > 0 || terminal.unsentTurn.length > 0;
    if (isNewState || !hasUnsent) clearRetry(terminal);
    if (!hasUnsent) terminal.failures.clear();
    // During the send the connection can have ended or the Terminal gone.
    if (!hasUnsent || memory.inventory === null || memory.terminals.get(address) !== terminal) return;
    if (terminal.retryTimer === null) retryLater(key, memory, address, terminal);
  }

  async function send(key, memory, address, terminal, record, isRetry) {
    // Nothing reads as notified while nothing can be sent.
    terminal.awaitsSender = !apns.ready();
    if (terminal.awaitsSender) return;
    const inspected = inspectItem(record, terminal.turns);
    // A send that failed waits for the next decision while what it said still holds.
    // What was notified is noted only once `deliver` returns: a report during the send
    // saves this memory, and a Helper killed there must send again after its restart.
    const isUnsent = (unsent) => (device) => unsent.includes(device.token);
    if (inspected?.status !== "idle") terminal.unsentTurn = [];
    if (inspected !== null && inspected.attention !== null) {
      if (terminal.notified !== inspected.attention) {
        terminal.failures.clear();
        terminal.unsentStatus = await deliver(key, address, inspected, inspected.wireAttention, "blocked");
        terminal.notified = inspected.attention;
      } else if (terminal.unsentStatus.length > 0) {
        const wants = isUnsent(terminal.unsentStatus);
        terminal.unsentStatus = await deliver(key, address, inspected, inspected.wireAttention, "blocked", {
          wants,
          isRetry,
        });
      } else {
        return;
      }
    } else {
      terminal.notified = null;
      terminal.unsentStatus = [];
      const ended = terminal.turns.ended;
      if (inspected?.status === "idle" && ended !== null) {
        const stillDone = (device) =>
          terminal.turns.isDoneFor(readSeenMark(directory, notificationKeyId(device.key), memory.core, address));
        if (!sameMark(terminal.notifiedTurn, ended)) {
          terminal.failures.clear();
          terminal.unsentTurn = await deliver(key, address, inspected, "done", "done", { wants: stillDone });
          terminal.notifiedTurn = ended;
        } else if (terminal.unsentTurn.length > 0) {
          const unsent = isUnsent(terminal.unsentTurn);
          const wants = (device) => unsent(device) && stillDone(device);
          terminal.unsentTurn = await deliver(key, address, inspected, "done", "done", { wants, isRetry });
        }
      }
    }
    remember(key, memory);
  }

  // One at a time per Terminal: a send can take a while, and a decision made
  // during another's send must see what that send settled.
  function decideNext(key, memory, address, terminal, isRetry = false) {
    terminal.deciding = terminal.deciding
      .then(() => decide(key, memory, address, isRetry))
      .catch((error) => say(key, `could not decide about ${JSON.stringify(address)}: ${error.message}`));
    return terminal.deciding;
  }

  /** Only a status that still holds after the debounce notifies, so a flap never reaches the user. */
  function decideLater(key, memory, address) {
    const terminal = memory.terminals.get(address);
    if (terminal === undefined) return;
    clearTimeout(terminal.timer);
    terminal.timer = setTimeout(() => {
      terminal.timer = null;
      decideNext(key, memory, address, terminal);
    }, readNotificationConfig(directory).debounceMs);
    terminal.timer.unref?.();
  }

  /**
   * Decides again by itself, apart from the debounce and whatever it is waiting
   * for, when the first unsent device is due.
   */
  function retryLater(key, memory, address, terminal) {
    const unsent = new Set([...terminal.unsentStatus, ...terminal.unsentTurn]);
    const waiting = [...terminal.failures]
      .filter(([token, failure]) => unsent.has(token) && hasTriesLeft(failure))
      .map(([, failure]) => failure);
    if (waiting.length === 0) return;
    // A due time is a moment, so time passed with no wait armed, as while a
    // connection was down, counts too.
    const at = now();
    for (const failure of waiting) failure.dueAt ??= at + waitFor(failure);
    const next = Math.min(...waiting.map((failure) => failure.dueAt));
    terminal.retryTimer = retryTimers.set(() => {
      terminal.retryTimer = null;
      for (const failure of waiting) {
        if (isOver(failure, next)) failure.dueAt = DUE;
      }
      // A debounce under way is about a change, and its decision tries this too.
      return terminal.timer === null ? decideNext(key, memory, address, terminal, true) : undefined;
    }, Math.max(next - at, 0));
  }

  /** A snapshot's Terminals. With `settled`, what they show already counts as notified. */
  function foldSnapshot(key, memory, inventory, { settled, armUnchanged = true }) {
    memory.inventory = inventory;
    let dirty = settled || armUnchanged;
    for (const [address, terminal] of memory.terminals) {
      if (inventory.has(address)) continue;
      clearTimeout(terminal.timer);
      clearRetry(terminal);
      memory.terminals.delete(address);
      dirty = true;
    }
    let canSend;
    const isSenderBack = () => (canSend ??= apns.ready());
    for (const [address, record] of inventory) {
      let terminal = memory.terminals.get(address);
      if (terminal === undefined) {
        terminal = new Terminal(TurnModel);
        memory.terminals.set(address, terminal);
        dirty = true;
      }
      foldItem(terminal.turns, record);
      if (settled) {
        terminal.notified = inspectItem(record, terminal.turns)?.attention ?? null;
        terminal.notifiedTurn = terminal.turns.ended;
      }
      const nextSignature = signatureOf(record, terminal.turns);
      const changed = nextSignature !== terminal.signature;
      terminal.signature = nextSignature;
      if (changed) dirty = true;
      // A wait under way is left alone: polls closer than the debounce would restart it for ever.
      const isDueAgain = terminal.awaitsSender && terminal.timer === null && isSenderBack();
      if (armUnchanged || changed || isDueAgain) decideLater(key, memory, address);
    }
    if (dirty) remember(key, memory);
  }

  function noteConnected(key, instanceId, inventory) {
    const memory = sessionNamed(key);
    const isKnownInstance = memory.core === instanceId;
    if (!isKnownInstance) {
      forgetTimers(memory);
      memory.terminals.clear();
      memory.core = instanceId;
    }
    foldSnapshot(key, memory, inventory, { settled: !isKnownInstance, armUnchanged: true });
  }

  function noteEnded(key) {
    const memory = sessionNamed(key);
    forgetTimers(memory);
    memory.inventory = null;
    if (!isRegistered(key)) {
      sessions.delete(key);
      rmSync(memoryPath(key), { force: true });
    }
  }

  return {
    sessionNamed,
    remember,
    clearRetry,
    decideLater,
    foldSnapshot,
    noteConnected,
    noteEnded,
  };
}

/** A listener for `followCoreSession`, sending for the registrations under the Helper's `directory`. */
export function notificationListener({ directory, log = () => {}, retryTimers = realRetryTimers }) {
  const say = (session, line) => log(`core session ${JSON.stringify(session)}: ${line}`);
  const notifier = createNotifier({
    directory,
    log,
    say,
    memoryPath: (session) => join(directory, "state", "notify", `${session}.json`),
    registrationSession: (session) => session,
    isRegistered: (session) => registeredSessions(directory).some((name) => normalizeSessionName(name) === session),
    TurnModel: TurnState,
    foldItem: foldRecord,
    signatureOf: decisionSignature,
    inspectItem(record) {
      const agent = agentIn(record);
      if (agent === null) return null;
      const attention = ATTENTION_STATUSES.has(agent.status) ? agent.status : null;
      return {
        kind: agent.kind,
        status: agent.status,
        attention,
        wireAttention: attention,
        project: typeof record.cwd === "string" && record.cwd !== "" ? basename(record.cwd) : null,
        title: strippedSidebarTitle(record.title),
      };
    },
    retryTimers,
  });

  // Each callback is guarded: a listener that throws would end the core's connection.
  const guarded = (body) => (report) => {
    try {
      body(report);
    } catch (error) {
      say(report.session, `could not follow for notifications: ${error.message}`);
    }
  };

  return {
    connected: guarded(({ session, coreId, inventory }) => {
      notifier.noteConnected(session, coreId, inventory);
    }),
    inventoryReplaced: guarded(({ session, inventory }) => {
      notifier.foldSnapshot(session, notifier.sessionNamed(session), inventory, { settled: false, armUnchanged: true });
    }),
    event: guarded(({ session, event, inventory }) => {
      const memory = notifier.sessionNamed(session);
      memory.inventory = inventory;
      if (event.type === "removed") {
        const terminal = memory.terminals.get(event.terminal);
        clearTimeout(terminal?.timer);
        if (terminal !== undefined) notifier.clearRetry(terminal);
        memory.terminals.delete(event.terminal);
        notifier.remember(session, memory);
        return;
      }
      if (!AGENT_EVENTS.has(event.type)) return;
      const record = inventory.get(event.terminal);
      if (record === undefined) return;
      let terminal = memory.terminals.get(event.terminal);
      if (terminal === undefined) {
        terminal = new Terminal(TurnState);
        memory.terminals.set(event.terminal, terminal);
      }
      foldEvent(terminal.turns, event, record);
      notifier.remember(session, memory);
      const signature = decisionSignature(record, terminal.turns);
      const isWaitingForThis = terminal.timer !== null && signature === terminal.signature;
      terminal.signature = signature;
      if (!isWaitingForThis) notifier.decideLater(session, memory, event.terminal);
    }),
    ended: guarded(({ session }) => {
      notifier.noteEnded(session);
    }),
  };
}

/** A listener for `followTmuxServer`, keeping records under `tmux/<socket>/notify.json`. */
export function tmuxNotificationListener({ directory, log = () => {}, retryTimers = realRetryTimers }) {
  const say = (socket, line) => log(`tmux socket ${JSON.stringify(socket)}: ${line}`);
  const notifier = createNotifier({
    directory,
    log,
    say,
    memoryPath: (socket) => join(directory, "tmux", socket, "notify.json"),
    registrationSession: (socket) => `tmux/${socket}`,
    isRegistered: (socket) =>
      registeredSessions(directory).some(
        (name) => name.startsWith("tmux/") && normalizeTmuxSocketName(name.slice("tmux/".length)) === socket,
      ),
    TurnModel: TmuxTurnState,
    foldItem: foldTmuxPane,
    signatureOf: tmuxDecisionSignature,
    inspectItem(pane, turns) {
      if (!pane.agentKind || pane.isDead) return null;
      const status = turns.agentStatus;
      const attention =
        status === "blocked" ? `blocked:${turns.blockedCount}` : status === "error" ? "error" : null;
      return {
        kind: pane.agentKind,
        status,
        attention,
        wireAttention: status,
        project:
          typeof pane.sessionName === "string" && pane.sessionName !== ""
            ? pane.sessionName
            : typeof pane.path === "string" && pane.path !== ""
              ? basename(pane.path)
              : null,
        title: tmuxKindLabel(pane.agentKind),
      };
    },
    retryTimers,
  });

  const guarded = (body) => (report) => {
    const socket = normalizeTmuxSocketName(report.socket);
    if (socket === null) return;
    try {
      body({ ...report, socket });
    } catch (error) {
      say(socket, `could not follow for notifications: ${error.message}`);
    }
  };

  return {
    serverStarted: guarded(({ socket, instance, panes }) => {
      notifier.noteConnected(socket, instance, tmuxPaneInventory(panes));
    }),
    panesUpdated: guarded(({ socket, instance, panes }) => {
      const memory = notifier.sessionNamed(socket);
      if (memory.core !== instance) {
        notifier.noteConnected(socket, instance, tmuxPaneInventory(panes));
        return;
      }
      notifier.foldSnapshot(socket, memory, tmuxPaneInventory(panes), { settled: false, armUnchanged: false });
    }),
    serverEnded: guarded(({ socket }) => {
      notifier.noteEnded(socket);
    }),
    followerStopped: guarded(({ socket }) => {
      notifier.noteEnded(socket);
    }),
  };
}

export function rexNotificationListener({ directory, log = () => {}, retryTimers = realRetryTimers }) {
  const say = (_key, line) => log(`rex: ${line}`);
  const notifier = createNotifier({
    directory,
    log,
    say,
    memoryPath: () => join(directory, "rex", "notify.json"),
    registrationSession: () => REX_SESSION,
    isRegistered: () => registeredSessions(directory).includes(REX_SESSION),
    TurnModel: RexTurnState,
    foldItem: foldRexPane,
    signatureOf: rexDecisionSignature,
    inspectItem(pane, turns) {
      if (!pane.agentKind) return null;
      const status = turns.agentStatus;
      const attention = ATTENTION_STATUSES.has(status) ? status : null;
      return {
        kind: pane.agentKind,
        status,
        attention,
        wireAttention: attention,
        project:
          typeof pane.sessionLabel === "string" && pane.sessionLabel !== ""
            ? pane.sessionLabel
            : typeof pane.cwd === "string" && pane.cwd !== ""
              ? basename(pane.cwd)
              : null,
        title: strippedSidebarTitle(pane.title) ?? rexKindLabel(pane.agentKind),
      };
    },
    retryTimers,
  });

  const guarded = (body) => (report) => {
    try {
      body(report);
    } catch (error) {
      say(REX_SESSION, `could not follow for notifications: ${error.message}`);
    }
  };

  return {
    connected: guarded(({ instanceId, inventory }) => {
      notifier.noteConnected(REX_SESSION, instanceId, inventory);
    }),
    updated: guarded(({ instanceId, inventory }) => {
      const memory = notifier.sessionNamed(REX_SESSION);
      if (memory.core !== instanceId) {
        notifier.noteConnected(REX_SESSION, instanceId, inventory);
        return;
      }
      notifier.foldSnapshot(REX_SESSION, memory, inventory, { settled: false, armUnchanged: false });
    }),
    ended: guarded(() => {
      notifier.noteEnded(REX_SESSION);
    }),
  };
}
