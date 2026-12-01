// One cmux pane's turns and prompts (ADR 0070), folded from the pane's latest
// cmux notification and its latest signs of work. A Blocked or Error episode
// lasts until the Agent is seen to move on, however often cmux notifies in it.

import { holdsDialog, isReadNotice } from "./signals.js";

const ATTENTION = new Set(["blocked", "error"]);
const PHASES = new Set(["working", "blocked", "error", "done"]);
const WHOLE_SECOND_SLACK_MS = 999;
// cmux can say Completed twice of one turn, moments apart.
const SAME_TURN_MS = 30_000;

const wholeNumber = (value) => (Number.isSafeInteger(value) && value >= 0 ? value : 0);
const textOrNull = (value) => (typeof value === "string" ? value : null);

// A time cmux wrote without a fraction can be up to a second early.
const precedes = (createdAt, since) =>
  createdAt + (createdAt % 1000 === 0 ? WHOLE_SECOND_SLACK_MS : 0) < since;

const NOTICE_MOVES = {
  permission: (turns) => turns.enterAttention("blocked"),
  error: (turns) => turns.enterAttention("error"),
  completed: (turns, { createdAt }) => turns.finish(createdAt),
  // cmux also says Waiting as the idle reminder after a finished turn, where
  // only a question asked since then makes it a prompt.
  waiting: (turns, _notice, requestAt) => {
    const isReminder = turns.phase === "done" && requestAt <= turns.since;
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
    if (noticeFirst) this.#take(notice, since, requestAt);
    this.#noteWork(strongAt, weakAt, held || (notice !== null && !notice.read));
    if (isNew && !noticeFirst) this.#take(notice, since, requestAt);
    else if (!isNew && notice !== null && notice.createdAt > this.since) this.#revisit(notice, since, requestAt);
    if (sample.kind === "omp") this.#noteProgram(sample.programState, sample.programAt ?? 0, since);
    if (notice === null && !held) this.#noteCleared();
    this.#dropUnknownDialog(sample, notice);
    if (this.phase === "done" && (watched || isReadNotice(notice))) this.seen = this.turn;
  }

  #noteWork(strongAt, weakAt, isWaiting) {
    // A submitted prompt outdates every notice before it, even mid-work.
    if (strongAt > this.since) {
      this.phase = "working";
      this.since = strongAt;
    }
    if (weakAt <= Math.max(this.since, this.passedOver)) return;
    // A tool can run beside a prompt nobody has read yet, or an open dialog.
    if (ATTENTION.has(this.phase) && isWaiting) this.passedOver = weakAt;
    else this.#move("working", weakAt);
  }

  // A dialog known only from the program's word may have closed once that word is
  // lost. A prompt cmux still lists unread holds the pane by itself.
  #dropUnknownDialog({ kind, programState = null }, notice) {
    const isOnlyDialog = kind === "omp" && this.phase === "blocked" && this.dialog === this.episode;
    const asks = notice !== null && !notice.read && (notice.class === "permission" || notice.class === "waiting");
    if (isOnlyDialog && programState === null && !asks) this.phase = null;
  }

  #noteProgram(state, at, since) {
    if (at <= this.since) return;
    if (state === "blocked") {
      // A report comes only on a change, so a later one is another dialog.
      if (this.phase === "blocked" && this.dialog === this.episode) this.episode += 1;
      else this.enterAttention("blocked");
      this.dialog = this.episode;
      if (at <= since) this.predating = this.#attentionKey;
    } else if (this.phase === "blocked") {
      this.phase = state === "working" ? "working" : null;
    } else {
      return;
    }
    this.since = at;
  }

  #take(notice, since, requestAt) {
    this.noticeId = notice.id;
    if (precedes(notice.createdAt, this.since)) return;
    if (!this.#openAnother(notice, requestAt)) {
      const move = NOTICE_MOVES[notice.class];
      if (move === undefined) return;
      const { phase, episode, turn } = this;
      move(this, notice, requestAt);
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
  #revisit(notice, since, requestAt) {
    if (this.phase === "working") this.#take(notice, since, requestAt);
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
    const asksAgain = notice.class === "permission" || notice.class === "waiting";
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
    this.since = Math.max(this.since, at);
  }

  enterAttention(phase) {
    if (this.phase === phase) return;
    this.phase = phase;
    this.episode += 1;
  }

  finish(at) {
    if (this.phase === "done" && at - this.since < SAME_TURN_MS) return;
    this.phase = "done";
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

  get agentStatus() {
    if (this.phase === "done") return "idle";
    return this.phase ?? "unknown";
  }

  get ended() {
    return this.phase === "done" ? { turn: this.turn, word: "done" } : null;
  }

  isDoneFor() {
    return this.ended !== null && this.seen < this.turn;
  }

  toJSON() {
    const { phase, since, turn, seen, episode, announced, predating, noticeId, passedOver, asked, dialog } = this;
    return { phase, since, turn, seen, episode, announced, predating, noticeId, passedOver, asked, dialog };
  }

  static restore(value) {
    const state = new CmuxTurnState();
    state.phase = PHASES.has(value?.phase) ? value.phase : null;
    for (const field of ["since", "turn", "seen", "episode", "passedOver", "asked", "dialog"]) {
      state[field] = wholeNumber(value?.[field]);
    }
    for (const field of ["announced", "predating", "noticeId"]) state[field] = textOrNull(value?.[field]);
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
    turns.noticeId,
    turns.phase,
    turns.episode,
    turns.turn,
    turns.seen,
  ]);
}
