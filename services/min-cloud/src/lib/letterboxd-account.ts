import { createHmac } from "node:crypto";
import type { PoolClient } from "pg";
import { query, withTransaction } from "../db.js";
import {
  type PartnerConfig, PartnerError, authorize, check, decryptTokens, effective, encryptTokens, grant,
  hash, partnerCall, partnerConfig, revoke, tokenGrant
} from "./letterboxd.js";
import { type Context, readPartner, who } from "./letterboxd-read.js";
import { type Write, allowWrite, prepare, receipt, writeId } from "./letterboxd-write.js";

type Link = {
  user_id: string; link_id: string; member_id: string; username: string; paused: boolean;
  capabilities: string[]; two_way: string[]; token_box: string; expires_at: Date;
  needs_reconnect: boolean; refresh_after: Date; last_sync_at: Date | null;
};

// Serialize token rotation, account changes and writes across server replicas.
// Commit state consumption, refreshes and delivery outcomes even on partner errors.
async function locked<T>(user: string, run: (db: PoolClient, link?: Link) => Promise<T>) {
  const outcome = await withTransaction(async db => {
    await db.query("SET LOCAL lock_timeout = '5s'");
    await db.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 51))", [user]);
    const { rows: [link] } = await db.query<Link>("SELECT * FROM letterboxd_links WHERE user_id=$1", [user]);
    try {
      return { result: await run(db, link) };
    } catch (error) {
      if (!(error instanceof PartnerError)) throw error;
      if (link && error.message === "needs_reconnect") {
        await db.query("UPDATE letterboxd_links SET needs_reconnect=true WHERE user_id=$1", [user]);
      }
      return { error };
    }
  });
  if (outcome.error) throw outcome.error;
  return outcome.result;
}

function available(config: PartnerConfig | null, link?: Link) {
  if (!config) return [];
  return effective(config.grants.filter(c => !link || link.capabilities.includes(c)));
}

export async function status(user: string, config: PartnerConfig | null) {
  const { rows: [row] } = await query(
    `SELECT member_id, username, paused, last_sync_at, expires_at, needs_reconnect, capabilities, two_way,
       (SELECT count(*)::int FROM letterboxd_operations o WHERE o.link_id=l.link_id AND state='uncertain') AS pending
     FROM letterboxd_links l WHERE user_id=$1`, [user]);
  const capabilities = available(config, row);
  return {
    enabled: !!config, connected: !!row, paused: row?.paused ?? false,
    memberId: row?.member_id ?? null, username: row?.username ?? null,
    lastSyncAt: row?.last_sync_at ?? null, pendingChanges: row?.pending ?? 0,
    needsReconnect: !!row && (row.needs_reconnect || row.expires_at.getTime() <= Date.now()),
    capabilities, twoWay: capabilities.includes("twoWay")
      ? (row?.two_way ?? []).filter((action: string) => capabilities.includes(`write:${action}`)) : []
  };
}

export function startLink(user: string, config: PartnerConfig, consent: Parameters<typeof authorize>[1]) {
  return locked(user, async (db, link) => {
    check(!link, 409, "already_connected");
    const { capabilities, response } = authorize(config, consent);
    await db.query(
      `INSERT INTO letterboxd_authorizations (user_id, state_hash, capabilities, expires_at)
       VALUES ($1,$2,$3,now()+interval '10 minutes')
       ON CONFLICT (user_id) DO UPDATE SET state_hash=excluded.state_hash,
         capabilities=excluded.capabilities, expires_at=excluded.expires_at`,
      [user, hash(response.state), capabilities]);
    return response;
  });
}

export async function exchange(user: string, config: PartnerConfig, state: string, code: string) {
  await locked(user, async (db, link) => {
    check(!link, 409, "already_connected");
    const { rows: [attempt] } = await db.query(
      `DELETE FROM letterboxd_authorizations WHERE user_id=$1 AND state_hash=$2 AND expires_at>now()
       RETURNING capabilities`, [user, hash(state)]);
    check(attempt, 400, "invalid_state");
    const allowed = available(config, attempt);
    const result = await tokenGrant(config, allowed, { code });
    try {
      const { member } = await who(partnerCall(result.tokens.access));
      const box = encryptTokens(config.key, `${user}:${member.id}`, result.tokens);
      const linked = await db.query(
        `INSERT INTO letterboxd_links (user_id, member_id, username, token_box, expires_at, capabilities)
         VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING`,
        [user, member.id, member.username, box, result.expiresAt, result.capabilities]);
      check(linked.rowCount, 409, "member_already_linked");
    } catch (error) {
      await revoke(config, result.tokens);
      throw error;
    }
  });
  return status(user, config);
}

export async function disconnect(user: string, config: PartnerConfig | null) {
  const old = await locked(user, async (db, link) => {
    await db.query("DELETE FROM letterboxd_authorizations WHERE user_id=$1", [user]);
    await db.query("DELETE FROM letterboxd_links WHERE user_id=$1", [user]);
    return link;
  });
  let revoked = !old;
  if (old && config) {
    try {
      revoked = await revoke(config, decryptTokens(config.key, `${user}:${old.member_id}`, old.token_box));
    } catch { revoked = false; }
  }
  return { ...await status(user, config), revoked };
}

export async function settings(user: string, config: PartnerConfig | null, input: { paused: boolean } | { twoWay: string[] }) {
  await locked(user, async (db, link) => {
    check(link, 409, "not_connected");
    if ("paused" in input) {
      await db.query("UPDATE letterboxd_links SET paused=$2 WHERE user_id=$1", [user, input.paused]);
    } else {
      const caps = available(config, link);
      if (input.twoWay.length) grant(caps, "twoWay");
      for (const action of input.twoWay) grant(caps, `write:${action}`);
      await db.query("UPDATE letterboxd_links SET two_way=$2 WHERE user_id=$1", [user, [...new Set(input.twoWay)]]);
    }
  });
  return status(user, config);
}

function active(link?: Link): asserts link is Link {
  check(link, 409, "not_connected");
  check(!link.paused, 409, "paused");
  check(!link.needs_reconnect && link.expires_at.getTime() > Date.now(), 409, "needs_reconnect");
}

async function context(db: PoolClient, config: PartnerConfig, link: Link, windowMs = 60_000): Promise<Context> {
  const owner = `${link.user_id}:${link.member_id}`;
  let tokens = decryptTokens(config.key, owner, link.token_box);
  let capabilities = available(config, link);
  if (tokens.refresh && capabilities.includes("refresh") && link.expires_at.getTime() - Date.now() <= windowMs) {
    check(link.refresh_after.getTime() <= Date.now(), 503, "refresh_backoff");
    try {
      const refreshed = await tokenGrant(config, capabilities, { refresh: tokens.refresh });
      tokens = refreshed.tokens;
      capabilities = refreshed.capabilities;
      await db.query(
        `UPDATE letterboxd_links SET token_box=$2, expires_at=$3, capabilities=$4,
          refresh_failures=0, refresh_after=now() WHERE user_id=$1`,
        [link.user_id, encryptTokens(config.key, owner, tokens), refreshed.expiresAt, capabilities]);
    } catch (error) {
      if (!(error instanceof PartnerError)) throw error;
      check(error.status === 503, 409, "needs_reconnect");
      await db.query(
        `UPDATE letterboxd_links SET refresh_failures=refresh_failures+1,
         refresh_after=now()+interval '30 seconds' * power(2,least(refresh_failures,6)) WHERE user_id=$1`,
        [link.user_id]);
      throw error;
    }
  }
  return { call: partnerCall(tokens.access), linkId: link.link_id, memberId: link.member_id, capabilities };
}

export function read(user: string, config: PartnerConfig, input: Parameters<typeof readPartner>[1]) {
  return locked(user, async (db, link) => {
    active(link);
    grant(available(config, link), input.resource);
    const page = await readPartner(await context(db, config, link), input);
    await db.query("UPDATE letterboxd_links SET last_sync_at=now() WHERE user_id=$1", [user]);
    return page;
  });
}

// A member may clear the pending indicator after checking Letterboxd. Keep
// the reservation so replaying the same operation still cannot send it again.
export async function acknowledge(user: string, config: PartnerConfig | null, operationId: string) {
  await locked(user, async (db, link) => {
    check(link, 409, "not_connected");
    const result = await db.query(
      `UPDATE letterboxd_operations SET state='reviewed'
       WHERE link_id=$1 AND operation_id=$2 AND state IN ('uncertain','reviewed')`, [link.link_id, operationId]);
    check(result.rowCount, 409, "not_pending");
  });
  return status(user, config);
}

export async function write(user: string, config: PartnerConfig, input: Write) {
  const reserved = await locked(user, async (db, link) => {
    active(link);
    allowWrite(available(config, link), link.two_way, input);
    const fingerprint = createHmac("sha256", config.key).update(JSON.stringify(input)).digest("hex");
    const prior = await db.query(
      "SELECT * FROM letterboxd_operations WHERE link_id=$1 AND operation_id=$2", [link.link_id, input.operationId]);
    const previous = prior.rows[0];
    if (previous) {
      check(previous.fingerprint === fingerprint, 409, "operation_mismatch");
      check(previous.state === "applied", 409, previous.state === "rejected" ? "partner_rejected" : "uncertain");
      return { previous: receipt(input, previous.remote_id) };
    }
    await db.query(
      `INSERT INTO letterboxd_operations (link_id, operation_id, fingerprint, action, origin, base_version)
       VALUES ($1,$2,$3,$4,$5,$6)`,
      [link.link_id, input.operationId, fingerprint, input.action, "origin" in input ? input.origin : "manual", input.baseVersion]);
    return { linkId: link.link_id };
  });
  if (reserved.previous) return reserved.previous;

  // The reservation must survive a crash, a lost response or a failed COMMIT.
  return locked(user, async (db, link) => {
    const keys = [reserved.linkId, input.operationId];
    const pending = await db.query(
      `SELECT 1 FROM letterboxd_operations WHERE link_id=$1 AND operation_id=$2 AND state='uncertain'`, keys);
    check(pending.rowCount && link?.link_id === reserved.linkId, 409, "not_pending");
    let sent = false;
    try {
      active(link);
      const ctx = await context(db, config, link);
      allowWrite(ctx.capabilities, link.two_way, input);
      const plan = await prepare(ctx, input);
      sent = true;
      const id = writeId(input, plan, await ctx.call(plan.path, plan));
      await db.query(
        `UPDATE letterboxd_operations SET state='applied', remote_id=$3 WHERE link_id=$1 AND operation_id=$2`,
        [...keys, id]);
      return receipt(input, id);
    } catch (error) {
      if (!sent) {
        await db.query("DELETE FROM letterboxd_operations WHERE link_id=$1 AND operation_id=$2", keys);
      } else if (error instanceof PartnerError && error.status < 500) {
        await db.query("UPDATE letterboxd_operations SET state='rejected' WHERE link_id=$1 AND operation_id=$2", keys);
      } else {
        throw new PartnerError(409, "uncertain");
      }
      throw error;
    }
  });
}

// Explicit member refresh consent only. No unattended content writes or snapshots.
export async function refreshDue(config = partnerConfig()) {
  if (!config?.grants.includes("refresh")) return { skipped: true };
  await query("DELETE FROM letterboxd_authorizations WHERE expires_at<=now()");
  const due = await query(
    `SELECT user_id FROM letterboxd_links
     WHERE NOT paused AND NOT needs_reconnect AND 'refresh'=ANY(capabilities)
       AND refresh_after<=now() AND expires_at<=now()+interval '5 minutes'
     ORDER BY expires_at LIMIT 25`);
  let refreshed = 0, failed = 0;
  for (const { user_id } of due.rows) {
    try {
      const didRefresh = await locked(user_id, async (db, link) => {
        active(link);
        const window = 300_000;
        if (!link.capabilities.includes("refresh") || link.expires_at.getTime() > Date.now() + window) return false;
        await context(db, config, link, window);
        return true;
      });
      if (didRefresh) refreshed++;
    } catch { failed++; }
  }
  return { refreshed, failed };
}
