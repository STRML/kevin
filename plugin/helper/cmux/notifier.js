// Sends cmux panes' Blocked, Error and Done through the Helper's notifier
// (ADR 0070). A push names the Agent and the folder and carries nothing cmux
// wrote, unless the owner asks for the notification's text.

import { readFileSync } from "node:fs";
import { basename, join } from "node:path";

import { createNotifier } from "../notifications/notifier.js";
import { registeredSessions } from "../shared/delivery/registrations.js";
import { forDisplay } from "../shared/display-text.js";
import { tmuxKindLabel } from "../tmux/turn-state.js";
import { holdsDialog, isReadNotice } from "./signals.js";
import { CmuxTurnState, cmuxDecisionSignature } from "./turn-state.js";

export const CMUX_SESSION = "cmux";
const OPTIONS_FILE = "cmux-notify.json";

function includesText(directory) {
  try {
    return JSON.parse(readFileSync(join(directory, OPTIONS_FILE), "utf8"))?.include_text === true;
  } catch {
    return false;
  }
}

export const wantsCmuxFollower = (directory) => registeredSessions(directory).includes(CMUX_SESSION);

export function cmuxNotifier({ directory, log, retryTimers, sendAlert }) {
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
    inspectItem(pane, turns) {
      if (pane.kind === null) return null;
      const status = turns.agentStatus;
      const text = includesText(directory) ? forDisplay(pane.notice?.body) : null;
      return {
        kind: pane.kind,
        status,
        // A read notice says nothing of a dialog the Agent opened itself.
        attention: turns.announce({
          watched: pane.watched,
          read: isReadNotice(pane.notice) && !holdsDialog(pane),
        }),
        wireAttention: status,
        project: pane.cwd === null ? null : basename(pane.cwd),
        title: text || tmuxKindLabel(pane.kind),
      };
    },
    retryTimers,
    sendAlert,
  });
}
