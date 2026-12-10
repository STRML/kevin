import { createHash } from "node:crypto";
import { closeSync, mkdirSync, openSync, readSync, statSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";

import { compactTranscriptRecord } from "./compact.js";
import { dbPathForTranscript } from "./paths.js";

const SCHEMA_VERSION = "2";
const ANCHOR_BYTES = 4096;
const CHUNK_BYTES = 2 * 1024 * 1024;
const DEFAULT_MAX_OPEN_DBS = 64;
const MAX_LIMIT = 2000;

export class StoreHttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function sha256Hex(buffer) {
  return createHash("sha256").update(buffer).digest("hex");
}

/**
 * Hashes the leading anchor bytes for file-identity checks. Pi/OMP rewrites its
 * fixed-width `"title"` slot in line 0 in place; blanking that mutable field
 * prevents routine title updates from triggering a full SQLite rebuild + reset.
 */
function anchorDigest(buf) {
  if (buf.length === 0) return "";
  if (buf[0] === 0x7b) {
    const nl = buf.indexOf(0x0a);
    const lineEnd = nl === -1 ? buf.length : nl;
    if (lineEnd > 0 && lineEnd <= 4096) {
      const line = buf.subarray(0, lineEnd).toString("utf8");
      if (line.includes('"type":"session"') || line.includes('"type": "session"')) {
        try {
          const parsed = JSON.parse(line);
          if (parsed && parsed.type === "session" && typeof parsed.title === "string") {
            const { title: _ignored, ...stable } = parsed;
            const stableHead = Buffer.from(JSON.stringify(stable), "utf8");
            const tail = nl === -1 ? Buffer.alloc(0) : buf.subarray(nl);
            return sha256Hex(Buffer.concat([stableHead, tail]));
          }
        } catch {
          // Fall back to raw bytes when line 0 is incomplete or non-JSON.
        }
      }
    }
  }
  return sha256Hex(buf);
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

function clampLimit(raw, fallback, max = MAX_LIMIT) {
  if (raw == null) return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 0) return fallback;
  return Math.min(n, max);
}

export function createTranscriptStore({ cacheDir, maxOpenDbs = DEFAULT_MAX_OPEN_DBS } = {}) {
  mkdirSync(cacheDir, { recursive: true });
  const openDbs = new Map();

  function evictOldestIfNeeded() {
    while (openDbs.size >= maxOpenDbs) {
      const oldestKey = openDbs.keys().next().value;
      const entry = openDbs.get(oldestKey);
      openDbs.delete(oldestKey);
      try {
        entry?.db?.close();
      } catch {
        // Ignore close errors on eviction.
      }
    }
  }

  function loadMetaMap(db) {
    const rows = db.prepare("SELECT key, value FROM meta").all();
    const map = Object.create(null);
    for (const row of rows) map[row.key] = row.value;
    return map;
  }

  function getDbEntry(canonicalPath) {
    const existing = openDbs.get(canonicalPath);
    if (existing) {
      openDbs.delete(canonicalPath);
      openDbs.set(canonicalPath, existing);
      return existing;
    }

    evictOldestIfNeeded();
    const sqlitePath = dbPathForTranscript(cacheDir, canonicalPath);
    const db = new DatabaseSync(sqlitePath);
    db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      PRAGMA temp_store = MEMORY;
      PRAGMA cache_size = -8000;
      CREATE TABLE IF NOT EXISTS rows (
        seq INTEGER PRIMARY KEY,
        byte_off INTEGER NOT NULL,
        byte_len INTEGER NOT NULL,
        role TEXT NOT NULL,
        ts TEXT,
        row_json TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    `);

    const stmts = {
      insertRow: db.prepare(
        "INSERT INTO rows (seq, byte_off, byte_len, role, ts, row_json) VALUES (?, ?, ?, ?, ?, ?)",
      ),
      upsertMeta: db.prepare(
        "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
      ),
      tailDesc: db.prepare("SELECT row_json FROM rows ORDER BY seq DESC LIMIT ?"),
      pageDesc: db.prepare("SELECT seq, row_json FROM rows WHERE seq < ? ORDER BY seq DESC LIMIT ?"),
      sinceAsc: db.prepare("SELECT row_json FROM rows WHERE seq > ? ORDER BY seq ASC LIMIT ?"),
      allAsc: db.prepare("SELECT row_json FROM rows ORDER BY seq ASC LIMIT ?"),
    };

    const meta = loadMetaMap(db);
    const entry = {
      db,
      stmts,
      state: {
        schemaVersion: meta.schema_version ?? "",
        indexedOffset: Number(meta.indexed_offset ?? 0),
        fileSize: Number(meta.file_size ?? 0),
        totalRows: Number(meta.total_rows ?? 0),
        anchorLen: Number(meta.anchor_len ?? 0),
        anchorHash: meta.anchor_hash ?? "",
        ino: meta.ino != null ? Number(meta.ino) : -1,
        dev: meta.dev != null ? Number(meta.dev) : -1,
        mtimeNs: meta.mtime_ns != null ? BigInt(meta.mtime_ns) : -1n,
      },
    };
    openDbs.set(canonicalPath, entry);
    return entry;
  }

  function statFileOrThrow(canonicalPath) {
    let st;
    try {
      st = statSync(canonicalPath, { bigint: true });
    } catch (error) {
      if (error && (error.code === "ENOENT" || error.code === "ENOTDIR")) {
        throw new StoreHttpError(404, "transcript file not found");
      }
      throw new StoreHttpError(500, error?.message ?? "failed to stat transcript");
    }
    if (!st.isFile()) {
      throw new StoreHttpError(400, "path is not a regular file");
    }
    return {
      size: Number(st.size),
      ino: Number(st.ino),
      dev: Number(st.dev),
      mtimeNs: st.mtimeNs,
    };
  }

  function persistMeta(stmts, canonicalPath, state) {
    stmts.upsertMeta.run("schema_version", SCHEMA_VERSION);
    stmts.upsertMeta.run("file_path", canonicalPath);
    stmts.upsertMeta.run("indexed_offset", String(state.indexedOffset));
    stmts.upsertMeta.run("file_size", String(state.fileSize));
    stmts.upsertMeta.run("total_rows", String(state.totalRows));
    stmts.upsertMeta.run("anchor_len", String(state.anchorLen));
    stmts.upsertMeta.run("anchor_hash", state.anchorHash);
    stmts.upsertMeta.run("ino", String(state.ino));
    stmts.upsertMeta.run("dev", String(state.dev));
    stmts.upsertMeta.run("mtime_ns", state.mtimeNs.toString());
  }

  function indexRangeInTx(fd, stmts, startOffset, fileSize, startSeq) {
    let seq = startSeq;
    let indexedOffset = startOffset;
    const remaining = fileSize - startOffset;
    if (remaining <= 0) return { seq, indexedOffset };

    const chunkBuf = Buffer.allocUnsafe(Math.min(CHUNK_BYTES, remaining));
    let leftover = null;
    let leftoverOffset = startOffset;
    let pos = startOffset;

    const emitLine = (lineBuf, byteOff) => {
      const byteLen = lineBuf.length;
      if (byteLen === 0) return;
      const rawText = lineBuf.toString("utf8");
      if (rawText.trim().length === 0) return;
      let parsed;
      try {
        parsed = JSON.parse(rawText);
      } catch {
        return;
      }
      const compact = compactTranscriptRecord(parsed, seq, byteOff, byteLen);
      if (!compact) return;
      stmts.insertRow.run(seq, byteOff, byteLen, compact.role, compact.ts, JSON.stringify(compact));
      seq += 1;
    };

    while (pos < fileSize) {
      const toRead = Math.min(chunkBuf.length, fileSize - pos);
      const bytesRead = readSync(fd, chunkBuf, 0, toRead, pos);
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
        emitLine(lineBuf, lineOff);
        indexedOffset = lineOff + lineBuf.length + 1;
        cursor = newline + 1;
      }

      if (cursor < bytesRead) {
        const tail = Buffer.from(slice.subarray(cursor));
        if (leftover !== null) {
          leftover = Buffer.concat([leftover, tail]);
        } else {
          leftover = tail;
          leftoverOffset = pos + cursor;
        }
      }
      pos += bytesRead;
    }

    // Handle a complete final JSONL line written without a trailing newline.
    if (leftover !== null && leftover.length > 0) {
      const rawText = leftover.toString("utf8");
      if (rawText.trim().length > 0) {
        try {
          const parsed = JSON.parse(rawText);
          const compact = compactTranscriptRecord(parsed, seq, leftoverOffset, leftover.length);
          if (compact) {
            stmts.insertRow.run(
              seq,
              leftoverOffset,
              leftover.length,
              compact.role,
              compact.ts,
              JSON.stringify(compact),
            );
            seq += 1;
          }
          indexedOffset = leftoverOffset + leftover.length;
        } catch {
          // Incomplete trailing line: keep indexedOffset before it until completed.
        }
      } else {
        indexedOffset = leftoverOffset + leftover.length;
      }
    }

    return { seq, indexedOffset };
  }

  function syncIndex(canonicalPath) {
    const stat = statFileOrThrow(canonicalPath);
    const entry = getDbEntry(canonicalPath);
    const { db, stmts, state } = entry;

    if (
      state.schemaVersion === SCHEMA_VERSION &&
      state.indexedOffset === stat.size &&
      state.fileSize === stat.size &&
      state.ino === stat.ino &&
      state.dev === stat.dev &&
      state.mtimeNs === stat.mtimeNs
    ) {
      return { entry, stat, reset: false };
    }

    let fd;
    try {
      fd = openSync(canonicalPath, "r");
    } catch (error) {
      if (error && error.code === "ENOENT") {
        throw new StoreHttpError(404, "transcript file not found");
      }
      throw new StoreHttpError(500, error?.message ?? "failed to open transcript");
    }

    try {
      const hadPriorIndex = state.schemaVersion !== "";
      let needsRebuild = !hadPriorIndex || state.schemaVersion !== SCHEMA_VERSION || stat.size < state.indexedOffset;
      let anchorBuf = null;

      if (!needsRebuild && state.indexedOffset > 0) {
        const checkLen = state.anchorLen > 0 ? Math.min(state.anchorLen, stat.size) : Math.min(ANCHOR_BYTES, stat.size);
        anchorBuf = readRangeSync(fd, 0, Math.min(ANCHOR_BYTES, stat.size));
        if (checkLen > 0) {
          const prefixHash = anchorDigest(anchorBuf.subarray(0, checkLen));
          if (prefixHash !== state.anchorHash) {
            needsRebuild = true;
          }
        }
      }

      if (!needsRebuild && stat.size === state.indexedOffset) {
        state.fileSize = stat.size;
        state.ino = stat.ino;
        state.dev = stat.dev;
        state.mtimeNs = stat.mtimeNs;
        return { entry, stat, reset: false };
      }

      const startOffset = needsRebuild ? 0 : state.indexedOffset;
      const startSeq = needsRebuild ? 0 : state.totalRows;

      db.exec("BEGIN IMMEDIATE");
      try {
        if (needsRebuild) {
          db.exec("DELETE FROM rows");
        }
        const { seq, indexedOffset } = indexRangeInTx(fd, stmts, startOffset, stat.size, startSeq);

        const nextAnchorLen = Math.min(ANCHOR_BYTES, indexedOffset);
        let nextAnchorHash = state.anchorHash;
        if (needsRebuild || state.anchorLen < nextAnchorLen) {
          if (nextAnchorLen === 0) {
            nextAnchorHash = "";
          } else {
            const buf =
              anchorBuf && anchorBuf.length >= nextAnchorLen
                ? anchorBuf.subarray(0, nextAnchorLen)
                : readRangeSync(fd, 0, nextAnchorLen);
            nextAnchorHash = anchorDigest(buf);
          }
        }

        state.schemaVersion = SCHEMA_VERSION;
        state.indexedOffset = indexedOffset;
        state.fileSize = stat.size;
        state.totalRows = seq;
        state.anchorLen = nextAnchorLen;
        state.anchorHash = nextAnchorHash;
        state.ino = stat.ino;
        state.dev = stat.dev;
        state.mtimeNs = stat.mtimeNs;
        persistMeta(stmts, canonicalPath, state);
        db.exec("COMMIT");
      } catch (error) {
        try {
          db.exec("ROLLBACK");
        } catch {
          // Ignore rollback error.
        }
        throw error;
      }

      return { entry, stat, reset: hadPriorIndex && needsRebuild };
    } finally {
      try {
        closeSync(fd);
      } catch {
        // Ignore close error.
      }
    }
  }

  function tailResult(canonicalPath, rawLimit) {
    const limit = clampLimit(rawLimit, 50);
    const { entry, stat } = syncIndex(canonicalPath);
    const totalRows = entry.state.totalRows;
    const rawRows = limit === 0 ? [] : entry.stmts.tailDesc.all(limit).reverse();
    const json =
      '{"path":' +
      JSON.stringify(canonicalPath) +
      ',"fileSize":' +
      stat.size +
      ',"totalRows":' +
      totalRows +
      ',"nextSeq":' +
      totalRows +
      ',"rows":[' +
      rawRows.map((row) => row.row_json).join(",") +
      "]}";
    return { json, fileSize: stat.size, totalRows, nextSeq: totalRows, rowCount: rawRows.length, reset: false };
  }

  function sinceResult(canonicalPath, rawAfter, rawLimit) {
    const limit = clampLimit(rawLimit, 200);
    const after = rawAfter == null ? -1 : Number(rawAfter);
    const { entry, stat, reset } = syncIndex(canonicalPath);
    const totalRows = entry.state.totalRows;
    let rawRows;
    if (limit === 0) {
      rawRows = [];
    } else if (reset) {
      rawRows = entry.stmts.allAsc.all(limit);
    } else {
      rawRows = entry.stmts.sinceAsc.all(after, limit);
    }
    const json =
      '{"path":' +
      JSON.stringify(canonicalPath) +
      ',"fileSize":' +
      stat.size +
      ',"totalRows":' +
      totalRows +
      ',"nextSeq":' +
      totalRows +
      ',"reset":' +
      (reset ? "true" : "false") +
      ',"rows":[' +
      rawRows.map((row) => row.row_json).join(",") +
      "]}";
    return { json, fileSize: stat.size, totalRows, nextSeq: totalRows, rowCount: rawRows.length, reset };
  }

  return {
    tailResult,
    sinceResult,

    tailJson(canonicalPath, rawLimit) {
      return tailResult(canonicalPath, rawLimit).json;
    },

    pageJson(canonicalPath, rawBefore, rawLimit) {
      const limit = clampLimit(rawLimit, 50);
      const entry = getDbEntry(canonicalPath);
      if (entry.state.schemaVersion !== SCHEMA_VERSION || (entry.state.totalRows === 0 && entry.state.indexedOffset === 0)) {
        syncIndex(canonicalPath);
      }
      const totalRows = entry.state.totalRows;
      const fileSize = entry.state.fileSize;
      const before = rawBefore == null ? totalRows : Math.max(0, Number(rawBefore));
      const rawRows = limit === 0 || before <= 0 ? [] : entry.stmts.pageDesc.all(before, limit).reverse();
      const hasMore = rawRows.length > 0 && rawRows[0].seq > 0;
      return (
        '{"path":' +
        JSON.stringify(canonicalPath) +
        ',"fileSize":' +
        fileSize +
        ',"totalRows":' +
        totalRows +
        ',"before":' +
        before +
        ',"hasMore":' +
        (hasMore ? "true" : "false") +
        ',"rows":[' +
        rawRows.map((row) => row.row_json).join(",") +
        "]}"
      );
    },

    sinceJson(canonicalPath, rawAfter, rawLimit) {
      return sinceResult(canonicalPath, rawAfter, rawLimit).json;
    },

    close() {
      for (const entry of openDbs.values()) {
        try {
          entry.db.close();
        } catch {
          // Ignore close errors during shutdown.
        }
      }
      openDbs.clear();
    },
  };
}
