// Sealing Live Activity content to fit (docs/agents/live-activity-contract.md).
// Content over budget, or refused as too large, sheds titles, then rows, then
// agents. Shared by the relay sender and the direct APNs sender.

import { encryptActivityEnvelope } from "../activity-envelope.js";

const CT_BUDGET = 2800;
const LAST_STEP = 3;

function dropTitles(plaintextObject) {
  return {
    agents: plaintextObject.agents.map((agent) => {
      const entry = {};
      entry.kind = agent.kind;
      entry.pane = agent.pane;
      if (Array.isArray(agent.rows)) entry.rows = agent.rows;
      entry.status = agent.status;
      if (typeof agent.workspace === "string" && agent.workspace.length > 0) {
        entry.workspace = agent.workspace;
      }
      return entry;
    }),
    host: plaintextObject.host,
    v: plaintextObject.v,
  };
}

function emptyAgents(plaintextObject) {
  return { agents: [], host: plaintextObject.host, v: plaintextObject.v };
}

function plaintextAtStep(plaintextObject, step) {
  if (step <= 0) return plaintextObject;
  if (step === 1) return dropTitles(plaintextObject);
  if (step === 2) {
    const content = dropTitles(plaintextObject);
    content.agents = content.agents.map(({ rows, ...agent }) => agent);
    return content;
  }
  return emptyAgents(plaintextObject);
}

function ciphertextFits(envelope) {
  return JSON.parse(envelope).ct.length <= CT_BUDGET;
}

/**
 * Seals `plaintextObject` with `key` and hands each envelope to `send`, which
 * answers "ok", "pruned" or "too_large". Envelopes `fits` refuses are skipped
 * until nothing is left to shed. Returns the last answer.
 */
export async function sendFittingActivity(plaintextObject, key, { fits, send }) {
  for (let step = 0; ; step += 1) {
    const envelope = encryptActivityEnvelope(plaintextAtStep(plaintextObject, step), key);
    const isLast = step === LAST_STEP;
    if (!isLast && !(ciphertextFits(envelope) && fits(envelope))) continue;
    const outcome = await send(envelope);
    if (outcome !== "too_large" || isLast) return outcome;
  }
}
