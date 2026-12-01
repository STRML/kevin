#!/usr/bin/env node
// A dry run of the one-line previews the Helper keeps for cmux panes, over this
// Mac's real files: cmux's hook files, the Agents' own transcripts and the process
// table. It prints, per pane, the Agent, the line's kind, its length and its first
// 60 characters, or why there is none. It writes nothing outside a temporary folder
// it removes, and talks to cmux only when given a socket with --socket (one read,
// `mobile.workspace.list`).
//
//   node scripts/cmux-preview.mjs [--home DIR] [--socket PATH] [--counts]

import { mkdtempSync, rmSync, writeFileSync, readFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { hookSessions, statusOfEntry, withSeed } from "../plugin/helper/cmux/hook-sessions.js";
import { processInspector, processStarts, processSurface } from "../plugin/helper/cmux/host.js";
import { agentKindNamed } from "../plugin/helper/cmux/signals.js";
import { openRequests, socketConnector } from "../plugin/helper/cmux/socket.js";
import { cmuxSummaries } from "../plugin/helper/cmux/summaries.js";

const HEAD_CHARACTERS = 60;

const bareFeed = async () => ({ items: [] });

const basePane = (kind) => ({
  kind,
  pid: null,
  excluded: false,
  unsure: false,
  strongAt: 0,
  weakAt: 0,
  requestAt: 0,
  programState: null,
  programAt: 0,
  session: null,
  sessionPid: null,
  sessionAt: 0,
  homes: {},
  cwd: null,
  notice: null,
  feed: bareFeed,
});

/** Why a pane that has a live entry still gets no line, or null when it may. */
function whyNot(verdict) {
  if (verdict === null) return "its process is gone";
  if (verdict.core) return "its process belongs to herdr-core";
  if (!verdict.interactive) return "its process is a one-shot or nested run";
  return null;
}

/**
 * One row per pane: `{surface, kind, status, k, length, head, session, reason}`.
 * `terminals` is `[{surface, kind}]` (cmux's own labels), else every surface cmux's
 * hook files list. A live hook entry's Agent is the row's kind, whatever else says.
 */
export async function previewRows({ home = homedir(), terminals = null, starts = processStarts(), surfaceOf = processSurface(), inspect = processInspector(), now = Date.now } = {}) {
  const seeder = hookSessions({ home, starts, surfaceOf, now });
  const wanted = terminals ?? (await seeder.listed()).map((surface) => ({ surface, kind: null }));
  const seeds = await seeder.read(wanted.map(({ surface }) => surface));
  const directory = mkdtempSync(join(tmpdir(), "cmux-preview-"));
  try {
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [{ token: "a0".repeat(32), key: Buffer.alloc(32, 1).toString("base64url"), env: "sandbox", session: "cmux", notify: { blocked: true, done: true } }] }));
    const items = [];
    const rows = new Map();
    for (const { surface, kind } of wanted) {
      const row = { surface, kind: seeds.get(surface)?.kind ?? kind ?? "unknown", status: "unknown", k: null, length: 0, head: "", session: null, reason: null };
      rows.set(surface, row);
      const seed = seeds.get(surface);
      if (seed === undefined) {
        row.reason = "no live hook entry for it";
        continue;
      }
      row.session = seed.id;
      const verdict = await inspect(seed.pid, now()).catch(() => null);
      row.reason = whyNot(verdict);
      if (row.reason !== null) continue;
      const pane = withSeed({ ...basePane(seed.kind), pid: verdict.pid, homes: verdict.homes ?? {}, cwd: seed.cwd }, seed);
      pane.current = () => pane;
      row.status = statusOfEntry(pane.entry);
      if (row.status === "unknown") row.reason = `its status is unknown (cmux says ${JSON.stringify(seed.lifecycle)})`;
      else items.push({ surface, status: row.status, counters: [0, 0], pane });
    }
    await cmuxSummaries({ directory, home, now }).refresh("preview", items);
    let lines = {};
    try {
      lines = JSON.parse(readFileSync(join(directory, "cmux", "summaries.json"), "utf8")).panes;
    } catch {
      lines = {};
    }
    for (const { surface } of items) {
      const row = rows.get(surface);
      const line = lines[surface];
      if (line === undefined) {
        row.reason = "its transcript holds no words for it";
        continue;
      }
      Object.assign(row, { k: line.k, length: [...line.text].length, head: [...line.text].slice(0, HEAD_CHARACTERS).join("") });
    }
    return [...rows.values()];
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

async function terminalsFrom(path) {
  const requests = openRequests(socketConnector(path));
  try {
    const inventory = await requests.request("mobile.workspace.list");
    return (inventory?.workspaces ?? [])
      .flatMap((workspace) => workspace.terminals ?? [])
      .filter((terminal) => typeof terminal.id === "string")
      .map((terminal) => ({ surface: terminal.id.toUpperCase(), kind: agentKindNamed(terminal.agent_source) }))
      .filter(({ kind }) => kind !== null);
  } finally {
    requests.connection.close();
  }
}

export function summarize(rows) {
  const counts = {};
  for (const row of rows) {
    const key = `${row.kind}: ${row.k === null ? `no line, ${row.reason}` : `line (${row.k})`}`;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return counts;
}

async function main(argv) {
  const option = (name) => (argv.includes(name) ? argv[argv.indexOf(name) + 1] : undefined);
  const home = option("--home") ?? homedir();
  const socket = option("--socket");
  const rows = await previewRows({ home, terminals: socket === undefined ? null : await terminalsFrom(socket) });
  if (!argv.includes("--counts")) {
    for (const row of rows) {
      const shown = row.k === null ? `-- ${row.reason}` : `${row.k.padEnd(6)} ${String(row.length).padStart(4)}  ${row.head}`;
      console.log(`${row.surface.slice(0, 8)}  ${row.kind.padEnd(6)} ${row.status.padEnd(8)} ${shown}`);
    }
  }
  console.log(`${rows.filter((row) => row.k !== null).length} lines for ${rows.length} panes`);
  for (const [key, count] of Object.entries(summarize(rows)).sort()) console.log(`${String(count).padStart(4)}  ${key}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) await main(process.argv.slice(2));
