import { randomBytes } from "node:crypto";
import type { PoolClient } from "pg";
import { query, withTransaction } from "../db.js";
import { hashToken } from "./passwords.js";
import { config } from "../config.js";
import {
  AgentError, TOOLS, UNDO_TTL_MS, allScopes, expandScopes, failure, grantsForScopes, toolsForScopes, toolByName,
  validateInput
} from "./agent-protocol.js";
import { isListTool, prepareListCall } from "./agent-lists.js";
import { tokenState } from "./agent-pairing.js";
import { revertWrite, toolHandlers } from "./agent-tools.js";
import { undoListWrite } from "./user-lists.js";
import { loadLibrary, lockLibrary, resolveInput, saveLibrary, snapshotApps, snapshotFreshness } from "./agent-library.js";

export { AgentError as AgentHttpError, TOOLS as AGENT_TOOLS };

type Input = Record<string, unknown>;
type Connection = { id: string; name: string; userId: string; scopes: string[] };
type Patch = { movies?: { id: string }[]; podcasts?: { id: string }[] };
type Output = { result?: Input; before?: Patch; after?: Patch; summary?: string } & Input;
const newId = () => randomBytes(8).toString("hex");
// Keep pre-existing and bootstrap grants limited to the original two apps.
const legacyScopes = allScopes({ apps: ["mov", "pod"] });

export const parseInvoke = (body: Input) => {
  const name = String(body.name || body.tool || "").trim();
  const raw = body.arguments ?? body.input ?? body.args ?? {};
  if (typeof raw !== "object" || Array.isArray(raw)) throw new AgentError("invalid_input", "Expected an arguments object.");
  return { name, args: raw as Input };
};

export const describeTools = (scopes = allScopes()) =>
  toolsForScopes(scopes).map(tool => ({
    ...tool, storage: !tool.app ? "connection" : snapshotApps.includes(tool.app) ? "snapshot" : "cloud"
  }));

const revokedFailure = (row: { name: string; revoked_at: Date; revoked_reason: string | null }) =>
  failure(row.revoked_reason === "replaced" ? "replaced" : "revoked", { name: row.name, at: row.revoked_at });

/**
 * The connection for a token hash, or why there is none.
 *
 * The person can approve between the connection read and the pairing read. An
 * approved pairing is committed together with its connection, so in that case
 * read the connection again instead of calling a token unknown in the instant
 * it becomes valid: the CLI discards a token the server says it does not know.
 */
async function findConnection(tokenHash: string) {
  const read = async () => (await query(
    `SELECT id, user_id, name, scopes, created_at, last_used_at, revoked_at, revoked_reason, expires_at
     FROM agent_connections WHERE token_hash = $1`, [tokenHash]
  )).rows[0];
  const row = await read();
  // An expired OAuth token reads as unknown, which tells the assistant to refresh it.
  if (row && !row.revoked_at && row.expires_at && row.expires_at <= new Date()) return { failure: failure("token_unknown") };
  if (row) return { row };
  const { approved, pending, failure: reason } = await tokenState(tokenHash);
  const committed = approved ? await read() : undefined;
  return committed ? { row: committed } : { pending, failure: reason };
}

const tokenHashOf = (token: string | null) => {
  const secret = token?.trim() ?? "";
  if (!secret) throw failure("token_missing");
  return hashToken(secret);
};

async function loadConnection(token: string | null): Promise<Connection> {
  const found = await findConnection(tokenHashOf(token));
  if (!("row" in found)) throw found.failure;
  const row = found.row;
  if (row.revoked_at) throw revokedFailure(row);
  return { id: row.id, userId: row.user_id, name: row.name, scopes: expandScopes(row.scopes) };
}

const touch = (id: string) =>
  query("UPDATE agent_connections SET last_used_at = NOW() WHERE id = $1 AND revoked_at IS NULL", [id]);

/** The scopes of a working token, without counting as use. */
export const scopesForToken = async (token: string) => (await loadConnection(token)).scopes;

export async function listToolsForToken(token: string | null) {
  const connection = await loadConnection(token);
  const tools = describeTools(connection.scopes);
  await touch(connection.id);
  return { ok: true, tools, names: tools.map(tool => tool.name) };
}

/**
 * Where a token stands, for `min-agent connect` and `min-agent status`:
 * approved with its access, still waiting for the person, or a plain failure.
 */
export async function statusForToken(token: string | null) {
  const found = await findConnection(tokenHashOf(token));
  if (!("row" in found)) {
    if (found.pending) return found.pending;
    throw found.failure;
  }
  const row = found.row;
  if (row.revoked_at) throw revokedFailure(row);
  // Counts as use, so the person sees the agent picked up its approval.
  await touch(row.id);
  const access = grantsForScopes(row.scopes);
  const snapshots = await snapshotFreshness({ query }, row.user_id, Object.keys(access));
  return {
    ok: true, status: "approved", name: row.name, access,
    connection: { id: row.id, name: row.name, scopes: row.scopes, createdAt: row.created_at, lastUsedAt: row.last_used_at },
    ...(Object.keys(snapshots).length ? { snapshots } : {})
  };
}

function changedIds(before: Patch, after: Patch) {
  return [...new Set([before, after].flatMap(patch =>
    (patch.movies ?? patch.podcasts ?? []).map(row => row.id)))];
}

async function undo(db: PoolClient, connection: Connection, input: Input) {
  const { rows } = await db.query(
    `SELECT * FROM agent_undo WHERE connection_id = $1 AND ($2::text IS NULL OR id = $2)
       AND undone_at IS NULL AND expires_at > NOW() ORDER BY created_at DESC LIMIT 1 FOR UPDATE`,
    [connection.id, input.undoId ?? null]
  );
  const record = rows[0];
  if (!record) throw new AgentError("not_found", "No unexpired undoable write found.", 404);
  if (!connection.scopes.includes(`${record.app}.write`)) {
    throw failure("wrong_app", {
      name: connection.name, tool: { kind: "write", app: record.app, name: "undo" }, scopes: connection.scopes
    });
  }
  if (isListTool(record.tool)) {
    await undoListWrite(db, connection.userId, record);
  } else {
    const library = await loadLibrary(db, connection.userId, record.app, true);
    revertWrite(library, record);
    await saveLibrary(db, connection.userId, record.app, library, changedIds(record.before, record.after));
  }
  await db.query("UPDATE agent_undo SET undone_at = NOW() WHERE id = $1", [record.id]);
  return { undone: { id: record.id, tool: record.tool, app: record.app, summary: record.summary } };
}

async function recordUndo(
  db: PoolClient, connection: Connection, tool: string, app: string, change: { before: object; after: object; summary?: string }
) {
  const undoId = newId();
  await db.query(
    `INSERT INTO agent_undo (id, connection_id, tool, app, before, after, summary, expires_at)
     VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`,
    [undoId, connection.id, tool, app, change.before, change.after, change.summary, new Date(Date.now() + UNDO_TTL_MS)]
  );
  return undoId;
}

function authorize(connection: Connection, name: string, input: Input) {
  const tool = toolByName(name);
  if (!tool) throw new AgentError("unknown_tool", `Unknown tool "${name}".`, 404);
  const allowed = toolsForScopes(connection.scopes);
  if (!allowed.includes(tool)) throw failure("wrong_app", { name: connection.name, tool, scopes: connection.scopes });
  validateInput(tool, input);
  return { tool, allowed };
}

type ListCall = Awaited<ReturnType<typeof prepareListCall>>;

async function dispatch(
  db: PoolClient, connection: Connection, name: string, input: Input, listCall?: ListCall
): Promise<Input> {
  const { tool, allowed } = authorize(connection, name, input);
  if (name === "whoami") {
    const copies = snapshotApps.filter(app => connection.scopes.includes(`${app}.read`));
    return {
      connection, scopes: connection.scopes, tools: allowed.map(item => item.name), snapshotApps: copies,
      snapshots: await snapshotFreshness(db, connection.userId, copies)
    };
  }
  if (name === "list_capabilities") return { tools: describeTools(connection.scopes) };
  if (name === "list_undo_history") {
    const rows = await db.query(
      `SELECT id, tool, app, summary, created_at, expires_at, undone_at
       FROM agent_undo WHERE connection_id = $1 ORDER BY created_at DESC LIMIT $2`,
      [connection.id, input.limit ?? 20]
    );
    return { undo: rows.rows };
  }
  if (name === "list_audit_log") {
    const rows = await db.query(
      `SELECT id, tool, app, input, ok, error, undo_id, created_at
       FROM agent_audit WHERE connection_id = $1 AND ($2::text IS NULL OR app = $2)
       ORDER BY created_at DESC LIMIT $3`, [connection.id, input.app ?? null, input.limit ?? 25]
    );
    return { audit: rows.rows };
  }

  const writing = tool.kind === "write";
  if (writing) await lockLibrary(db, connection.userId);
  if (name === "undo") return undo(db, connection, input);
  const app = tool.app;
  if (listCall) {
    const { result, change } = await listCall(db);
    if (!change) return { ...result, storage: "cloud" };
    return { ...result, storage: "cloud", summary: change.summary, undoId: await recordUndo(db, connection, name, app, change) };
  }
  const library = await loadLibrary(db, connection.userId, app, writing);
  const movieCount = library.movies.length;
  const args = await resolveInput(db, library, name, input);
  const catalogMatch = library.movies.length > movieCount;
  const handler = toolHandlers[name as keyof typeof toolHandlers] as (library: object, args: Input) => Output;
  const output = handler(library, args);
  const result = output.result ?? output;
  const storage = snapshotApps.includes(app) ? "snapshot" : "cloud";
  if (!writing) {
    if (storage === "cloud") return { ...result, storage };
    return { ...result, storage, snapshot: (await snapshotFreshness(db, connection.userId, [app]))[app] };
  }

  const before = catalogMatch ? { movies: [] } : output.before!;
  const after = output.after!;
  await saveLibrary(db, connection.userId, app, library, changedIds(before, after));
  const undoId = await recordUndo(db, connection, name, app, { before, after, summary: output.summary });
  return { ...result, storage, ...(name === "record_podcast_listen" ? { recorded: true } : {}), summary: output.summary, undoId };
}

export async function invokeForToken(token: string | null, name: string, args: Input) {
  const connection = await loadConnection(token);
  if (!name) throw new AgentError("invalid_input", "Provide an action name.");
  const audit = `INSERT INTO agent_audit (id, connection_id, connection_name, tool, app, input, ok, error, undo_id)
                 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)`;
  const details = [newId(), connection.id, connection.name, name, toolByName(name)?.app ?? null];
  try {
    let listCall: ListCall | undefined;
    if (isListTool(name)) {
      authorize(connection, name, args);
      listCall = await prepareListCall(connection, name, args);
    }
    return await withTransaction(async db => {
      const result = await dispatch(db, connection, name, args, listCall);
      const active = await db.query(
        "UPDATE agent_connections SET last_used_at = NOW() WHERE id = $1 AND revoked_at IS NULL", [connection.id]
      );
      if (!active.rowCount) throw failure("revoked", { name: connection.name, at: new Date() });
      // Record which fields were used, not private notes, playback payloads or credentials.
      await db.query(audit, [...details, { fields: Object.keys(args) }, true, null, result.undoId ?? null]);
      return { ok: true, ...result };
    });
  } catch (error) {
    const code = error instanceof AgentError ? error.code : "error";
    await query(audit, [...details, {}, false, code, null]).catch(() => undefined);
    throw error;
  }
}

export async function createAgentConnection(input: { userId: string; name?: string; apps?: string[]; write?: boolean }) {
  const token = `minagt_${randomBytes(32).toString("base64url")}`;
  const id = newId();
  const name = input.name?.trim() || "VM agent";
  const scopes = allScopes({ apps: input.apps === undefined ? ["mov", "pod"] : input.apps, write: input.write });
  await query(
    `INSERT INTO agent_connections (id, user_id, name, token_hash, scopes) VALUES ($1,$2,$3,$4,$5)`,
    [id, input.userId, name, hashToken(token), scopes]
  );
  return {
    token, connection: { id, name, userId: input.userId, scopes },
    warning: "Copy this token now. It is stored as a hash and cannot be shown again."
  };
}

export const ensureBootstrapAgent = async () => {
  const token = config.agentToken.trim();
  if (!token) return;
  const hashed = hashToken(token);
  const existing = await query(`SELECT id FROM agent_connections WHERE token_hash = $1`, [hashed]);
  if (existing.rowCount) return;
  const email = config.agentUserEmail.trim().toLowerCase();
  const user = email
    ? await query(`SELECT id FROM users WHERE lower(email) = $1`, [email])
    : await query(`SELECT id FROM users WHERE is_admin = TRUE ORDER BY created_at ASC LIMIT 1`);
  const userId = user.rows[0]?.id;
  if (!userId) return;
  await query(
    `INSERT INTO agent_connections (id, user_id, name, token_hash, scopes)
     VALUES ($1, $2, $3, $4, $5)
     ON CONFLICT (token_hash) DO NOTHING`,
    [newId(), userId, "Bootstrap VM agent", hashed, legacyScopes]
  );
};
