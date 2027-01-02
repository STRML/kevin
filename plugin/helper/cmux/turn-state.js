// One cmux pane's turns and prompts (ADR 0070), folded from the pane's latest
// cmux notification and its latest signs of work. A Blocked or Error episode
// lasts until the Agent is seen to move on, however often cmux notifies in it.

import { statusOfEntry } from "./hook-sessions.js";
import { holdsDialog, isDialog, isReadNotice } from "./signals.js";

const ATTENTION = new Set(["blocked", "error"]);
const PHASES = new Set(["working", "blocked", "error", "done"]);
const WHOLE_SECOND_SLACK_MS = 999;
// cmux can say Completed twice of one turn, moments apart.
const SAME_TURN_MS = 30_000;
const STALE_AGY_ACTIVITY_MS = 2 * 60 * 1000;

const wholeNumber = (value) => (Number.isSafeInteger(value) && value >= 0 ? value : 0);
const textOrNull = (value) => (typeof value === "string" ? value : null);

// A time cmux wrote without a fraction can be up to a second early.
const precedes = (createdAt, since) =>
  createdAt + (createdAt % 1000 === 0 ? WHOLE_SECOND_SLACK_MS : 0) < since;

// Claude Code's built-in idle_prompt reminder text (and compaction summary echoes),
// which cmux surfaces with subtitle "Waiting" / "Needs input" even though no dialog waits.
const IDLE_REMINDER_BODY =
  /^(?:claude is waiting for your input\.?|waiting on:\s*this session is being continued from a previous conversation\b)/i;

const isIdleReminderNotice = (notice) =>
  notice?.class === "waiting" &&
  typeof notice.body === "string" &&
  IDLE_REMINDER_BODY.test(notice.body.trim());

function latestIdleAtOf(sample) {
  if (!sample || sample.kind === "omp" || sample.kind === "agy" || sample.kind === null) return 0;
  const entryAt = sample.entry?.updatedAt ?? 0;
  const entryStatus = sample.entry ? statusOfEntry(sample.entry) : "unknown";
  const programIsIdle = sample.programState === "done" || sample.programState === "idle";
  return Math.max(
    sample.stopAt ?? 0,
    programIsIdle ? (sample.programAt ?? 0) : 0,
    entryStatus === "idle" ? entryAt : 0,
  );
}

function isHookEntrySettledIdle(sample) {
  if (!sample || sample.kind === "omp" || sample.kind === "agy" || sample.kind === null) return false;
  const entry = sample.entry;
  if (!entry || statusOfEntry(entry) !== "idle") return false;
  return latestIdleAtOf(sample) > (sample.strongAt ?? 0);
}

function hasFreshProgramWorking(sample, idleAt) {
  return sample?.programState === "working" && (sample?.programAt ?? 0) > idleAt;
}

function isStopSettledIdle(sample, idleAt) {
  if (!sample || sample.kind === "omp" || sample.kind === "agy" || sample.kind === null) return false;
  const stopAt = sample.stopAt ?? 0;
  return (
    stopAt > (sample.strongAt ?? 0) &&
    stopAt >= (sample.requestAt ?? 0) &&
    !hasFreshProgramWorking(sample, idleAt) &&
    !isDialog(sample.programState)
  );
}

const NOTICE_MOVES = {
  permission: (turns) => turns.enterAttention("blocked"),
  question: (turns) => turns.enterAttention("blocked"),
  error: (turns) => turns.enterAttention("error"),
  completed: (turns, { createdAt }) => turns.finish(createdAt),
  // cmux also says Waiting / Needs input as the idle reminder after a finished turn
  // or /compact, where only a question/permission request asked since then makes it a prompt.
  waiting: (turns, notice, requestAt, sample) => {
    const idleAt = latestIdleAtOf(sample);
    const sampleIsIdle = idleAt > Math.max(sample?.strongAt ?? 0, sample?.weakAt ?? 0);
    const isReminder =
      isIdleReminderNotice(notice) ||
      (requestAt <= Math.max(turns.since, idleAt) &&
        (turns.phase === "done" ||
          turns.isSettledIdle ||
          sampleIsIdle ||
          isHookEntrySettledIdle(sample) ||
          isStopSettledIdle(sample, idleAt)));
    if (!isReminder && !ATTENTION.has(turns.phase)) turns.enterAttention("blocked");
  },
};

export class CmuxTurnState {
  phase = null;
  since = 0;
  turn = 0;
  seen = 0;
  episode = 0;
  /** The episode a push was decided for, which stays decided while it lasts. */
  announced = null;
  /** The episode that already stood when this cmux was first watched. */
  predating = null;
  noticeId = null;
  passedOver = 0;
  /** The latest question the episode accounts for. */
  asked = 0;
  /** The episode a dialog the Agent reported belongs to. */
  dialog = 0;
  /** Stable fingerprint/key of the currently confirmed Antigravity prompt, or null. */
  agyPromptKey = null;
  /** Stuck antigravity "working" cleared without synthesizing a finished turn. */
  #settledIdle = false;

  noteSample(sample) {
    const { notice = null, strongAt = 0, weakAt = 0, requestAt = 0 } = sample;
    const { watched = false, excluded = false, since = 0 } = sample;
    const held = holdsDialog(sample);
    if (excluded) {
      this.phase = null;
      // A pane still to be judged keeps its notice for when it can be.
      if (!sample.unsure) this.noticeId = notice?.id ?? null;
      return;
    }
    const isNew = notice !== null && notice.id !== this.noticeId;
    const noticeFirst = isNew && precedes(notice.createdAt, Math.max(strongAt, weakAt));
    if (noticeFirst) this.#take(notice, since, requestAt, sample);
    this.#noteWork(strongAt, weakAt, held || (notice !== null && !notice.read));
    if (isNew && !noticeFirst) this.#take(notice, since, requestAt, sample);
    else if (!isNew && notice !== null && notice.createdAt > this.since) this.#revisit(notice, since, requestAt, sample);
    if (sample.kind === "omp" || (sample.kind === null && sample.programState != null)) {
      this.#noteProgram(sample.programState, sample.programAt ?? 0, since);
    } else if (sample.kind === "agy") {
      this.#noteAgyState(sample, since);
    } else if (sample.kind !== null) {
      this.#noteHookAgentState(sample);
    }
    if (notice === null && !held) {
      this.#noteCleared();
    }
    if (this.phase === "done" && (watched || isReadNotice(notice))) this.seen = this.turn;
    // Episodes observed while the user is physically active at the unlocked Mac
    // are dropped permanently so locking/walking away later never triggers a
    // backlog burst of stale phone pings.
    if (ATTENTION.has(this.phase) && watched && this.announced !== this.#attentionKey) {
      this.predating = this.#attentionKey;
    }
  }

  #noteAgyState(sample, since) {
    const {
      entry,
      programState,
      programAt = 0,
      strongAt = 0,
      weakAt = 0,
      agyPrompt = null,
      agyScreenClearedAt = 0,
      notice = null,
    } = sample;
    const entryAt = entry?.updatedAt ?? 0;
    const entryStatus = entry ? statusOfEntry(entry) : "unknown";

    if (agyPrompt !== null) {
      const promptAt = agyPrompt.at > 0 ? agyPrompt.at : Date.now();
      if (this.phase !== "blocked") {
        if (this.agyPromptKey === agyPrompt.key) {
          // Same still-open prompt reclaimed after a transient working signal.
          this.phase = "blocked";
          this.#settledIdle = false;
        } else {
          this.enterAttention("blocked");
          this.agyPromptKey = agyPrompt.key;
          if (promptAt <= since) this.predating = this.#attentionKey;
        }
        this.since = Math.max(this.since, promptAt);
      } else if (this.agyPromptKey !== null && agyPrompt.key !== this.agyPromptKey) {
        // Distinct back-to-back prompt while already blocked: open a new episode.
        this.episode += 1;
        this.agyPromptKey = agyPrompt.key;
        this.since = Math.max(this.since, promptAt);
        if (promptAt <= since) this.predating = this.#attentionKey;
      } else if (this.agyPromptKey === null) {
        this.agyPromptKey = agyPrompt.key;
        this.since = Math.max(this.since, promptAt);
      }
      return;
    }

    if (this.agyPromptKey !== null) {
      this.agyPromptKey = null;
      if (this.phase === "blocked") {
        // Confirmed prompt cleared (GENERIC landed or screen cleared): exit blocked
        // even when a stale cmux noticeId remains.
        this.phase = entryStatus === "working" ? "working" : null;
        this.since = Math.max(this.since, agyScreenClearedAt, entryAt, notice?.createdAt ?? 0);
      }
    }

    if (
      this.phase === "blocked" &&
      agyScreenClearedAt > this.since &&
      (entryStatus !== "blocked" || agyScreenClearedAt > entryAt)
    ) {
      this.phase = entryStatus === "working" ? "working" : null;
      this.since = Math.max(
        this.since,
        agyScreenClearedAt,
        entryStatus === "working" ? entryAt : 0,
        notice?.createdAt ?? 0,
      );
      return;
    }

    if (isDialog(programState) && programAt > this.since) {
      if (this.phase === "blocked" && this.dialog === this.episode) this.episode += 1;
      else this.enterAttention("blocked");
      this.dialog = this.episode;
      this.since = programAt;
      if (programAt <= since) this.predating = this.#attentionKey;
      return;
    }
    if (this.phase === "blocked" && this.dialog === this.episode && !isDialog(programState) && programAt > this.since) {
      this.phase = programState === "working" ? "working" : null;
      this.since = programAt;
      return;
    }

    if (entryStatus === "blocked" && entryAt > this.since && agyScreenClearedAt <= entryAt) {
      if (this.phase !== "blocked") {
        this.enterAttention("blocked");
        this.since = Math.max(this.since, entryAt);
        if (entryAt <= since) this.predating = this.#attentionKey;
      }
      return;
    }
    if (
      this.phase === "blocked" &&
      entry &&
      entryStatus !== "blocked" &&
      (this.noticeId === null
        ? entryAt > this.since
        : entryStatus === "working" && entryAt > this.since && agyScreenClearedAt > this.since)
    ) {
      this.phase = entryStatus === "working" ? "working" : null;
      this.since = Math.max(this.since, entryAt, agyScreenClearedAt, notice?.createdAt ?? 0);
      return;
    }
    if (this.phase !== "working") {
      if (!ATTENTION.has(this.phase) && programState === "working" && programAt > this.since) {
        this.#move("working", programAt);
      }
      return;
    }
    if ((programState === "done" || programState === "idle") && programAt > this.since) {
      this.phase = null;
      this.#settledIdle = true;
      return;
    }
    if (entryStatus === "idle") {
      if (entry.hookEvent === "Stop" && entryAt >= this.since) {
        this.phase = null;
        this.#settledIdle = true;
      } else if (
        programState !== "working" &&
        Math.max(strongAt, weakAt, programAt, this.since) < Date.now() - STALE_AGY_ACTIVITY_MS
      ) {
        this.phase = null;
        this.#settledIdle = true;
      }
    }
  }

  #noteHookAgentState(sample) {
    const {
      entry,
      programState,
      programAt = 0,
      strongAt = 0,
      weakAt = 0,
      stopAt = 0,
    } = sample;
    const entryAt = entry?.updatedAt ?? 0;
    const entryStatus = entry ? statusOfEntry(entry) : "unknown";
    const programIsIdle = programState === "done" || programState === "idle";
    const entryIsIdle = entryStatus === "idle";
    const latestWorkAt = Math.max(this.since, strongAt, weakAt);
    const latestIdleAt = Math.max(
      stopAt,
      programIsIdle ? programAt : 0,
      entryIsIdle ? entryAt : 0,
    );

    if (this.phase === "working") {
      const hookAndProgramIdle =
        entryIsIdle && entry?.hookEvent === "Stop" && programIsIdle && latestIdleAt > strongAt;
      const stopBeatsWeakBounce =
        isStopSettledIdle(sample, latestIdleAt) && weakAt <= stopAt + 2_000;
      if (latestIdleAt > latestWorkAt || hookAndProgramIdle || stopBeatsWeakBounce) {
        // Settle to idle without synthesizing a finished turn or pushing this.since
        // past a concurrent Completed notification's whole-second timestamp.
        this.phase = null;
        this.#settledIdle = true;
        this.passedOver = Math.max(this.passedOver, weakAt);
        return;
      }
      if (programState === "clear" && programAt > latestWorkAt) {
        this.phase = null;
        this.#settledIdle = false;
        this.passedOver = Math.max(this.passedOver, weakAt);
      }
      return;
    }

    if (this.phase === "blocked") {
      // cmux can leave stale waiting/permission/question notices active after a
      // turn finishes while claude-hook-sessions.json is idle + hookEvent "Stop"
      // or the pane's Stop hook outdates every prompt and request (even if
      // OSC 7501 still carries a stale "working" timestamp from before Stop).
      const programAllowsIdle = !hasFreshProgramWorking(sample, latestIdleAt) && !isDialog(programState);
      const hookStopSettledIdle =
        entryStatus === "idle" &&
        entry?.hookEvent === "Stop" &&
        latestIdleAt > strongAt &&
        programAllowsIdle;
      const waitingNoticeStoppedIdle =
        (sample.notice === null || sample.notice?.class === "waiting") &&
        isStopSettledIdle(sample, latestIdleAt);
      if (
        (stopAt > this.since && (sample.requestAt ?? 0) <= this.since) ||
        (isIdleReminderNotice(sample.notice) && latestIdleAt > Math.max(strongAt, weakAt)) ||
        hookStopSettledIdle ||
        waitingNoticeStoppedIdle
      ) {
        this.phase = null;
        this.#settledIdle = true;
      }
      return;
    }
    if (ATTENTION.has(this.phase)) return;

    if (programState === "working" && programAt > Math.max(this.since, latestIdleAt)) {
      this.#move("working", programAt);
      return;
    }
    if (entryStatus === "working" && entryAt > Math.max(this.since, latestIdleAt)) {
      this.#move("working", entryAt);
      return;
    }
    if (this.phase === null) {
      if (programIsIdle && programAt > this.since) {
        this.#settledIdle = true;
      } else if (programState === "clear" && programAt > this.since) {
        this.#settledIdle = false;
      }
    }
  }

  #noteWork(strongAt, weakAt, isWaiting) {
    // A submitted prompt outdates every notice before it, even mid-work.
    if (strongAt > this.since) {
      this.phase = "working";
      this.#settledIdle = false;
      this.since = strongAt;
    }
    if (weakAt <= Math.max(this.since, this.passedOver)) return;
    // A tool can run beside a prompt nobody has read yet, or an open dialog.
    if (ATTENTION.has(this.phase) && isWaiting) this.passedOver = weakAt;
    else this.#move("working", weakAt);
  }

  #noteProgram(state, at, since) {
    if (at <= this.since) return;
    if (isDialog(state)) {
      // A report comes only on a change, so a later one is another dialog.
      if (this.phase === "blocked" && this.dialog === this.episode) this.episode += 1;
      else this.enterAttention("blocked");
      this.dialog = this.episode;
      if (at <= since) this.predating = this.#attentionKey;
    } else if (state === "error" || state === "failed") {
      this.enterAttention("error");
      if (at <= since) this.predating = this.#attentionKey;
    } else if (state === "working") {
      this.phase = "working";
      this.#settledIdle = false;
    } else if (state === "done") {
      if (this.phase === "working" || this.phase === "blocked") {
        this.finish(at);
        if (at <= since) this.seen = this.turn;
      } else if (this.phase === "done" || this.phase === "error") {
        return;
      } else if (at > since) {
        this.finish(at);
      } else {
        this.phase = null;
        this.#settledIdle = true;
      }
    } else if (this.phase === "blocked") {
      this.phase = null;
      this.#settledIdle = state === "idle";
    } else if (state === "clear") {
      this.phase = null;
      this.#settledIdle = false;
    } else if (state === "idle") {
      if (this.phase === "done" || this.phase === "error") return;
      // Settle to idle without pushing this.since past a concurrent Completed notice.
      this.phase = null;
      this.#settledIdle = true;
      return;
    } else {
      return;
    }
    this.since = at;
  }

  #take(notice, since, requestAt, sample) {
    this.noticeId = notice.id;
    if (precedes(notice.createdAt, this.since)) return;
    if (!this.#openAnother(notice, requestAt)) {
      const move = NOTICE_MOVES[notice.class];
      if (move === undefined) return;
      const { phase, episode, turn } = this;
      move(this, notice, requestAt, sample);
      if (this.phase !== phase || this.episode !== episode || this.turn !== turn) this.#begin(notice, requestAt);
    }
    // What stood before this cmux was first watched is old news.
    if (precedes(notice.createdAt, since)) {
      this.seen = this.turn;
      if (ATTENTION.has(this.phase)) this.predating = this.#attentionKey;
    }
  }

  // Events can trail the snapshot: the prompt a notice answers, or the question
  // it shows, may be reported only after the notice was read.
  #revisit(notice, since, requestAt, sample) {
    if (this.phase === "working") this.#take(notice, since, requestAt, sample);
    else this.#openAnother(notice, requestAt);
  }

  #openAnother(notice, requestAt) {
    if (!this.#isAnotherPrompt(notice, requestAt)) return false;
    this.episode += 1;
    this.#begin(notice, requestAt);
    return true;
  }

  // What went before, work included, belongs to what this notice replaced.
  #begin(notice, requestAt) {
    this.since = Math.max(this.since, notice.createdAt, this.passedOver);
    this.asked = requestAt;
  }

  // A prompt answered away from the Mac can stay unread. Work since then and a
  // new question show that this notice is about another one.
  #isAnotherPrompt(notice, requestAt) {
    const asksAgain =
      (notice.class === "permission" || notice.class === "question" || notice.class === "waiting") &&
      !isIdleReminderNotice(notice);
    return (
      asksAgain &&
      this.phase === "blocked" &&
      this.passedOver > this.since &&
      requestAt > Math.max(this.asked, this.since)
    );
  }

  #noteCleared() {
    if (this.noticeId === null) return;
    this.noticeId = null;
    if (ATTENTION.has(this.phase)) this.phase = null;
    this.seen = this.turn;
  }

  #move(phase, at) {
    if (this.phase === phase) return;
    this.phase = phase;
    this.#settledIdle = false;
    this.since = Math.max(this.since, at);
  }

  enterAttention(phase) {
    if (this.phase === phase) return;
    this.phase = phase;
    this.#settledIdle = false;
    if (phase !== "blocked") this.agyPromptKey = null;
    this.episode += 1;
  }

  finish(at) {
    if (this.phase === "done" && at - this.since < SAME_TURN_MS) return;
    this.phase = "done";
    this.#settledIdle = false;
    this.agyPromptKey = null;
    this.turn += 1;
  }

  get #attentionKey() {
    return `${this.phase}:${this.episode}`;
  }

  /**
   * The episode to notify about, or null. While the user can see the prompt it
   * waits, and once decided it stays, so looking at it cannot send it twice.
   */
  announce({ watched, read }) {
    if (!ATTENTION.has(this.phase)) return null;
    const key = this.#attentionKey;
    if (this.announced === key) return key;
    if (watched || read || this.predating === key) return null;
    this.announced = key;
    return key;
  }

  get isSettledIdle() {
    return this.#settledIdle;
  }

  get agentStatus() {
    if (this.phase === "done") return "idle";
    return this.phase ?? (this.#settledIdle ? "idle" : "unknown");
  }

  get ended() {
    return this.phase === "done" ? { turn: this.turn, word: "done" } : null;
  }

  isDoneFor() {
    return this.ended !== null && this.seen < this.turn;
  }

  toJSON() {
    const { phase, since, turn, seen, episode, announced, predating, noticeId, passedOver, asked, dialog, agyPromptKey } = this;
    return {
      phase,
      since,
      turn,
      seen,
      episode,
      announced,
      predating,
      noticeId,
      passedOver,
      asked,
      dialog,
      agyPromptKey,
      ...(this.#settledIdle ? { settledIdle: true } : {}),
    };
  }

  static restore(value) {
    const state = new CmuxTurnState();
    state.phase = PHASES.has(value?.phase) ? value.phase : null;
    for (const field of ["since", "turn", "seen", "episode", "passedOver", "asked", "dialog"]) {
      state[field] = wholeNumber(value?.[field]);
    }
    for (const field of ["announced", "predating", "noticeId", "agyPromptKey"]) state[field] = textOrNull(value?.[field]);
    state.#settledIdle = value?.settledIdle === true;
    return state;
  }
}

export function cmuxDecisionSignature(pane, turns) {
  return JSON.stringify([
    pane.kind,
    pane.excluded,
    pane.watched,
    pane.notice?.read ?? null,
    pane.programState,
    pane.programAt,
    pane.stopAt ?? 0,
    pane.agyPrompt?.key ?? null,
    pane.entry?.lifecycle ?? null,
    pane.entry?.updatedAt ?? 0,
    turns.noticeId,
    turns.phase,
    turns.agentStatus,
    turns.episode,
    turns.turn,
    turns.seen,
  ]);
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

/** A pane's status as the app's Agents list shows it: its turns', else what its records last said. */
export const statusShownFor = (pane, turns) =>
  turns.agentStatus === "unknown" ? fallbackStatusFor(pane) : turns.agentStatus;
