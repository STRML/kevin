// What a cmux alert says beyond the status (ADR 0070). A detail must belong to
// the pane's session and to the turn its notification is about: where nothing
// certainly does, the notification's own words are all that is said.

import { homedir } from "node:os";
import { join } from "node:path";

import { AGY_AGENT_TOOLS, openAgyToolCalls, questionIndexIn } from "./agy-prompt.js";
import { isDialog, noticeClass } from "./signals.js";
import { DEEPEST_TAIL_BYTES, agyBrainHomes, agyTail, claudeEntries, codexEntries, ompTail } from "./transcript.js";

// A request and the notification that shows it are made about together.
const REQUEST_LEAD_MS = 10_000;
// cmux writes some times to the second.
const SECOND_MS = 1000;

// The latest moment a time may stand for. A notification timed to the second was
// made somewhere within it, so nothing in that second can be put before or after.
const latestOf = (at) => at + (at % SECOND_MS === 0 ? SECOND_MS - 1 : 0);
// With no turn start known, only what was said just before the notification counts.
const RECENT_MS = 120_000;
// A hook and the transcript time one prompt this closely.
export const SAME_PROMPT_MS = 5000;
const PERMISSION_BODY_WORDS = /\b(permission|approve|approval|allow|run this command|accept this file edit|do you trust)\b/i;

const NOTICE_CLASSES = { blocked: ["permission", "waiting", "question"], error: ["error"], done: ["completed"] };

const parsed = (text) => {
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
};

export const instant = (value) => {
  const at = Date.parse(value);
  return Number.isFinite(at) ? at : null;
};

const textIn = (value) => (typeof value === "string" ? value : "");
const listIn = (value) => (Array.isArray(value) ? value : []);

/** Markdown as the plain text a notification can show. */
export const plain = (markdown) =>
  textIn(markdown)
    .replace(/^\s*```.*$/gm, "")
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/^\s{0,3}(#{1,6}|>)\s*/gm, "")
    .replace(/(\*\*|__|`)/g, "")
    .replace(/\n{2,}/g, "\n")
    .trim();

function permissionDetail(tool, input) {
  const fields = typeof input === "string" ? parsed(input) : input;
  if (typeof fields !== "object" || fields === null) {
    // cmux cuts a long input, which then no longer parses.
    return { k: "permission", head: tool, text: textIn(input) };
  }
  const rawCommand = fields.command ?? fields.CommandLine;
  const command = Array.isArray(rawCommand) ? rawCommand.join(" ") : rawCommand;
  const mcpTarget = [fields.ServerName, fields.ToolName]
    .filter((value) => typeof value === "string" && value !== "")
    .join(" / ");
  const target = [
    command,
    fields.file_path,
    fields.url,
    fields.Url,
    fields.path,
    fields.Path,
    fields.TargetFile,
    fields.AbsolutePath,
    mcpTarget || null,
  ].find((value) => typeof value === "string" && value !== "");
  const text = [target, fields.description].filter((value) => typeof value === "string" && value !== "").join("\n");
  return { k: "permission", head: tool, text };
}

function questionDetail(questions, wordsKey, index = 0) {
  const list = listIn(questions);
  const chosen = list[index] ?? list[0];
  if (typeof chosen?.[wordsKey] !== "string") return null;
  return {
    k: "question",
    head: chosen.header,
    text: chosen[wordsKey],
    // More than the four a detail keeps, should some say nothing.
    opts: listIn(chosen.options)
      .slice(0, 32)
      .map((option) => (typeof option === "string" ? option : option?.label)),
  };
}

// cmux sends ExitPlanMode's tool input as JSON text, the plan being its `plan`.
const planIn = (text) => {
  const wrapped = typeof text === "string" && text.startsWith("{") ? parsed(text) : null;
  return typeof wrapped?.plan === "string" ? wrapped.plan : text;
};

const planDetail = (text) => {
  const words = plain(planIn(text));
  return words === "" ? null : { k: "plan", text: words };
};

const FEED_KINDS = {
  question: (item) => questionDetail(item.questions, "prompt"),
  permissionRequest: (item) =>
    permissionDetail(
      item.tool_name ?? item.tool,
      item.tool_input ?? (typeof item.command === "string" ? { command: item.command } : null),
    ),
  exitPlan: (item) => planDetail(item.plan_summary || item.plan),
};

async function fromFeed({ feed, pane, turn }) {
  if (feed === undefined) return null;
  const workstream = pane.session?.workstream;
  const sessionId = pane.session?.id ?? null;
  const tabId = pane.surface ?? null;
  if (!workstream && !sessionId && !tabId) return null;
  const answer = await feed();
  const fitting = listIn(answer?.items).filter((item) => {
    const isNextSource = item?.source === "acpmux" || item?.source === "cmux";
    const isPending = item?.status === "pending" || (item?.status === undefined && isNextSource);
    if (!isPending || !Object.hasOwn(FEED_KINDS, item.kind)) return false;
    // Classic cmux feed items match by workstream_id + timestamp window.
    if (workstream && item.workstream_id === workstream) {
      const at = instant(item?.created_at);
      return (
        at !== null &&
        at + SECOND_MS > Math.max(turn.start, turn.end - REQUEST_LEAD_MS) &&
        at <= turn.latest
      );
    }
    // cmux-next AgentDialogDesk feed items carry session_id / agent_session / tab_id (no workstream_id / created_at).
    if (item.source === "acpmux" || item.source === "cmux") {
      if (sessionId && (item.session_id === sessionId || item.agent_session === sessionId)) return true;
      if (tabId && typeof item.tab_id === "string" && item.tab_id.toUpperCase() === tabId.toUpperCase()) return true;
    }
    return false;
  });
  // Two that fit leave no telling which the notification is about.
  return fitting.length === 1 ? FEED_KINDS[fitting[0].kind](fitting[0]) : null;
}

export const blocksOf = (entry) => listIn(entry.message?.content);

export const isPrompt = (entry) =>
  entry.type === "user" &&
  (typeof entry.message?.content === "string" ||
    (blocksOf(entry).some((block) => block.type === "text") && !blocksOf(entry).some((block) => block.type === "tool_result")));

// What the CLI and the harness write into a user record that no one typed.
const HARNESS_TEXT =
  /^(<(command-|local-command|system-reminder|user-prompt-submit-hook|bash-|task-notification|event[\s>]|cross-session-message)|\[Request interrupted|This session is being continued)/;

/** The words of a user record, as it was written. */
export function promptText(entry) {
  const { content } = entry.message;
  return typeof content === "string" ? content : blocksOf(entry).filter((block) => block.type === "text").map((block) => block.text).join("\n");
}

/** Whether `text` is something the harness put in a prompt, not what a person typed. */
export const isHarnessText = (text) => HARNESS_TEXT.test(text.trimStart());

/**
 * A prompt a person typed: marked so by its origin, or, with no origin, not
 * shaped like what the harness writes there (a task notification, a queued
 * event, another session's message, an interruption or a continued session).
 */
export function isHumanPrompt(entry) {
  if (!isPrompt(entry) || entry.isMeta === true) return false;
  const kind = entry.origin?.kind;
  return kind === undefined ? !isHarnessText(promptText(entry)) : kind === "human";
}

/** `entries` up to where `begins` marks a turn begun after the notification. */
function beforeNextTurn(entries, turn, begins) {
  const next = entries.findIndex((entry) => begins(entry) && entry.at > turn.end);
  return next < 0 ? entries : entries.slice(0, next);
}

/** The conversation's own entries up to the notification, each with its time. */
export function claudeConversation(entries, sessionId, turn) {
  const own = entries
    .filter((entry) => !entry.isSidechain && !entry.isMeta && (entry.sessionId ?? sessionId) === sessionId)
    .map((entry) => ({ ...entry, at: instant(entry.timestamp) }))
    .filter((entry) => entry.at !== null && entry.at <= turn.latest);
  return beforeNextTurn(own, turn, isPrompt);
}

const beginsCodexTurn = ({ type, payload }) =>
  (type === "event_msg" && ["task_started", "turn_started", "user_message"].includes(payload?.type)) ||
  (type === "response_item" && payload?.type === "message" && payload.role === "user");

/** What was written in this turn: after its prompt, and not before it began. */
function ofThisTurn(conversation, turn) {
  const promptAt = conversation.findLastIndex(isPrompt);
  const after = conversation.slice(promptAt + 1);
  if (turn.start > 0) return after.filter((entry) => entry.at + SECOND_MS > turn.start);
  return promptAt < 0 ? [] : after.filter((entry) => turn.end - entry.at <= RECENT_MS);
}

// The notification names the tool it asks about, as in "Bash needs approval".
function isNamedBy(notice, tool) {
  if (typeof tool !== "string" || tool === "" || AGY_AGENT_TOOLS.has(tool)) return false;
  const escaped = tool.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`(^|[^A-Za-z0-9_])${escaped}([^A-Za-z0-9_]|$)`).test(textIn(notice?.body));
}

function openToolDetail(entries, notice) {
  const results = new Set(entries.flatMap(blocksOf).filter((block) => block.type === "tool_result").map((block) => block.tool_use_id));
  const open = entries
    .filter((entry) => entry.type === "assistant")
    .flatMap(blocksOf)
    .filter((block) => block.type === "tool_use" && !results.has(block.id));
  const asked = open.findLast((block) => block.name === "AskUserQuestion" || block.name === "ExitPlanMode");
  if (asked?.name === "AskUserQuestion") return questionDetail(asked.input?.questions, "question");
  if (asked !== undefined) return planDetail(asked.input?.plan);
  // An open tool may only be running, so it is the one that waits when the
  // notification says so and no other of its name is open.
  const named = open.filter((block) => isNamedBy(notice, block.name));
  return named.length === 1 ? permissionDetail(named[0].name, named[0].input) : null;
}

export const textOf = (entry) =>
  blocksOf(entry)
    .filter((block) => block.type === "text")
    .map((block) => block.text)
    .join("\n");

export const lastWords = (entries, wants) =>
  entries.filter((entry) => entry.type === "assistant" && wants(entry) && textOf(entry) !== "").at(-1);

const CLAUDE_READERS = {
  blocked: openToolDetail,
  done(entries) {
    const last = lastWords(entries, (entry) => !entry.isApiErrorMessage);
    return last === undefined ? null : { k: "done", text: plain(textOf(last)) };
  },
  error(entries) {
    const last = lastWords(entries, (entry) => entry.isApiErrorMessage === true);
    return last === undefined ? null : { k: "error", text: textOf(last) };
  },
};

const completion = (entries) =>
  entries.findLast((entry) => entry.type === "event_msg" && entry.payload?.type === "task_complete")?.payload;

const CODEX_READERS = {
  blocked(entries) {
    const outputs = new Set(
      entries.filter((entry) => entry.payload?.type === "function_call_output").map((entry) => entry.payload.call_id),
    );
    const call = entries.findLast(
      (entry) =>
        entry.payload?.type === "function_call" &&
        entry.payload.name === "request_user_input" &&
        !outputs.has(entry.payload.call_id),
    );
    return call === undefined ? null : questionDetail(parsed(call.payload.arguments)?.questions, "question");
  },
  done(entries) {
    const done = completion(entries);
    if (typeof done?.last_agent_message !== "string") return null;
    return { k: "done", tookMs: done.duration_ms, text: plain(done.last_agent_message) };
  },
  error(entries) {
    const message = completion(entries)?.error?.message;
    return typeof message === "string" ? { k: "error", text: message } : null;
  },
};

const beginsAgyTurn = (entry) =>
  entry.type === "USER_INPUT" && (entry.source === "USER_EXPLICIT" || entry.source === "USER" || !entry.source);

const AGY_READERS = {
  blocked(entries, notice, pane) {
    const open = openAgyToolCalls(entries);
    if (open === null || open.openCalls.length === 0) return null;
    const asked = open.openCalls.findLast(({ call }) => call.name === "ask_question");
    if (asked !== undefined) {
      const promptIdx = Number.isSafeInteger(pane?.agyPrompt?.questionIndex) ? pane.agyPrompt.questionIndex : null;
      const index =
        (promptIdx !== null && promptIdx > 0 ? promptIdx : null) ??
        questionIndexIn(notice?.subtitle) ??
        questionIndexIn(notice?.body) ??
        promptIdx ??
        0;
      return questionDetail(asked.call.args?.questions, "question", index);
    }
    const named = notice ? open.openCalls.filter(({ call }) => isNamedBy(notice, call.name)) : [];
    if (named.length === 1) return permissionDetail(named[0].call.name, named[0].call.args);
    if (open.gatedCalls.length >= 1) return permissionDetail(open.gatedCalls[0].call.name, open.gatedCalls[0].call.args);
    if (open.openCalls.length === 1) return permissionDetail(open.openCalls[0].call.name, open.openCalls[0].call.args);
    return null;
  },
  done(entries) {
    const last = entries.findLast((entry) => entry.type === "PLANNER_RESPONSE" && typeof entry.content === "string" && entry.content.trim() !== "");
    return last === undefined ? null : { k: "done", text: plain(last.content) };
  },
  error(entries) {
    const failed = entries.findLast((entry) => entry.type === "ERROR_MESSAGE" || (entry.status === "ERROR" && (entry.error || entry.content)));
    const text = failed?.error || failed?.content;
    return typeof text === "string" && text.trim() !== "" ? { k: "error", text: plain(text) } : null;
  },
};

export function ompText(content) {
  if (typeof content === "string") return content;
  return listIn(content)
    .filter((block) => block?.type === "text" && typeof block.text === "string")
    .map((block) => block.text)
    .join("\n");
}

function ompActiveBranch(entries) {
  const byId = new Map();
  let leaf = null;
  for (const entry of entries) {
    if (!entry || typeof entry !== "object") continue;
    if (entry.type === "session" || entry.type === "title") continue;
    if (typeof entry.id === "string" && entry.id !== "") {
      byId.set(entry.id, entry);
      if (entry.type === "model_usage" && typeof entry.activeLeafId === "string") {
        leaf = entry.activeLeafId;
      } else {
        leaf = entry.id;
      }
    }
  }
  if (byId.size === 0 || leaf === null) return entries;
  const chain = [];
  const seen = new Set();
  while (leaf !== null && !seen.has(leaf)) {
    seen.add(leaf);
    const node = byId.get(leaf);
    if (!node) break;
    chain.push(node);
    leaf = typeof node.parentId === "string" ? node.parentId : null;
  }
  chain.reverse();
  if (!chain.some((entry) => entry?.type === "message") && entries.some((entry) => entry?.type === "message")) {
    return entries;
  }
  return chain;
}

export function ompConversation(entries, fallbackAt = null, turn = null) {
  const active = ompActiveBranch(entries);
  const stamped = active
    .filter((entry) => entry?.type === "message" && entry.message && typeof entry.message.role === "string")
    .map((entry) => {
      const msgTs = Number.isFinite(entry.message?.timestamp) ? Math.round(entry.message.timestamp) : null;
      const at = instant(entry.timestamp) ?? msgTs ?? fallbackAt;
      return { ...entry, at };
    })
    .filter((entry) => entry.at !== null && (turn === null || entry.at <= turn.latest));
  if (turn === null) return stamped;
  return beforeNextTurn(stamped, turn, (entry) => entry.message?.role === "user");
}

function ompOpenToolCalls(entries) {
  const closed = new Set();
  for (const entry of entries) {
    if (entry.message?.role === "toolResult" && typeof entry.message.toolCallId === "string") {
      closed.add(entry.message.toolCallId);
    }
  }
  const open = [];
  for (const entry of entries) {
    if (entry.message?.role !== "assistant") continue;
    for (const block of listIn(entry.message.content)) {
      if (block?.type === "toolCall" && typeof block.name === "string") {
        if (typeof block.id === "string" && closed.has(block.id)) continue;
        open.push(block);
      }
    }
  }
  return open;
}

const OMP_READERS = {
  blocked(entries) {
    const open = ompOpenToolCalls(entries);
    const ask = open.findLast((call) => call.name === "ask");
    if (ask !== undefined) {
      const questions = ask.arguments?.questions;
      return questionDetail(questions, "question") ?? questionDetail(questions, "prompt");
    }
    const call = open.at(-1);
    return call === undefined ? null : permissionDetail(call.name, call.arguments);
  },
  done(entries) {
    const last = entries.findLast(
      (entry) => entry.message?.role === "assistant" && ompText(entry.message.content).trim() !== "",
    );
    return last === undefined ? null : { k: "done", text: plain(ompText(last.message.content)) };
  },
  error(entries) {
    const failed = entries.findLast(
      (entry) =>
        entry.message?.role === "assistant" &&
        entry.message.stopReason === "error" &&
        (typeof entry.message.errorMessage === "string" || ompText(entry.message.content) !== ""),
    );
    if (failed === undefined) return null;
    const text = failed.message.errorMessage || ompText(failed.message.content);
    return text ? { k: "error", text: plain(text) } : null;
  },
};

/** The transcript's words for the turn. Notes on `turn` when its prompt says the turn began. */
async function fromTranscript({ status, pane, notice, turn, home }) {
  const sessionId = pane.session?.id;
  if (!sessionId) return null;
  if (pane.kind === "omp") {
    const ompHome = pane.homes?.omp || join(home, ".omp", "agent");
    const tail = await ompTail({
      ompHome,
      home,
      sessionId,
      transcriptPath: pane.entry?.transcript ?? null,
      cwd: pane.session?.cwd ?? pane.cwd ?? null,
    });
    if (tail === null) return null;
    const fallbackAt = Number.isFinite(tail.mtimeMs) ? Math.round(tail.mtimeMs) : null;
    const conversation = ompConversation(tail.entries, fallbackAt, turn);
    const promptAt = conversation.findLastIndex((entry) => entry.message?.role === "user");
    turn.promptAt = promptAt >= 0 ? conversation[promptAt].at : undefined;
    const after = conversation.slice(promptAt + 1);
    const earliest = turn.start > 0 ? turn.start - SECOND_MS : turn.end - RECENT_MS;
    const within =
      promptAt < 0
        ? after.filter((entry) => entry.at >= earliest)
        : after.filter((entry) => turn.start === 0 || entry.at + SECOND_MS > turn.start);
    return OMP_READERS[status]?.(within) ?? null;
  }
  if (pane.kind === "claude") {
    const configDir = pane.homes?.claude || join(home, ".claude");
    const entries = await claudeEntries({ configDir, sessionId, cwd: pane.session.cwd });
    if (entries === null) return null;
    const conversation = claudeConversation(entries, sessionId, turn);
    turn.promptAt = conversation.findLast(isPrompt)?.at;
    return CLAUDE_READERS[status](ofThisTurn(conversation, turn), notice);
  }
  if (pane.kind === "agy") {
    const [agyHome, ...extraHomes] = agyBrainHomes(home);
    const tail = await agyTail({
      agyHome,
      extraHomes,
      transcriptPath: pane.entry?.transcript ?? null,
      sessionId,
      bytes: DEEPEST_TAIL_BYTES,
    });
    if (tail === null) return null;
    const fallbackAt = Number.isFinite(tail.mtimeMs) ? Math.round(tail.mtimeMs) : null;
    const stamped = tail.entries
      .map((entry) => ({ ...entry, at: instant(entry.created_at) ?? fallbackAt }))
      .filter((entry) => entry.at !== null && entry.at <= turn.latest);
    const bounded = beforeNextTurn(stamped, turn, beginsAgyTurn);
    const promptAt = bounded.findLastIndex(beginsAgyTurn);
    turn.promptAt = promptAt >= 0 ? bounded[promptAt].at : undefined;
    const after = bounded.slice(promptAt + 1);
    const earliest = turn.start > 0 ? turn.start - SECOND_MS : turn.end - RECENT_MS;
    const within = promptAt < 0 ? after.filter((entry) => entry.at >= earliest) : after.filter((entry) => turn.start === 0 || entry.at + SECOND_MS > turn.start);
    return AGY_READERS[status](within, notice, pane);
  }
  if (pane.kind !== "codex") return null;
  const codexHome = pane.homes?.codex || join(home, ".codex");
  const entries = await codexEntries({ codexHome, sessionId });
  if (entries === null) return null;
  const earliest = turn.start > 0 ? turn.start - SECOND_MS : turn.end - RECENT_MS;
  const within = entries
    .map((entry) => ({ ...entry, at: instant(entry.timestamp) }))
    .filter((entry) => entry.at !== null && entry.at >= earliest && entry.at <= turn.latest);
  return CODEX_READERS[status](beforeNextTurn(within, turn, beginsCodexTurn));
}

function fromNotice({ status, notice, pane }) {
  const body = notice?.body || (status === "blocked" && pane?.entry?.lifecycle === "needsInput" ? pane.entry.lastBody : "");
  if (!body) return null;
  let kind;
  if (status !== "blocked") {
    kind = status;
  } else if (notice !== null && notice !== undefined) {
    kind = notice.class === "permission" ? "permission" : "question";
  } else if (pane?.agyPrompt?.kind === "permission" || pane?.agyPrompt?.kind === "plan" || pane?.agyPrompt?.kind === "question") {
    kind = pane.agyPrompt.kind;
  } else if (noticeClass(pane?.entry?.lastSubtitle) === "permission") {
    kind = "permission";
  } else if (PERMISSION_BODY_WORDS.test(body)) {
    kind = "permission";
  } else {
    kind = "question";
  }
  return { k: kind, text: body };
}

function duration(ms) {
  const seconds = Math.round(ms / 1000);
  const [hours, minutes] = [Math.floor(seconds / 3600), Math.floor((seconds % 3600) / 60)];
  const parts = [hours && `${hours}h`, (hours || minutes) && `${minutes}m`, `${seconds % 60}s`];
  return parts.filter(Boolean).join(" ");
}

// When the turn began, or 0 where the two accounts of it differ: the one that is
// older then belongs to an earlier turn.
function startOf({ start, promptAt }) {
  if (promptAt === undefined) return start;
  return start === 0 || Math.abs(promptAt - start) <= SAME_PROMPT_MS ? promptAt : 0;
}

const withDuration = (detail, turn) => {
  if (detail?.k !== "done") return detail;
  const start = startOf(turn);
  const { tookMs = start > 0 ? turn.end - start : null, ...rest } = detail;
  return tookMs > 0 ? { ...rest, head: `Finished in ${duration(tookMs)}` } : rest;
};

const attempt = async (source) => {
  try {
    return await source();
  } catch {
    // Nothing is logged: what failed may quote the conversation.
    return null;
  }
};

/**
 * The detail for one decision, or null. `pane` and `notice` are what the
 * decision was made from, `feed` answers cmux's pending requests, and `current`
 * says what is known of the pane now.
 */
export async function cmuxDetail({ status, pane, notice, feed, current = () => pane, home = homedir(), noticeWords = true }) {
  const hasNotice = NOTICE_CLASSES[status]?.includes(notice?.class) === true;
  const asksByHook = status === "blocked" && pane.entry?.lifecycle === "needsInput" && pane.entry?.hookEvent !== "Stop";
  const asksByAgy = status === "blocked" && pane.kind === "agy" && Boolean(pane.agyPrompt);
  const fromProgram =
    pane.kind === "omp" &&
    (pane.programAt ?? 0) > 0 &&
    ((status === "done" && pane.programState === "done") ||
      (status === "error" && (pane.programState === "error" || pane.programState === "failed")) ||
      (status === "blocked" && isDialog(pane.programState)));
  if (!hasNotice && !asksByHook && !asksByAgy && !fromProgram) return null;
  const effectiveNotice =
    asksByAgy && hasNotice && (pane.agyPrompt.at ?? 0) > latestOf(notice.createdAt) ? null : notice;
  const hasEffectiveNotice = NOTICE_CLASSES[status]?.includes(effectiveNotice?.class) === true;
  const at = hasEffectiveNotice
    ? Math.max(effectiveNotice.createdAt, asksByAgy ? (pane.agyPrompt.at ?? 0) : 0, fromProgram ? (pane.programAt ?? 0) : 0)
    : (pane.agyPrompt?.at ?? (fromProgram ? pane.programAt : undefined) ?? pane.entry?.updatedAt ?? 0);
  const start = pane.strongAt <= at ? (pane.strongAt ?? 0) : 0;
  const turn = { start, end: at, latest: latestOf(at) };
  // Another session, a prompt since the notification or a later question has
  // moved the pane on.
  const hasMovedOn = () => {
    const nowPane = current();
    const { session, strongAt = 0, requestAt = 0 } = nowPane;
    if (session?.id !== pane.session?.id || session?.workstream !== pane.session?.workstream) return true;
    if (asksByAgy && nowPane.agyPrompt?.key !== pane.agyPrompt.key) return true;
    return strongAt > turn.end || (status === "blocked" && requestAt > turn.latest);
  };
  if (hasMovedOn()) return null;
  const sources = [
    ...(status === "blocked" ? [() => fromFeed({ feed, pane, turn })] : []),
    () => fromTranscript({ status, pane, notice: effectiveNotice, turn, home }),
    ...(asksByAgy ? [() => pane.agyPrompt.detail ?? null] : []),
    ...(noticeWords ? [() => fromNotice({ status, notice: effectiveNotice, pane })] : []),
  ];
  let found = null;
  for (let next = 0; found === null && next < sources.length; next += 1) {
    found = await attempt(sources[next]);
  }
  // Asked again: the prompt can have come while reading.
  return hasMovedOn() ? null : withDuration(found, turn);
}
