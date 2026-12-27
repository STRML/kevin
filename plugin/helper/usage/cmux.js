// Records the Usage environment on a Mac that runs cmux and no herdr-core. The
// app reads a cmux Host's Usage as the unnamed core session's, whose record is
// otherwise written only when that core connects (ADR 0033). This needs no
// Notification Registration, because Usage does not.

import { existsSync } from "node:fs";
import { homedir, userInfo } from "node:os";
import { delimiter } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";

import { hookSessions } from "../cmux/hook-sessions.js";
import { processStarts, processSurface } from "../cmux/host.js";
import { hasAnyCmuxSocket } from "../cmux/socket.js";
import { readProcessEnvironment } from "../shared/usage/process-environment.js";
import { ACCOUNT_PROGRAMS } from "../shared/usage/programs.js";
import { ENVIRONMENT_NAMES, readUsageRuntime, writeUsageRuntime } from "../shared/usage/runtime-record.js";
import { helperStateDirectory, sessionRuntimeDirectory } from "./layout.js";

const SESSION = "default";
const POLL_MS = 3000;
// Each look for an Agent reads the process table.
const AGENT_POLL_MS = 30_000;
const READ_TIME_LIMIT_MS = 3000;

// What says whose files are the Default Account's. An Agent may run with a second
// Account's, so these never come from one.
const ACCOUNT_NAMES = new Set(["HOME", "USER", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME"]);
const AGENT_NAMES = ENVIRONMENT_NAMES.filter((name) => !ACCOUNT_NAMES.has(name));

const isSet = (value) => typeof value === "string" && value !== "";

/** Every recorded name, with null for one that is not set, as the record holds it. */
const recorded = (environment) =>
  Object.fromEntries(ENVIRONMENT_NAMES.map((name) => [name, isSet(environment[name]) ? environment[name] : null]));

function helperEnvironment() {
  const environment = recorded(process.env);
  environment.HOME ??= homedir();
  if (environment.USER === null) {
    try {
      environment.USER = userInfo().username;
    } catch {
      // Usage reads without it.
    }
  }
  return environment;
}

/** Where an Agent's shell finds programs and the network, or null while no Agent runs. */
async function agentEnvironment(seeder, readEnvironment) {
  const seeds = await seeder.read(await seeder.listed());
  for (const { kind, pid } of seeds.values()) {
    if (!ACCOUNT_PROGRAMS.includes(kind)) continue;
    const environment = await readEnvironment(pid, AGENT_NAMES, Date.now() + READ_TIME_LIMIT_MS);
    if (!isSet(environment?.PATH)) continue;
    // cmux puts a folder of wrappers for one surface on that surface's PATH.
    const PATH = environment.PATH
      .split(delimiter)
      .filter((folder) => !folder.includes("/cmux-cli-shims/") && !folder.includes("/cmux-tui/builds/"))
      .join(delimiter);
    return Object.fromEntries(AGENT_NAMES.map((name) => [name, name === "PATH" ? PATH : (environment[name] ?? null)]));
  }
  return null;
}

/**
 * Makes sure there is a record, once the app has asked for Usage, which makes the
 * session's folder. The last record, or else the Helper's own environment, serves
 * at once under the Node.js this Helper runs on. The first Agent found then
 * brings its PATH and network settings up to date, once in each Helper run. A
 * core that connects writes its own record over this one.
 */
export function cmuxUsage({
  directory,
  log = () => {},
  home = homedir(),
  hasCmux = () => hasAnyCmuxSocket(process.env, home),
  seeder = hookSessions({ home, starts: processStarts(), surfaceOf: processSurface() }),
  readEnvironment = readProcessEnvironment,
  pollMs = POLL_MS,
  agentPollMs = AGENT_POLL_MS,
}) {
  const stopping = new AbortController();
  const { signal } = stopping;
  const configDir = sessionRuntimeDirectory(directory, SESSION);
  const own = helperEnvironment();
  let isServing = false;

  const record = (environment) =>
    writeUsageRuntime(environment, { configDir, stateDir: helperStateDirectory(directory), node: process.execPath, herdr: null });

  const last = () => {
    const environment = readUsageRuntime(configDir)?.env;
    return environment === undefined ? null : recorded(environment);
  };

  /** True once an Agent has been read. */
  const look = async () => {
    if (!existsSync(configDir) || !hasCmux()) return false;
    const base = last() ?? own;
    record(base);
    if (!isServing) log("cmux: recorded an environment for Usage, to be brought up to date from an Agent");
    isServing = true;
    const agent = await agentEnvironment(seeder, readEnvironment);
    if (agent === null || signal.aborted) return false;
    // A core that connected during the read has recorded its own.
    if (!isDeepStrictEqual(last(), base)) return true;
    record({ ...base, ...agent });
    log("cmux: brought the Usage environment up to date from an Agent");
    return true;
  };

  const run = async () => {
    let said = null;
    while (!signal.aborted) {
      try {
        if (await look()) return;
      } catch (error) {
        const line = `cmux: could not record the Usage environment: ${error?.message ?? error}`;
        if (line !== said) log(line);
        said = line;
      }
      await delay(isServing ? agentPollMs : pollMs, undefined, { signal }).catch(() => {});
    }
  };
  const done = run();

  return {
    stop() {
      stopping.abort();
      return done;
    },
  };
}
