#!/usr/bin/env node

import { parseArgs } from "node:util";

import { readClaudeAccounts } from "./shared/usage/accounts.js";
import { cacheDirectory } from "./shared/usage/cache.js";
import { answerClaudeLimitsRequest } from "./shared/usage/claude-limits.js";
import { readUsageRuntime } from "./shared/usage/runtime-record.js";

try {
  const { values } = parseArgs({
    options: { config: { type: "string" }, accounts: { type: "string" } },
    allowPositionals: false,
  });
  const runtime = readUsageRuntime(values.config);
  if (runtime) {
    const accounts = readClaudeAccounts(values.accounts ?? values.config, runtime);
    await answerClaudeLimitsRequest(runtime, cacheDirectory(runtime), accounts);
  }
} catch {
  process.exitCode = 1;
}
