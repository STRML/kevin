// Proactive Antigravity (agy) prompt detection from transcript_full.jsonl and
// cmux's live terminal viewport (`surface.read_text`).
// agy 1.5.24 does not fire PermissionRequest or Notification hooks, so waiting
// approvals, multi-page questions, plan approvals and workspace trust dialogs
// are detected by combining open user-gated tool calls in the transcript with
// throttled viewport confirmation. Nothing read from the screen or transcript
// is ever logged.

import { createHash } from "node:crypto";
import { homedir } from "node:os";

import { CmuxRequestError } from "./socket.js";
import { DEEPEST_TAIL_BYTES, agyBrainHomes, agyTail } from "./transcript.js";

/** Tools that delegate to another Agent, whose own tool calls may be waiting. */
export const AGY_AGENT_TOOLS = new Set(["Task", "Agent", "invoke_subagent", "browser_subagent"]);

/** Antigravity tools that can block waiting for user approval or input. */
export const AGY_USER_GATED_TOOLS = new Set([
  "run_command",
  "edit_file",
  "replace_file_content",
  "multi_replace_file_content",
  "write_file",
  "write_to_file",
  "ask_question",
  "call_mcp_tool",
]);

const DEFAULT_GRACE_MS = 250;
const DEFAULT_SCREEN_POLL_MS = 350;
const DEFAULT_UNBOUND_SCREEN_POLL_MS = 1500;
const DEFAULT_VERIFIED_CLEAR_POLL_MS = 1500;
const DEFAULT_MISSING_TRANSCRIPT_MS = 500;
const DEFAULT_MAX_SCREEN_READS_PER_TICK = 4;
const DEFAULT_RATE_LIMIT_COOLDOWN_MS = 1500;
const SCREEN_READ_TIMEOUT_MS = 1000;
const BOTTOM_LINES = 35;

// ANSI CSI/OSC escape stripper in case a surface returns control sequences.
const ANSI_ESCAPE = /\x1B(?:\][^\x07\x1B]*(?:\x07|\x1B\\)|\[[0-?]*[ -/]*[@-~])/g;
const LEADING_CHROME = /^[\s│┃╭╮╰╯─━┌┐└┘├┤┬┴┼•❯›>*○●◉☐☑□■]+/;
const QUESTION_HEADER = /\bQuestion\s*\(?(\d+)\s*\/\s*(\d+)\)?/i;
const QUESTION_LINE = /\bQuestion\s+(\d+)\s*\/\s*(\d+)\s*:\s*(.*)$/i;
const NAV_FOOTER =
  /(?:↑\s*\/\s*↓\s*Navigate|\benter\s+(?:Submit|Select|Confirm)\b|\bf\s+full\s+diff\b|\besc\s+(?:Cancel|Close|Back)\b)/i;
const COMPOSER_RULE = /^[─━]{8,}$/;
const COMPOSER_PROMPT_ROW = /^[>!]$|^[>!]\s/;
const NUMBERED_CHOICE = /^(?:[❯›>*]\s*)?(\d+)\.\s+\S/;
const MAX_COMPOSER_BODY_LINES = 20;
const MAX_COMPOSER_TRAIL_LINES = 14;
const SUBAGENT_APPROVE_HINT = /\bctrl\+k\s+approve\b/i;
const SUBAGENT_MANAGE_HINT = /\balt\+j\s+manage\b/i;
const SUBAGENT_HEADER = /^(.+?)\s+needs\s+approval\s+for\s+(.+)$/i;
const SUBAGENT_RULE = /^[─━-]{4,}$/;
const SUBAGENT_ID_RE = /\bconversationId["']?\s*[:=]\s*["']?([0-9a-f-]{8,})/gi;
const SUBAGENT_LIST_OUTPUT = /\bYou have \d+ active subagent/i;

const instant = (value) => {
  const at = Date.parse(value);
  return Number.isFinite(at) ? at : null;
};

/** 0-based active question index from "Question 2/3" or "Question (2/3)", or null if absent. */
export function questionIndexIn(text) {
  if (typeof text !== "string" || text === "") return null;
  const match = QUESTION_HEADER.exec(text);
  if (!match) return null;
  const current = Number(match[1]);
  const total = Number(match[2]);
  return Number.isSafeInteger(current) && current >= 1 && current <= total ? current - 1 : null;
}

/**
 * Finds unmatched tool calls in the latest `PLANNER_RESPONSE` of an `agy`
 * transcript slice. Supports parallel tool calls by counting started/completed
 * `GENERIC` result steps (`type === "GENERIC"`, including `status === "RUNNING"`
 * since a running step has already cleared permission) and ignoring
 * `EPHEMERAL_MESSAGE` notes.
 */
export function openAgyToolCalls(entries) {
  if (!Array.isArray(entries) || entries.length === 0) return null;
  const planIdx = entries.findLastIndex((entry) => entry?.type === "PLANNER_RESPONSE");
  if (planIdx < 0) return null;
  const plan = entries[planIdx];
  const rawCalls = Array.isArray(plan?.tool_calls) ? plan.tool_calls : [];
  if (rawCalls.length === 0) return null;

  const trailing = entries.slice(planIdx + 1).filter((entry) => entry?.type !== "EPHEMERAL_MESSAGE");
  if (trailing.some((entry) => entry?.type === "USER_INPUT" || entry?.type === "ERROR_MESSAGE")) return null;

  // A GENERIC step with status === "RUNNING" has already cleared permission and
  // started executing (e.g. a backgrounded command), so count all GENERIC steps
  // as started/completed for permission gating.
  const completed = trailing.filter((entry) => entry?.type === "GENERIC");
  if (completed.length >= rawCalls.length) return null;

  const remaining = rawCalls
    .map((call, toolIndex) => ({ call, toolIndex }))
    .filter(({ call }) => typeof call === "object" && call !== null && typeof call.name === "string");

  let unattributed = 0;
  for (const step of completed) {
    const stepCallId = step.tool_call_id ?? step.call_id ?? null;
    if (typeof stepCallId === "string" && stepCallId !== "") {
      const byId = remaining.findIndex(({ call }) => call.id === stepCallId || call.call_id === stepCallId);
      if (byId >= 0) {
        remaining.splice(byId, 1);
        continue;
      }
    }
    const stepTool = step.tool_name ?? step.name ?? null;
    if (typeof stepTool === "string" && stepTool !== "") {
      const byName = remaining.findIndex(({ call }) => call.name === stepTool);
      if (byName >= 0) {
        remaining.splice(byName, 1);
        continue;
      }
    }
    unattributed += 1;
  }

  // Unattributed completed GENERIC steps in a parallel batch belong to non-gated
  // tools first (which execute immediately without waiting for approval).
  while (unattributed > 0 && remaining.length > 0) {
    const nonGated = remaining.findIndex(({ call }) => !AGY_USER_GATED_TOOLS.has(call.name));
    remaining.splice(nonGated >= 0 ? nonGated : 0, 1);
    unattributed -= 1;
  }

  const openCalls = remaining.filter(({ call }) => !AGY_AGENT_TOOLS.has(call.name));
  const agentCalls = remaining.filter(({ call }) => AGY_AGENT_TOOLS.has(call.name));
  const gatedCalls = openCalls.filter(({ call }) => AGY_USER_GATED_TOOLS.has(call.name));
  const stepKey = plan.step_index ?? plan.created_at ?? planIdx;
  const planAt = instant(plan.created_at);
  return { plan, planIdx, stepKey, planAt, openCalls, agentCalls, gatedCalls };
}

function cleanLine(line) {
  return line.replace(ANSI_ESCAPE, "").replace(/\r/g, "").trim();
}

function normalizedForFingerprint(lines) {
  return lines
    .map((line) => line.replace(LEADING_CHROME, "").replace(/\s+/g, " ").trim())
    .filter((line) => line !== "" && !NAV_FOOTER.test(line))
    .join("\n");
}

function fingerprintOf(category, lines) {
  const material = `${category}\n${normalizedForFingerprint(lines)}`;
  return createHash("sha256").update(material).digest("hex").slice(0, 16);
}

function firstMeaningfulAfter(lines, index) {
  for (let next = index + 1; next < lines.length; next += 1) {
    const candidate = lines[next].replace(LEADING_CHROME, "").trim();
    if (
      candidate === "" ||
      NAV_FOOTER.test(candidate) ||
      /^(yes|no|allow|deny|cancel|reject|once|always|esc\b)/i.test(candidate)
    ) {
      continue;
    }
    return candidate;
  }
  return "";
}

function hasNumberedChoicesBelow(tail, idx) {
  let sawOne = false;
  for (let i = idx + 1; i < tail.length; i += 1) {
    const match = NUMBERED_CHOICE.exec(tail[i]);
    if (!match) continue;
    const num = Number(match[1]);
    if (num === 1) sawOne = true;
    else if (sawOne && num === 2) return true;
  }
  return false;
}

/**
 * Finds an active `agy` input box near the bottom of `tail`: a full-width `─`
 * top rule, a `>` or `!` prompt row right below it, optional draft continuation
 * lines, and a matching `─` bottom rule near the bottom (allowing the Swarm bar,
 * background task tray, and status footer below the bottom rule).
 */
function findAgyComposer(tail) {
  if (!Array.isArray(tail) || tail.length < 3) return null;
  for (let top = tail.length - 3; top >= 0; top -= 1) {
    const topLine = tail[top];
    if (!COMPOSER_RULE.test(topLine)) continue;
    if (!COMPOSER_PROMPT_ROW.test(tail[top + 1])) continue;
    const searchLimit = Math.min(tail.length, top + 2 + MAX_COMPOSER_BODY_LINES);
    let bottom = -1;
    for (let i = top + 2; i < searchLimit; i += 1) {
      if (COMPOSER_RULE.test(tail[i])) {
        if (Math.abs(tail[i].length - topLine.length) <= 2) {
          bottom = i;
        }
        break;
      }
    }
    if (bottom < 0) continue;
    const trailing = tail.slice(bottom + 1);
    if (trailing.length > MAX_COMPOSER_TRAIL_LINES) continue;
    if (trailing.some((line) => line.startsWith("Resume with -c"))) continue;
    const body = tail.slice(top + 1, bottom);
    if (hasNumberedChoicesBelow(body, -1) && trailing.some((line) => NAV_FOOTER.test(line))) {
      continue;
    }
    return { top, bottom };
  }
  return null;
}

/** Whether `tail` (non-blank trimmed lines) contains an active `agy` composer box near the bottom. */
export function hasAgyComposer(tail) {
  return findAgyComposer(tail) !== null;
}

/**
 * Inspects visible terminal text from cmux `surface.read_text` for an active
 * Antigravity interactive prompt dialog. Returns `{ kind, category,
 * questionIndex, fingerprint, detail }` or null.
 */
export function detectAgyScreenPrompt(text) {
  if (typeof text !== "string" || text.trim() === "") return null;
  const allLines = text.split("\n").map(cleanLine).filter((line) => line !== "");
  if (allLines.length === 0) return null;
  const exitIdx = allLines.findLastIndex((line) => line.startsWith("Resume with -c"));
  const liveLines = exitIdx >= 0 ? allLines.slice(exitIdx + 1) : allLines;
  if (liveLines.length === 0) return null;
  const tail = liveLines.slice(-BOTTOM_LINES);

  // When the live composer box is open, agy is NOT showing a full-screen permission,
  // question, plan, or workspace trust dialog; ONLY an inline subagent approval card
  // sitting immediately above the composer's top rule can be waiting.
  const composer = findAgyComposer(tail);
  if (composer !== null) {
    return detectSubagentApprovalPrompt(tail, composer.top);
  }

  const footerIdx = tail.findLastIndex((line) => NAV_FOOTER.test(line));
  const hasFooter = footerIdx >= 0 && tail.length - footerIdx <= 12;

  const trustIdx = tail.findLastIndex((line) => /Do you trust the contents of this/i.test(line));
  if (trustIdx >= 0) {
    const accessIdx = tail.findLastIndex((line, index) => index <= trustIdx && /Accessing workspace:/i.test(line));
    const start = accessIdx >= 0 ? accessIdx : trustIdx;
    const accessLine = accessIdx >= 0 ? tail[accessIdx].replace(/^.*Accessing workspace:\s*/i, "").trim() : "";
    const promptLine = tail[trustIdx].replace(LEADING_CHROME, "").trim();
    return {
      kind: "permission",
      category: "trust",
      questionIndex: 0,
      fingerprint: fingerprintOf("trust", tail.slice(start)),
      detail: { k: "permission", head: "Workspace trust", text: accessLine || promptLine },
    };
  }

  const questionIdx = tail.findLastIndex((line) => QUESTION_LINE.test(line));
  if (questionIdx >= 0) {
    const match = QUESTION_LINE.exec(tail[questionIdx]);
    const current = Number(match[1]);
    const total = Number(match[2]);
    const questionIndex = Number.isSafeInteger(current) && current >= 1 && current <= total ? current - 1 : 0;
    const inline = match[3].trim();
    const body = inline || firstMeaningfulAfter(tail, questionIdx);
    return {
      kind: "question",
      category: "question",
      questionIndex,
      fingerprint: fingerprintOf("question", tail.slice(questionIdx)),
      detail: body ? { k: "question", text: body } : null,
    };
  }

  const subagentPrompt = detectSubagentApprovalPrompt(tail, -1);
  if (subagentPrompt !== null) return subagentPrompt;

  const fileAccessIdx = tail.findLastIndex((line) => /Allow access to this file\?/i.test(line));
  if (fileAccessIdx >= 0 && (hasFooter || hasNumberedChoicesBelow(tail, fileAccessIdx))) {
    const headerIdx = tail.findLastIndex((line, index) => index < fileAccessIdx && /^File access\b/i.test(line));
    const start = headerIdx >= 0 ? headerIdx : Math.max(0, fileAccessIdx - 4);
    const targetLines = tail
      .slice(headerIdx >= 0 ? headerIdx + 1 : start, fileAccessIdx)
      .map((line) => line.replace(LEADING_CHROME, "").trim())
      .filter((line) => line !== "" && !COMPOSER_RULE.test(line));
    let summary = "";
    for (const line of targetLines) {
      if (summary === "") {
        summary = line;
      } else {
        const direct = summary.endsWith("/") || summary.endsWith("\\") || summary.endsWith("-") || line.startsWith("/");
        summary += direct ? line : ` ${line}`;
      }
    }
    return {
      kind: "permission",
      category: "file_access",
      questionIndex: 0,
      fingerprint: fingerprintOf("file_access", tail.slice(start)),
      detail: {
        k: "permission",
        head: "File access",
        text: summary || tail[fileAccessIdx].replace(LEADING_CHROME, "").trim(),
      },
    };
  }

  const permPatterns = [
    ["permission", /Requesting permission for:\s*(.*)$/i],
    ["command", /Run this command\?/i],
    ["edit", /Accept this file edit\?/i],
    ["write", /Allow creation of this file\?/i],
  ];
  for (const [category, pattern] of permPatterns) {
    const idx = tail.findLastIndex((line) => pattern.test(line));
    if (idx < 0) continue;
    // Require a dialog navigation footer or explicit numbered choices below the
    // match so prose or scrollback mentioning these phrases never false-positives.
    if (!hasFooter && !hasNumberedChoicesBelow(tail, idx)) continue;
    const matched = tail[idx].replace(LEADING_CHROME, "").trim();
    const toolMatch = /Requesting permission for:\s*(.+)$/i.exec(matched);
    const head = toolMatch ? toolMatch[1].trim() : undefined;
    const nextLine = firstMeaningfulAfter(tail, idx);
    const body = head ? (nextLine || matched) : [matched, nextLine].filter(Boolean).join("\n");
    return {
      kind: "permission",
      category,
      questionIndex: 0,
      fingerprint: fingerprintOf(category, tail.slice(idx)),
      detail: body ? { k: "permission", ...(head ? { head } : {}), text: body } : null,
    };
  }

  const planIdx = tail.findLastIndex((line) => /\bApprove plan\b/i.test(line));
  if (planIdx >= 0 && tail.length - planIdx <= 25) {
    const looksLikeDialog = hasFooter || hasNumberedChoicesBelow(tail, planIdx);
    if (looksLikeDialog) {
      return {
        kind: "plan",
        category: "plan",
        questionIndex: 0,
        fingerprint: fingerprintOf("plan", tail.slice(planIdx)),
        detail: { k: "plan", text: "Approve plan" },
      };
    }
  }

  if (hasFooter) {
    const start = Math.max(0, footerIdx - 8);
    const slice = tail.slice(start, footerIdx + 1);
    const header = slice.find((line) => !NAV_FOOTER.test(line))?.replace(LEADING_CHROME, "").trim() ?? "";
    return {
      kind: "permission",
      category: "dialog",
      questionIndex: 0,
      fingerprint: fingerprintOf("dialog", slice),
      detail: header ? { k: "permission", text: header } : null,
    };
  }

  return null;
}

function stripSubagentBorder(line) {
  if (!/^[│┃]/.test(line)) return null;
  return line.slice(1).trim();
}

function detectSubagentApprovalPrompt(tail, composerTop = -1) {
  const searchEnd = composerTop >= 0 ? composerTop : tail.length;
  if (searchEnd <= 0) return null;
  let hintIdx = -1;
  for (let i = searchEnd - 1; i >= 0; i -= 1) {
    const stripped = stripSubagentBorder(tail[i]);
    if (stripped !== null && SUBAGENT_APPROVE_HINT.test(stripped)) {
      hintIdx = i;
      break;
    }
  }
  if (hintIdx < 0) return null;
  let cardEnd = hintIdx;
  if (hintIdx + 1 < searchEnd) {
    const nextStripped = stripSubagentBorder(tail[hintIdx + 1]);
    if (nextStripped !== null && SUBAGENT_MANAGE_HINT.test(nextStripped)) {
      cardEnd = hintIdx + 1;
    }
  }
  let trailingEnd = searchEnd;
  if (composerTop < 0) {
    for (let i = cardEnd + 1; i < searchEnd; i += 1) {
      if (SUBAGENT_RULE.test(tail[i]) && i + 1 < searchEnd && COMPOSER_PROMPT_ROW.test(tail[i + 1])) {
        trailingEnd = i;
        break;
      }
    }
  }
  // Only blank lines (already stripped from `tail`) may sit between `cardEnd`
  // and the composer's top rule (or bottom of screen), matching AgyDialogParser.swift.
  if (cardEnd + 1 !== trailingEnd) return null;

  let cardTop = hintIdx;
  while (cardTop > 0 && stripSubagentBorder(tail[cardTop - 1]) !== null) {
    cardTop -= 1;
  }
  if (cardTop >= hintIdx) return null;

  const strippedLines = tail.slice(cardTop, hintIdx).map(stripSubagentBorder);
  const headerEnd = strippedLines.findIndex((line) => line === "" || SUBAGENT_RULE.test(line));
  const headerSlice = headerEnd >= 0 ? strippedLines.slice(0, headerEnd) : strippedLines;
  const headerText = headerSlice.join(" ").trim();
  const headerMatch = SUBAGENT_HEADER.exec(headerText);
  if (!headerMatch) return null;
  const head = `${headerMatch[1].trim()} needs approval for ${headerMatch[2].trim()}`;

  const bodyLines = (headerEnd >= 0 ? strippedLines.slice(headerEnd) : [])
    .filter((line) => line !== "" && !SUBAGENT_RULE.test(line))
    .map((line) => line.replace(/^[●•]\s*/, "").trim())
    .filter((line) => line !== "");
  const text = bodyLines.join(" ") || head;
  const cardLines = tail.slice(cardTop, cardEnd + 1);
  return {
    kind: "permission",
    category: "subagent",
    questionIndex: 0,
    fingerprint: fingerprintOf("subagent", cardLines),
    detail: { k: "permission", head, text },
  };
}

const isDialogState = (state) => state === "blocked" || state === "unconfirmed";

/**
 * Tracks proactive Antigravity prompt state per cmux surface across snapshots.
 * Reads transcripts only when their file stamp changes and throttles
 * `surface.read_text` calls so working panes without open gated calls incur
 * zero screen-read RPCs.
 */
export function agyPromptProbe({ home = homedir(), now = Date.now, timings = {} } = {}) {
  const graceMs = timings.agyPromptGraceMs ?? DEFAULT_GRACE_MS;
  const screenPollMs = timings.agyScreenPollMs ?? DEFAULT_SCREEN_POLL_MS;
  const unboundScreenPollMs = timings.agyUnboundScreenPollMs ?? DEFAULT_UNBOUND_SCREEN_POLL_MS;
  const verifiedClearPollMs = timings.agyVerifiedClearPollMs ?? DEFAULT_VERIFIED_CLEAR_POLL_MS;
  const missingTranscriptMs = timings.agyMissingTranscriptMs ?? DEFAULT_MISSING_TRANSCRIPT_MS;
  const maxScreenReadsPerTick = timings.agyMaxScreenReadsPerTick ?? DEFAULT_MAX_SCREEN_READS_PER_TICK;
  const rateLimitCooldownMs = timings.agyRateLimitCooldownMs ?? DEFAULT_RATE_LIMIT_COOLDOWN_MS;
  const surfaces = new Map();
  let currentBoot = null;
  let screenSupported = true;
  let rateLimitedUntil = 0;

  const entryFor = (surface) => {
    let state = surfaces.get(surface);
    if (state === undefined) {
      state = {
        sessionId: null,
        activityStamp: 0,
        path: null,
        stamp: null,
        offset: 0,
        tailSig: null,
        ino: -1,
        dev: -1,
        entries: [],
        open: null,
        activeSubagentIds: new Set(),
        hasSubagentLaunch: false,
        lastPlanCalledAgentTool: false,
        missingUntil: 0,
        transcriptKey: null,
        transcriptFirstSeenAt: 0,
        verifiedClearTranscriptKey: null,
        screenReadAt: -Infinity,
        screenPrompt: null,
        screenKey: null,
        screenFirstSeenAt: 0,
        screenClearedAt: 0,
        hasScreenReading: false,
      };
      surfaces.set(surface, state);
    }
    return state;
  };

  async function readOpenCalls(pane, state) {
    const sessionId = pane.session?.id ?? null;
    if (!sessionId) {
      state.sessionId = null;
      state.path = null;
      state.stamp = null;
      state.open = null;
      state.activeSubagentIds.clear();
      state.hasSubagentLaunch = false;
      state.lastPlanCalledAgentTool = false;
      return null;
    }
    const activityStamp = Math.max(pane.strongAt ?? 0, pane.weakAt ?? 0, pane.entry?.updatedAt ?? 0);
    if (state.sessionId !== sessionId) {
      state.sessionId = sessionId;
      state.activityStamp = activityStamp;
      state.path = null;
      state.stamp = null;
      state.offset = 0;
      state.tailSig = null;
      state.ino = -1;
      state.dev = -1;
      state.entries = [];
      state.open = null;
      state.activeSubagentIds.clear();
      state.hasSubagentLaunch = false;
      state.lastPlanCalledAgentTool = false;
      state.verifiedClearTranscriptKey = null;
      state.missingUntil = 0;
    } else if (activityStamp > state.activityStamp) {
      state.activityStamp = activityStamp;
      state.missingUntil = 0;
    }
    if (state.missingUntil > now()) return state.open;
    const [agyHome, ...extraHomes] = agyBrainHomes(home);
    const tail = await agyTail({
      agyHome,
      extraHomes,
      transcriptPath: pane.entry?.transcript ?? null,
      sessionId,
      known: state.path
        ? {
            path: state.path,
            stamp: state.stamp,
            incremental: true,
            offset: state.offset,
            tailSig: state.tailSig,
            ino: state.ino,
            dev: state.dev,
          }
        : null,
      bytes: DEEPEST_TAIL_BYTES,
    });
    if (tail === null) {
      state.missingUntil = now() + missingTranscriptMs;
      state.open = null;
      return null;
    }
    state.missingUntil = 0;
    state.path = tail.path;
    state.stamp = tail.stamp;
    if (!tail.unchanged) {
      state.offset = tail.offset ?? state.offset;
      state.tailSig = tail.tailSig ?? state.tailSig;
      state.ino = tail.ino ?? state.ino;
      state.dev = tail.dev ?? state.dev;
      const incoming = tail.entries ?? [];
      if (!tail.incremental) {
        state.activeSubagentIds.clear();
        state.hasSubagentLaunch = false;
        state.lastPlanCalledAgentTool = false;
      }
      for (const entry of incoming) {
        if (entry?.type === "USER_INPUT" || entry?.type === "CHECKPOINT") {
          state.activeSubagentIds.clear();
          state.hasSubagentLaunch = false;
          state.lastPlanCalledAgentTool = false;
        } else if (entry?.type === "PLANNER_RESPONSE" && Array.isArray(entry.tool_calls)) {
          const launchedAgent = entry.tool_calls.some(
            (call) => typeof call?.name === "string" && AGY_AGENT_TOOLS.has(call.name),
          );
          state.lastPlanCalledAgentTool = launchedAgent;
          if (launchedAgent) {
            state.hasSubagentLaunch = true;
          }
        } else if (entry?.type === "PLANNER_RESPONSE") {
          state.lastPlanCalledAgentTool = false;
        } else if (
          entry?.type === "GENERIC" &&
          state.lastPlanCalledAgentTool &&
          typeof entry.content === "string" &&
          !SUBAGENT_LIST_OUTPUT.test(entry.content)
        ) {
          for (const match of entry.content.matchAll(SUBAGENT_ID_RE)) {
            state.activeSubagentIds.add(match[1]);
          }
        } else if (entry?.type === "SYSTEM_MESSAGE" && typeof entry.content === "string") {
          for (const id of [...state.activeSubagentIds]) {
            if (entry.content.includes(id)) {
              state.activeSubagentIds.delete(id);
            }
          }
          if (state.activeSubagentIds.size === 0 && /subagent|completed|finished|exited/i.test(entry.content)) {
            state.hasSubagentLaunch = false;
          }
        }
      }
      const merged = tail.incremental ? [...state.entries, ...incoming] : incoming;
      const lastPlanIdx = merged.findLastIndex((entry) => entry?.type === "PLANNER_RESPONSE");
      state.entries = lastPlanIdx >= 0 ? merged.slice(lastPlanIdx) : merged.slice(-500);
      state.open = openAgyToolCalls(state.entries);
    }
    return state.open;
  }

  async function readScreen(terminalId, requests, state, { bookSince, isFirst, intervalMs, force, allowRpc }) {
    if (!screenSupported || requests == null) return { available: false, prompt: null, rpcUsed: false };
    const at = now();
    if (!force && state.hasScreenReading && at - state.screenReadAt < intervalMs) {
      if (state.screenPrompt === null) {
        state.screenClearedAt = Math.max(state.screenClearedAt, at);
      }
      return { available: true, prompt: state.screenPrompt, rpcUsed: false };
    }
    if (!allowRpc || at < rateLimitedUntil) {
      return { available: false, prompt: null, deferred: true, rpcUsed: false };
    }
    try {
      const result = await requests.request("surface.read_text", { surface_id: terminalId }, { giveUpMs: SCREEN_READ_TIMEOUT_MS });
      if (typeof result?.text !== "string") return { available: false, prompt: null, rpcUsed: true };
      const readAt = now();
      state.screenReadAt = readAt;
      state.hasScreenReading = true;
      const prompt = detectAgyScreenPrompt(result.text);
      state.screenPrompt = prompt;
      if (prompt !== null) {
        const key = `${prompt.category}:${prompt.fingerprint}`;
        if (state.screenKey !== key) {
          state.screenKey = key;
          state.screenFirstSeenAt = isFirst && bookSince > 0 ? bookSince : readAt;
        }
        state.screenClearedAt = 0;
      } else {
        state.screenKey = null;
        state.screenFirstSeenAt = 0;
        state.screenClearedAt = readAt;
      }
      return { available: true, prompt, rpcUsed: true };
    } catch (error) {
      if (error instanceof CmuxRequestError) {
        if (/method_not_found|unknown_method|unsupported/i.test(error.code)) {
          screenSupported = false;
        } else if (/rate_limit/i.test(error.code)) {
          rateLimitedUntil = now() + rateLimitCooldownMs;
        }
      }
      return { available: false, prompt: null, rpcUsed: true };
    }
  }

  return {
    reset() {
      surfaces.clear();
      screenSupported = true;
      rateLimitedUntil = 0;
    },
    async inspect(panes, requests, { boot, bookSince = 0, isFirst = false, activeBlocked = new Set() } = {}) {
      if (boot !== currentBoot) {
        surfaces.clear();
        currentBoot = boot;
        screenSupported = true;
        rateLimitedUntil = 0;
      }
      const live = new Set();
      const results = new Map();
      const candidates = [];

      // Pass 1: inspect local transcript state (0 cmux RPCs) and prioritize panes
      // that genuinely need a screen read so background polls never starve active prompts
      // or trip cmux's socket burst rate limit.
      for (const pane of panes) {
        if (pane.kind !== "agy" || pane.excluded || pane.unsure) continue;
        const surface = pane.surface;
        live.add(surface);
        const state = entryFor(surface);
        const open = await readOpenCalls(pane, state);
        const firstGated = open?.gatedCalls[0] ?? null;
        const nextTranscriptKey = firstGated
          ? `transcript:${open.stepKey}:${firstGated.toolIndex}:${firstGated.call.name}`
          : null;
        const transcriptChanged = nextTranscriptKey !== state.transcriptKey;
        if (transcriptChanged) {
          state.transcriptKey = nextTranscriptKey;
          state.verifiedClearTranscriptKey = null;
          const at = now();
          state.transcriptFirstSeenAt =
            nextTranscriptKey === null
              ? 0
              : open.planAt !== null && open.planAt <= at
                ? open.planAt
                : at;
        }
        const stopped = pane.entry?.hookEvent === "Stop" || pane.programState === "idle" || pane.programState === "done";
        if (stopped) {
          state.activeSubagentIds.clear();
          state.hasSubagentLaunch = false;
          state.lastPlanCalledAgentTool = false;
        }
        const graceElapsed = nextTranscriptKey !== null && now() - state.transcriptFirstSeenAt >= graceMs;
        const needsInput = pane.entry?.lifecycle === "needsInput" && pane.entry?.hookEvent !== "Stop";
        const programBlocked = isDialogState(pane.programState);
        const isUnbound = !pane.session?.id;
        const isTrackingBlocked = activeBlocked.has(surface) || state.screenPrompt !== null;
        const hasActiveSubagent =
          !stopped &&
          ((open?.agentCalls?.length ?? 0) > 0 || state.activeSubagentIds.size > 0 || state.hasSubagentLaunch);

        const wantsScreen =
          (firstGated !== null && graceElapsed && !stopped) ||
          needsInput ||
          programBlocked ||
          isUnbound ||
          isTrackingBlocked ||
          hasActiveSubagent;

        if (!wantsScreen) {
          results.set(surface, { agyPrompt: null, agyScreenClearedAt: 0 });
          continue;
        }

        const alreadyVerifiedClear =
          firstGated !== null &&
          state.verifiedClearTranscriptKey === nextTranscriptKey &&
          !isTrackingBlocked &&
          !programBlocked &&
          !needsInput;
        const intervalMs =
          alreadyVerifiedClear
            ? verifiedClearPollMs
            : (isUnbound || hasActiveSubagent) && !isTrackingBlocked && !programBlocked && !needsInput
              ? unboundScreenPollMs
              : screenPollMs;
        const force =
          (transcriptChanged && firstGated !== null && graceElapsed && !stopped) ||
          (needsInput && (pane.entry?.updatedAt ?? 0) > state.screenReadAt);
        const priority =
          isTrackingBlocked || programBlocked || needsInput
            ? 0
            : firstGated !== null && graceElapsed && !alreadyVerifiedClear
              ? 1
              : 2;
        candidates.push({
          pane,
          surface,
          state,
          open,
          firstGated,
          nextTranscriptKey,
          graceElapsed,
          stopped,
          intervalMs,
          force,
          priority,
        });
      }

      // Highest-priority panes first; within the same priority, oldest screenReadAt first
      // (fair round-robin across panes when capped by maxScreenReadsPerTick).
      candidates.sort((a, b) => a.priority - b.priority || a.state.screenReadAt - b.state.screenReadAt);

      let rpcsUsed = 0;
      for (const item of candidates) {
        const { pane, surface, state, open, firstGated, nextTranscriptKey, graceElapsed, stopped, intervalMs, force } = item;
        const screen = await readScreen(pane.terminalId, requests, state, {
          bookSince,
          isFirst,
          intervalMs,
          force,
          allowRpc: rpcsUsed < maxScreenReadsPerTick,
        });
        if (screen.rpcUsed) rpcsUsed += 1;

        if (screen.available && screen.prompt !== null) {
          state.verifiedClearTranscriptKey = null;
          if (firstGated !== null) {
            const qSuffix =
              firstGated.call.name === "ask_question" && screen.prompt.questionIndex > 0
                ? `:q${screen.prompt.questionIndex}`
                : "";
            const rawAt = open.planAt ?? state.transcriptFirstSeenAt;
            const at =
              open.planAt !== null && open.planAt + 1000 >= (pane.strongAt ?? 0)
                ? Math.max(rawAt, pane.strongAt ?? 0)
                : rawAt;
            results.set(surface, {
              agyPrompt: {
                key: `${nextTranscriptKey}${qSuffix}`,
                kind: firstGated.call.name === "ask_question" ? "question" : screen.prompt.kind,
                questionIndex: screen.prompt.questionIndex,
                at,
                source: "transcript+screen",
                detail: screen.prompt.detail,
              },
              agyScreenClearedAt: 0,
            });
          } else {
            results.set(surface, {
              agyPrompt: {
                key: `screen:${screen.prompt.category}:${screen.prompt.fingerprint}`,
                kind: screen.prompt.kind,
                questionIndex: screen.prompt.questionIndex,
                at: state.screenFirstSeenAt || now(),
                source: "screen",
                detail: screen.prompt.detail,
              },
              agyScreenClearedAt: 0,
            });
          }
          continue;
        }

        if (screen.available && screen.prompt === null) {
          // Screen read succeeded and confirmed no interactive dialog is open.
          if (nextTranscriptKey !== null) {
            state.verifiedClearTranscriptKey = nextTranscriptKey;
          }
          results.set(surface, { agyPrompt: null, agyScreenClearedAt: state.screenClearedAt });
          continue;
        }

        // Graceful fallback ONLY when the cmux server does not support surface.read_text
        // at all (`screenSupported === false`). Never synthesize a transcript-only prompt
        // on a transient read_text timeout, rate_limited response, or deferred budget cap.
        if (!screenSupported && firstGated !== null && graceElapsed && !stopped) {
          const rawAt = open.planAt ?? state.transcriptFirstSeenAt;
          const at =
            open.planAt !== null && open.planAt + 1000 >= (pane.strongAt ?? 0)
              ? Math.max(rawAt, pane.strongAt ?? 0)
              : rawAt;
          results.set(surface, {
            agyPrompt: {
              key: nextTranscriptKey,
              kind: firstGated.call.name === "ask_question" ? "question" : "permission",
              questionIndex: 0,
              at,
              source: "transcript",
              detail: null,
            },
            agyScreenClearedAt: 0,
          });
        } else {
          results.set(surface, { agyPrompt: null, agyScreenClearedAt: 0 });
        }
      }
      for (const surface of surfaces.keys()) {
        if (!live.has(surface)) surfaces.delete(surface);
      }
      return results;
    },
  };
}
