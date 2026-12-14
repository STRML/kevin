// Sends cmux panes' Blocked, Error and Done through the Helper's notifier
// (ADR 0070). A push names the Agent and the folder, and inside its sealed
// envelope says what the Agent asks or said, unless the owner turns that off.

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join } from "node:path";

import { createNotifier } from "../notifications/notifier.js";
import { registeredSessions } from "../shared/delivery/registrations.js";
import { tmuxKindLabel } from "../tmux/turn-state.js";
import { cmuxDetail } from "./detail.js";
import { holdsDialog, isReadNotice } from "./signals.js";
import { cmuxAlertName } from "./title.js";
import { CmuxTurnState, cmuxDecisionSignature } from "./turn-state.js";

export const CMUX_SESSION = "cmux";
const OPTIONS_FILE = "cmux-notify.json";

// On unless the owner turns it off. A file that cannot be understood may be the
// owner turning it off, so it counts as off.
export function includesText(directory) {
  let text;
  try {
    text = readFileSync(join(directory, OPTIONS_FILE), "utf8");
  } catch (error) {
    return error.code === "ENOENT";
  }
  try {
    return JSON.parse(text)?.include_text !== false;
  } catch {
    return false;
  }
}

const REMEMBERED_DETAILS = 200;

/** Each decision's detail, so a send tried again says what the first one did. */
function detailMemory() {
  const found = new Map();
  return async (decision, look) => {
    if (found.has(decision)) return found.get(decision);
    const detail = await look();
    if (detail !== null) {
      if (found.size >= REMEMBERED_DETAILS) found.clear();
      found.set(decision, detail);
    }
    return detail;
  };
}

export const wantsCmuxFollower = (directory) => registeredSessions(directory).includes(CMUX_SESSION);

export function cmuxNotifier({ directory, home = homedir(), log, retryTimers, sendAlert, userActive = null }) {
  const remembered = detailMemory();
  return createNotifier({
    directory,
    log,
    say: (_key, line) => log(`cmux: ${line}`),
    memoryPath: () => join(directory, "cmux", "notify.json"),
    registrationSession: () => CMUX_SESSION,
    isRegistered: () => wantsCmuxFollower(directory),
    TurnModel: CmuxTurnState,
    foldItem: (turns, pane) => turns.noteSample(pane),
    signatureOf: cmuxDecisionSignature,
    suppressWhenActive: userActive,
    inspectItem(pane, turns) {
      if (pane.kind === null) return null;
      const status = turns.agentStatus;
      const wanted = status === "idle" ? "done" : status;
      const decision = [pane.surface, pane.session?.id, wanted, turns.episode, turns.turn, pane.notice?.id, pane.agyPrompt?.key].join(" ");
      const wantsText = includesText(directory);
      const label = tmuxKindLabel(pane.kind);
      const project = pane.cwd === null ? null : basename(pane.cwd);
      const name = wantsText ? cmuxAlertName({ title: pane.title, label, folder: project }) : null;
      const look = () => cmuxDetail({ status: wanted, pane, notice: pane.notice, feed: pane.feed, current: pane.current, home });
      return {
        kind: pane.kind,
        status,
        // A read notice says nothing of a dialog the Agent opened itself.
        attention: turns.announce({
          watched: pane.watched,
          read: isReadNotice(pane.notice) && !holdsDialog(pane),
        }),
        wireAttention: status,
        project,
        title: name || label,
        // Only a pane's own name is sealed as one: an app cannot tell it from a title cmux used to put the notice body in.
        named: name !== null,
        detail: wantsText ? () => remembered(decision, look) : undefined,
      };
    },
    retryTimers,
    sendAlert,
  });
}
