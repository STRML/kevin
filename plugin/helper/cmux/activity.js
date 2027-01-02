// Live Activity updates for cmux panes (ADR 0070): a listener for the follower.
// cmux writes no seen marks, so Done is the same for every device and clears as
// the notifier's does: its notice read or cleared, the user active at the
// unlocked Mac, a new turn, or the pane gone.

import { basename, join } from "node:path";

import { createActivityUpdater } from "../notifications/activity.js";
import { shortHostName } from "../shared/activity-state.js";
import { tmuxKindLabel } from "../tmux/turn-state.js";
import { CMUX_SESSION, includesText, wantsCmuxFollower } from "./notifier.js";
import { cmuxAlertName } from "./title.js";
import { CmuxTurnState, statusShownFor } from "./turn-state.js";

const ATTENTION = new Set(["blocked", "error"]);

const statusIn = (pane, turns) => (turns.isDoneFor() ? "done" : statusShownFor(pane, turns));

const isShown = (pane) => pane.kind !== null && !pane.excluded && !pane.unsure;

/** cmux's own workspaces stay out: a workspace holds panes of several Agents. */
function snapshotView(inventory, turns, { named }) {
  const agents = [];
  const blockedCounts = {};
  for (const [address, pane] of inventory) {
    if (!isShown(pane)) continue;
    const paneTurns = turns.get(address);
    const status = statusIn(pane, paneTurns);
    if (ATTENTION.has(status)) blockedCounts[address] = paneTurns.episode;
    const label = tmuxKindLabel(pane.kind);
    const folder = pane.cwd === null ? null : basename(pane.cwd);
    const name = named ? cmuxAlertName({ title: pane.title, label, folder }) : null;
    agents.push({
      pane_id: address,
      agent_status: status,
      agent: pane.kind,
      terminal_title: name,
      terminal_title_stripped: name ?? label,
      cwd: pane.cwd,
      backend: "cmux",
      tokens: {},
    });
  }
  return { agents, workspaceLabels: new Map(), tabs: new Map(), panes: new Map(), blockedCounts };
}

/** Keeps what each device was sent in `cmux/activity.json`. */
export function cmuxLiveActivityListener({ directory, log = () => {}, hostName = shortHostName() }) {
  const say = (_key, line) => log(`cmux: ${line}`);
  const updater = createActivityUpdater({
    directory,
    log,
    say,
    hostName,
    memoryPath: () => join(directory, "cmux", "activity.json"),
    registrationSession: () => CMUX_SESSION,
    isRegistered: () => wantsCmuxFollower(directory),
    TurnModel: CmuxTurnState,
    foldItem: (turns, pane) => turns.noteSample(pane),
    // Nothing else of a pane is sent for its own sake, and a busy pane's times
    // would put the debounce off for as long as it works.
    signatureOf: (pane, turns) => JSON.stringify([isShown(pane), pane.kind, statusIn(pane, turns), turns.episode]),
    buildSnapshotView: (inventory, turns) => snapshotView(inventory, turns, { named: includesText(directory) }),
  });

  // A listener that throws would end the follower's look.
  const guarded = (body) => (report) => {
    try {
      body(report);
    } catch (error) {
      say(CMUX_SESSION, `could not follow for Live Activities: ${error.message}`);
    }
  };

  return {
    updated: guarded(({ boot, inventory }) => {
      const memory = updater.sessionNamed(CMUX_SESSION);
      if (memory.core !== boot) updater.noteConnected(CMUX_SESSION, boot, inventory);
      else updater.foldSnapshot(CMUX_SESSION, memory, inventory, { alwaysSchedule: false });
    }),
    ended: guarded(() => updater.noteEnded(CMUX_SESSION)),
  };
}
