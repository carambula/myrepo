import { randomBytes } from "node:crypto";
import { lookup } from "node:dns";
import https from "node:https";
import { BlockList, isIP } from "node:net";
import { query } from "../db.js";
import { hashToken } from "./passwords.js";

// Who may ask for access over OAuth. Assistants introduce themselves in one of two ways: they
// register (RFC 7591), or their client id is the https address of a document describing them.

export class OAuthError extends Error {
  constructor(readonly code: string, message: string, readonly status = 400) {
    super(message);
  }
}

export type OAuthClient = { id: string; name: string; redirectUris: string[]; secretHash: string | null };

const LOOPBACK = ["localhost", "127.0.0.1", "[::1]"];
// Desktop apps whose callback scheme has no dot in it.
const APP_SCHEMES = ["cursor:", "vscode:", "vscode-insiders:", "claude:"];

const parseUrl = (value: unknown) => {
  if (typeof value !== "string" || value.length > 2000) return null;
  try {
    return new URL(value);
  } catch {
    return null;
  }
};

export const isLoopback = (url: URL) => url.protocol === "http:" && LOOPBACK.includes(url.hostname);

/** Where a browser may be sent back to: an https site, this computer, or a desktop app. */
export function allowedRedirect(value: unknown) {
  const url = parseUrl(value);
  if (!url || url.username || url.password || String(value).includes("#")) return false;
  if (url.protocol === "https:") return true;
  if (url.protocol === "http:") return isLoopback(url);
  return APP_SCHEMES.includes(url.protocol) || /^[a-z][a-z0-9+-]*(\.[a-z0-9+-]+)+:$/.test(url.protocol);
}

/** Exact match, except that an app on this computer picks a free port each time (RFC 8252). */
export function redirectMatches(registered: string[], requested: string) {
  if (registered.includes(requested)) return true;
  const wanted = parseUrl(requested);
  if (!wanted || !isLoopback(wanted) || !allowedRedirect(requested)) return false;
  return registered.some(uri => {
    const known = new URL(uri);
    return isLoopback(known) && known.hostname === wanted.hostname
      && known.pathname === wanted.pathname && known.search === wanted.search;
  });
}

const clientName = (value: unknown, fallback: string) =>
  (typeof value === "string" ? value : "")
    .replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, " ")
    .replace(/\s+/g, " ").trim().slice(0, 80) || fallback;

// Some clients register several callbacks. One unusable callback should not sink the others.
function usableRedirects(value: unknown) {
  const uris = Array.isArray(value) ? [...new Set(value.slice(0, 10).filter(allowedRedirect) as string[])] : [];
  if (!uris.length) throw new OAuthError("invalid_redirect_uri", "No usable redirect URI. Use https or a loopback address.");
  return uris;
}

export async function registerClient(body: Record<string, any>) {
  const redirectUris = usableRedirects(body?.redirect_uris);
  const first = new URL(redirectUris[0]);
  const name = clientName(body.client_name, first.protocol === "https:" ? first.hostname : "Assistant");
  // RFC 7591 defaults to a secret, but most MCP clients are public and say so. Honour what is asked.
  const method = ["client_secret_post", "client_secret_basic"].includes(body.token_endpoint_auth_method)
    ? body.token_endpoint_auth_method as string : "none";
  const secret = method === "none" ? null : randomBytes(32).toString("base64url");
  const id = `minclient_${randomBytes(16).toString("hex")}`;
  await query(
    `DELETE FROM agent_oauth_clients c WHERE COALESCE(c.last_used_at, c.created_at) < NOW() - INTERVAL '30 days'
       AND NOT EXISTS (SELECT 1 FROM agent_connections a WHERE a.oauth_client_id = c.id AND a.revoked_at IS NULL)`
  );
  await query("INSERT INTO agent_oauth_clients (id, name, redirect_uris, secret_hash) VALUES ($1,$2,$3,$4)",
    [id, name, redirectUris, secret && hashToken(secret)]);
  return {
    client_id: id, client_id_issued_at: Math.floor(Date.now() / 1000), client_name: name, redirect_uris: redirectUris,
    grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], token_endpoint_auth_method: method,
    ...(secret ? { client_secret: secret, client_secret_expires_at: 0 } : {})
  };
}

// Fetching a document from an address a stranger chose must never reach a private network.
const blocked = new BlockList();
for (const [net, bits] of [["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8], ["169.254.0.0", 16],
  ["172.16.0.0", 12], ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.168.0.0", 16], ["198.18.0.0", 15],
  ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 3]] as const) blocked.addSubnet(net, bits, "ipv4");
const publicV6 = new BlockList();
publicV6.addSubnet("2000::", 3, "ipv6");
for (const [net, bits] of [["2001::", 23], ["2001:db8::", 32], ["2002::", 16]] as const) blocked.addSubnet(net, bits, "ipv6");

export function isPublicAddress(address: string) {
  const family = isIP(address);
  if (family === 4) return !blocked.check(address, "ipv4");
  return family === 6 && publicV6.check(address, "ipv6") && !blocked.check(address, "ipv6");
}

const MAX_DOCUMENT_BYTES = 16 * 1024;

/** The address is checked inside the connection's own lookup, so DNS cannot swap it afterwards. */
function fetchDocument(url: URL): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const request = https.get(url, {
      headers: { Accept: "application/json", "User-Agent": "MinCloud/0.1" },
      signal: AbortSignal.timeout(5000),
      agent: false,
      lookup: (host, options, done: any) => lookup(host, { all: true }, (error, found) => {
        if (error) return done(error);
        if (!found.length || found.some(entry => !isPublicAddress(entry.address))) {
          return done(new Error("Not a public address."));
        }
        if (options.all) done(null, found);
        else done(null, found[0].address, found[0].family);
      })
    }, response => {
      if (response.statusCode !== 200) {
        response.resume();
        return reject(new Error(`HTTP ${response.statusCode}`));
      }
      const chunks: Buffer[] = [];
      let size = 0;
      response.on("data", (chunk: Buffer) => {
        size += chunk.length;
        if (size > MAX_DOCUMENT_BYTES) request.destroy(new Error("Document too large."));
        else chunks.push(chunk);
      });
      response.on("error", reject);
      response.on("end", () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
        } catch (error) {
          reject(error);
        }
      });
    });
    request.on("error", reject);
  });
}

let loadDocument: (url: URL) => Promise<unknown> = fetchDocument;
const documents = new Map<string, { client: OAuthClient; until: number }>();

export function setDocumentLoaderForTests(loader: (url: URL) => Promise<unknown>) {
  loadDocument = loader;
  documents.clear();
}

export const isDocumentClient = (id: string) => id.startsWith("https://");

async function documentClient(id: string): Promise<OAuthClient> {
  const cached = documents.get(id);
  if (cached && cached.until > Date.now()) return cached.client;
  const url = parseUrl(id);
  const host = url?.hostname.replace(/^\[|\]$/g, "") ?? "";
  if (!url || url.href !== id || url.pathname === "/" || url.username || url.password || url.hash || url.port
      || isIP(host) || !host.includes(".")) {
    throw new OAuthError("invalid_client", "That client id is not a usable https address.");
  }
  let doc: any;
  try {
    doc = await loadDocument(url);
  } catch {
    throw new OAuthError("invalid_client", `Couldn't read the client's description at ${host}.`);
  }
  if (!doc || doc.client_id !== id) throw new OAuthError("invalid_client", "The client's description names another client.");
  const methods = [doc.token_endpoint_auth_method ?? "none",
    ...(Array.isArray(doc.token_endpoint_auth_methods_supported) ? doc.token_endpoint_auth_methods_supported : [])];
  if (!methods.includes("none")) throw new OAuthError("invalid_client", "Only public clients can connect this way.");
  const client = { id, name: clientName(doc.client_name, host), redirectUris: usableRedirects(doc.redirect_uris), secretHash: null };
  if (documents.size > 500) documents.clear();
  documents.set(id, { client, until: Date.now() + 60 * 60 * 1000 });
  return client;
}

export async function findClient(id: unknown): Promise<OAuthClient> {
  if (typeof id !== "string" || !id) throw new OAuthError("invalid_request", "client_id is missing.");
  if (isDocumentClient(id)) return documentClient(id);
  const { rows } = await query("SELECT * FROM agent_oauth_clients WHERE id = $1", [id]);
  if (!rows[0]) throw new OAuthError("invalid_client", "Min Cloud no longer recognizes this connector. Remove it from your assistant and add it again.", 401);
  return { id, name: rows[0].name, redirectUris: rows[0].redirect_uris, secretHash: rows[0].secret_hash };
}
