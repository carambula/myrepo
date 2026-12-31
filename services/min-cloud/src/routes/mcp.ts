import path from "node:path";
import { fileURLToPath } from "node:url";
import express, { Router, type NextFunction, type Request, type Response } from "express";
import { requireUser, type AuthUser } from "../auth.js";
import { AgentHttpError, scopesForToken } from "../lib/agent.js";
import { serveMcp } from "../lib/agent-mcp.js";
import {
  approveRequest, denyRequest, describeRequest, exchangeToken, mcpUrl, readAuthRequest, resourceMetadata, revokeToken,
  serverMetadata
} from "../lib/agent-oauth.js";
import { OAuthError, registerClient } from "../lib/oauth-clients.js";

// The MCP endpoint assistants connect to, and the OAuth endpoints they sign in through.
const router = Router();
const page = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../public/authorize.html");

/** Assistants compare these addresses with the one the person typed, so they follow the request. */
function issuer(req: Request) {
  const host = req.get("host") ?? "";
  const local = /^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/.test(host);
  return new URL(`${local ? req.protocol : "https"}://${host}`).origin;
}

const bearer = (req: Request) => /^bearer\s+(.+)$/i.exec(req.header("authorization") ?? "")?.[1].trim() ?? null;

function limiter(max: number, windowMs: number) {
  const seen = new Map<string, { count: number; until: number }>();
  return (req: Request, res: Response, next: NextFunction) => {
    const key = req.ip ?? "unknown";
    const now = Date.now();
    let entry = seen.get(key);
    if (!entry || entry.until < now) {
      if (seen.size > 10000) seen.clear();
      seen.set(key, entry = { count: 0, until: now + windowMs });
    }
    if (++entry.count > max) {
      res.status(429).set("Retry-After", String(Math.ceil((entry.until - now) / 1000)))
        .json({ error: "temporarily_unavailable", error_description: "Too many requests. Try again later.", message: "Too many requests. Try again later." });
      return;
    }
    next();
  };
}

const handle = (run: (req: Request, res: Response) => Promise<unknown>, status = 200) => async (req: Request, res: Response) => {
  res.set({ "Cache-Control": "no-store", Pragma: "no-cache" });
  try {
    res.status(status).json(await run(req, res) ?? {});
  } catch (error) {
    if (error instanceof OAuthError) {
      res.status(error.status).json({ error: error.code, error_description: error.message, message: error.message });
    } else if (error instanceof AgentHttpError) {
      res.status(error.status).json(error.toJSON());
    } else throw error;
  }
};

router.get(["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"],
  (req, res) => { res.json(resourceMetadata(issuer(req))); });
router.get(["/.well-known/oauth-authorization-server", "/.well-known/oauth-authorization-server/mcp"],
  (req, res) => { res.json(serverMetadata(issuer(req))); });

const form = express.urlencoded({ extended: false, limit: "32kb" });
const tenMinutes = 10 * 60 * 1000;
// Hosted assistants register and refresh for all their users from a few shared addresses.
router.post("/oauth/register", limiter(200, tenMinutes), handle(req => registerClient(req.body ?? {}), 201));
router.post("/oauth/token", form, handle(req => exchangeToken(issuer(req), req.body ?? {}, req.header("authorization"))));
router.post("/oauth/revoke", form, handle(req => revokeToken(req.body?.token)));

router.get("/oauth/authorize", (_req, res) => {
  res.set({
    "Cache-Control": "no-store",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
  }).sendFile(page);
});

// The approval page sends the query it was opened with; it is checked again every time.
const requestOf = (req: Request) => {
  const params: Record<string, string | string[]> = Object.create(null);
  for (const [key, value] of new URLSearchParams(String(req.body?.query ?? ""))) {
    params[key] = key in params ? [value, value] : value;
  }
  return readAuthRequest(issuer(req), params);
};
const pageLimit = limiter(60, tenMinutes);
router.post("/oauth/request", pageLimit, handle(async req => describeRequest(await requestOf(req))));
router.post("/oauth/approve", pageLimit, requireUser, handle(async req => ({
  redirect: await approveRequest(issuer(req), (req as Request & { user: AuthUser }).user.id, await requestOf(req), req.body?.grants)
})));
router.post("/oauth/deny", pageLimit, handle(async req => ({ redirect: denyRequest(issuer(req), await requestOf(req)) })));

router.all("/mcp", async (req, res) => {
  const token = bearer(req);
  const challenge = (problem?: string) => {
    const metadata = `resource_metadata="${issuer(req)}/.well-known/oauth-protected-resource/mcp"`;
    res.status(401).set({
      "WWW-Authenticate": `Bearer ${problem ? 'error="invalid_token", ' : ""}${metadata}`,
      "Access-Control-Expose-Headers": "WWW-Authenticate", "Cache-Control": "no-store"
    }).json({ error: problem ? "invalid_token" : "unauthorized", error_description: problem ?? "Sign in to Min Cloud." });
  };
  if (!token) {
    // Someone who opened the address in a browser.
    const accept = req.header("accept") ?? "";
    if (req.method === "GET" && accept.includes("text/html") && !accept.includes("text/event-stream")) {
      res.redirect("/connect");
      return;
    }
    return challenge();
  }
  let scopes: string[];
  try {
    scopes = await scopesForToken(token);
  } catch (error) {
    if (error instanceof AgentHttpError) return challenge(error.message);
    throw error;
  }
  (req as Request & { auth: unknown }).auth = { token, clientId: "min-cloud", scopes, resource: new URL(mcpUrl(issuer(req))) };
  await serveMcp(req, res, req.body);
});

export default router;
