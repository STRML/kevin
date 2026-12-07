import { createHash } from "node:crypto";
import { existsSync, readdirSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, delimiter, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";

const DEFAULT_ROOT_NAMES = [".claude", ".gemini", ".codex", ".omp", ".pi"];
const DEFAULT_ROOTS_CACHE_TTL_MS = 30_000;
const allowedRootsCache = new Map();

export function invalidateAllowedRootsCache(home = null) {
  if (home == null) {
    allowedRootsCache.clear();
    return;
  }
  const homeResolved = resolve(home);
  const homeReal = safeRealpath(homeResolved) ?? homeResolved;
  for (const key of allowedRootsCache.keys()) {
    if (key.startsWith(`${homeResolved}\0`) || key.includes(`\0${homeReal}\0`)) {
      allowedRootsCache.delete(key);
    }
  }
}

function safeRealpath(target) {
  try {
    return realpathSync(target);
  } catch {
    return null;
  }
}

/**
 * Resolves the deepest existing ancestor's realpath and appends the remaining
 * relative segments, so non-existent leaf paths still cannot bypass symlinks.
 */
function resolveRealpathWithMissingTail(resolvedPath) {
  const direct = safeRealpath(resolvedPath);
  if (direct !== null) return direct;

  const tail = [];
  let cursor = resolvedPath;
  while (true) {
    const parent = dirname(cursor);
    if (parent === cursor) break;
    tail.unshift(basename(cursor));
    cursor = parent;
    const ancestorReal = safeRealpath(cursor);
    if (ancestorReal !== null) {
      return join(ancestorReal, ...tail);
    }
  }
  return resolvedPath;
}

function isWithin(root, candidate) {
  const rel = relative(root, candidate);
  return rel === "" || (!rel.startsWith("..") && !isAbsolute(rel));
}

function isWithinAgyHome(homePath, candidate) {
  const rel = relative(homePath, candidate);
  if (rel === "" || rel.startsWith("..") || isAbsolute(rel)) return false;
  const firstSegment = rel.split(sep)[0];
  return firstSegment.startsWith(".agy") && firstSegment !== "." && firstSegment !== "..";
}

export function parseAllowRoots(raw) {
  if (Array.isArray(raw)) {
    return raw.map((item) => String(item).trim()).filter(Boolean);
  }
  if (typeof raw !== "string" || raw.trim() === "") return [];
  return raw
    .split(delimiter)
    .map((item) => item.trim())
    .filter(Boolean);
}

/**
 * Validates absolute transcript/swarm paths against ~/.claude, ~/.gemini,
 * ~/.agy*, ~/.codex, ~/.omp, ~/.pi, and any roots configured via KEVIN_INDEX_ALLOW_ROOTS.
 */
export function createPathValidator({
  home = homedir(),
  allowRoots = null,
  now = Date.now,
  rootsCacheTtlMs = DEFAULT_ROOTS_CACHE_TTL_MS,
} = {}) {
  const homeResolved = resolve(home);
  const homeReal = safeRealpath(homeResolved) ?? homeResolved;

  function getAgyDirNames() {
    const readAgyNames = () => {
      const names = [];
      if (existsSync(homeReal)) {
        try {
          for (const entry of readdirSync(homeReal, { withFileTypes: true })) {
            if (entry.name.startsWith(".agy")) names.push(entry.name);
          }
        } catch {
          // Ignore unreadable home; dynamic ~/.agy* check still covers valid paths.
        }
      }
      return names;
    };

    if (allowRoots !== null || rootsCacheTtlMs <= 0) {
      return readAgyNames();
    }
    const envRoots = process.env.KEVIN_INDEX_ALLOW_ROOTS ?? "";
    const cacheKey = `${homeResolved}\0${homeReal}\0${envRoots}`;
    const currentTime = now();
    const cached = allowedRootsCache.get(cacheKey);
    if (cached && currentTime < cached.expiresAt) {
      return cached.agyNames;
    }
    const agyNames = readAgyNames();
    allowedRootsCache.set(cacheKey, { agyNames, expiresAt: currentTime + rootsCacheTtlMs });
    return agyNames;
  }

  function buildAllowedRoots() {
    const roots = new Set();
    const addRoot = (dir) => {
      const res = resolve(dir);
      roots.add(res);
      const real = safeRealpath(res);
      if (real) roots.add(real);
    };

    for (const name of DEFAULT_ROOT_NAMES) {
      addRoot(join(homeResolved, name));
      if (homeReal !== homeResolved) addRoot(join(homeReal, name));
    }

    for (const name of getAgyDirNames()) {
      addRoot(join(homeReal, name));
      if (homeReal !== homeResolved) addRoot(join(homeResolved, name));
    }

    const extra = allowRoots !== null ? parseAllowRoots(allowRoots) : parseAllowRoots(process.env.KEVIN_INDEX_ALLOW_ROOTS);
    for (const root of extra) {
      if (isAbsolute(root)) addRoot(root);
    }
    return [...roots];
  }

  return {
    validate(rawPath) {
      if (typeof rawPath !== "string" || rawPath.length === 0 || rawPath.includes("\0")) {
        return { ok: false, status: 400, error: "path must be a non-empty string" };
      }
      if (!isAbsolute(rawPath)) {
        return { ok: false, status: 400, error: "path must be absolute" };
      }

      const resolved = resolve(rawPath);
      const real = resolveRealpathWithMissingTail(resolved);
      const roots = buildAllowedRoots();

      const resolvedAllowed =
        isWithinAgyHome(homeResolved, resolved) ||
        isWithinAgyHome(homeReal, resolved) ||
        roots.some((root) => isWithin(root, resolved));
      const realAllowed =
        isWithinAgyHome(homeResolved, real) ||
        isWithinAgyHome(homeReal, real) ||
        roots.some((root) => isWithin(root, real));

      if (!resolvedAllowed || !realAllowed) {
        return { ok: false, status: 403, error: "path is outside allowed transcript roots" };
      }
      return { ok: true, resolved, real };
    },
  };
}

export function dbPathForTranscript(cacheDir, canonicalPath) {
  const hash = createHash("sha256").update(canonicalPath).digest("hex").slice(0, 32);
  return join(cacheDir, `${hash}.sqlite`);
}
