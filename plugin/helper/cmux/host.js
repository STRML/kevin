// What only the Mac can say: whether the process behind a hook is an Agent the
// user is talking to, and whether the user is at the Mac (ADR 0070).

import { execFile } from "node:child_process";
import { basename } from "node:path";

import { readProcessEnvironment } from "../shared/usage/process-environment.js";

const TIMEOUT_MS = 2000;
const IDLE_LIMIT_MS = 120_000;
const AGENT_PROGRAMS = new Set(["claude", "codex", "omp", "pi", "agy", "antigravity"]);
const RUNTIMES = new Set(["node", "bun", "deno"]);
const SHELLS = new Set(["sh", "bash", "zsh", "dash"]);
const PRINT_FLAGS = new Set(["-p", "--print", "--prompt"]);
const ENVIRONMENT = ["HC_TERMINAL_ID", "HC_SCOPE", "TMUX", "CMUX_AGENT_MANAGED_SUBAGENT"];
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

// cmux's wrappers pass their hooks as inline JSON, whose own commands carry flags.
function withoutInlineJson(command) {
  let depth = 0;
  let kept = "";
  for (const character of command) {
    if (character === "{") depth += 1;
    else if (character === "}" && depth > 0) depth -= 1;
    else if (depth === 0) kept += character;
  }
  return kept;
}

function programOf(command) {
  const words = withoutInlineJson(command).split(/\s+/).filter(Boolean);
  const first = basename(words[0] ?? "");
  const startsAt = RUNTIMES.has(first) ? 1 : 0;
  return { name: basename(words[startsAt] ?? "").replace(/\.[cm]?js$/, ""), args: words.slice(startsAt + 1) };
}

function runsOneShot(command) {
  const { name, args } = programOf(command);
  // `-p` selects a profile in Codex.
  if (name === "codex") return args.includes("exec");
  const end = args.indexOf("--");
  return args.slice(0, end < 0 ? args.length : end).some((word) => PRINT_FLAGS.has(word));
}

const parentOf = (table, row) => table.get(row.parent);

const isAgent = (row) => row !== undefined && AGENT_PROGRAMS.has(programOf(row.command).name);

// Without a recorded pid of its own, a hook reports the shell that ran it.
function agentBehind(table, row) {
  const isHookShell = SHELLS.has(programOf(row.command).name) && row.command.includes(" -c ");
  const parent = parentOf(table, row);
  return isHookShell && isAgent(parent) ? parent : row;
}

function runsUnderAnAgent(table, agent) {
  const { name } = programOf(agent.command);
  let row = parentOf(table, agent);
  // A launcher and the binary of the same name it runs are one Agent.
  while (row !== undefined && programOf(row.command).name === name) row = parentOf(table, row);
  for (let depth = 0; depth < ANCESTOR_LIMIT && row !== undefined; depth += 1) {
    if (isAgent(row)) return true;
    row = parentOf(table, row);
  }
  return false;
}

const tmuxSocketIn = (value) => (value ? basename(value.split(",")[0]) : null);

/**
 * `inspect(pid)` resolves to null for a process that is gone, otherwise
 * `{interactive, core, unreadable, tmux}`. A failed `ps` rejects, which judges
 * nothing. A process whose environment cannot be read may be herdr-core's.
 */
export function processInspector({ ps = runPs, readEnvironment = readProcessEnvironment } = {}) {
  return async (pid) => {
    const table = parseProcessTable(await ps(["-axww", "-o", "pid=,ppid=,tty=,command="]));
    const started = table.get(pid);
    if (started === undefined) return null;
    const row = agentBehind(table, started);
    const read = await readEnvironment(pid, ENVIRONMENT, Date.now() + TIMEOUT_MS);
    const environment = read ?? {};
    return {
      interactive:
        !row.tty.startsWith("?") &&
        !runsOneShot(row.command) &&
        !runsUnderAnAgent(table, row) &&
        environment.CMUX_AGENT_MANAGED_SUBAGENT !== "1",
      core: read === null || Boolean(environment.HC_TERMINAL_ID || environment.HC_SCOPE),
      unreadable: read === null,
      tmux: tmuxSocketIn(environment.TMUX),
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
