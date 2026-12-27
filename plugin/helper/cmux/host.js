// What only the Mac can say: whether the process behind a hook is an Agent the
// user is talking to, and whether the user is at the Mac (ADR 0070).

import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { basename, join } from "node:path";

import { readProcessEnvironment } from "../shared/usage/process-environment.js";
import { cmuxNextUUID } from "./socket.js";

const TIMEOUT_MS = 2000;
const IDLE_LIMIT_MS = 120_000;
const AGENT_PROGRAMS = new Set(["claude", "codex", "omp", "pi", "agy", "antigravity"]);
const RUNTIMES = new Set(["node", "bun", "deno"]);
const SHELLS = new Set(["sh", "bash", "zsh", "dash"]);
const PRINT_FLAGS = new Set(["-p", "--print", "--prompt"]);
const ENVIRONMENT = [
  "HC_TERMINAL_ID",
  "HC_SCOPE",
  "TMUX",
  "CMUX_AGENT_MANAGED_SUBAGENT",
  "CLAUDE_CONFIG_DIR",
  "CODEX_HOME",
  "PI_CODING_AGENT_DIR",
  "PI_CONFIG_DIR",
  "OMP_PROFILE",
  "PI_PROFILE",
];

// Where the Agent keeps its sessions, when it says so with an absolute path.
const homesIn = ({ CLAUDE_CONFIG_DIR, CODEX_HOME, PI_CODING_AGENT_DIR, PI_CONFIG_DIR, OMP_PROFILE, PI_PROFILE }) => {
  let ompHome = null;
  if (PI_CODING_AGENT_DIR?.startsWith("/")) ompHome = PI_CODING_AGENT_DIR;
  else if (PI_CONFIG_DIR?.startsWith("/")) ompHome = PI_CONFIG_DIR;
  else {
    const profile = OMP_PROFILE || PI_PROFILE;
    if (typeof profile === "string" && /^[A-Za-z0-9._-]+$/.test(profile)) {
      ompHome = join(homedir(), ".omp", "profiles", profile, "agent");
    }
  }
  return {
    ...(CLAUDE_CONFIG_DIR?.startsWith("/") ? { claude: CLAUDE_CONFIG_DIR } : {}),
    ...(CODEX_HOME?.startsWith("/") ? { codex: CODEX_HOME } : {}),
    ...(ompHome ? { omp: ompHome } : {}),
  };
};
const ANCESTOR_LIMIT = 32;

const runPs = (args) =>
  new Promise((resolve, reject) => {
    execFile(
      "/bin/ps",
      args,
      { timeout: TIMEOUT_MS, killSignal: "SIGKILL", maxBuffer: 8 << 20, encoding: "utf8", env: { LC_ALL: "C" } },
      (error, stdout) => (error ? reject(error) : resolve(stdout)),
    );
  });

const runIoreg = (args) =>
  new Promise((resolve, reject) => {
    execFile(
      "/usr/sbin/ioreg",
      args,
      { timeout: TIMEOUT_MS, killSignal: "SIGKILL", maxBuffer: 8 << 20, encoding: "utf8" },
      (error, stdout) => (error ? reject(error) : resolve(stdout)),
    );
  });

export function parseProcessTable(output) {
  const table = new Map();
  for (const line of output.split("\n")) {
    const match = /^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.*)$/.exec(line);
    if (match) table.set(Number(match[1]), { parent: Number(match[2]), tty: match[3], command: match[4] });
  }
  return table;
}

// cmux's wrappers pass their hooks as inline JSON, whose own commands carry
// flags. A brace without a partner is somebody's text and stays.
function withoutInlineJson(command) {
  const stripped = command.replace(/\{[^{}]*\}/g, "");
  return stripped === command ? command : withoutInlineJson(stripped);
}

function programOf(command) {
  const words = withoutInlineJson(command).split(/\s+/).filter(Boolean);
  const isRuntime = RUNTIMES.has(basename(words[0] ?? ""));
  let startsAt = isRuntime ? 1 : 0;
  while (isRuntime && words[startsAt]?.startsWith("-")) startsAt += 1;
  const name = basename(words[startsAt] ?? "").replace(/\.[cm]?js$/, "");
  return { name, isRuntime, args: words.slice(startsAt + 1) };
}

// Options, their values, and the first free word. What follows that word is the
// prompt, which `ps` shows unquoted and which may say anything.
function leadingWords(args) {
  const words = [];
  let previous = "";
  for (const word of args) {
    if (word === "--") break;
    words.push(word);
    const isValue = previous.startsWith("-") && !previous.includes("=");
    if (!word.startsWith("-") && !isValue) break;
    previous = word;
  }
  return words;
}

function runsOneShot(command) {
  const { name, args } = programOf(command);
  const words = leadingWords(args);
  // `-p` selects a profile in Codex.
  if (name === "codex") return words.includes("exec");
  return words.some((word) => PRINT_FLAGS.has(word.split("=")[0]));
}

const parentOf = (table, row) => table.get(row.parent);

const isAgent = (row) => row !== undefined && AGENT_PROGRAMS.has(programOf(row.command).name);

// Without a recorded pid of its own, a hook reports the shell that ran it.
function agentBehind(table, pid) {
  const row = table.get(pid);
  const isHookShell = SHELLS.has(programOf(row.command).name) && row.command.includes(" -c ");
  return isHookShell && isAgent(parentOf(table, row)) ? row.parent : pid;
}

// A script a runtime runs, starting the binary of the same name, is one Agent.
function isLauncherOf(parent, child) {
  const outer = programOf(parent.command);
  const inner = programOf(child.command);
  return outer.isRuntime && !inner.isRuntime && outer.name === inner.name;
}

function runsUnderAnAgent(table, agent) {
  let child = agent;
  let row = parentOf(table, child);
  while (row !== undefined && isLauncherOf(row, child)) {
    child = row;
    row = parentOf(table, row);
  }
  for (let depth = 0; depth < ANCESTOR_LIMIT && row !== undefined; depth += 1) {
    if (isAgent(row)) return true;
    row = parentOf(table, row);
  }
  return false;
}

const tmuxSocketIn = (value) => (value ? basename(value.split(",")[0]) : null);

/**
 * What `ps -o pid=,pgid=,tpgid=,lstart=` lists: when each process began, in whole
 * seconds, and whether its process group is the foreground group of its terminal.
 */
export function parseProcessStarts(output) {
  const starts = new Map();
  for (const line of output.split("\n")) {
    const match = /^\s*(\d+)\s+(\d+)\s+(-?\d+)\s+(\w{3}\s+\w{3}\s+\d+\s+\d\d:\d\d:\d\d\s+\d{4})\s*$/.exec(line);
    const at = match === null ? NaN : Date.parse(match[4]);
    if (Number.isFinite(at)) starts.set(Number(match[1]), { start: Math.floor(at / 1000), isForeground: Number(match[3]) > 0 && match[2] === match[3] });
  }
  return starts;
}

/**
 * `starts(pids)` resolves to a Map of those processes that are alive to
 * `{start, isForeground}`. A process gone is left out; a failed `ps` rejects,
 * which proves nothing.
 */
export function processStarts({ ps = runPs } = {}) {
  return async (pids) => {
    const wanted = pids.filter((pid) => Number.isSafeInteger(pid) && pid > 1);
    if (wanted.length === 0) return new Map();
    // `ps -p` exits non-zero when none of them is alive, which is an answer.
    const output = await ps(["-o", "pid=,pgid=,tpgid=,lstart=", "-p", wanted.join(",")]).catch((error) => (error?.code === 1 ? (error.stdout ?? "") : Promise.reject(error)));
    return parseProcessStarts(output);
  };
}

/**
 * `surfaceOf(pid)` resolves to the cmux surface the process was started in, which
 * is its `CMUX_SURFACE_ID` (upper-cased) on classic cmux or the deterministic UUIDv5
 * of `CMUX_TUI_TERMINAL_ID` on cmux-next, or null when it carries neither or its
 * environment cannot be read. A process keeps the terminal it was started under.
 */
export function processSurface({ readEnvironment = readProcessEnvironment } = {}) {
  return async (pid) => {
    try {
      const env = await readEnvironment(pid, ["CMUX_SURFACE_ID", "CMUX_TUI_TERMINAL_ID"], Date.now() + TIMEOUT_MS);
      const classic = env?.CMUX_SURFACE_ID;
      if (typeof classic === "string" && classic !== "") return classic.toUpperCase();
      const nextTerm = env?.CMUX_TUI_TERMINAL_ID;
      if (typeof nextTerm === "string" && nextTerm !== "") return cmuxNextUUID("term", nextTerm);
      return null;
    } catch {
      return null;
    }
  };
}

/**
 * `inspect(pid, since)` resolves to null for a process that is gone, otherwise
 * `{pid, interactive, core, unreadable, tmux}`, naming the Agent's own process.
 * A failed `ps` rejects, which judges nothing. A process whose environment
 * cannot be read may be herdr-core's. One process table answers every question
 * about a moment before it was taken.
 */
export function processInspector({ ps = runPs, readEnvironment = readProcessEnvironment, now = Date.now } = {}) {
  let taken = null;
  const tableAfter = async (since) => {
    if (taken !== null && taken.at > since) return taken.table;
    const at = now();
    const table = parseProcessTable(await ps(["-axww", "-o", "pid=,ppid=,tty=,command="]));
    taken = { at, table };
    return table;
  };
  return async (pid, since) => {
    const table = await tableAfter(since);
    if (!table.has(pid)) return null;
    const agent = agentBehind(table, pid);
    const row = table.get(agent);
    const read = await readEnvironment(agent, ENVIRONMENT, Date.now() + TIMEOUT_MS);
    const environment = read ?? {};
    return {
      pid: agent,
      interactive:
        !row.tty.startsWith("?") &&
        !runsOneShot(row.command) &&
        !runsUnderAnAgent(table, row) &&
        environment.CMUX_AGENT_MANAGED_SUBAGENT !== "1",
      core: read === null || Boolean(environment.HC_TERMINAL_ID || environment.HC_SCOPE),
      unreadable: read === null,
      tmux: tmuxSocketIn(environment.TMUX),
      homes: homesIn(environment),
    };
  };
}

/** Whether someone is at the Mac. Anything unreadable counts as away, so a push is sent. */
export function userActivityReader({ ioreg = runIoreg, idleLimitMs = IDLE_LIMIT_MS } = {}) {
  return async () => {
    try {
      const [session, input] = await Promise.all([
        ioreg(["-n", "Root", "-d1"]),
        ioreg(["-c", "IOHIDSystem", "-d", "4"]),
      ]);
      if (/"CGSSessionScreenIsLocked"\s*=\s*Yes/.test(session)) return false;
      const idle = /"HIDIdleTime"\s*=\s*(\d+)/.exec(input);
      return idle !== null && Number(idle[1]) / 1e6 < idleLimitMs;
    } catch {
      return false;
    }
  };
}
