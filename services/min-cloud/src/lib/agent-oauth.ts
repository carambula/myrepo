import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import type { PoolClient } from "pg";
import { query, withTransaction } from "../db.js";
import { APPS, APP_IDS, AgentError, grantsForScopes, scopesForGrants } from "./agent-protocol.js";
import { snapshotApps } from "./agent-library.js";
import { findClient, isDocumentClient, isLoopback, OAuthError, redirectMatches } from "./oauth-clients.js";
import { hashToken } from "./passwords.js";

// OAuth 2.1 for the MCP endpoint: authorization code with PKCE, and rotating refresh tokens.

const CODE_TTL_MS = 5 * 60 * 1000;
const ACCESS_TTL_S = 60 * 60;
const REFRESH_TTL_MS = 90 * 24 * 60 * 60 * 1000;
// Assistants sometimes refresh twice at once. Only later reuse looks like a stolen token.
const REFRESH_GRACE_MS = 60 * 1000;

export const SCOPE = "min";
export const mcpUrl = (issuer: string) => `${issuer}/mcp`;

const secret = (prefix: string) => `${prefix}${randomBytes(32).toString("base64url")}`;
const same = (a: string, b: string) => {
  const [left, right] = [Buffer.from(a), Buffer.from(b)];
  return left.length === right.length && timingSafeEqual(left, right);
};
const param = (params: Record<string, unknown>, key: string) => {
  const value = params[key];
  if (value === undefined || value === "") return undefined;
  if (typeof value !== "string") throw new OAuthError("invalid_request", `${key} must be given once.`);
  return value;
};

export const resourceMetadata = (issuer: string) => ({
  resource: mcpUrl(issuer), authorization_servers: [issuer], scopes_supported: [SCOPE],
  bearer_methods_supported: ["header"], resource_name: "Min Cloud"
});

export const serverMetadata = (issuer: string) => ({
  issuer,
  authorization_endpoint: `${issuer}/oauth/authorize`,
  token_endpoint: `${issuer}/oauth/token`,
  registration_endpoint: `${issuer}/oauth/register`,
  revocation_endpoint: `${issuer}/oauth/revoke`,
  scopes_supported: [SCOPE, "offline_access"],
  response_types_supported: ["code"],
  grant_types_supported: ["authorization_code", "refresh_token"],
  code_challenge_methods_supported: ["S256"],
  token_endpoint_auth_methods_supported: ["none", "client_secret_post", "client_secret_basic"],
  client_id_metadata_document_supported: true,
  authorization_response_iss_parameter_supported: true
});

function checkResource(issuer: string, resource: string | undefined) {
  if (resource === undefined) return;
  const wanted = resource.replace(/\/$/, "");
  if (wanted !== mcpUrl(issuer) && wanted !== issuer) {
    throw new OAuthError("invalid_target", `This server only issues access for ${mcpUrl(issuer)}.`);
  }
}

/** Changes to the device-only apps would never reach the device, so they are offered read-only. */
const mostFor = (app: string) => (snapshotApps.includes(app) ? "read" : "write");

/** Apps a client asked for by name, such as "mov.read". Anything else means the person chooses freely. */
function offered(scope: string | undefined): Record<string, string> {
  const asked = grantsForScopes((scope ?? "").split(" ")) as Record<string, string>;
  const apps = Object.keys(asked).length ? Object.keys(asked) : APP_IDS;
  return Object.fromEntries(apps.map(app => [app, asked[app] === "read" ? "read" : mostFor(app)]));
}

export type AuthRequest = {
  clientId: string; clientName: string; redirectUri: string; challenge: string; state?: string;
  offered: Record<string, string>;
};

function back(issuer: string, redirectUri: string, state: string | undefined, values: Record<string, string>) {
  const url = new URL(redirectUri);
  for (const [key, value] of Object.entries(values)) url.searchParams.set(key, value);
  if (state !== undefined) url.searchParams.set("state", state);
  url.searchParams.set("iss", issuer);
  return url.href;
}

/**
 * Check an authorization request. Problems are shown to the person: anyone can register a client,
 * so sending them straight back would make this an open redirect.
 */
export async function readAuthRequest(issuer: string, params: Record<string, unknown>): Promise<AuthRequest> {
  const client = await findClient(param(params, "client_id"));
  const redirectUri = param(params, "redirect_uri") ?? (client.redirectUris.length === 1 ? client.redirectUris[0] : "");
  if (!redirectMatches(client.redirectUris, redirectUri)) {
    throw new OAuthError("invalid_request", "This app asked to return to an address it didn't register.");
  }
  const state = param(params, "state");
  if (param(params, "response_type") !== "code") throw new OAuthError("unsupported_response_type", "Use response_type=code.");
  const challenge = param(params, "code_challenge") ?? "";
  if (param(params, "code_challenge_method") !== "S256" || !/^[A-Za-z0-9_-]{43}$/.test(challenge)) {
    throw new OAuthError("invalid_request", "PKCE with S256 is required.");
  }
  checkResource(issuer, param(params, "resource"));
  return { clientId: client.id, clientName: client.name, redirectUri, challenge, state, offered: offered(param(params, "scope")) };
}

export function describeRequest(request: AuthRequest) {
  const target = new URL(request.redirectUri);
  const local = target.protocol !== "https:";
  return {
    name: request.clientName,
    destination: isLoopback(target) ? "an app on this computer" : local ? `the ${target.protocol.slice(0, -1)} app` : target.hostname,
    local,
    apps: Object.entries(request.offered).map(([id, most]) => ({
      id, name: (APPS as Record<string, { name: string; description: string }>)[id].name,
      description: (APPS as Record<string, { description: string }>)[id].description, most
    }))
  };
}

export const denyRequest = (issuer: string, request: AuthRequest) =>
  back(issuer, request.redirectUri, request.state, { error: "access_denied", error_description: "The person declined." });

export async function approveRequest(issuer: string, userId: string, request: AuthRequest, grants: unknown) {
  const chosen: Record<string, string> = {};
  for (const [app, level] of Object.entries(grants && typeof grants === "object" ? grants : {})) {
    if (level !== "read" && level !== "write") continue;
    const most = Object.hasOwn(request.offered, app) ? request.offered[app] : undefined;
    if (!most || (level === "write" && most !== "write")) {
      throw new AgentError("forbidden", "That access isn't available for this connection.", 403);
    }
    chosen[app] = level;
  }
  const scopes = scopesForGrants(chosen);
  const code = secret("");
  await query("DELETE FROM agent_oauth_codes WHERE expires_at < NOW() - INTERVAL '1 day'");
  await query(
    `INSERT INTO agent_oauth_codes (code_hash, user_id, client_id, client_name, redirect_uri, code_challenge, scopes, expires_at)
     VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`,
    [hashToken(code), userId, request.clientId, request.clientName, request.redirectUri, request.challenge, scopes,
      new Date(Date.now() + CODE_TTL_MS)]
  );
  return back(issuer, request.redirectUri, request.state, { code });
}

/** Which client is calling the token endpoint, proving itself if it was given a secret. */
async function callingClient(body: Record<string, unknown>, authorization = "") {
  let id = param(body, "client_id");
  let given = param(body, "client_secret");
  if (/^basic /i.test(authorization)) {
    const decoded = Buffer.from(authorization.slice(6).trim(), "base64").toString();
    const split = decoded.indexOf(":");
    try {
      id = decodeURIComponent(decoded.slice(0, split));
      given = decodeURIComponent(decoded.slice(split + 1));
    } catch {
      throw new OAuthError("invalid_client", "Malformed client credentials.", 401);
    }
  }
  if (!id) throw new OAuthError("invalid_request", "client_id is missing.");
  // A code or refresh token already proves this client passed the check when it was approved.
  if (isDocumentClient(id)) return id;
  const client = await findClient(id);
  if (client.secretHash && !same(client.secretHash, hashToken(given ?? ""))) {
    throw new OAuthError("invalid_client", "Wrong client secret.", 401);
  }
  await query("UPDATE agent_oauth_clients SET last_used_at = NOW() WHERE id = $1", [id]);
  return id;
}

async function issue(db: PoolClient, connectionId: string) {
  const access = secret("minagt_");
  const refresh = secret("minref_");
  await db.query("UPDATE agent_connections SET token_hash = $2, expires_at = $3 WHERE id = $1",
    [connectionId, hashToken(access), new Date(Date.now() + ACCESS_TTL_S * 1000)]);
  await db.query("DELETE FROM agent_oauth_refresh WHERE connection_id = $1 AND expires_at < NOW()", [connectionId]);
  await db.query("INSERT INTO agent_oauth_refresh (token_hash, connection_id, expires_at) VALUES ($1,$2,$3)",
    [hashToken(refresh), connectionId, new Date(Date.now() + REFRESH_TTL_MS)]);
  return { access_token: access, token_type: "Bearer", expires_in: ACCESS_TTL_S, refresh_token: refresh, scope: SCOPE };
}

const end = (db: PoolClient, connectionId: string) =>
  db.query(
    "UPDATE agent_connections SET revoked_at = NOW(), revoked_reason = 'revoked' WHERE id = $1 AND revoked_at IS NULL",
    [connectionId]);

const invalidGrant = (message: string) => new OAuthError("invalid_grant", message);

/** Runs in a transaction. A returned error commits what was done, such as ending a connection. */
async function settle<T>(run: (db: PoolClient) => Promise<T | OAuthError>): Promise<T> {
  const outcome = await withTransaction(run);
  if (outcome instanceof OAuthError) throw outcome;
  return outcome;
}

export async function exchangeToken(issuer: string, body: Record<string, unknown>, authorization?: string) {
  const grant = param(body, "grant_type");
  if (grant !== "authorization_code" && grant !== "refresh_token") {
    throw new OAuthError("unsupported_grant_type", "Use authorization_code or refresh_token.");
  }
  checkResource(issuer, param(body, "resource"));
  const clientId = await callingClient(body, authorization);

  if (grant === "authorization_code") {
    const code = param(body, "code") ?? "";
    const verifier = param(body, "code_verifier") ?? "";
    const redirectUri = param(body, "redirect_uri");
    return settle(async db => {
      const { rows } = await db.query("SELECT * FROM agent_oauth_codes WHERE code_hash = $1 FOR UPDATE", [hashToken(code)]);
      const row = rows[0];
      if (!row || row.client_id !== clientId) return invalidGrant("Unknown authorization code.");
      if (redirectUri !== undefined && redirectUri !== row.redirect_uri) return invalidGrant("redirect_uri doesn't match.");
      if (!same(createHash("sha256").update(verifier).digest("base64url"), row.code_challenge)) {
        return invalidGrant("PKCE verification failed.");
      }
      if (row.connection_id) {
        await end(db, row.connection_id);
        return invalidGrant("That authorization code was already used.");
      }
      if (row.expires_at <= new Date()) return invalidGrant("That authorization code expired.");
      const id = randomBytes(8).toString("hex");
      await db.query(
        `INSERT INTO agent_connections (id, user_id, name, token_hash, scopes, oauth_client_id) VALUES ($1,$2,$3,$4,$5,$6)`,
        [id, row.user_id, row.client_name, hashToken(secret("")), row.scopes, clientId]);
      await db.query("UPDATE agent_oauth_codes SET connection_id = $2 WHERE code_hash = $1", [row.code_hash, id]);
      return issue(db, id);
    });
  }

  const refresh = param(body, "refresh_token") ?? "";
  return settle(async db => {
    const { rows } = await db.query(
      `SELECT r.*, c.oauth_client_id, c.revoked_at FROM agent_oauth_refresh r
       JOIN agent_connections c ON c.id = r.connection_id WHERE r.token_hash = $1 FOR UPDATE OF c, r`, [hashToken(refresh)]);
    const row = rows[0];
    if (!row || row.oauth_client_id !== clientId || row.revoked_at || row.expires_at <= new Date()) {
      return invalidGrant("This connection has ended. Connect again.");
    }
    if (row.used_at && Date.now() - row.used_at.getTime() > REFRESH_GRACE_MS) {
      await end(db, row.connection_id);
      return invalidGrant("That refresh token was already used. Connect again.");
    }
    if (!row.used_at) await db.query("UPDATE agent_oauth_refresh SET used_at = NOW() WHERE token_hash = $1", [row.token_hash]);
    return issue(db, row.connection_id);
  });
}

/** RFC 7009: holding either token is enough to end the connection. Unknown tokens are ignored. */
export async function revokeToken(token: unknown) {
  if (typeof token !== "string" || !token) return;
  await query(
    `UPDATE agent_connections SET revoked_at = NOW(), revoked_reason = 'revoked'
     WHERE oauth_client_id IS NOT NULL AND revoked_at IS NULL
       AND (token_hash = $1 OR id = (SELECT connection_id FROM agent_oauth_refresh WHERE token_hash = $1))`,
    [hashToken(token)]);
}
