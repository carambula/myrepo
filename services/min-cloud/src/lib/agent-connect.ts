import { AGENT_TOKEN_PREFIX } from "./agent-protocol.js";

// The connector handshake Cadence uses at /connect/api-key: a custom connector opens the page
// with ?service=&spec= (base64 JSON) and may name where the token goes back to. Ported from
// Cadence's server/app/connect.py so the same connectors work with Min Cloud.

type Json = Record<string, unknown>;

export class SpecError extends Error {}

export function decodeSpec(raw: unknown): Json {
  const text = (typeof raw === "string" ? raw : "").trim();
  if (!text) return {};
  let lastError: unknown;
  for (const alphabet of [text, text.replace(/-/g, "+").replace(/_/g, "/")]) {
    try {
      const parsed = JSON.parse(Buffer.from(alphabet, "base64").toString("utf8"));
      if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) throw new SpecError("Connector spec must be a JSON object.");
      return parsed as Json;
    } catch (error) {
      if (error instanceof SpecError) throw error;
      lastError = error;
    }
  }
  throw new SpecError(`Connector spec is not valid base64 JSON.${lastError ? "" : ""}`);
}

export function connectorFromSpec(spec: Json): Json {
  const connector = spec.connector;
  if (connector === undefined || connector === null) return spec;
  if (typeof connector !== "object" || Array.isArray(connector)) throw new SpecError("connector must be an object.");
  return connector as Json;
}

const firstProxy = (connector: Json): Json => {
  const proxies = connector.token_proxy;
  return Array.isArray(proxies) && proxies[0] && typeof proxies[0] === "object" ? proxies[0] as Json : {};
};

export const tokenField = (connector: Json) => String(firstProxy(connector).field ?? "").trim() || "access_token";
export const tokenPlacement = (connector: Json) => String(firstProxy(connector).placement ?? "").trim() || "bearer_header";

export const normalizeHost = (host: string) => (host || "").trim().split(":")[0].toLowerCase();

export function listedHosts(connector: Json): string[] {
  const hosts = connector.hosts;
  return Array.isArray(hosts) ? hosts.map(host => normalizeHost(String(host))).filter(Boolean) : [];
}

export function hostsMatch(connector: Json, requestHost: string | undefined) {
  const listed = listedHosts(connector);
  return !listed.length || listed.includes(normalizeHost(requestHost ?? ""));
}

/** A token is only sent back to this host, a host the spec lists, or a local address over plain http. */
export function isSafeRedirect(url: string, connector: Json, requestHost: string | undefined) {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return false;
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return false;
  const host = normalizeHost(parsed.hostname);
  if (!host) return false;
  if (parsed.protocol === "http:" && host !== "localhost" && host !== "127.0.0.1") return false;
  return host === normalizeHost(requestHost ?? "") || listedHosts(connector).includes(host);
}

const serviceName = (connector: Json) => {
  let name = String(connector.name ?? "").trim();
  if (name.startsWith("custom.")) name = name.slice(7);
  return name || "min-cloud";
};

const one = (value: unknown) => (typeof value === "string" ? value : Array.isArray(value) ? String(value[0] ?? "") : "");

export function discovery(query: Record<string, unknown>, requestHost: string | undefined) {
  const service = one(query.service).trim() || null;
  const spec = decodeSpec(query.spec);
  const connector = connectorFromSpec(spec);
  const redirect = (one(query.redirect_uri) || one(query.redirect_url) || one(query.return_to)).trim();
  return {
    ok: true,
    service: service ?? serviceName(connector),
    mode: connector.mode || "api_key",
    connector: connector.name || "custom.min-cloud",
    token_field: tokenField(connector),
    placement: tokenPlacement(connector),
    token_prefix: AGENT_TOKEN_PREFIX,
    hosts_match: hostsMatch(connector, requestHost),
    listed_hosts: listedHosts(connector),
    redirect_ok: Boolean(redirect) && isSafeRedirect(redirect, connector, requestHost),
    guide: "/agent",
    catalog: "/agent.json",
    whoami: "/agent/whoami"
  };
}
