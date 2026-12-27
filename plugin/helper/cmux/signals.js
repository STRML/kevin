// What cmux's notification list and event stream say about a pane (ADR 0070).
// cmux words these for display, so anything not listed here means nothing.

import { isSessionId } from "./transcript.js";

const NOTICE_WORDS = [
  ["permission", "permission"],
  ["approval", "permission"],
  ["approve", "permission"],
  ["action required", "permission"],
  ["confirmation", "permission"],
  ["confirm", "permission"],
  ["input needed", "permission"],
  ["needs attention", "permission"],
  ["needs approval", "permission"],
  ["needs sign-in", "permission"],
  ["question", "question"],
  ["asks a question", "question"],
  ["error", "error"],
  ["failed", "error"],
  ["completed", "completed"],
  ["turn complete", "completed"],
  ["task complete", "completed"],
  ["done", "completed"],
  ["is done", "completed"],
  ["stopped", "completed"],
  ["waiting", "waiting"],
  ["needs input", "waiting"],
];

const AGENT_KINDS = new Map([
  ["claude", "claude"],
  ["claude_code", "claude"],
  ["claude-code", "claude"],
  ["codex", "codex"],
  ["omp", "omp"],
  ["oh-my-pi", "omp"],
  ["oh_my_pi", "omp"],
  ["pi", "omp"],
  ["antigravity", "agy"],
  ["agy", "agy"],
]);

const SIDEBAR_WORKING = "running";
const SIDEBAR_WORKING_WORDS = new Set([
  "running",
  "waiting",
  "reading",
  "editing",
  "writing",
  "searching",
  "search",
  "grep",
  "fetching",
  "web",
  "working",
  "thinking",
]);
// The hooks by which an Agent starts work or asks the user something.
const HOOK_ACTIVITY = new Map([
  ["UserPromptSubmit", "strong"],
  ["PreInvocation", "strong"],
  ["PermissionRequest", "request"],
  ["AskUserQuestion", "request"],
  ["ExitPlanMode", "request"],
]);

function hookActivity(payload) {
  if (payload.hook_event_name === "PreToolUse") {
    return payload.tool_name === "ask_question" || payload.tool_name === "AskUserQuestion" ? "request" : null;
  }
  if (payload.hook_event_name === "Notification") {
    const kind = typeof payload.notification_type === "string" ? payload.notification_type.trim().toLowerCase() : "";
    return kind === "permission_prompt" || kind === "elicitation_dialog" ? "request" : null;
  }
  return HOOK_ACTIVITY.get(payload.hook_event_name) ?? null;
}

export const agentKindNamed = (name) =>
  typeof name === "string" ? (AGENT_KINDS.get(name.toLowerCase()) ?? null) : null;

const OMP_TITLE_PREFIX =
  /^[\s\u2800-\u28ff\u2726\u2727\u2733\u2734\u273b\u273d\u25cf\u25cb\u25c6\u25c7\u25a0\u25a1\u25b6\u25b8\u25cc\u25ef\u2b24\u2b58\u276f\u203a\u23f3\u23f1\u23f2\u26a0\u2713\u2714\u2717\u2718\u2757\u2753•·◦▪▫▸▹►▻★☆✦✧✱✳✴✵✶✷✸✹✺✻✼✽✾✿❀❁❂❃❄❅❆❇❈❉❊❋●○◆◇■□▶▷◀◁▲△▼▽⏳⌛⏱⏲⚠✓✔✕✖✗✘❗❓!]*π(?:-[^\s:]+)?(?:\s|$)/u;

/** Whether a terminal title carries Oh My Pi's `π` / `π-<profile>` harness prefix. */
export const isOmpTitle = (title) => typeof title === "string" && OMP_TITLE_PREFIX.test(title);

const BODY_NOTICE_PATTERNS = [
  [/\b(?:needs? your permission|permission required|requires? permission|approval required|needs? approval|needs? sign-in)\b/i, "permission"],
  [/\b(?:needs? your input|waiting for input|needs? input)\b/i, "waiting"],
  [/\b(?:has a question|asking a question|asks a question)\b/i, "question"],
  [/\b(?:is done)\b/i, "completed"],
];

export function noticeClass(subtitle, body = null) {
  const text = typeof subtitle === "string" ? subtitle.trim().toLowerCase() : "";
  const fromSubtitle = NOTICE_WORDS.find(([word]) => text.startsWith(word))?.[1] ?? null;
  if (fromSubtitle !== null || typeof body !== "string" || body.trim() === "") return fromSubtitle;
  const trimmedBody = body.trim();
  const bodyPrefix = NOTICE_WORDS.find(([word]) => trimmedBody.toLowerCase().startsWith(word))?.[1] ?? null;
  if (bodyPrefix !== null) return bodyPrefix;
  return BODY_NOTICE_PATTERNS.find(([pattern]) => pattern.test(trimmedBody))?.[1] ?? null;
}

const instant = (value) => {
  const at = Date.parse(value);
  return Number.isFinite(at) ? at : null;
};

const processId = (value) => {
  const pid = Number(value);
  return Number.isSafeInteger(pid) && pid > 1 ? pid : null;
};

const surfaceNamed = (value) => (typeof value === "string" && value !== "" ? value.toUpperCase() : null);

// cmux names a session `cmux-feed-v1:<base64 source>:<base64 agent session id>`.
function sessionIn(payload) {
  if (typeof payload.session_id !== "string") return null;
  const [scheme, , encoded] = payload.session_id.split(":");
  if (scheme !== "cmux-feed-v1" || !encoded) return null;
  const id = Buffer.from(encoded, "base64url").toString("utf8");
  if (!isSessionId(id)) return null;
  return { id, workstream: payload.session_id, cwd: typeof payload.cwd === "string" ? payload.cwd : null };
}

// Only a submitted prompt proves the Agent moved on. A subagent's tools run
// beside a prompt that still waits, so no tool hook counts as work.
function hookSignal(event) {
  const payload = event.payload;
  if (payload.phase !== undefined && payload.phase !== "received") return null;
  return {
    surface: surfaceNamed(payload.surface_id ?? event.surface_id),
    kind: agentKindNamed(payload._source),
    pid: processId(payload._ppid),
    // Only Claude Code's hooks are seen to name the Agent itself. Another's may
    // name a shell that is gone at once.
    lastingProcess: payload._source === "claude",
    activity: hookActivity(payload),
    session: sessionIn(payload),
    hookEvent: typeof payload.hook_event_name === "string" ? payload.hook_event_name : null,
  };
}

function sidebarSignal(event) {
  if (event.payload.command !== "set_status" || typeof event.payload.args !== "string") return null;
  const [key, ...rest] = event.payload.args.split(/\s+/);
  const options = new Map();
  const words = [];
  for (const word of rest) {
    const option = /^--([a-z-]+)=(.*)$/.exec(word);
    if (option) options.set(option[1], option[2]);
    else if (options.size === 0) words.push(word);
  }
  const firstWord = (words[0] ?? "").toLowerCase().replace(/[^a-z]+/g, "");
  const isWorking = options.get("work") === SIDEBAR_WORKING || SIDEBAR_WORKING_WORDS.has(firstWord);
  return {
    surface: surfaceNamed(options.get("panel")),
    kind: agentKindNamed(key),
    pid: processId(options.get("pid")),
    lastingProcess: true,
    activity: isWorking ? "weak" : null,
  };
}

// A program's own OSC 7501 record. Only the root one, without an id, is the
// Agent's; a program reports it again only when it changes.
function programSignal(event) {
  const { payload } = event;
  const isRootCleared = payload.event === "clear" && payload.id === "";
  const root = Array.isArray(payload.records) ? payload.records.find((record) => record?.id === "") : undefined;
  if (!isRootCleared && typeof root?.state !== "string") return null;
  return {
    surface: surfaceNamed(event.surface_id),
    kind: null,
    pid: null,
    lastingProcess: true,
    activity: null,
    programState: isRootCleared ? "clear" : root.state,
  };
}

const SIGNAL_READERS = [
  ["agent.hook.", hookSignal],
  ["sidebar.metadata.updated", sidebarSignal],
  ["program_status.changed", programSignal],
];

/** A dialog last reported open, in events lost since: nothing has said it closed. */
export const UNCONFIRMED_DIALOG = "unconfirmed";

export const isDialog = (programState) => programState === "blocked" || programState === UNCONFIRMED_DIALOG;

export const hasAgyDialog = (pane) =>
  pane.kind === "agy" &&
  (Boolean(pane.agyPrompt) ||
    isDialog(pane.programState) ||
    (pane.entry?.lifecycle === "needsInput" && pane.entry?.hookEvent !== "Stop"));

/** Whether the pane's Agent itself says a dialog waits (OMP program status or active Antigravity prompt). */
export const holdsDialog = (pane) =>
  ((pane.kind === "omp" || pane.kind === null) && isDialog(pane.programState)) || hasAgyDialog(pane);

/** `{surface, kind, pid, lastingProcess, activity, at}`, with `programState` for a status report, or null. */
export function paneSignal(event) {
  if (typeof event?.name !== "string" || typeof event.payload !== "object" || event.payload === null) return null;
  const read = SIGNAL_READERS.find(([name]) => event.name.startsWith(name))?.[1];
  const signal = read?.(event) ?? null;
  const at = instant(event.occurred_at);
  if (signal === null || signal.surface === null || at === null) return null;
  if (signal.kind === null && signal.programState === undefined) return null;
  return { ...signal, at };
}

// One that is understood outranks one that is not, and otherwise the newer wins.
const outranks = (notice, other) => {
  if (other === undefined) return true;
  const isClear = notice.class !== null;
  if (isClear !== (other.class !== null)) return isClear;
  return notice.createdAt > other.createdAt;
};

/** The notification that speaks for each surface. */
export function noticesBySurface(notifications) {
  const notices = new Map();
  for (const entry of Array.isArray(notifications) ? notifications : []) {
    const surface = surfaceNamed(entry?.surface_id);
    const createdAt = instant(entry?.created_at);
    if (surface === null || createdAt === null || typeof entry.id !== "string") continue;
    const notice = {
      id: entry.id,
      class: noticeClass(entry.subtitle, entry.body),
      subtitle: typeof entry.subtitle === "string" ? entry.subtitle : null,
      createdAt,
      read: entry.is_read === true,
      body: typeof entry.body === "string" ? entry.body : null,
    };
    if (outranks(notice, notices.get(surface))) notices.set(surface, notice);
  }
  return notices;
}

/** Whether the user has read what the pane's notification says. One not understood says nothing. */
export const isReadNotice = (notice) => notice !== null && notice.class !== null && notice.read;
