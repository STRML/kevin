// The one line each cmux pane shows under its title: what it asks, what it last
// said, or the prompt it works on. Written to cmux/summaries.json for the loop to
// relay. It comes from the Agent's own transcript through the readers that
// decide an alert's detail, and obeys the same rules as to which session and
// turn the words belong to. Nothing here is ever logged.

import { chmodSync, existsSync, mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

import { fitLine } from "../shared/notification-detail.js";
import {
  SAME_PROMPT_MS,
  blocksOf,
  claudeConversation,
  cmuxDetail,
  instant,
  isPrompt,
  lastWords,
  plain,
  textOf,
} from "./detail.js";
import { includesText } from "./notifier.js";
import { claudeTail, codexTail } from "./transcript.js";

const FILE = join("cmux", "summaries.json");
const CAP_BYTES = 256 * 1024;
// A file nothing has changed in is written again this often, so that a reader can
// tell a Helper that is gone from one with nothing new to say.
const HEARTBEAT_MS = 30_000;
// How soon a pane that is working is read again, and how long a pane with no
// transcript is left alone.
const WORKING_EVERY_MS = 5000;
const MISSING_FOR_MS = 30_000;
// A message may not be written yet when the pane first reads as finished.
const TRIES_WHEN_EMPTY = 4;
const SECOND_MS = 1000;
// What the CLI writes into a prompt that no one typed.
const NOT_TYPED = /^(<(command-|local-command|system-reminder|user-prompt-submit-hook|bash-)|\[Request interrupted)/;

/** Whether the pane holds another session, or has had a prompt or request since `pane` was taken. */
function hasMovedOn(pane) {
  const current = pane.current();
  return (
    current.session?.id !== pane.session.id ||
    current.session?.workstream !== pane.session.workstream ||
    (current.strongAt ?? 0) !== (pane.strongAt ?? 0) ||
    (current.requestAt ?? 0) !== (pane.requestAt ?? 0)
  );
}

const fresh = (key) => ({ key, tries: 0, readAt: -Infinity, words: undefined, stamp: null, path: null });

const wordsOf = (k, text, at) => {
  const line = fitLine(text);
  return line === "" || at === null || at === undefined ? null : { k, text: line, at };
};

function promptText(entry) {
  const { content } = entry.message;
  return typeof content === "string" ? content : blocksOf(entry).filter((block) => block.type === "text").map((block) => block.text).join("\n");
}

/** A prompt a person typed, which is shown as it was. */
function typedPrompt(entry) {
  const text = promptText(entry);
  return NOT_TYPED.test(text.trimStart()) ? null : wordsOf("prompt", text, entry.at);
}

// The notification's own generic words are no summary, so only a request or
// the transcript's open question counts.
function askedWords(detail, notice) {
  if (detail === null) return null;
  const first = (detail.text ?? "").split("\n")[0];
  const text = detail.k === "permission" && detail.head ? `${detail.head}: ${first}`.replace(/: $/, "") : first || detail.head;
  return wordsOf("ask", text, notice.createdAt);
}

function claudeWords({ status, entries, pane }) {
  const conversation = claudeConversation(entries, pane.session.id, { end: Infinity, latest: Infinity });
  const promptAt = conversation.findLastIndex(isPrompt);
  const prompt = promptAt < 0 ? null : conversation[promptAt];
  const start = pane.strongAt ?? 0;
  // A prompt a hook reported that the transcript does not hold yet: what it holds is an earlier turn's.
  if (start > 0 && prompt !== null && prompt.at + SAME_PROMPT_MS < start) return null;
  if (status === "working" && prompt === null && start === 0) return null;
  const after = conversation.slice(promptAt + 1).filter((entry) => start === 0 || entry.at + SECOND_MS > start);
  if (status === "error") {
    const last = lastWords(after, (entry) => entry.isApiErrorMessage === true);
    return last === undefined ? null : wordsOf("error", textOf(last), last.at);
  }
  const last = lastWords(after, (entry) => !entry.isApiErrorMessage);
  if (last !== undefined) return wordsOf("said", plain(textOf(last)), last.at);
  return status === "working" && prompt !== null ? typedPrompt(prompt) : null;
}

const assistantText = (entry) => {
  const { type, payload } = entry;
  if (type === "event_msg" && payload?.type === "agent_message") return payload.message;
  if (type !== "response_item" || payload?.type !== "message" || payload.role !== "assistant") return null;
  const blocks = Array.isArray(payload.content) ? payload.content : [];
  return blocks.map((block) => block?.text).filter((text) => typeof text === "string").join("\n");
};

const startsCodexTurn = ({ type, payload }) =>
  type === "event_msg" && ["task_started", "turn_started", "user_message"].includes(payload?.type);

function codexWords({ status, entries }) {
  const stamped = entries.map((entry) => ({ ...entry, at: instant(entry.timestamp) })).filter((entry) => entry.at !== null);
  const begun = stamped.findLastIndex(startsCodexTurn);
  const after = stamped.slice(begun + 1);
  const completion = after.findLast((entry) => entry.type === "event_msg" && entry.payload?.type === "task_complete");
  if (status === "error") {
    return typeof completion?.payload?.error?.message === "string"
      ? wordsOf("error", completion.payload.error.message, completion.at)
      : null;
  }
  if (status === "idle" && typeof completion?.payload?.last_agent_message === "string") {
    return wordsOf("said", plain(completion.payload.last_agent_message), completion.at);
  }
  const last = after.findLast((entry) => typeof assistantText(entry) === "string" && assistantText(entry).trim() !== "");
  if (last !== undefined) return wordsOf("said", plain(assistantText(last)), last.at);
  const typed = stamped.findLast((entry) => entry.type === "event_msg" && entry.payload?.type === "user_message");
  return status === "working" && typed !== undefined ? wordsOf("prompt", typed.payload.message, typed.at) : null;
}

const READERS = {
  claude: { tail: (pane, home, known) => claudeTail({ configDir: pane.homes?.claude || join(home, ".claude"), sessionId: pane.session.id, cwd: pane.session.cwd, known }), words: claudeWords },
  codex: { tail: (pane, home, known) => codexTail({ codexHome: pane.homes?.codex || join(home, ".codex"), sessionId: pane.session.id, known }), words: codexWords },
};

/**
 * Keeps `cmux/summaries.json` current. `refresh` takes the panes of one cmux
 * process, each `{ surface, status, counters, pane }`: `counters` change when a
 * hook or notification moves the pane on, and `pane` is the follower's record.
 */
export function cmuxSummaries({ directory, home = homedir(), now = Date.now }) {
  const path = join(directory, FILE);
  const memory = new Map();
  const missing = new Map();
  let boot = null;
  let written = null;
  let writtenAt = -Infinity;
  let epoch = 0;
  let running = null;
  let queued = null;

  function remove() {
    rmSync(path, { force: true });
    written = null;
    writtenAt = -Infinity;
  }

  function publish(panes) {
    const sizeOf = (entry) => Buffer.byteLength(JSON.stringify(entry));
    let kept = Object.entries(panes).sort((a, b) => b[1].at - a[1].at);
    const envelope = Buffer.byteLength(JSON.stringify({ v: 1, boot, wrote: now(), panes: {} }));
    let total = envelope + kept.reduce((sum, [surface, entry]) => sum + sizeOf(surface) + sizeOf(entry) + 2, 0);
    while (total > CAP_BYTES && kept.length > 0) {
      const [surface, entry] = kept.pop();
      total -= sizeOf(surface) + sizeOf(entry) + 2;
    }
    kept = kept.sort((a, b) => (a[0] < b[0] ? -1 : 1));
    const content = JSON.stringify({ v: 1, boot, panes: Object.fromEntries(kept) });
    if (content === written && now() - writtenAt < HEARTBEAT_MS && existsSync(path)) return;
    const text = JSON.stringify({ v: 1, boot, wrote: now(), panes: Object.fromEntries(kept) });
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    const temporary = `${path}.${process.pid}.tmp`;
    writeFileSync(temporary, text, { mode: 0o600 });
    chmodSync(temporary, 0o600);
    renameSync(temporary, path);
    written = content;
    writtenAt = now();
  }

  async function transcriptWords(item, state) {
    const { pane, status } = item;
    const reader = READERS[pane.kind];
    if (reader === undefined || missing.get(pane.session.id) > now()) return null;
    const tail = await reader.tail(pane, home, { path: state.path, stamp: state.stamp });
    if (tail === null) {
      missing.set(pane.session.id, now() + MISSING_FOR_MS);
      return null;
    }
    missing.delete(pane.session.id);
    state.path = tail.path;
    state.stamp = tail.stamp;
    return tail.unchanged ? state.words : reader.words({ status, entries: tail.entries, pane });
  }

  const wordsFor = async (item, state) => {
    const { pane, status } = item;
    if (status === "blocked") {
      const detail = await cmuxDetail({ status, pane, notice: pane.notice, feed: pane.feed, current: pane.current, home, noticeWords: false });
      return askedWords(detail, pane.notice);
    }
    return ["working", "idle", "error"].includes(status) ? transcriptWords(item, state) : null;
  };

  const isDue = (state) =>
    state.words === undefined
      ? true
      : now() - state.readAt >= WORKING_EVERY_MS && (state.words === null ? state.tries < TRIES_WHEN_EMPTY : state.isWorking);

  async function summarize(item) {
    const { surface, status, counters, pane } = item;
    if (!pane.session?.id) return null;
    const key = [pane.session.id, status, pane.notice?.id, pane.strongAt, pane.requestAt, ...counters].join("\u0000");
    let state = memory.get(surface);
    if (state?.key !== key) {
      state = fresh(key);
      memory.set(surface, state);
    }
    state.isWorking = status === "working";
    if (!isDue(state)) return state.words;
    state.readAt = now();
    state.tries += 1;
    let words = null;
    if (!hasMovedOn(pane)) {
      try {
        words = await wordsFor(item, state);
      } catch {
        words = null;
      }
    }
    if (hasMovedOn(pane)) words = null;
    state.words = words;
    return words;
  }

  async function run(next) {
    const mine = epoch;
    if (!includesText(directory)) {
      remove();
      return;
    }
    if (next.boot !== boot) {
      memory.clear();
      boot = next.boot;
    }
    const panes = {};
    const found = [];
    const live = new Set();
    for (const item of next.items) {
      live.add(item.surface);
      const words = await summarize(item);
      // A prompt or another session may have come while others were read.
      if (words !== null) found.push([item, words]);
    }
    for (const [item, words] of found) {
      if (hasMovedOn(item.pane)) continue;
      const { pid } = item.pane;
      panes[item.surface] = { session: item.pane.session.id, ...(Number.isSafeInteger(pid) ? { pid } : {}), ...words };
    }
    for (const surface of memory.keys()) if (!live.has(surface)) memory.delete(surface);
    if (mine === epoch) publish(panes);
  }

  async function drain(first) {
    let next = first;
    while (next !== null) {
      try {
        await run(next);
      } catch {
        // What failed may quote the conversation, so nothing is said of it.
      }
      next = queued;
      queued = null;
    }
  }

  return {
    refresh(newBoot, items) {
      const next = { boot: newBoot, items };
      if (running !== null) {
        queued = next;
        return running;
      }
      running = drain(next).finally(() => {
        running = null;
      });
      return running;
    },
    clear() {
      epoch += 1;
      queued = null;
      memory.clear();
      boot = null;
      remove();
    },
  };
}
