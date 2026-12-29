import { createHash, randomBytes, randomInt } from "node:crypto";
import type { PoolClient } from "pg";
import { query, withTransaction } from "../db.js";
import {
  AgentError, allScopes, expandScopes, failure, grantsForScopes, scopesForGrants
} from "./agent-protocol.js";

type Row = Record<string, any>;

// No 0/O, 1/I/L or U, so a code survives being read aloud or typed from a photo.
const CODE_ALPHABET = "23456789ABCDEFGHJKMNPQRSTVWXYZ";
const CODE_LENGTH = 8;
export const CODE_TTL_MS = 10 * 60 * 1000;
// Once an agent has claimed a code, the person always gets this long to decide.
const APPROVAL_GRACE = "5 minutes";
export const POLL_AFTER_MS = 2000;

const newId = () => randomBytes(8).toString("hex");
const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");

export const normalizeCode = (code: unknown) =>
  String(code ?? "").toUpperCase().replace(/[^0-9A-Z]/g, "");
const hashCode = (code: unknown) => sha256(`min-agent-code:${normalizeCode(code)}`);
const formatCode = (code: string) => `${code.slice(0, 4)}-${code.slice(4)}`;

/** Four digits the person compares between the app and the agent's output. */
export const checkNumberFor = (tokenHash: string) =>
  String(parseInt(sha256(`min-agent-check:${tokenHash}`).slice(0, 8), 16) % 10000).padStart(4, "0");

const agentName = (value: unknown) =>
  (typeof value === "string" ? value : "").replace(/[\u0000-\u001f\u007f]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80)
  || "Agent";

const isLive = (row: Row) => row.status === "waiting" || row.status === "claimed";
const isExpired = (row: Row) => isLive(row) && new Date(row.expires_at).getTime() <= Date.now();

const connectionView = (row: Row) => ({
  id: row.id, name: row.name, scopes: row.scopes, access: grantsForScopes(row.scopes),
  created_at: row.created_at, last_used_at: row.last_used_at
});

const lockUser = (db: PoolClient, userId: string) =>
  db.query("SELECT id FROM users WHERE id = $1 FOR UPDATE", [userId]);

/** What the signed-in person sees while pairing. */
async function personView(db: PoolClient, row: Row) {
  const status = isExpired(row) ? "expired" : row.status;
  const view: Row = { id: row.id, status, expiresAt: row.expires_at, agent: null, replaces: null, connection: null };
  if (!row.token_hash) return view;
  view.agent = {
    name: row.agent_name, checkNumber: row.check_number, requested: grantsForScopes(row.requested_scopes)
  };
  if (status === "claimed") {
    const existing = await db.query(
      `SELECT id, name, scopes, created_at, last_used_at FROM agent_connections
       WHERE user_id = $1 AND lower(name) = lower($2) AND revoked_at IS NULL
       ORDER BY created_at DESC LIMIT 1`, [row.user_id, row.agent_name]
    );
    if (existing.rows[0]) view.replaces = connectionView(existing.rows[0]);
  }
  if (status === "approved" && row.connection_id) {
    const connection = await db.query(
      "SELECT id, name, scopes, created_at, last_used_at FROM agent_connections WHERE id = $1", [row.connection_id]
    );
    if (connection.rows[0]) view.connection = connectionView(connection.rows[0]);
  }
  return view;
}

/** Start a pairing. One live code per account: starting again cancels the last one. */
export async function startPairing(userId: string) {
  return withTransaction(async db => {
    await lockUser(db, userId);
    await db.query("DELETE FROM agent_pairings WHERE expires_at < NOW() - INTERVAL '1 day'");
    await db.query(
      `UPDATE agent_pairings SET status = 'cancelled', resolved_at = NOW()
       WHERE user_id = $1 AND status IN ('waiting', 'claimed')`, [userId]
    );
    for (let attempt = 0; attempt < 5; attempt += 1) {
      const code = Array.from({ length: CODE_LENGTH }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join("");
      const inserted = await db.query(
        `INSERT INTO agent_pairings (id, user_id, code_hash, expires_at) VALUES ($1, $2, $3, $4)
         ON CONFLICT (code_hash) DO NOTHING RETURNING *`,
        [newId(), userId, hashCode(code), new Date(Date.now() + CODE_TTL_MS)]
      );
      if (inserted.rows[0]) return { ...(await personView(db, inserted.rows[0])), code: formatCode(code) };
    }
    throw new AgentError("error", "Couldn't create a code. Try again.", 500);
  });
}

async function ownedPairing(db: PoolClient, userId: string, id: string) {
  const { rows } = await db.query(
    "SELECT * FROM agent_pairings WHERE id = $1 AND user_id = $2 FOR UPDATE", [id, userId]
  );
  if (!rows[0]) throw new AgentError("not_found", "That connection request wasn't found. Start again to get a new code.", 404);
  return rows[0];
}

export async function pairingStatus(userId: string, id: string) {
  return withTransaction(async db => personView(db, await ownedPairing(db, userId, id)));
}

/** Deny a claimed request, or cancel a code nobody has used yet. Safe to repeat. */
export async function endPairing(userId: string, id: string) {
  return withTransaction(async db => {
    const row = await ownedPairing(db, userId, id);
    if (!isLive(row)) return personView(db, row);
    const updated = await db.query(
      "UPDATE agent_pairings SET status = $2, resolved_at = NOW() WHERE id = $1 RETURNING *",
      [id, row.status === "claimed" ? "denied" : "cancelled"]
    );
    return personView(db, updated.rows[0]);
  });
}

/**
 * Approve a claimed request. Replaces an active connection with the same name
 * and activates the agent's token hash in one transaction. Safe to repeat.
 */
export async function approvePairing(userId: string, id: string, grants?: unknown) {
  return withTransaction(async db => {
    await lockUser(db, userId);
    const row = await ownedPairing(db, userId, id);
    if (row.status === "approved") return { ...(await personView(db, row)), replaced: 0 };
    if (row.status === "waiting" && !isExpired(row)) {
      throw new AgentError("not_claimed", "No agent has used this code yet.", 409);
    }
    if (row.status === "denied" || row.status === "cancelled") {
      throw new AgentError("conflict", "This request was already declined. Start again to get a new code.", 409);
    }
    if (isExpired(row)) {
      throw new AgentError("code_expired", "This request expired. Start again to get a new code.", 410, { reason: "code_expired" });
    }
    const requested = new Set(expandScopes(row.requested_scopes));
    const scopes = grants === undefined ? row.requested_scopes : scopesForGrants(grants);
    const extra = expandScopes(scopes).filter((scope: string) => !requested.has(scope));
    if (extra.length) {
      throw new AgentError("forbidden", `${row.agent_name} didn't ask for ${extra.join(", ")}.`, 403, { reason: "not_requested" });
    }
    const replaced = await db.query(
      `UPDATE agent_connections SET revoked_at = NOW(), revoked_reason = 'replaced'
       WHERE user_id = $1 AND lower(name) = lower($2) AND revoked_at IS NULL`, [userId, row.agent_name]
    );
    const connectionId = newId();
    await db.query(
      "INSERT INTO agent_connections (id, user_id, name, token_hash, scopes) VALUES ($1, $2, $3, $4, $5)",
      [connectionId, userId, row.agent_name, row.token_hash, scopes]
    );
    const updated = await db.query(
      `UPDATE agent_pairings SET status = 'approved', connection_id = $2, resolved_at = NOW()
       WHERE id = $1 RETURNING *`, [id, connectionId]
    );
    return { ...(await personView(db, updated.rows[0])), replaced: replaced.rowCount ?? 0 };
  });
}

const pendingView = (row: Row) => ({
  ok: true, status: "pending", name: row.agent_name, checkNumber: row.check_number,
  message: failure("pending_approval", { name: row.agent_name, checkNumber: row.check_number }).message,
  requested: grantsForScopes(row.requested_scopes), expiresAt: row.expires_at, pollAfterMs: POLL_AFTER_MS
});

/**
 * An agent claims a code with the hash of a token it generated. Repeating the
 * same claim returns the same answer; a different token gets "already used".
 */
export async function claimPairing(input: { code?: unknown; name?: unknown; tokenHash?: unknown; apps?: unknown; write?: unknown }) {
  const tokenHash = String(input.tokenHash ?? "").toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(tokenHash)) {
    throw new AgentError("invalid_input", "Send tokenHash, the SHA-256 of a token the agent generated.");
  }
  if (normalizeCode(input.code).length !== CODE_LENGTH) throw failure("code_invalid");
  const requested = allScopes({
    apps: input.apps === undefined ? undefined : input.apps as string[],
    write: input.write === undefined ? true : input.write as boolean
  });
  return withTransaction(async db => {
    const { rows } = await db.query("SELECT * FROM agent_pairings WHERE code_hash = $1 FOR UPDATE", [hashCode(input.code)]);
    const row = rows[0];
    if (!row) throw failure("code_invalid");
    if (row.status === "cancelled") throw failure("code_cancelled");
    if (row.token_hash && row.token_hash !== tokenHash) throw failure("code_used");
    if (row.status === "denied") throw failure("declined", { name: row.agent_name });
    if (row.status === "approved") return { ...pendingView(row), status: "approved" };
    if (isExpired(row)) throw failure("code_expired");
    if (row.status === "claimed") return pendingView(row);
    const taken = await db.query("SELECT 1 FROM agent_connections WHERE token_hash = $1", [tokenHash]);
    if (taken.rowCount) throw new AgentError("invalid_input", "That token is already in use. Generate a new one.");
    const claimed = await db.query(
      `UPDATE agent_pairings SET status = 'claimed', agent_name = $2, token_hash = $3, requested_scopes = $4,
         check_number = $5, claimed_at = NOW(), expires_at = GREATEST(expires_at, NOW() + INTERVAL '${APPROVAL_GRACE}')
       WHERE id = $1 RETURNING *`,
      [row.id, agentName(input.name), tokenHash, requested, checkNumberFor(tokenHash)]
    );
    return pendingView(claimed.rows[0]);
  });
}

/**
 * Where a token with no connection stands. `approved` means the person has
 * approved it, so its connection exists now even if a read just before this
 * one missed it. Otherwise `pending` is set while the person has not decided,
 * and `failure` says in plain words why the token opens nothing.
 */
export async function tokenState(tokenHash: string) {
  const { rows } = await query(
    "SELECT * FROM agent_pairings WHERE token_hash = $1 ORDER BY created_at DESC LIMIT 1", [tokenHash]
  );
  const row = rows[0];
  const approved = row?.status === "approved";
  const pending = row?.status === "claimed" && !isExpired(row) ? pendingView(row) : null;
  if (row?.status === "claimed") {
    const reason = pending ? "pending_approval" : "approval_expired";
    return { approved, pending, failure: failure(reason, { name: row.agent_name, checkNumber: row.check_number }) };
  }
  if (row?.status === "denied") return { approved, pending, failure: failure("declined", { name: row.agent_name }) };
  if (row?.status === "cancelled") return { approved, pending, failure: failure("code_cancelled") };
  const session = await query("SELECT 1 FROM sessions WHERE token_hash = $1", [tokenHash]);
  return { approved, pending, failure: failure(session.rowCount ? "session_token" : "token_unknown") };
}
