import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { z } from "zod";

const api = "https://api.letterboxd.com/api/v0";
export const lid = z.string().regex(/^[A-Za-z0-9]{1,64}$/);
export const resources = [
  "profile", "relationship", "watchlist", "watched", "likes", "ratings",
  "diary", "reviews", "lists", "listEntries", "editorial", "friends", "overlap"
] as const;
export const syncActions = ["watched", "watchlist", "rating", "like"] as const;
const dependencies: Record<string, string[]> = {
  watched: ["relationship"], watchlist: ["relationship"], rating: ["relationship"], like: ["relationship"],
  log: ["relationship", "diary"], editLog: ["diary"], review: ["reviews"], createList: ["lists"],
  editList: ["lists", "listEntries"], favorites: ["profile"]
};
const known = new Set<string>([
  ...resources, "refresh", "private", "twoWay", ...Object.keys(dependencies).map(a => `write:${a}`)
]);

export class PartnerError extends Error {
  constructor(public status: number, code: string) { super(code); }
}

export function check(ok: unknown, status: number, code: string): asserts ok {
  if (!ok) throw new PartnerError(status, code);
}

export function grant(caps: string[], capability: string) {
  check(caps.includes(capability), 403, "not_granted");
}

export function effective(caps: string[]) {
  const eligible = caps.filter(c => !c.startsWith("write:") || dependencies[c.slice(6)]?.every(d => caps.includes(d)));
  return eligible.filter(c => {
    if (c === "twoWay") return syncActions.some(a => eligible.includes(`write:${a}`));
    if (c === "write:review") return eligible.includes("write:log") || eligible.includes("write:editLog");
    if (c === "listEntries") return eligible.includes("lists");
    return true;
  });
}

export function partnerConfig(env = process.env) {
  if (env.LETTERBOXD_ENABLED !== "true" || env.LETTERBOXD_PARTNER_APPROVED !== "true") return null;
  const clientId = env.LETTERBOXD_CLIENT_ID;
  const secret = env.LETTERBOXD_CLIENT_SECRET;
  const redirectUri = env.LETTERBOXD_REDIRECT_URI;
  const revokeUrl = env.LETTERBOXD_REVOKE_URL;
  const key = Buffer.from(env.LETTERBOXD_TOKEN_KEY || "", "base64");
  const grants = [...new Set((env.LETTERBOXD_GRANTS || "").split(",").map(c => c.trim()))];
  if (!clientId || !secret || !redirectUri || !revokeUrl || key.length !== 32 ||
      key.toString("base64") !== env.LETTERBOXD_TOKEN_KEY ||
      !grants.includes("profile") || grants.some(c => !known.has(c))) return null;
  try {
    const callback = new URL(redirectUri);
    const revoke = new URL(revokeUrl);
    if (callback.username || callback.password || callback.port || callback.search || callback.hash ||
        !/^(https|[a-z][a-z0-9-]*(\.[a-z0-9-]+)+):$/.test(callback.protocol) ||
        revoke.origin !== new URL(api).origin || revoke.username || revoke.password ||
        revoke.search || revoke.hash || revoke.pathname === "/") return null;
  } catch { return null; }
  return { clientId, secret, redirectUri, revokeUrl, key, grants: effective(grants) };
}
export type PartnerConfig = NonNullable<ReturnType<typeof partnerConfig>>;

export const hash = (text: string) => createHash("sha256").update(text).digest("hex");
export type Tokens = { access: string; refresh?: string };

export function encryptTokens(key: Buffer, owner: string, tokens: Tokens) {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(Buffer.from(owner));
  const data = Buffer.concat([cipher.update(JSON.stringify(tokens)), cipher.final()]);
  return Buffer.concat([iv, cipher.getAuthTag(), data]).toString("base64");
}

export function decryptTokens(key: Buffer, owner: string, box: string): Tokens {
  const bytes = Buffer.from(box, "base64");
  const decipher = createDecipheriv("aes-256-gcm", key, bytes.subarray(0, 12));
  decipher.setAAD(Buffer.from(owner));
  decipher.setAuthTag(bytes.subarray(12, 28));
  return JSON.parse(Buffer.concat([decipher.update(bytes.subarray(28)), decipher.final()]).toString());
}

export const consent = z.strictObject({
  write: z.boolean().default(false), private: z.boolean().default(false), refresh: z.boolean().default(false)
});

function scopeFor(cap: string) {
  if (cap.startsWith("write:")) return "content:modify";
  if (cap === "refresh") return "oauth:refresh";
  if (cap === "private") return "profile:private:view";
}

export function authorize(config: PartnerConfig, options: z.infer<typeof consent>) {
  for (const flag of ["private", "refresh"] as const) if (options[flag]) grant(config.grants, flag);
  if (options.write) check(config.grants.some(c => c.startsWith("write:")), 403, "not_granted");
  const capabilities = effective(config.grants.filter(c => {
    if (c === "private" || c === "refresh") return options[c];
    return !c.startsWith("write:") || options.write;
  }));
  const state = randomBytes(32).toString("base64url");
  const url = new URL(`${api}/auth/authorize`);
  url.search = new URLSearchParams({
    response_type: "code", client_id: config.clientId, redirect_uri: config.redirectUri, state
  }).toString();
  const scopes = [...new Set(capabilities.map(scopeFor).filter(Boolean))];
  if (scopes.length) url.searchParams.set("scope", scopes.join(" "));
  return { capabilities, response: { state, authorizationUrl: url.href, redirectUri: config.redirectUri } };
}

async function request(url: string, init: RequestInit) {
  try {
    const response = await fetch(url, { ...init, redirect: "error", signal: AbortSignal.timeout(10_000) });
    if (response.status === 401) throw new PartnerError(409, "needs_reconnect");
    if (response.status === 429 || response.status >= 500) throw new PartnerError(503, "partner_unavailable");
    check(response.ok, response.status === 403 ? 403 : 409, "partner_rejected");
    const text = await response.text();
    return text ? JSON.parse(text) as unknown : null;
  } catch (error) {
    if (error instanceof PartnerError) throw error;
    throw new PartnerError(503, "partner_unavailable");
  }
}

function form(config: PartnerConfig, params: Record<string, string>): RequestInit {
  return {
    method: "POST", headers: { Accept: "application/json" },
    body: new URLSearchParams({ client_id: config.clientId, client_secret: config.secret, ...params })
  };
}

export async function tokenGrant(config: PartnerConfig, allowed: string[], input: { code: string } | { refresh: string }) {
  const start = Date.now();
  const response = await request(`${api}/auth/token`, form(config, "code" in input ? {
    grant_type: "authorization_code", code: input.code, redirect_uri: config.redirectUri
  } : { grant_type: "refresh_token", refresh_token: input.refresh }));
  const parsed = z.object({
    access_token: z.string().min(1), expires_in: z.int().positive().max(31536000),
    refresh_token: z.string().min(1).optional(), scope: z.string().optional()
  }).safeParse(response);
  check(parsed.success, 503, "partner_response");
  const data = parsed.data;
  const refresh = data.refresh_token ?? ("refresh" in input ? input.refresh : undefined);
  const capabilities = effective(allowed.filter(c => {
    const scope = scopeFor(c);
    if (c === "refresh" && !refresh) return false;
    // An omitted scope on refresh retains the original grant. Require explicit
    // confirmation of additional scopes on initial exchange.
    return !scope || (data.scope === undefined ? "refresh" in input : data.scope.split(/\s+/).includes(scope));
  }));
  return {
    tokens: { access: data.access_token, refresh },
    expiresAt: new Date(start + data.expires_in * 1000), capabilities
  };
}

export async function revoke(config: PartnerConfig, tokens: Tokens) {
  const results = await Promise.allSettled([tokens.access, tokens.refresh].map(async (token, i) => {
    if (token) await request(config.revokeUrl, form(config, {
      token, token_type_hint: i ? "refresh_token" : "access_token"
    }));
  }));
  return results.every(r => r.status === "fulfilled");
}

export type Mutation = { method: "PATCH" | "POST"; body: object };
export type Call = (path: string, mutation?: Mutation) => Promise<unknown>;

export function partnerCall(access: string): Call {
  return (path, mutation) => request(`${api}${path}`, {
    method: mutation?.method ?? "GET",
    headers: { Accept: "application/json", Authorization: `Bearer ${access}`,
      ...(mutation && { "Content-Type": "application/json" }) },
    body: mutation && JSON.stringify(mutation.body)
  });
}
