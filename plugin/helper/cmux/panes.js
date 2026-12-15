// What the watcher knows of each pane between snapshots, kept on disk so a
// restarted Helper resumes the same cmux: its Agent, its last signs of work, and
// whether its process is one whose turns reach the user.

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

import { UNCONFIRMED_DIALOG, isDialog } from "./signals.js";

const VERSION = 1;
const VERDICT_LIFE_MS = 60_000;
const ACTIVITY_FIELDS = { strong: "strongAt", weak: "weakAt", request: "requestAt" };
// Only explicit session-switch hooks may replace an active Antigravity parent session on the same PID.
const AGY_SESSION_SWITCH_HOOKS = new Set(["SessionStart", "UserPromptSubmit"]);

const emptyPane = () => ({
  kind: null,
  pid: null,
  excluded: false,
  /** Excluded only because the process could not be judged yet. */
  unsure: false,
  excludedPid: null,
  strongAt: 0,
  weakAt: 0,
  requestAt: 0,
  stopAt: 0,
  programState: null,
  programAt: 0,
  /** The session the last accepted hook named, and where its Agent keeps its files. */
  session: null,
  /** The process whose hook named that session, and when. */
  sessionPid: null,
  sessionAt: 0,
  homes: {},
});
const emptyBook = () => ({ boot: null, since: 0, seq: null, isNotified: false, panes: {} });

const isRecord = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const isCount = (value) => Number.isSafeInteger(value) && value >= 0;

/** A saved book, or null for one that cannot be trusted whole. */
function savedBook(path) {
  try {
    const { v, boot, since, seq, isNotified = false, panes } = JSON.parse(readFileSync(path, "utf8"));
    const isSound =
      v === VERSION &&
      (boot === null || typeof boot === "string") &&
      isCount(since) &&
      (seq === null || isCount(seq)) &&
      isRecord(panes) &&
      Object.values(panes).every(isRecord);
    return isSound ? { boot, since, seq, isNotified: isNotified === true, panes } : null;
  } catch {
    return null;
  }
}

export class PaneBook {
  #path;
  #inspect;
  #isCoveredElsewhere;
  #now;
  #book = emptyBook();
  #verdicts = new Map();
  #saved = null;

  constructor({ path, inspectProcess, isCoveredElsewhere, now = Date.now }) {
    this.#path = path;
    this.#inspect = inspectProcess;
    this.#isCoveredElsewhere = isCoveredElsewhere;
    this.#now = now;
    // Absent or unsound: this cmux reads as seen for the first time.
    this.#book = savedBook(path) ?? emptyBook();
  }

  get boot() {
    return this.#book.boot;
  }

  /** When this cmux process was first watched. */
  get since() {
    return this.#book.since;
  }

  get seq() {
    return this.#book.seq;
  }

  /** Surfaces, processes and sequence numbers all belong to one cmux process. */
  enter(boot) {
    if (this.#book.boot === boot) return;
    this.#book = { ...emptyBook(), boot, since: this.#now() };
    this.#verdicts.clear();
  }

  noteSequence(seq, boot) {
    if (boot === this.#book.boot && isCount(seq)) this.#book.seq = seq;
  }

  /** Whether the notifier has been given this cmux's panes before. */
  get isNotified() {
    return this.#book.isNotified;
  }

  noteNotified() {
    this.#book.isNotified = true;
  }

  paneFor(surface) {
    return this.#book.panes[surface] ?? emptyPane();
  }

  /** Learns from one signal, and nothing if cmux is replaced while its process is read. */
  async note({ surface, kind, pid, lastingProcess, activity, programState, session, hookEvent = null, seededSession = null, at }) {
    const { boot } = this.#book;
    const pane = { ...this.paneFor(surface) };
    let judgedPid = null;
    if (pid !== null) {
      // A process gone by the time its old report is read proves nothing.
      const judged = await this.#judge(pid, lastingProcess && at >= this.since, at);
      if (judged?.eligible === false && (await this.#isNestedBeside(pane, judged.pid, at))) return;
      if (boot !== this.#book.boot) return;
      judgedPid = judged?.pid ?? null;
      if (judged !== null) {
        if (kind !== null && pane.kind !== null && kind !== pane.kind && (session === null || session === undefined)) {
          Object.assign(pane, { session: null, sessionPid: null, sessionAt: 0 });
        }
        pane.excluded = !judged.eligible;
        pane.unsure = judged.unsure === true;
        if (judged.eligible) {
          pane.pid = judged.pid;
          pane.excludedPid = null;
          pane.homes = judged.homes ?? {};
        } else {
          pane.excludedPid = judged.pid;
        }
      } else if (kind !== null && pane.kind !== null && kind !== pane.kind) {
        // What was learned of another Agent's process says nothing of this one.
        Object.assign(pane, { pid: null, excluded: false, unsure: false, excludedPid: null, session: null, sessionPid: null, sessionAt: 0 });
      }
    } else if (programState !== undefined && pane.excluded && !pane.unsure) {
      const priorPid = pane.excludedPid ?? pane.sessionPid ?? pane.pid;
      if (priorPid !== null) {
        let alive = true;
        try {
          alive = (await this.#inspect(priorPid, at)) !== null;
        } catch {
          alive = true;
        }
        if (boot !== this.#book.boot) return;
        if (!alive) {
          Object.assign(pane, {
            kind: null,
            pid: null,
            excluded: false,
            unsure: false,
            excludedPid: null,
            session: null,
            sessionPid: null,
            sessionAt: 0,
          });
        }
      }
    }
    const effectiveKind = kind ?? pane.kind;
    const incomingPid = judgedPid ?? pid;
    const activeSession = pane.session ?? (seededSession?.kind === "agy" ? { id: seededSession.id } : null);
    const activePid = pane.sessionPid ?? pane.pid ?? (seededSession?.kind === "agy" ? seededSession.pid : null);
    if (
      effectiveKind === "agy" &&
      typeof hookEvent === "string" &&
      !AGY_SESSION_SWITCH_HOOKS.has(hookEvent) &&
      session !== null &&
      session !== undefined &&
      activeSession !== null &&
      session.id !== activeSession.id &&
      incomingPid !== null &&
      activePid !== null &&
      incomingPid === activePid
    ) {
      return;
    }
    pane.kind = effectiveKind;
    if (session !== null && session !== undefined) {
      pane.session = session;
      pane.sessionPid = pid === null ? null : (judgedPid ?? pid);
      pane.sessionAt = at;
    }
    if (programState !== undefined && programState !== pane.programState) {
      pane.programState = programState;
      pane.programAt = at;
    }
    const field = ACTIVITY_FIELDS[activity];
    if (field !== undefined) pane[field] = Math.max(pane[field] ?? 0, at);
    if (hookEvent === "Stop" || hookEvent === "StopFailure" || hookEvent === "SessionStart") {
      pane.stopAt = Math.max(pane.stopAt ?? 0, at);
    }
    this.#book.panes[surface] = pane;
  }

  /** `{pid, eligible, unsure}` for a process, or null when nothing can be said of it. */
  async #judge(pid, lastingProcess, at) {
    const known = this.#verdicts.get(pid);
    const isFresh = known !== undefined && this.#now() - known.at < VERDICT_LIFE_MS;
    // An unjudged pid is only remembered for one that cannot be waited for.
    if (isFresh && (known.judged !== null || !lastingProcess)) return known.judged;
    const earlier = known?.judged ?? null;
    const { boot } = this.#book;
    let verdict;
    try {
      verdict = await this.#inspect(pid, at);
    } catch {
      return earlier;
    }
    // A process that exited, or whose environment cannot be read this time,
    // stays what it was seen to be.
    if (earlier !== null && (verdict === null || verdict.unreadable)) return earlier;
    // Never read: left to herdr-core for now, and looked at again next time.
    if (verdict?.unreadable) return { pid: verdict.pid ?? pid, eligible: false, unsure: true };
    const judged = verdict === null && !lastingProcess ? null : this.#verdictOn(pid, verdict);
    if (boot === this.#book.boot) this.#verdicts.set(pid, { judged, at: this.#now() });
    return judged;
  }

  // A process gone before anyone looked was a one-shot run.
  #verdictOn(pid, verdict) {
    const eligible =
      verdict !== null && verdict.interactive && !verdict.core && !this.#isCoveredElsewhere(verdict);
    return { pid: verdict?.pid ?? pid, eligible, homes: verdict?.homes };
  }

  async #isNestedBeside(pane, pid, at) {
    if (pane.pid === null || pane.pid === pid || pane.excluded) return false;
    try {
      return (await this.#inspect(pane.pid, at)) !== null;
    } catch {
      return true;
    }
  }

  /**
   * After lost events, what a program last said may no longer hold. An open
   * dialog stays, unconfirmed: a program reports only changes, so dropping it
   * would leave one still open unannounced.
   */
  forgetProgramStates(boot) {
    if (boot !== this.#book.boot) return;
    for (const pane of Object.values(this.#book.panes)) {
      pane.programState = isDialog(pane.programState) ? UNCONFIRMED_DIALOG : null;
    }
  }

  keepOnly(surfaces) {
    for (const surface of Object.keys(this.#book.panes)) {
      if (!surfaces.has(surface)) delete this.#book.panes[surface];
    }
  }

  save() {
    const text = JSON.stringify({ v: VERSION, ...this.#book });
    if (text === this.#saved) return;
    const temporary = `${this.#path}.tmp-${process.pid}`;
    mkdirSync(dirname(this.#path), { recursive: true, mode: 0o700 });
    writeFileSync(temporary, text, { mode: 0o600 });
    renameSync(temporary, this.#path);
    this.#saved = text;
  }
}
