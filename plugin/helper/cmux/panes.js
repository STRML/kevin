// What the watcher knows of each pane between snapshots, kept on disk so a
// restarted Helper resumes the same cmux: its Agent, its last signs of work, and
// whether its process is one whose turns reach the user.

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

const VERSION = 1;
const VERDICT_LIFE_MS = 60_000;
const ACTIVITY_FIELDS = { strong: "strongAt", weak: "weakAt", request: "requestAt" };

const emptyPane = () => ({
  kind: null,
  pid: null,
  excluded: false,
  /** Excluded only because the process could not be judged yet. */
  unsure: false,
  strongAt: 0,
  weakAt: 0,
  requestAt: 0,
  programState: null,
  programAt: 0,
});
const emptyBook = () => ({ boot: null, since: 0, seq: null, panes: {} });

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
    try {
      const file = JSON.parse(readFileSync(path, "utf8"));
      if (file?.v === VERSION && typeof file.panes === "object") this.#book = { ...emptyBook(), ...file };
    } catch {
      // Absent or unreadable: this cmux reads as seen for the first time.
    }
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
    this.#book = { ...emptyBook(), boot, since: Date.now() };
    this.#verdicts.clear();
  }

  noteSequence(seq) {
    this.#book.seq = seq;
  }

  paneFor(surface) {
    return this.#book.panes[surface] ?? emptyPane();
  }

  async note({ surface, kind, pid, lastingProcess, activity, programState, at }) {
    const pane = { ...this.paneFor(surface) };
    if (pid !== null) {
      const judged = await this.#judge(pid, lastingProcess);
      if (judged?.eligible === false && (await this.#isNestedBeside(pane, pid))) return;
      if (judged !== null) {
        pane.excluded = !judged.eligible;
        pane.unsure = judged.unsure === true;
        if (judged.eligible) pane.pid = pid;
      }
    }
    pane.kind = kind ?? pane.kind;
    if (programState !== undefined && programState !== pane.programState) {
      pane.programState = programState;
      pane.programAt = at;
    }
    const field = ACTIVITY_FIELDS[activity];
    if (field !== undefined) pane[field] = Math.max(pane[field] ?? 0, at);
    this.#book.panes[surface] = pane;
  }

  /** `{eligible, unsure}` for a process, or null when nothing can be said of it. */
  async #judge(pid, lastingProcess) {
    const known = this.#verdicts.get(pid);
    if (known !== undefined && this.#now() - known.at < VERDICT_LIFE_MS) return known;
    let verdict;
    try {
      verdict = await this.#inspect(pid);
    } catch {
      return known ?? null;
    }
    // A process that exited, or whose environment cannot be read this time,
    // stays what it was seen to be.
    if (known !== undefined && (verdict === null || verdict.unreadable)) return known;
    if (verdict === null && !lastingProcess) return null;
    // Never read: left to herdr-core for now, and looked at again next time.
    if (verdict?.unreadable) return { eligible: false, unsure: true };
    // A process gone before anyone looked was a one-shot run.
    const eligible =
      verdict !== null && verdict.interactive && !verdict.core && !this.#isCoveredElsewhere(verdict);
    const judged = { eligible, at: this.#now() };
    this.#verdicts.set(pid, judged);
    return judged;
  }

  async #isNestedBeside(pane, pid) {
    if (pane.pid === null || pane.pid === pid || pane.excluded) return false;
    try {
      return (await this.#inspect(pane.pid)) !== null;
    } catch {
      return true;
    }
  }

  /** After lost events, what a program last said may no longer hold. */
  forgetProgramStates() {
    for (const pane of Object.values(this.#book.panes)) pane.programState = null;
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
