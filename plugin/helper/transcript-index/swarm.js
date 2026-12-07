import { createHash } from "node:crypto";
import { closeSync, existsSync, openSync, readFileSync, readSync, statSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const ANCHOR_BYTES = 4096;
const CHUNK_BYTES = 512 * 1024;
const VIEW_MAX_BYTES = 256 * 1024;
const STUCK_INTERVAL_MS = 10 * 60 * 1000;
const STEP_ERROR_SETTLE_MS = 60 * 1000;
const MAX_SWARMS = 32;
const ROLE_WORKER_NAME_RE = /^(narrator|monitor)(?:-\d+)?$/;
const QUOTA_ERROR_RE = /RESOURCE_EXHAUSTED|quota|\b429\b|exhausted your capacity|rate.?limit/i;

export class SwarmHttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function sha256Hex(buffer) {
  return createHash("sha256").update(buffer).digest("hex");
}

function readRangeSync(fd, offset, length) {
  if (length <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(length);
  let total = 0;
  while (total < length) {
    const n = readSync(fd, buf, total, length - total, offset + total);
    if (n <= 0) break;
    total += n;
  }
  return total === length ? buf : buf.subarray(0, total);
}

function safeStat(filePath) {
  try {
    const st = statSync(filePath, { bigint: true });
    if (!st.isFile()) return null;
    return {
      size: Number(st.size),
      ino: Number(st.ino),
      dev: Number(st.dev),
      mtimeNs: st.mtimeNs,
      mtimeMs: Number(st.mtimeNs / 1_000_000n),
    };
  } catch {
    return null;
  }
}

function effectiveRole(name, storedRole) {
  if (typeof storedRole === "string" && storedRole.length > 0 && storedRole !== "worker") {
    return storedRole;
  }
  const match = ROLE_WORKER_NAME_RE.exec(name);
  if (match) return match[1];
  return typeof storedRole === "string" && storedRole.length > 0 ? storedRole : "worker";
}

function isRoleWorker(name, role) {
  if (role === "coordinator" || name === "coordinator") return false;
  if (role && role !== "worker" && role !== "coordinator") return true;
  return ROLE_WORKER_NAME_RE.test(name);
}

function oneLine(text, maxLength = 96) {
  if (typeof text !== "string") return "";
  const cleaned = text
    .replaceAll("`", "")
    .replaceAll("**", "")
    .trim()
    .replace(/\s+/g, " ");
  if (cleaned.length <= maxLength) return cleaned;
  return `${cleaned.slice(0, maxLength - 1).trimEnd()}…`;
}

function stringArg(key, args) {
  if (!args || typeof args !== "object") return null;
  const rawVal = args[key];
  if (typeof rawVal !== "string") return null;
  const raw = rawVal.trim();
  if (!raw) return null;
  if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) {
    try {
      const decoded = JSON.parse(raw);
      if (typeof decoded === "string") return decoded.trim() || null;
    } catch {
      // Keep raw string.
    }
  }
  return raw;
}

function describeToolCall(call) {
  const name = typeof call?.name === "string" ? call.name : "";
  if (!name) return null;
  if (name === "swarm_wait") return "Waiting for posts";
  if (name === "read_board") return "Reading the board";
  if (name === "post_message") return "Posting to the board";

  const summary = stringArg("toolSummary", call.args) ?? stringArg("toolAction", call.args);
  if (summary) return oneLine(summary);

  const filePath = stringArg("Path", call.args) ?? stringArg("AbsolutePath", call.args) ?? stringArg("TargetFile", call.args);
  if (filePath) {
    const base = basename(filePath);
    if (name === "read_file" || name === "view_file") return `Read ${base}`;
    if (name === "write_file" || name === "write_to_file") return `Write ${base}`;
    if (name === "edit_file" || name === "replace_file_content" || name === "multi_replace_file_content") {
      return `Edit ${base}`;
    }
  }

  if ((name === "grep_search" || name === "codebase_search" || name === "code_search")) {
    const query = stringArg("Query", call.args);
    if (query) return oneLine(`Search ${query}`);
  }
  if (name === "swarm") {
    const action = stringArg("action", call.args);
    if (action) {
      const target = stringArg("name", call.args) ?? "";
      return oneLine(`swarm ${action} ${target}`);
    }
  }
  return name;
}

function thinkingHeading(thinking) {
  if (typeof thinking !== "string" || thinking.length === 0) return null;
  let latest = null;
  for (const rawLine of thinking.split("\n")) {
    const trimmed = rawLine.trim();
    if (trimmed.length >= 7 && trimmed.startsWith("**") && trimmed.endsWith("**")) {
      const inner = trimmed.slice(2, -2).trim();
      if (inner.length > 0 && !inner.includes("*")) {
        latest = oneLine(inner);
      }
    }
  }
  return latest;
}

function createIncrementalFileTailer() {
  return {
    offset: 0,
    size: 0,
    anchorLen: 0,
    anchorHash: "",
    ino: -1,
    dev: -1,
    mtimeNs: -1n,
    mtimeMs: null,
  };
}

function pollIncrementalLines(filePath, tailer, onLine) {
  const st = safeStat(filePath);
  if (!st) {
    const hadData = tailer.offset > 0 || tailer.size > 0;
    Object.assign(tailer, createIncrementalFileTailer());
    return { exists: false, reset: hadData, mtimeMs: null };
  }

  if (
    tailer.offset === st.size &&
    tailer.size === st.size &&
    tailer.ino === st.ino &&
    tailer.dev === st.dev &&
    tailer.mtimeNs === st.mtimeNs
  ) {
    return { exists: true, reset: false, mtimeMs: st.mtimeMs, unchanged: true };
  }

  let fd;
  try {
    fd = openSync(filePath, "r");
  } catch {
    return { exists: false, reset: false, mtimeMs: null };
  }

  try {
    let reset = st.size < tailer.offset;
    let anchorBuf = null;
    if (!reset && tailer.offset > 0) {
      const checkLen = tailer.anchorLen > 0 ? Math.min(tailer.anchorLen, st.size) : Math.min(ANCHOR_BYTES, st.size);
      anchorBuf = readRangeSync(fd, 0, Math.min(ANCHOR_BYTES, st.size));
      if (checkLen > 0 && sha256Hex(anchorBuf.subarray(0, checkLen)) !== tailer.anchorHash) {
        reset = true;
      }
    }

    if (!reset && st.size === tailer.offset) {
      tailer.size = st.size;
      tailer.ino = st.ino;
      tailer.dev = st.dev;
      tailer.mtimeNs = st.mtimeNs;
      tailer.mtimeMs = st.mtimeMs;
      return { exists: true, reset: false, mtimeMs: st.mtimeMs, unchanged: true };
    }

    const startOffset = reset ? 0 : tailer.offset;
    if (reset) {
      onLine(null, true);
    }

    let pos = startOffset;
    let indexedOffset = startOffset;
    let leftover = null;
    let leftoverOffset = startOffset;
    const remaining = st.size - startOffset;

    if (remaining > 0) {
      const chunkBuf = Buffer.allocUnsafe(Math.min(CHUNK_BYTES, remaining));
      while (pos < st.size) {
        const bytesRead = readSync(fd, chunkBuf, 0, Math.min(chunkBuf.length, st.size - pos), pos);
        if (bytesRead <= 0) break;
        const slice = chunkBuf.subarray(0, bytesRead);
        let cursor = 0;
        let newline;
        while ((newline = slice.indexOf(0x0a, cursor)) >= 0) {
          let lineBuf;
          let lineOff;
          if (leftover !== null) {
            lineBuf = Buffer.concat([leftover, slice.subarray(cursor, newline)]);
            lineOff = leftoverOffset;
            leftover = null;
          } else {
            lineBuf = slice.subarray(cursor, newline);
            lineOff = pos + cursor;
          }
          if (lineBuf.length > 0) {
            const text = lineBuf.toString("utf8").trim();
            if (text.length > 0) {
              try {
                const parsed = JSON.parse(text);
                if (parsed && typeof parsed === "object") onLine(parsed, false);
              } catch {
                // Skip invalid line.
              }
            }
          }
          indexedOffset = lineOff + lineBuf.length + 1;
          cursor = newline + 1;
        }
        if (cursor < bytesRead) {
          const tail = Buffer.from(slice.subarray(cursor));
          if (leftover !== null) leftover = Buffer.concat([leftover, tail]);
          else {
            leftover = tail;
            leftoverOffset = pos + cursor;
          }
        }
        pos += bytesRead;
      }

      if (leftover !== null && leftover.length > 0) {
        const text = leftover.toString("utf8").trim();
        if (text.length > 0) {
          try {
            const parsed = JSON.parse(text);
            if (parsed && typeof parsed === "object") onLine(parsed, false);
            indexedOffset = leftoverOffset + leftover.length;
          } catch {
            // Incomplete line; wait for newline.
          }
        } else {
          indexedOffset = leftoverOffset + leftover.length;
        }
      }
    }

    const nextAnchorLen = Math.min(ANCHOR_BYTES, indexedOffset);
    if (reset || tailer.anchorLen < nextAnchorLen) {
      if (nextAnchorLen === 0) {
        tailer.anchorHash = "";
      } else {
        const buf =
          anchorBuf && anchorBuf.length >= nextAnchorLen
            ? anchorBuf.subarray(0, nextAnchorLen)
            : readRangeSync(fd, 0, nextAnchorLen);
        tailer.anchorHash = sha256Hex(buf);
      }
      tailer.anchorLen = nextAnchorLen;
    }

    tailer.offset = indexedOffset;
    tailer.size = st.size;
    tailer.ino = st.ino;
    tailer.dev = st.dev;
    tailer.mtimeNs = st.mtimeNs;
    tailer.mtimeMs = st.mtimeMs;
    return { exists: true, reset, mtimeMs: st.mtimeMs, unchanged: false };
  } finally {
    try {
      closeSync(fd);
    } catch {
      // Ignore close error.
    }
  }
}

function createMemberTranscriptSummary(conversationId, transcriptPath) {
  return {
    conversationId,
    transcriptPath,
    tailer: createIncrementalFileTailer(),
    seenSteps: new Set(),
    lineCount: 0,
    highestStepIndex: -1,
    latestPlannerCalls: [],
    resultsSinceLatestPlanner: [],
    hasSeenPlannerInCurrentTurn: false,
    latestStepKind: null,
    latestStepStatus: null,
    latestStepError: null,
    activity: null,
    mtimeMs: null,
  };
}

function resetMemberSummary(summary) {
  summary.seenSteps.clear();
  summary.lineCount = 0;
  summary.highestStepIndex = -1;
  summary.latestPlannerCalls = [];
  summary.resultsSinceLatestPlanner = [];
  summary.hasSeenPlannerInCurrentTurn = false;
  summary.latestStepKind = null;
  summary.latestStepStatus = null;
  summary.latestStepError = null;
  summary.activity = null;
}

function isMemberTurnEnded(summary) {
  if (summary.latestStepKind !== "PLANNER_RESPONSE" && summary.latestStepKind !== "GENERIC") {
    return false;
  }
  if (!summary.hasSeenPlannerInCurrentTurn) return false;
  if (summary.latestPlannerCalls.length === 0) {
    return summary.resultsSinceLatestPlanner.length === 0 && summary.latestStepKind === "PLANNER_RESPONSE";
  }
  const waitIndex = summary.latestPlannerCalls.findIndex((call) => call.name === "swarm_wait");
  if (waitIndex < 0 || summary.resultsSinceLatestPlanner.length < summary.latestPlannerCalls.length) {
    return false;
  }
  return summary.resultsSinceLatestPlanner[waitIndex] === "DONE";
}

function applyStepToMemberSummary(summary, step) {
  if (step === null) {
    resetMemberSummary(summary);
    return;
  }
  if (typeof step.step_index === "number" && Number.isInteger(step.step_index)) {
    if (summary.seenSteps.has(step.step_index)) return;
    summary.seenSteps.add(step.step_index);
    if (step.step_index > summary.highestStepIndex) {
      summary.highestStepIndex = step.step_index;
    }
  }
  summary.lineCount += 1;
  summary.latestStepKind = typeof step.type === "string" ? step.type : null;
  summary.latestStepStatus = typeof step.status === "string" ? step.status : null;
  summary.latestStepError = typeof step.error === "string" ? step.error : null;

  switch (summary.latestStepKind) {
    case "USER_INPUT":
      summary.hasSeenPlannerInCurrentTurn = false;
      summary.latestPlannerCalls = [];
      summary.resultsSinceLatestPlanner = [];
      summary.activity = null;
      break;
    case "PLANNER_RESPONSE": {
      const calls = Array.isArray(step.tool_calls)
        ? step.tool_calls
            .filter((item) => item && typeof item.name === "string")
            .map((item) => ({ name: item.name, args: item.args }))
        : [];
      summary.hasSeenPlannerInCurrentTurn = true;
      summary.latestPlannerCalls = calls;
      summary.resultsSinceLatestPlanner = [];
      if (calls.some((call) => call.name === "swarm_wait")) {
        summary.activity = null;
      } else {
        let toolLabel = null;
        for (let i = calls.length - 1; i >= 0; i -= 1) {
          toolLabel = describeToolCall(calls[i]);
          if (toolLabel) break;
        }
        if (toolLabel) {
          summary.activity = toolLabel;
        } else {
          const heading = thinkingHeading(step.thinking);
          if (heading) summary.activity = heading;
          else if (calls.length === 0) summary.activity = null;
        }
      }
      break;
    }
    case "GENERIC":
      summary.resultsSinceLatestPlanner.push(summary.latestStepStatus ?? "");
      if (isMemberTurnEnded(summary)) summary.activity = null;
      break;
    case "SYSTEM_MESSAGE":
      if (isMemberTurnEnded(summary)) {
        summary.hasSeenPlannerInCurrentTurn = false;
        summary.latestPlannerCalls = [];
        summary.resultsSinceLatestPlanner = [];
        summary.activity = null;
      }
      break;
    default:
      break;
  }
}

function memberFailure(summary, nowMs) {
  if (!summary.latestStepKind) return null;
  const isModelError = summary.latestStepKind === "ERROR_MESSAGE";
  const isSettledToolError =
    summary.latestStepStatus === "ERROR" &&
    summary.mtimeMs !== null &&
    nowMs - summary.mtimeMs >= STEP_ERROR_SETTLE_MS;
  if (!isModelError && !isSettledToolError) return null;

  const rawText = (summary.latestStepError ?? "").trim();
  const detail = rawText.length === 0 ? (isModelError ? "Model error" : "Step failed") : oneLine(rawText, 180);
  const kind = QUOTA_ERROR_RE.test(detail) ? "quota" : "error";
  return { kind, detail };
}

function memberSortRank(member, roleWorker) {
  if (member.role === "coordinator" || member.name === "coordinator") return 0;
  switch (member.status) {
    case "error":
      return 1;
    case "working":
      return 2;
    case "waiting":
      return roleWorker ? 4 : 3;
    case "killed":
      return 5;
    default:
      return 6;
  }
}

function parseRosterJson(rawText) {
  let root;
  try {
    root = JSON.parse(rawText);
  } catch {
    return null;
  }
  if (!root || typeof root !== "object") return null;
  const title = typeof root.title === "string" ? root.title : "";
  const members = Object.create(null);
  if (root.members && typeof root.members === "object") {
    for (const [name, fields] of Object.entries(root.members)) {
      if (!fields || typeof fields !== "object") continue;
      const conversationId = typeof fields.conversation_id === "string" ? fields.conversation_id : "";
      const role = typeof fields.role === "string" ? fields.role : "";
      const model =
        (typeof fields.model === "string" && fields.model) ||
        (typeof fields.applied_model === "string" && fields.applied_model) ||
        (typeof fields.desired_model === "string" && fields.desired_model) ||
        "";
      const workspaceMode = typeof fields.workspace_mode === "string" ? fields.workspace_mode : "inherit";
      const wakeMode = typeof fields.wake_mode === "string" ? fields.wake_mode : "";
      const lastReadSeq = Number.isFinite(Number(fields.last_read_seq)) ? Number(fields.last_read_seq) : 0;
      const isKilled =
        fields.killed === true || fields.desired_state === "KILLED" || fields.phase === "KILLED";
      const channels = Array.isArray(fields.channels)
        ? fields.channels.filter((ch) => typeof ch === "string")
        : [];
      members[name] = {
        conversationId,
        role,
        model,
        workspaceMode,
        wakeMode,
        lastReadSeq,
        isKilled,
        channels,
      };
    }
  }
  return { title, members };
}

function parseBoardRecord(raw, fallbackSeq, rev) {
  const seqNum = Number(raw.seq);
  const seq = Number.isFinite(seqNum) && seqNum > 0 ? seqNum : fallbackSeq;
  const agent = typeof raw.agent === "string" ? raw.agent : "";
  const text = typeof raw.text === "string" ? raw.text : "";
  const time = typeof raw.time === "string" ? raw.time : "";
  const kind = typeof raw.kind === "string" ? raw.kind : null;
  const rawChannel = typeof raw.channel === "string" ? raw.channel : "";
  const channel = rawChannel.length > 0 ? rawChannel : "main";
  let control = null;
  if (raw.control && typeof raw.control === "object") {
    control = {
      op: typeof raw.control.op === "string" ? raw.control.op : "",
      channel: typeof raw.control.channel === "string" ? raw.control.channel : "",
      topic: typeof raw.control.topic === "string" ? raw.control.topic : "",
      members: Array.isArray(raw.control.members)
        ? raw.control.members.filter((m) => typeof m === "string")
        : [],
    };
  }
  return {
    seq,
    rev,
    agent,
    text,
    time,
    kind,
    channel,
    isControl: control !== null,
    control,
  };
}

function computeChannelsAndCounts(entries) {
  const channelOrder = [];
  const channelMap = new Map();
  const postCounts = new Map();
  const boardPosts = [];
  let postsAreMonotonic = true;
  let lastSeq = -Infinity;

  for (const entry of entries) {
    if (entry.control && entry.control.channel && entry.control.channel !== "main") {
      const ch = entry.control.channel;
      if (entry.control.op === "create" && !channelMap.has(ch)) {
        channelOrder.push(ch);
        channelMap.set(ch, {
          name: ch,
          topic: entry.control.topic ?? "",
          createdBy: entry.agent ?? "",
          isArchived: false,
        });
      } else if (entry.control.op === "archive") {
        if (!channelMap.has(ch)) {
          channelOrder.push(ch);
          channelMap.set(ch, {
            name: ch,
            topic: "",
            createdBy: "",
            isArchived: true,
          });
        } else {
          channelMap.get(ch).isArchived = true;
        }
      }
      continue;
    }

    if (!entry.isControl) {
      if (entry.seq <= lastSeq) postsAreMonotonic = false;
      lastSeq = entry.seq;
      boardPosts.push(entry);
      const prev = postCounts.get(entry.agent) ?? { posts: 0, lastSeq: 0 };
      prev.posts += 1;
      prev.lastSeq = entry.seq;
      postCounts.set(entry.agent, prev);
    }
  }

  return {
    channels: channelOrder.map((name) => channelMap.get(name)),
    postCounts,
    boardPosts,
    postsAreMonotonic,
  };
}

function countUnread(name, lastReadSeq, boardPosts, postsAreMonotonic) {
  if (boardPosts.length === 0) return 0;
  if (postsAreMonotonic) {
    let low = 0;
    let high = boardPosts.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (boardPosts[mid].seq > lastReadSeq) high = mid;
      else low = mid + 1;
    }
    let unread = 0;
    for (let i = low; i < boardPosts.length; i += 1) {
      if (boardPosts[i].agent !== name) unread += 1;
    }
    return unread;
  }
  let unread = 0;
  for (const post of boardPosts) {
    if (post.seq > lastReadSeq && post.agent !== name) unread += 1;
  }
  return unread;
}

export function createSwarmSummarizer({ pathValidator } = {}) {
  const swarmCache = new Map();

  function resolveSwarmLayout(canonicalBrain) {
    const directMembers = join(canonicalBrain, "members.json");
    if (existsSync(directMembers)) {
      return {
        brainDir: dirname(dirname(canonicalBrain)),
        swarmDir: canonicalBrain,
        brainBaseDir: dirname(dirname(dirname(canonicalBrain))),
      };
    }
    const nestedSwarm = join(canonicalBrain, ".system_generated", "swarm");
    const nestedMembers = join(nestedSwarm, "members.json");
    if (existsSync(nestedMembers)) {
      return {
        brainDir: canonicalBrain,
        swarmDir: nestedSwarm,
        brainBaseDir: dirname(canonicalBrain),
      };
    }
    return null;
  }

  function getSwarmState(swarmDir) {
    let state = swarmCache.get(swarmDir);
    if (state) {
      swarmCache.delete(swarmDir);
      swarmCache.set(swarmDir, state);
      return state;
    }
    while (swarmCache.size >= MAX_SWARMS) {
      const oldestKey = swarmCache.keys().next().value;
      swarmCache.delete(oldestKey);
    }
    state = {
      rosterStat: null,
      roster: null,
      boardTailer: createIncrementalFileTailer(),
      boardEntries: [],
      boardRev: 0,
      resetAtRev: 0,
      compiled: computeChannelsAndCounts([]),
      members: new Map(),
      viewStat: null,
      overview: null,
    };
    swarmCache.set(swarmDir, state);
    return state;
  }

  return {
    summarizeSwarm(canonicalBrain, rawAfterRev, nowMs = Date.now(), clientMetaHash = null) {
      const layout = resolveSwarmLayout(canonicalBrain);
      if (!layout) {
        throw new SwarmHttpError(404, "swarm directory or members.json not found");
      }

      const { brainDir, swarmDir, brainBaseDir } = layout;
      const membersPath = join(swarmDir, "members.json");
      const membersCheck = pathValidator.validate(membersPath);
      if (!membersCheck.ok) {
        throw new SwarmHttpError(membersCheck.status, membersCheck.error);
      }

      const state = getSwarmState(swarmDir);
      const rosterStat = safeStat(membersCheck.real);
      if (!rosterStat) {
        throw new SwarmHttpError(404, "members.json not found");
      }
      if (
        !state.roster ||
        !state.rosterStat ||
        state.rosterStat.size !== rosterStat.size ||
        state.rosterStat.ino !== rosterStat.ino ||
        state.rosterStat.mtimeNs !== rosterStat.mtimeNs
      ) {
        const parsed = parseRosterJson(readFileSync(membersCheck.real, "utf8"));
        if (!parsed) {
          throw new SwarmHttpError(500, "failed to parse members.json");
        }
        state.roster = parsed;
        state.rosterStat = rosterStat;
      }

      // Incrementally tail board.jsonl.
      const boardPath = join(swarmDir, "board.jsonl");
      const boardCheck = pathValidator.validate(boardPath);
      let boardDirty = false;
      if (boardCheck.ok) {
        const boardResult = pollIncrementalLines(boardCheck.real, state.boardTailer, (raw, isReset) => {
          boardDirty = true;
          if (isReset) {
            state.boardEntries = [];
            state.resetAtRev = state.boardRev + 1;
            return;
          }
          state.boardRev += 1;
          state.boardEntries.push(parseBoardRecord(raw, state.boardEntries.length + 1, state.boardRev));
        });
        if (boardResult.reset && !boardDirty) {
          state.boardEntries = [];
          state.boardRev += 1;
          state.resetAtRev = state.boardRev;
          boardDirty = true;
        }
      }
      if (boardDirty) {
        state.compiled = computeChannelsAndCounts(state.boardEntries);
      }

      // Incrementally tail each member's compact transcript.jsonl without returning raw transcripts.
      const rosterMembers = state.roster.members;
      for (const name of [...state.members.keys()]) {
        if (!rosterMembers[name]) state.members.delete(name);
      }

      for (const [name, raw] of Object.entries(rosterMembers)) {
        const convId = raw.conversationId;
        if (!convId || convId.includes("/") || convId.includes("\\") || convId.includes("..")) {
          continue;
        }
        const transcriptPath = join(brainBaseDir, convId, ".system_generated", "logs", "transcript.jsonl");
        const txCheck = pathValidator.validate(transcriptPath);
        if (!txCheck.ok) continue;

        let summary = state.members.get(name);
        if (!summary || summary.conversationId !== convId || summary.transcriptPath !== txCheck.real) {
          summary = createMemberTranscriptSummary(convId, txCheck.real);
          state.members.set(name, summary);
        }

        const res = pollIncrementalLines(txCheck.real, summary.tailer, (step) => {
          applyStepToMemberSummary(summary, step);
        });
        summary.mtimeMs = res.mtimeMs;
      }

      // Optional view.json.
      const viewPath = join(swarmDir, "view.json");
      const viewCheck = pathValidator.validate(viewPath);
      if (viewCheck.ok) {
        const vStat = safeStat(viewCheck.real);
        if (vStat && vStat.size <= VIEW_MAX_BYTES) {
          if (
            !state.viewStat ||
            state.viewStat.size !== vStat.size ||
            state.viewStat.ino !== vStat.ino ||
            state.viewStat.mtimeNs !== vStat.mtimeNs
          ) {
            try {
              state.overview = JSON.parse(readFileSync(viewCheck.real, "utf8"));
            } catch {
              // Ignore malformed view.json.
            }
            state.viewStat = vStat;
          }
        } else if (!vStat) {
          state.overview = null;
          state.viewStat = null;
        }
      }

      const builtMembers = [];
      for (const [name, raw] of Object.entries(rosterMembers)) {
        const role = effectiveRole(name, raw.role);
        const roleWorker = isRoleWorker(name, role);
        const summary = state.members.get(name);
        const failure = summary ? memberFailure(summary, nowMs) : null;
        const hasSteps = summary ? summary.lineCount > 0 : false;
        const turnEnded = summary ? isMemberTurnEnded(summary) : false;

        let status;
        if (raw.isKilled) {
          status = "killed";
        } else if (failure) {
          status = "error";
        } else if (hasSteps) {
          status = turnEnded ? "waiting" : "working";
        } else if (raw.wakeMode === "mentions" || raw.wakeMode === "anything") {
          status = "waiting";
        } else {
          status = "working";
        }

        const isStuck =
          status === "working" && summary?.mtimeMs != null && nowMs - summary.mtimeMs > STUCK_INTERVAL_MS;
        const counts = state.compiled.postCounts.get(name) ?? { posts: 0, lastSeq: 0 };
        const unread = countUnread(
          name,
          raw.lastReadSeq,
          state.compiled.boardPosts,
          state.compiled.postsAreMonotonic,
        );
        const steps = summary ? Math.max(summary.lineCount, summary.highestStepIndex + 1) : 0;

        builtMembers.push({
          _roleWorker: roleWorker,
          name,
          conversationId: raw.conversationId,
          role,
          model: raw.model,
          workspaceMode: raw.workspaceMode,
          wakeMode: raw.wakeMode,
          status,
          isKilled: raw.isKilled,
          isStuck,
          steps,
          posts: counts.posts,
          unread,
          lastReadSeq: raw.lastReadSeq,
          lastPostSeq: counts.lastSeq,
          activity: status === "working" ? (summary?.activity ?? null) : null,
          failure,
          channels: raw.channels,
          updatedAt: summary?.mtimeMs != null ? new Date(summary.mtimeMs).toISOString() : null,
        });
      }

      builtMembers.sort((a, b) => {
        const rankA = memberSortRank(a, a._roleWorker);
        const rankB = memberSortRank(b, b._roleWorker);
        if (rankA !== rankB) return rankA - rankB;
        return a.name.localeCompare(b.name);
      });

      const members = builtMembers.map(({ _roleWorker, ...rest }) => rest);
      const afterRev = rawAfterRev == null ? 0 : Math.max(0, Number(rawAfterRev));
      const reset = afterRev > 0 && (state.resetAtRev > afterRev || afterRev > state.boardRev);
      const posts = reset ? state.boardEntries : state.boardEntries.filter((entry) => entry.rev > afterRev);
      const head = state.boardEntries.length > 0 ? state.boardEntries[state.boardEntries.length - 1].seq : 0;
      const metaHash = createHash("sha1")
        .update(JSON.stringify([state.roster.title, members, state.compiled.channels, state.overview]))
        .digest("hex")
        .slice(0, 16);

      if (typeof clientMetaHash === "string" && clientMetaHash.length > 0 && !reset && clientMetaHash === metaHash) {
        return {
          brain: brainDir,
          swarmDir,
          rev: state.boardRev,
          resetAtRev: state.resetAtRev,
          reset,
          head,
          posts,
          metaHash,
          metaUnchanged: true,
        };
      }

      return {
        brain: brainDir,
        swarmDir,
        title: state.roster.title,
        rev: state.boardRev,
        resetAtRev: state.resetAtRev,
        reset,
        head,
        members,
        channels: state.compiled.channels,
        posts,
        overview: state.overview,
        metaHash,
      };
    },
  };
}
