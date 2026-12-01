// What cmux's notification list and event stream say about a pane (ADR 0070).
// cmux words these for display, so anything not listed here means nothing.

const NOTICE_WORDS = [
  ["permission", "permission"],
  ["error", "error"],
  ["completed", "completed"],
  ["waiting", "waiting"],
  ["needs input", "waiting"],
];

const AGENT_KINDS = new Map([
  ["claude", "claude"],
  ["claude_code", "claude"],
  ["codex", "codex"],
  ["omp", "omp"],
  ["antigravity", "agy"],
]);

const SIDEBAR_WORKING = "running";
// The hooks by which an Agent asks the user something.
const HOOK_ACTIVITY = new Map([
  ["UserPromptSubmit", "strong"],
  ["PermissionRequest", "request"],
  ["AskUserQuestion", "request"],
  ["ExitPlanMode", "request"],
]);

export const agentKindNamed = (name) => AGENT_KINDS.get(name) ?? null;

export function noticeClass(subtitle) {
  const text = typeof subtitle === "string" ? subtitle.trim().toLowerCase() : "";
  return NOTICE_WORDS.find(([word]) => text.startsWith(word))?.[1] ?? null;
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

// Only a submitted prompt proves the Agent moved on. A subagent's tools run
// beside a prompt that still waits, so no tool hook counts as work.
function hookSignal(event) {
  const payload = event.payload;
  if (payload.phase !== undefined && payload.phase !== "received") return null;
  return {
    surface: surfaceNamed(payload.surface_id ?? event.surface_id),
    kind: agentKindNamed(payload._source),
    pid: processId(payload._ppid),
    // cmux records no pid for Antigravity, so its hooks may name a passing shell.
    lastingProcess: payload._source !== "antigravity",
    activity: HOOK_ACTIVITY.get(payload.hook_event_name) ?? null,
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
  const isWorking = options.get("work") === SIDEBAR_WORKING || words.join(" ").toLowerCase() === SIDEBAR_WORKING;
  return {
    surface: surfaceNamed(options.get("panel")),
    kind: agentKindNamed(key),
    pid: processId(options.get("pid")),
    lastingProcess: true,
    activity: isWorking ? "weak" : null,
  };
}

/** `{surface, kind, pid, lastingProcess, activity, at}` from one event frame, or null when it says nothing of a pane's Agent. */
export function paneSignal(event) {
  if (typeof event?.name !== "string" || typeof event.payload !== "object" || event.payload === null) return null;
  let signal = null;
  if (event.name.startsWith("agent.hook.")) signal = hookSignal(event);
  else if (event.name === "sidebar.metadata.updated") signal = sidebarSignal(event);
  const at = instant(event.occurred_at);
  if (signal === null || signal.surface === null || signal.kind === null || at === null) return null;
  return { ...signal, at };
}

/** The newest notification cmux holds for each surface. The list comes newest first. */
export function noticesBySurface(notifications) {
  const notices = new Map();
  for (const entry of Array.isArray(notifications) ? notifications : []) {
    const surface = surfaceNamed(entry?.surface_id);
    const createdAt = instant(entry?.created_at);
    if (surface === null || createdAt === null || typeof entry.id !== "string") continue;
    if ((notices.get(surface)?.createdAt ?? -Infinity) >= createdAt) continue;
    notices.set(surface, {
      id: entry.id,
      class: noticeClass(entry.subtitle),
      createdAt,
      read: entry.is_read === true,
      body: typeof entry.body === "string" ? entry.body : null,
    });
  }
  return notices;
}
