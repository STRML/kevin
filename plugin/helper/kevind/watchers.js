import { existsSync, readFileSync, statSync, watch } from "node:fs";
import { basename, dirname, join } from "node:path";

const CHAT_DEBOUNCE_MS = 30;
const SWARM_DEBOUNCE_MS = 15;
const SWARM_POLL_MS = 250;
const INVENTORY_DEBOUNCE_MS = 10;
const INVENTORY_POLL_MS = 200;
const LIVE_WATCH_POLL_MS = 2000;

function readJsonIfPresent(filePath) {
  if (!existsSync(filePath)) return null;
  try {
    return JSON.parse(readFileSync(filePath, "utf8"));
  } catch {
    return null;
  }
}

function safeStatStamp(filePath) {
  try {
    const st = statSync(filePath, { bigint: true });
    return `${st.ino}:${st.size}:${st.mtimeNs}`;
  } catch {
    return null;
  }
}

/**
 * Manages per-connection & shared file watchers for `chat.subscribe`,
 * `swarm.subscribe`, and `inventory.subscribe`.
 */
export function createSubscriptionManager({ directory, store, swarm, pathValidator, timings = {} } = {}) {
  const chatDebounceMs = timings.chatDebounceMs ?? CHAT_DEBOUNCE_MS;
  const swarmDebounceMs = timings.swarmDebounceMs ?? SWARM_DEBOUNCE_MS;
  const swarmPollMs = timings.swarmPollMs ?? SWARM_POLL_MS;
  const swarmLivePollMs = timings.swarmLivePollMs ?? LIVE_WATCH_POLL_MS;
  const inventoryDebounceMs = timings.inventoryDebounceMs ?? INVENTORY_DEBOUNCE_MS;
  const inventoryPollMs = timings.inventoryPollMs ?? INVENTORY_POLL_MS;
  const inventoryLivePollMs = timings.inventoryLivePollMs ?? LIVE_WATCH_POLL_MS;
  const chatWatchers = new Map();
  const swarmWatchers = new Map();
  let inventoryWatcher = null;

  // --- Chat transcript watchers ---
  function acquireChatWatcher(canonicalPath, onDelta) {
    let entry = chatWatchers.get(canonicalPath);
    if (!entry) {
      entry = {
        path: canonicalPath,
        subscribers: new Set(),
        watcher: null,
        dirWatcher: null,
        timer: null,
        lastKnownSeq: -1,
        closed: false,
      };
      chatWatchers.set(canonicalPath, entry);

      const initial = store.tailResult(canonicalPath, 0);
      entry.lastKnownSeq = initial.nextSeq - 1;

      const flush = () => {
        entry.timer = null;
        if (entry.closed || entry.subscribers.size === 0) return;
        try {
          const res = store.sinceResult(canonicalPath, entry.lastKnownSeq, 500);
          if (!res.reset && res.rowCount === 0) return;
          const prevSeq = entry.lastKnownSeq;
          entry.lastKnownSeq = res.nextSeq - 1;
          for (const sub of entry.subscribers) {
            sub(res, prevSeq);
          }
        } catch {
          // File may be mid-rotation; next fs event will retry.
        }
      };

      const scheduleFlush = () => {
        if (entry.closed || entry.timer !== null) return;
        entry.timer = setTimeout(flush, chatDebounceMs);
        entry.timer.unref?.();
      };

      const attachFileWatcher = () => {
        try {
          entry.watcher?.close();
        } catch {
          // Ignore close error.
        }
        entry.watcher = null;
        if (entry.closed || !existsSync(canonicalPath)) return;
        try {
          entry.watcher = watch(canonicalPath, { persistent: false }, (eventType) => {
            if (eventType === "rename") attachFileWatcher();
            scheduleFlush();
          });
          entry.watcher.on("error", () => {});
        } catch {
          // Fall back to parent directory watcher below.
        }
      };

      const parentDir = dirname(canonicalPath);
      const targetName = basename(canonicalPath);
      try {
        entry.dirWatcher = watch(parentDir, { persistent: false }, (_eventType, filename) => {
          if (!filename || filename === targetName) {
            if (!entry.watcher && existsSync(canonicalPath)) attachFileWatcher();
            scheduleFlush();
          }
        });
        entry.dirWatcher.on("error", () => {});
      } catch {
        // Ignore if directory cannot be watched directly.
      }
      attachFileWatcher();
    }

    entry.subscribers.add(onDelta);
    return () => {
      entry.subscribers.delete(onDelta);
      if (entry.subscribers.size === 0) {
        entry.closed = true;
        clearTimeout(entry.timer);
        try {
          entry.watcher?.close();
        } catch {
          // Ignore.
        }
        try {
          entry.dirWatcher?.close();
        } catch {
          // Ignore.
        }
        chatWatchers.delete(canonicalPath);
      }
    };
  }

  // --- Swarm watchers ---
  function acquireSwarmWatcher(canonicalBrain, swarmDir, onDelta) {
    let entry = swarmWatchers.get(canonicalBrain);
    if (!entry) {
      entry = {
        subscribers: new Set(),
        watcher: null,
        pollTimer: null,
        debounceTimer: null,
        lastRev: -1,
        lastDigest: "",
        closed: false,
      };
      swarmWatchers.set(canonicalBrain, entry);

      try {
        const initialSnap = swarm.summarizeSwarm(canonicalBrain, 0);
        entry.lastDigest = JSON.stringify({
          rev: initialSnap.rev,
          head: initialSnap.head,
          members: initialSnap.members,
          overview: initialSnap.overview,
        });
      } catch {
        // Leave lastDigest empty if initial summarize fails.
      }

      const check = () => {
        entry.debounceTimer = null;
        if (entry.closed || entry.subscribers.size === 0) return;
        try {
          const snap = swarm.summarizeSwarm(canonicalBrain, 0);
          const digest = JSON.stringify({ rev: snap.rev, head: snap.head, members: snap.members, overview: snap.overview });
          if (digest === entry.lastDigest) return;
          entry.lastDigest = digest;
          for (const sub of entry.subscribers) {
            sub(snap);
          }
        } catch {
          // Ignore transient parse race during write.
        }
      };

      const schedule = () => {
        if (entry.closed || entry.debounceTimer !== null) return;
        entry.debounceTimer = setTimeout(check, swarmDebounceMs);
        entry.debounceTimer.unref?.();
      };

      try {
        entry.watcher = watch(swarmDir, { persistent: false }, () => schedule());
        entry.watcher.on("error", () => {});
      } catch {
        // Fallback polling below handles missing watch.
      }
      const scheduleSwarmPoll = () => {
        if (entry.closed) return;
        const interval = entry.watcher ? swarmLivePollMs : swarmPollMs;
        entry.pollTimer = setTimeout(() => {
          entry.pollTimer = null;
          check();
          scheduleSwarmPoll();
        }, interval);
        entry.pollTimer.unref?.();
      };
      scheduleSwarmPoll();
    }

    entry.subscribers.add(onDelta);
    return () => {
      entry.subscribers.delete(onDelta);
      if (entry.subscribers.size === 0) {
        entry.closed = true;
        clearTimeout(entry.debounceTimer);
        clearTimeout(entry.pollTimer);
        try {
          entry.watcher?.close();
        } catch {
          // Ignore.
        }
        swarmWatchers.delete(canonicalBrain);
      }
    };
  }

  // --- Inventory (cmux summaries + statuses) watcher ---
  function readInventorySnapshot() {
    if (!directory) return { summaries: null, statuses: null };
    const cmuxDir = join(directory, "cmux");
    return {
      summaries: readJsonIfPresent(join(cmuxDir, "summaries.json")),
      statuses: readJsonIfPresent(join(cmuxDir, "statuses.json")),
    };
  }

  function acquireInventoryWatcher(onDelta) {
    if (!inventoryWatcher) {
      const cmuxDir = directory ? join(directory, "cmux") : null;
      const summariesPath = cmuxDir ? join(cmuxDir, "summaries.json") : null;
      const statusesPath = cmuxDir ? join(cmuxDir, "statuses.json") : null;

      const entry = {
        subscribers: new Set(),
        rootWatcher: null,
        cmuxWatcher: null,
        timer: null,
        pollTimer: null,
        lastStamp: "",
        lastContent: "",
        closed: false,
      };
      inventoryWatcher = entry;

      const check = () => {
        if (entry.timer !== null) {
          clearTimeout(entry.timer);
          entry.timer = null;
        }
        if (entry.closed || entry.subscribers.size === 0 || !summariesPath || !statusesPath) return;
        const stamp = `${safeStatStamp(summariesPath) ?? ""}|${safeStatStamp(statusesPath) ?? ""}`;
        if (stamp === entry.lastStamp && entry.lastContent !== "") return;
        const snap = readInventorySnapshot();
        const content = JSON.stringify(snap);
        entry.lastStamp = stamp;
        if (content === entry.lastContent) return;
        entry.lastContent = content;
        for (const sub of entry.subscribers) {
          sub(snap);
        }
      };

      const schedule = () => {
        if (entry.closed || entry.timer !== null) return;
        entry.timer = setTimeout(check, inventoryDebounceMs);
        entry.timer.unref?.();
      };

      const attachCmuxWatch = () => {
        if (entry.cmuxWatcher || !cmuxDir || !existsSync(cmuxDir)) return;
        try {
          entry.cmuxWatcher = watch(cmuxDir, { persistent: false }, () => schedule());
          entry.cmuxWatcher.on("error", () => {});
        } catch {
          // Ignore watch error.
        }
      };

      if (directory && existsSync(directory)) {
        try {
          entry.rootWatcher = watch(directory, { persistent: false }, (_ev, filename) => {
            if (!filename || filename === "cmux") {
              attachCmuxWatch();
              schedule();
            }
          });
          entry.rootWatcher.on("error", () => {});
        } catch {
          // Ignore.
        }
      }
      attachCmuxWatch();
      entry.lastContent = JSON.stringify(readInventorySnapshot());
      entry.lastStamp = summariesPath && statusesPath ? `${safeStatStamp(summariesPath) ?? ""}|${safeStatStamp(statusesPath) ?? ""}` : "";
      const scheduleInventoryPoll = () => {
        if (entry.closed) return;
        const hasLiveWatch = Boolean(entry.cmuxWatcher || entry.rootWatcher);
        const interval = hasLiveWatch ? inventoryLivePollMs : inventoryPollMs;
        entry.pollTimer = setTimeout(() => {
          entry.pollTimer = null;
          attachCmuxWatch();
          check();
          scheduleInventoryPoll();
        }, interval);
        entry.pollTimer.unref?.();
      };
      scheduleInventoryPoll();
    }

    inventoryWatcher.subscribers.add(onDelta);
    return () => {
      inventoryWatcher?.subscribers.delete(onDelta);
      if (inventoryWatcher && inventoryWatcher.subscribers.size === 0) {
        inventoryWatcher.closed = true;
        clearTimeout(inventoryWatcher.timer);
        clearTimeout(inventoryWatcher.pollTimer);
        try {
          inventoryWatcher.cmuxWatcher?.close();
        } catch {
          // Ignore.
        }
        try {
          inventoryWatcher.rootWatcher?.close();
        } catch {
          // Ignore.
        }
        inventoryWatcher = null;
      }
    };
  }

  function closeAll() {
    for (const entry of chatWatchers.values()) {
      entry.closed = true;
      clearTimeout(entry.timer);
      try {
        entry.watcher?.close();
      } catch {
        // Ignore.
      }
      try {
        entry.dirWatcher?.close();
      } catch {
        // Ignore.
      }
    }
    chatWatchers.clear();

    for (const entry of swarmWatchers.values()) {
      entry.closed = true;
      clearTimeout(entry.debounceTimer);
      clearTimeout(entry.pollTimer);
      try {
        entry.watcher?.close();
      } catch {
        // Ignore.
      }
    }
    swarmWatchers.clear();

    if (inventoryWatcher) {
      inventoryWatcher.closed = true;
      clearTimeout(inventoryWatcher.timer);
      clearTimeout(inventoryWatcher.pollTimer);
      try {
        inventoryWatcher.cmuxWatcher?.close();
      } catch {
        // Ignore.
      }
      try {
        inventoryWatcher.rootWatcher?.close();
      } catch {
        // Ignore.
      }
      inventoryWatcher = null;
    }
  }

  return {
    acquireChatWatcher,
    acquireSwarmWatcher,
    acquireInventoryWatcher,
    readInventorySnapshot,
    validatePath(rawPath) {
      return pathValidator.validate(rawPath);
    },
    closeAll,
  };
}
