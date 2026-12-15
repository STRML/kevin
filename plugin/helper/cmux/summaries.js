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
  claudeConversation,
  cmuxDetail,
  instant,
  isHarnessText,
  isHumanPrompt,
  isPrompt,
  lastWords,
  ompConversation,
  ompText,
  promptText,
  plain,
  textOf,
} from "./detail.js";
import { includesText, wantsCmuxFollower } from "./notifier.js";
import { DEEPEST_TAIL_BYTES, agyBrainHomes, agyTail, claudeTail, codexTail, ompTail } from "./transcript.js";

const FILE = join("cmux", "summaries.json");
// Under the 256 KB the loop reads at most, which it drops whole when over.
const CAP_BYTES = 240 * 1024;
// A file nothing has changed in is written again this often, so that a reader can
// tell a Helper that is gone from one with nothing new to say.
const HEARTBEAT_MS = 30_000;
// How soon a pane that is working is read again, and how long a pane with no
// transcript is left alone.
const WORKING_EVERY_MS = 5000;
const OMP_RECHECK_MS = 10_000;
const MISSING_FOR_MS = 30_000;
// A message may not be written yet when the pane first reads as finished.
const TRIES_WHEN_EMPTY = 4;
// How far back an idle pane's transcript is read, in turn, for the last thing it said.
const STEPS_BACK = [1024 * 1024, 2 * 1024 * 1024, DEEPEST_TAIL_BYTES];
const SECOND_MS = 1000;

/** Whether the pane holds another session, or has had a prompt or request since `pane` was taken. */
function hasMovedOn(pane) {
  const current = pane.current();
  return (
    current.session?.id !== pane.session?.id ||
    current.session?.workstream !== pane.session?.workstream ||
    (current.sessionPid ?? null) !== (pane.sessionPid ?? null) ||
    (current.strongAt ?? 0) !== (pane.strongAt ?? 0) ||
    (current.requestAt ?? 0) !== (pane.requestAt ?? 0) ||
    (current.agyPrompt?.key ?? null) !== (pane.agyPrompt?.key ?? null)
  );
}

const NOT_TRIED = Symbol("not tried");

const fresh = (key) => ({ key, tries: 0, readAt: -Infinity, words: undefined, stamp: null, path: null });

const wordsOf = (k, text, at) => {
  const line = fitLine(text);
  return line === "" || at === null || at === undefined ? null : { k, text: line, at };
};

/** A prompt a person typed, which is shown as it was. */
function typedPrompt(entry) {
  const text = promptText(entry);
  return isHarnessText(text) ? null : wordsOf("prompt", text, entry.at);
}

// The notification's own generic words are no summary, so only a request or
// the transcript's open question counts.
const GENERIC_ASK_BODIES = /^(antigravity has a question for you|.*needs your attention\.?)$/i;

function askedWords(detail, notice, entry, agyPrompt, programAt = 0) {
  if (detail === null) return null;
  const first = (detail.text ?? "").split("\n")[0];
  const text = detail.k === "permission" && detail.head ? `${detail.head}: ${first}`.replace(/: $/, "") : first || detail.head;
  const at =
    agyPrompt?.at && agyPrompt.at > (notice?.createdAt ?? 0)
      ? agyPrompt.at
      : (notice?.createdAt ?? agyPrompt?.at ?? (programAt > 0 ? programAt : undefined) ?? entry?.updatedAt);
  return wordsOf("ask", text, at);
}

// A pane that is busy or at rest shows the prompt it was given when it has said nothing at all.
const isAtWork = (status) => status === "working" || status === "idle";

function claudeWords({ status, entries, pane }) {
  const conversation = claudeConversation(entries, pane.session.id, { end: Infinity, latest: Infinity });
  const humanAt = conversation.findLastIndex(isHumanPrompt);
  const prompt = humanAt < 0 ? null : conversation[humanAt];
  const start = pane.strongAt ?? 0;
  // A prompt of any kind that a hook reported and the transcript does not hold yet: what it holds is an earlier turn's.
  const newest = conversation.findLast(isPrompt);
  if (start > 0 && newest !== undefined && newest.at + SAME_PROMPT_MS < start) return null;
  // A turn the harness began leaves the person's turn where it was.
  const after = conversation.slice(humanAt + 1).filter((entry) => prompt !== null || start === 0 || entry.at + SECOND_MS > start);
  if (status === "error") {
    const last = lastWords(after, (entry) => entry.isApiErrorMessage === true);
    return last === undefined ? null : wordsOf("error", textOf(last), last.at);
  }
  const isSaid = (entry) => !entry.isApiErrorMessage;
  const last = lastWords(after, isSaid) ?? (status === "working" ? undefined : lastWords(conversation, isSaid));
  if (last !== undefined) return wordsOf("said", plain(textOf(last)), last.at);
  return isAtWork(status) && prompt !== null ? typedPrompt(prompt) : null;
}

const assistantText = (entry) => {
  const { type, payload } = entry;
  if (type === "event_msg" && payload?.type === "agent_message") return payload.message;
  if (type !== "response_item" || payload?.type !== "message" || payload.role !== "assistant") return null;
  const blocks = Array.isArray(payload.content) ? payload.content : [];
  return blocks.map((block) => block?.text).filter((text) => typeof text === "string").join("\n");
};

const isEvent = (types) => ({ type, payload }) => type === "event_msg" && types.includes(payload?.type);
const startsCodexTurn = isEvent(["task_started", "turn_started", "user_message"]);
const opensCodexTurn = isEvent(["task_started", "turn_started"]);

function codexWords({ status, entries, pane }) {
  const stamped = entries.map((entry) => ({ ...entry, at: instant(entry.timestamp) })).filter((entry) => entry.at !== null);
  const begun = stamped.findLastIndex(startsCodexTurn);
  // A prompt a hook reported that the rollout does not hold yet: what it holds is an earlier turn's.
  const start = pane.strongAt ?? 0;
  if (start > 0 && begun >= 0 && stamped[begun].at + SAME_PROMPT_MS < start) return null;
  // With no start in the tail, only a hook's own turn start or a turn's completion places words.
  if (begun < 0 && start === 0 && status === "working") return null;
  const after = stamped.slice(begun + 1).filter((entry) => start === 0 || entry.at + SECOND_MS > start);
  const completion = after.findLast((entry) => entry.type === "event_msg" && entry.payload?.type === "task_complete");
  if (status === "error") {
    return typeof completion?.payload?.error?.message === "string"
      ? wordsOf("error", completion.payload.error.message, completion.at)
      : null;
  }
  if (status === "idle" && typeof completion?.payload?.last_agent_message === "string") {
    return wordsOf("said", plain(completion.payload.last_agent_message), completion.at);
  }
  const canTrustWords = begun >= 0 || start > 0;
  const last = canTrustWords
    ? after.findLast((entry) => typeof assistantText(entry) === "string" && assistantText(entry).trim() !== "")
    : undefined;
  if (last !== undefined) return wordsOf("said", plain(assistantText(last)), last.at);
  // Only a prompt that belongs to the turn that began last.
  const opened = stamped.findLastIndex(opensCodexTurn);
  const typed = stamped
    .slice(Math.max(opened, 0))
    .filter((entry) => start === 0 || entry.at + SECOND_MS > start)
    .findLast(isEvent(["user_message"]));
  return isAtWork(status) && typed !== undefined ? wordsOf("prompt", typed.payload.message, typed.at) : null;
}

// Antigravity's step log: what the model said is a PLANNER_RESPONSE it wrote, a prompt is the user's own input.
const isAgy = (type, source) => (entry) => entry.type === type && entry.source === source;
const isAgyPrompt = isAgy("USER_INPUT", "USER_EXPLICIT");
const isAgyReply = (entry) => isAgy("PLANNER_RESPONSE", "MODEL")(entry) && typeof entry.content === "string" && entry.content.trim() !== "";

// Mirrors AgyStep.userRequest. Extract before fitLine flattens and truncates the record.
function agyUserRequest(content) {
  if (typeof content !== "string") return "";
  const raw = content.trim();
  const open = "<USER_REQUEST>";
  if (!raw.startsWith(open)) return raw;
  const close = raw.indexOf("</USER_REQUEST>", open.length);
  return raw.slice(open.length, close === -1 ? undefined : close).trim();
}

function agyWords({ status, entries, mtimeMs }) {
  const fallbackAt = Number.isFinite(mtimeMs) ? Math.round(mtimeMs) : null;
  const stamped = entries
    .map((entry) => ({ ...entry, at: instant(entry.created_at) ?? fallbackAt }))
    .filter((entry) => entry.at !== null);
  const promptAt = stamped.findLastIndex(isAgyPrompt);
  const after = stamped.slice(promptAt + 1);
  if (status === "error") {
    const failed = after.findLast(isAgy("ERROR_MESSAGE", "SYSTEM"));
    return failed === undefined ? null : wordsOf("error", failed.content, failed.at);
  }
  const said = after.findLast(isAgyReply) ?? (status === "working" ? undefined : stamped.findLast(isAgyReply));
  if (said !== undefined) return wordsOf("said", plain(said.content), said.at);
  return (isAtWork(status) || status === "unknown") && promptAt >= 0
    ? wordsOf("prompt", agyUserRequest(stamped[promptAt].content), stamped[promptAt].at)
    : null;
}

function ompWords({ status, entries, mtimeMs }) {
  const fallbackAt = Number.isFinite(mtimeMs) ? Math.round(mtimeMs) : null;
  const stamped = ompConversation(entries, fallbackAt);
  const promptAt = stamped.findLastIndex((entry) => entry.message?.role === "user");
  const after = stamped.slice(promptAt + 1);
  if (status === "error") {
    const scope = promptAt >= 0 ? after : stamped;
    const failed = scope.findLast(
      (entry) =>
        entry.message?.role === "assistant" &&
        entry.message.stopReason === "error" &&
        (typeof entry.message.errorMessage === "string" || ompText(entry.message.content) !== ""),
    );
    if (failed === undefined) return null;
    const errText = failed.message.errorMessage || ompText(failed.message.content);
    return errText ? wordsOf("error", plain(errText), failed.at) : null;
  }
  const isSaid = (entry) => entry.message?.role === "assistant" && ompText(entry.message.content).trim() !== "";
  const said = after.findLast(isSaid) ?? (status === "working" ? undefined : stamped.findLast(isSaid));
  if (said !== undefined) return wordsOf("said", plain(ompText(said.message.content)), said.at);
  if ((isAtWork(status) || status === "unknown") && promptAt >= 0) {
    const prompt = ompText(stamped[promptAt].message.content);
    return prompt && !isHarnessText(prompt) ? wordsOf("prompt", prompt, stamped[promptAt].at) : null;
  }
  return null;
}

const READERS = {
  // Antigravity's step log is small, so a working pane's is read back as an idle one's is.
  agy: {
    stepsBackWhenWorking: true,
    tail: (pane, home, known, bytes) => {
      const [agyHome, ...extraHomes] = agyBrainHomes(home);
      return agyTail({
        agyHome,
        extraHomes,
        transcriptPath: pane.entry?.transcript ?? null,
        sessionId: pane.session.id,
        known,
        bytes,
      });
    },
    words: agyWords,
  },
  claude: { tail: (pane, home, known, bytes) => claudeTail({ configDir: pane.homes?.claude || join(home, ".claude"), sessionId: pane.session.id, cwd: pane.session.cwd, known, bytes }), words: claudeWords },
  codex: { tail: (pane, home, known, bytes) => codexTail({ codexHome: pane.homes?.codex || join(home, ".codex"), sessionId: pane.session.id, known, bytes }), words: codexWords },
  omp: {
    stepsBackWhenWorking: true,
    tail: (pane, home, known, bytes) =>
      ompTail({
        ompHome: pane.homes?.omp || join(home, ".omp", "agent"),
        home,
        sessionId: pane.session.id,
        transcriptPath: pane.entry?.transcript ?? null,
        cwd: pane.session.cwd ?? pane.cwd ?? null,
        known,
        bytes,
      }),
    words: ompWords,
  },
};

const STATUSES_FILE = join("cmux", "statuses.json");
const KNOWN_STATUSES = new Set(["blocked", "error", "working", "idle"]);

function writeAtomicJson(path, body) {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const temporary = `${path}.${process.pid}.tmp`;
  writeFileSync(temporary, body, { mode: 0o600 });
  chmodSync(temporary, 0o600);
  renameSync(temporary, path);
}

/**
 * Keeps `cmux/statuses.json` current with each followed pane's resolved Agent
 * status so the host loop reflects Helper-known blocked and idle states even
 * when cmux's own sidebar status lags.
 */
export function cmuxStatuses({ directory, now = Date.now }) {
  const path = join(directory, STATUSES_FILE);
  let written = null;
  let writtenAt = -Infinity;

  function clear() {
    rmSync(path, { force: true });
    written = null;
    writtenAt = -Infinity;
  }

  return {
    refresh(boot, items) {
      if (!boot || !wantsCmuxFollower(directory)) {
        clear();
        return;
      }
      const entries = [];
      for (const item of items) {
        if (!KNOWN_STATUSES.has(item.status)) continue;
        const pid = item.pane.sessionPid ?? item.pane.pid ?? null;
        const session = item.pane.session?.id ?? null;
        entries.push([
          item.surface,
          {
            status: item.status,
            ...(Number.isSafeInteger(pid) && pid > 1 ? { pid } : {}),
            ...(typeof session === "string" && session !== "" ? { session } : {}),
          },
        ]);
      }
      entries.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
      const panes = Object.fromEntries(entries);
      const content = JSON.stringify({ v: 1, boot, panes });
      if (content === written && now() - writtenAt < HEARTBEAT_MS && existsSync(path)) return;
      try {
        writeAtomicJson(path, JSON.stringify({ v: 1, boot, wrote: now(), panes }));
        written = content;
        writtenAt = now();
      } catch {
        // Best-effort status mirror alongside summaries.
      }
    },
    clear,
  };
}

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
  // What the newest snapshot says of each pane, so a read that began on an older one publishes nothing.
  let latest = { boot: null, keys: new Map(), panes: new Map() };
  // After lost events the book still holds what the pane was before them: a pane
  // shows no line until a report that names its session comes, which changes what is recorded here.
  let quarantined = new Map();
  // Events lost before any snapshot: the first one lists panes the book restored from before them.
  let isFirstHeld = false;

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
    writeAtomicJson(path, text);
    written = content;
    writtenAt = now();
  }

  // An idle pane's last message may lie before the end of a large transcript, past tool output.
  async function wordsFurtherBack(item, state, reader, tail) {
    let readTo = tail.size - (tail.from ?? 0);
    let prompted = null;
    for (const bytes of STEPS_BACK) {
      if (tail.from === 0 || readTo >= tail.size) break;
      const wider = await reader.tail(item.pane, home, { path: state.path, stamp: null }, bytes);
      if (wider === null) break;
      const words = reader.words({ status: item.status, entries: wider.entries, pane: item.pane, mtimeMs: wider.mtimeMs });
      if (words !== null && words.k !== "prompt") return words;
      prompted ??= words;
      readTo = wider.size - (wider.from ?? 0);
      if (wider.from === 0) break;
    }
    // A prompt is the last resort: the words may lie further back than the prompt was found.
    return prompted;
  }

  // What cmux kept of a finished turn's message, for a transcript that has none to show.
  function keptWords({ pane, status }, mtimeMs) {
    const kept = pane.entry;
    if (status !== "idle" || pane.kind !== "claude" || kept === undefined || !kept.lastSubtitle.startsWith("Completed")) return null;
    return kept.updatedAt + SECOND_MS < mtimeMs ? null : wordsOf("said", plain(kept.lastBody), kept.updatedAt);
  }

  async function transcriptWords(item, state) {
    const { pane, status } = item;
    const reader = READERS[pane.kind];
    if (reader === undefined) return null;
    const missingKey = pane.session.id;
    if (missing.get(missingKey) > now()) return NOT_TRIED;
    const tail = await reader.tail(pane, home, { path: state.path, stamp: state.stamp });
    if (tail === null) {
      missing.set(missingKey, now() + MISSING_FOR_MS);
      return null;
    }
    missing.delete(missingKey);
    state.path = tail.path;
    state.stamp = tail.stamp;
    if (tail.unchanged) return state.words;
    const words = reader.words({ status, entries: tail.entries, pane, mtimeMs: tail.mtimeMs });
    // A prompt stands only until the last message is found, and what cmux kept is better than it.
    if ((words !== null && words.k !== "prompt") || (status === "working" && !reader.stepsBackWhenWorking)) return words;
    const deeper = await wordsFurtherBack(item, state, reader, tail);
    if (deeper !== null && deeper.k !== "prompt") return deeper;
    return keptWords(item, tail.mtimeMs) ?? deeper ?? words;
  }

  const wordsFor = async (item, state) => {
    const { pane, status } = item;
    if (status === "blocked") {
      const detail = await cmuxDetail({ status, pane, notice: pane.notice, feed: pane.feed, current: pane.current, home, noticeWords: false });
      const agyAsk =
        detail === null &&
        pane.kind === "agy" &&
        (pane.notice?.class === "question" || pane.notice?.class === "permission") &&
        typeof pane.notice?.body === "string" &&
        !GENERIC_ASK_BODIES.test(pane.notice.body.trim())
          ? wordsOf("ask", plain(pane.notice.body), pane.notice.createdAt)
          : null;
      // No request or open question found: the last thing it said, which is what it waits on.
      return askedWords(detail, pane.notice, pane.entry, pane.agyPrompt, pane.programAt) ?? agyAsk ?? (pane.session?.id ? transcriptWords(item, state) : null);
    }
    return pane.session?.id && ["working", "idle", "error", "unknown"].includes(status)
      ? transcriptWords(item, state)
      : null;
  };

  // An idle pane's message may not be written yet: until then it shows its prompt, or nothing.
  const isProvisional = (words) => words === null || words.k === "prompt";

  const isDue = (state) =>
    state.words === undefined ||
    (now() - state.readAt >= WORKING_EVERY_MS &&
      (state.isWorking || (isProvisional(state.words) && state.tries < TRIES_WHEN_EMPTY))) ||
    (state.isOmp && now() - state.readAt >= OMP_RECHECK_MS);

  // Only a report that names a session says the pane still holds it: any other can come from a replacement process.
  const newsOf = ({ pane }) => JSON.stringify([pane.session?.id, pane.sessionPid, pane.sessionAt]);

  const canSummarize = ({ status, pane }) =>
    Boolean(pane.session?.id) || (pane.kind === "agy" && status === "blocked" && Boolean(pane.agyPrompt));

  const keyOf = ({ status, counters, pane }) =>
    [pane.session?.id ?? "", pane.session?.workstream ?? "", pane.sessionPid, status, pane.notice?.id, pane.agyPrompt?.key ?? "", pane.strongAt, pane.requestAt, pane.programAt ?? 0, ...counters].join("\u0000");

  async function summarize(item) {
    const { surface, status, pane } = item;
    if (!canSummarize(item)) return null;
    if (quarantined.has(surface)) {
      if (quarantined.get(surface) === newsOf(item)) return null;
      quarantined.delete(surface);
    }
    const key = keyOf(item);
    let state = memory.get(surface);
    if (state?.key !== key) {
      if (pane.session?.id) missing.delete(pane.session.id);
      state = fresh(key);
      memory.set(surface, state);
    }
    state.isWorking = status === "working";
    state.isOmp = pane.kind === "omp";
    if (!isDue(state)) return state.words;
    let words = null;
    if (!hasMovedOn(pane)) {
      try {
        words = await wordsFor(item, state);
      } catch {
        words = null;
      }
    }
    if (words === NOT_TRIED) return state.words ?? null;
    state.readAt = now();
    state.tries += 1;
    if (hasMovedOn(pane)) words = null;
    state.words = words;
    return words;
  }

  async function run(next) {
    const mine = epoch;
    const isAllowed = () => includesText(directory) && wantsCmuxFollower(directory);
    if (!isAllowed()) {
      remove();
      return;
    }
    if (next.boot !== boot) {
      memory.clear();
      if (boot !== null) quarantined = new Map();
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
      // Not what a newer snapshot or a prompt since has moved on from.
      const isCurrent = latest.boot === next.boot && latest.keys.get(item.surface) === keyOf(item);
      if (!isCurrent || hasMovedOn(item.pane)) continue;
      const { sessionPid } = item.pane;
      panes[item.surface] = {
        ...(item.pane.session?.id ? { session: item.pane.session.id } : {}),
        ...(Number.isSafeInteger(sessionPid) ? { pid: sessionPid } : {}),
        ...words,
      };
    }
    for (const surface of memory.keys()) if (!live.has(surface)) memory.delete(surface);
    if (mine !== epoch) return;
    // The owner may have turned text off, or removed the last device, during the reads.
    if (isAllowed()) publish(panes);
    else remove();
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
      latest = {
        boot: newBoot,
        keys: new Map(items.filter(canSummarize).map((entry) => [entry.surface, keyOf(entry)])),
        panes: new Map(items.map((entry) => [entry.surface, newsOf(entry)])),
      };
      if (isFirstHeld) {
        quarantined = new Map(latest.panes);
        isFirstHeld = false;
      }
      if (running !== null) {
        queued = next;
        return running;
      }
      running = drain(next).finally(() => {
        running = null;
      });
      return running;
    },
    /** Withdraws every line, after events were lost that may have moved panes on, until news of a pane comes. */
    forget() {
      epoch += 1;
      memory.clear();
      quarantined = new Map(latest.panes);
      isFirstHeld = latest.boot === null;
      remove();
    },
    clear() {
      epoch += 1;
      queued = null;
      memory.clear();
      quarantined = new Map();
      isFirstHeld = false;
      latest = { boot: null, keys: new Map(), panes: new Map() };
      boot = null;
      remove();
    },
  };
}
