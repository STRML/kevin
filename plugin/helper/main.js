// The Host Helper's entry point: Heeler's background service on a herdr-core
// or tmux Host (ADRs 0033 and 0046). The user service keeps this process running.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { cmuxLiveActivityListener } from "./cmux/activity.js";
import { start as followCmux } from "./cmux/follower.js";
import { combineListeners, followRegisteredSessions } from "./core/follower.js";
import { liveActivityListener, rexLiveActivityListener, tmuxLiveActivityListener } from "./notifications/activity.js";
import { notificationListener, rexNotificationListener, tmuxNotificationListener } from "./notifications/notifier.js";
import { combineRexListeners, followRexServer } from "./rex/follower.js";
import { keepApnsStatus } from "./shared/delivery/apns-status.js";
import { keepLogBounded } from "./shared/delivery/log-trim.js";
import { combineTmuxListeners, followStoredTmuxServers } from "./tmux/follower.js";
import { tmuxPipeReaderListener } from "./tmux/pipe-reader.js";
import { tmuxTranscriptListener } from "./tmux/transcript-watcher.js";
import { startFastEdgeServer } from "./kevind/noise-edge.js";
import { startTranscriptIndexServer } from "./transcript-index/index.js";
import { cmuxUsage } from "./usage/cmux.js";
import { usageSessions } from "./usage/layout.js";
import { rexUsageListener, tmuxUsageListener, usageListener } from "./usage/recorder.js";

const { version } = JSON.parse(readFileSync(new URL("./version.json", import.meta.url), "utf8"));

console.log(`Heeler Host Helper ${version} started`);

// This file is in the Helper directory's `app` folder, which an update replaces.
// The registrations sit beside that folder.
const directory = fileURLToPath(new URL("..", import.meta.url));
const log = (line) => console.log(line);
let transcriptIndex = null;
if (process.platform !== "win32") {
  try {
    transcriptIndex = startTranscriptIndexServer({ directory, log });
  } catch (error) {
    log(`transcript-index startup skipped: ${error?.message ?? error}`);
  }
}
keepLogBounded(directory);
keepApnsStatus({ directory, log });
let fastEdge = null;
if (process.platform === "darwin") {
  followCmux({ directory, log, listener: cmuxLiveActivityListener({ directory, log }) });
  cmuxUsage({ directory, log });
  try {
    fastEdge = startFastEdgeServer({ directory, log });
  } catch (error) {
    log(`fast-edge startup skipped: ${error?.message ?? error}`);
  }
}
followRegisteredSessions({
  directory,
  log,
  alsoFollow: () => usageSessions(directory),
  listener: combineListeners(
    usageListener({ directory, log }),
    notificationListener({ directory, log }),
    liveActivityListener({ directory, log }),
  ),
});
followStoredTmuxServers({
  directory,
  log,
  listener: combineTmuxListeners(
    tmuxUsageListener({ directory, log }),
    tmuxPipeReaderListener({ log }),
    tmuxTranscriptListener(),
    tmuxNotificationListener({ directory, log }),
    tmuxLiveActivityListener({ directory, log }),
  ),
});
followRexServer({
  directory,
  log,
  listener: combineRexListeners(
    rexUsageListener({ directory, log }),
    rexNotificationListener({ directory, log }),
    rexLiveActivityListener({ directory, log }),
  ),
});

// A stop asked for is a clean exit, so the service's result stays success.
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => {
    fastEdge?.close();
    transcriptIndex?.close();
    process.exit(0);
  });
}
