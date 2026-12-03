import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";

export class UnreadHttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function parseTimestampMs(raw, fallback) {
  if (raw === undefined || raw === null || raw === "") return fallback;
  if (typeof raw === "number" && Number.isFinite(raw) && raw >= 0) return Math.trunc(raw);
  if (typeof raw === "string") {
    if (/^\d+$/.test(raw.trim())) return Number(raw.trim());
    const parsed = Date.parse(raw);
    if (Number.isFinite(parsed) && parsed >= 0) return parsed;
  }
  throw new UnreadHttpError(400, "at must be a valid timestamp");
}

function formatWatermarkRow(row) {
  return {
    agentId: row.agent_id,
    unread: row.unread !== 0,
    status: row.status ?? null,
    readAt: row.read_at,
    updatedAt: row.updated_at,
    seq: row.seq,
  };
}

/**
 * Host-authoritative unread/read watermarks persisted in SQLite WAL
 * (`unread_watermarks` + `unread_meta`) so iPhone, iPad, and Mac stay in sync.
 */
export function createUnreadStore({ cacheDir, now = Date.now, onDelta = () => {} } = {}) {
  mkdirSync(cacheDir, { recursive: true });
  const dbPath = join(cacheDir, "unread-watermarks.sqlite");
  const db = new DatabaseSync(dbPath);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = NORMAL;
    PRAGMA temp_store = MEMORY;
    CREATE TABLE IF NOT EXISTS unread_watermarks (
      agent_id TEXT PRIMARY KEY,
      unread INTEGER NOT NULL DEFAULT 0,
      status TEXT,
      read_at INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL DEFAULT 0,
      seq INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS unread_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
  `);

  const stmts = {
    getMeta: db.prepare("SELECT value FROM unread_meta WHERE key = ?"),
    setMeta: db.prepare(
      "INSERT INTO unread_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
    ),
    getRow: db.prepare(
      "SELECT agent_id, unread, status, read_at, updated_at, seq FROM unread_watermarks WHERE agent_id = ?",
    ),
    allRows: db.prepare(
      "SELECT agent_id, unread, status, read_at, updated_at, seq FROM unread_watermarks ORDER BY agent_id ASC",
    ),
    upsertRow: db.prepare(`
      INSERT INTO unread_watermarks (agent_id, unread, status, read_at, updated_at, seq)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(agent_id) DO UPDATE SET
        unread = excluded.unread,
        status = excluded.status,
        read_at = excluded.read_at,
        updated_at = excluded.updated_at,
        seq = excluded.seq
    `),
  };

  function getMetaInt(key, fallback = 0) {
    const row = stmts.getMeta.get(key);
    if (!row) return fallback;
    const n = Number(row.value);
    return Number.isFinite(n) ? n : fallback;
  }

  let revision = getMetaInt("revision", 0);
  let markAllReadAt = getMetaInt("mark_all_read_at", 0);

  function snapshot(agentId = null) {
    if (typeof agentId === "string" && agentId.length > 0) {
      const row = stmts.getRow.get(agentId);
      return {
        revision,
        markAllReadAt,
        watermarks: row ? { [row.agent_id]: formatWatermarkRow(row) } : {},
      };
    }
    const watermarks = Object.create(null);
    for (const row of stmts.allRows.all()) {
      watermarks[row.agent_id] = formatWatermarkRow(row);
    }
    return { revision, markAllReadAt, watermarks };
  }

  function applyMutation(input) {
    if (!input || typeof input !== "object") {
      throw new UnreadHttpError(400, "request body must be a JSON object");
    }

    const unreadFlag =
      typeof input.unread === "boolean"
        ? input.unread
        : typeof input.isUnread === "boolean"
          ? input.isUnread
          : null;
    const op =
      input.op ??
      (unreadFlag === true ? "markUnread" : unreadFlag === false ? "markRead" : null);
    if (op !== "markRead" && op !== "markUnread" && op !== "markAllRead") {
      throw new UnreadHttpError(400, "op must be markRead, markUnread, or markAllRead");
    }

    const at = parseTimestampMs(input.at, now());
    const status = typeof input.status === "string" && input.status.length > 0 ? input.status : null;

    if (op === "markAllRead") {
      db.exec("BEGIN IMMEDIATE");
      const changed = [];
      try {
        const nextMarkAllAt = Math.max(markAllReadAt, at);
        const rows = stmts.allRows.all();
        revision += 1;
        markAllReadAt = nextMarkAllAt;
        stmts.setMeta.run("revision", String(revision));
        stmts.setMeta.run("mark_all_read_at", String(markAllReadAt));

        for (const row of rows) {
          if (row.unread === 0 && row.read_at >= nextMarkAllAt) continue;
          const nextReadAt = Math.max(row.read_at, nextMarkAllAt);
          const nextUpdatedAt = Math.max(row.updated_at, nextMarkAllAt);
          stmts.upsertRow.run(row.agent_id, 0, row.status, nextReadAt, nextUpdatedAt, revision);
          changed.push({
            agentId: row.agent_id,
            unread: false,
            status: row.status ?? null,
            readAt: nextReadAt,
            updatedAt: nextUpdatedAt,
            seq: revision,
          });
        }
        db.exec("COMMIT");
      } catch (error) {
        try {
          db.exec("ROLLBACK");
        } catch {
          // Ignore rollback error.
        }
        throw error;
      }

      const delta = { op, revision, markAllReadAt, changed };
      onDelta(delta);
      return { ...snapshot(), delta };
    }

    const agentId = typeof input.agentId === "string" ? input.agentId.trim() : "";
    if (!agentId) {
      throw new UnreadHttpError(400, "agentId is required");
    }

    db.exec("BEGIN IMMEDIATE");
    let entry;
    let didChange = false;
    try {
      const existing = stmts.getRow.get(agentId);
      const nextUnread = op === "markUnread" ? 1 : 0;
      const nextStatus = status ?? existing?.status ?? null;

      if (existing && input.at !== undefined && at < existing.updated_at) {
        // Stale timestamp loses to newer host watermark; return authoritative entry.
        entry = formatWatermarkRow(existing);
      } else {
        revision += 1;
        const nextReadAt = op === "markRead" ? Math.max(existing?.read_at ?? 0, at) : existing?.read_at ?? 0;
        const nextUpdatedAt = Math.max(existing?.updated_at ?? 0, at);
        stmts.upsertRow.run(agentId, nextUnread, nextStatus, nextReadAt, nextUpdatedAt, revision);
        stmts.setMeta.run("revision", String(revision));
        entry = {
          agentId,
          unread: nextUnread !== 0,
          status: nextStatus,
          readAt: nextReadAt,
          updatedAt: nextUpdatedAt,
          seq: revision,
        };
        didChange = true;
      }
      db.exec("COMMIT");
    } catch (error) {
      try {
        db.exec("ROLLBACK");
      } catch {
        // Ignore rollback error.
      }
      throw error;
    }

    const delta = { op, revision, markAllReadAt, changed: didChange ? [entry] : [] };
    if (didChange) onDelta(delta);
    return {
      revision,
      markAllReadAt,
      entry,
      watermarks: { [agentId]: entry },
      delta,
    };
  }

  function close() {
    try {
      db.close();
    } catch {
      // Ignore close errors.
    }
  }

  return {
    getState: snapshot,
    applyMutation,
    close,
  };
}
