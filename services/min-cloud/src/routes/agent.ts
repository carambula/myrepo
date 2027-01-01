import path from "node:path";
import { fileURLToPath } from "node:url";
import { Router, type NextFunction, type Request, type Response } from "express";
import { requireAdmin, requireUser, type AuthUser } from "../auth.js";
import {
  AgentHttpError,
  createAgentConnection,
  describeTools,
  invokeForToken,
  listToolsForToken,
  parseInvoke,
  statusForToken
} from "../lib/agent.js";
import { query } from "../db.js";
import { discovery, SpecError } from "../lib/agent-connect.js";
import { agentGuide, createKey, keyOptions } from "../lib/agent-keys.js";
import { importLibrary } from "../lib/agent-library.js";
import { approvePairing, claimPairing, endPairing, pairingStatus, startPairing } from "../lib/agent-pairing.js";
import { failure, grantsForScopes } from "../lib/agent-protocol.js";

const router = Router();

const readBearer = (req: Request) => {
  const header = req.header("authorization") || "";
  if (header.toLowerCase().startsWith("bearer ")) {
    return header.slice(7).trim();
  }
  return (req.header("x-min-cloud-token") || "").trim() || null;
};

const fail = (res: import("express").Response, error: unknown) => {
  if (error instanceof AgentHttpError) {
    res.status(error.status).json(error.toJSON());
    return;
  }
  res.status(500).json({ error: "error", message: "Unexpected agent error." });
};

router.get("/agent.json", (_req, res) => {
  res.json({
    guide: "/agent", connect: "/connect/api-key", cli: "/min-agent.mjs", mcp: "/mcp", account: "/#account",
    whoami: "/agent/whoami", catalog: "/agent/catalog", actions: "/agent/actions/{name}",
    tools: describeTools(),
    // Cadence's catalog shape, for agents that already read one.
    actions_catalog: describeTools().map(tool => ({
      name: tool.name, description: tool.description, scope: tool.scopes.join(" "), input: tool.inputSchema
    }))
  });
});

/** The address agents are given, so the guide names the host they reached. */
const origin = (req: Request) => {
  const host = req.get("host") ?? "";
  const local = /^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/.test(host);
  return `${local ? req.protocol : "https"}://${host}`;
};

router.get("/agent", (req, res) => {
  res.set({ "Access-Control-Allow-Origin": "*", "Content-Type": "text/markdown; charset=utf-8" }).send(agentGuide(origin(req)));
});

// The calls Cadence agents make: POST /agent/whoami, /agent/catalog and /agent/actions/{name}.
// Same engine as /invoke, in Cadence's reply shape. Errors also keep Min Cloud's message, reason and hint.
const cadenceFail = (res: Response, action: string, error: unknown) => {
  if (error instanceof AgentHttpError) {
    const { error: code, ...rest } = error.toJSON() as { error: string } & Record<string, unknown>;
    res.status(error.status).json({ ok: false, action, error: { code, ...rest }, ...rest });
    return;
  }
  res.status(500).json({ ok: false, action, error: { code: "error", message: "Unexpected agent error." } });
};

const objectBody = (req: Request) => {
  const body = req.body ?? {};
  if (typeof body !== "object" || Array.isArray(body)) throw new AgentHttpError("invalid_input", "Send a JSON object. {} is valid.");
  return body as Record<string, unknown>;
};

router.post("/agent/whoami", async (req, res) => {
  try {
    const who: Record<string, any> = await invokeForToken(readBearer(req), "whoami", {});
    res.set("Cache-Control", "no-store").json({
      ok: true, action: "whoami",
      data: {
        user_id: who.connection.userId, name: who.connection.name, connection: who.connection.name,
        scopes: who.scopes, access: grantsForScopes(who.scopes), snapshots: who.snapshots
      }
    });
  } catch (error) {
    cadenceFail(res, "whoami", error);
  }
});

router.post("/agent/catalog", async (req, res) => {
  try {
    const { tools } = await listToolsForToken(readBearer(req));
    res.set("Cache-Control", "no-store").json({
      ok: true, action: "catalog",
      data: { actions: tools.map((tool: { name: string; description: string; scopes: string[]; inputSchema: unknown }) => ({
        name: tool.name, description: tool.description, scope: tool.scopes.join(" "), input: tool.inputSchema
      })) }
    });
  } catch (error) {
    cadenceFail(res, "catalog", error);
  }
});

router.post("/agent/actions/:name", async (req, res) => {
  const name = String(req.params.name);
  try {
    const { ok: _ok, ...data }: Record<string, any> = await invokeForToken(readBearer(req), name, objectBody(req));
    res.set("Cache-Control", "no-store").json({ ok: true, action: name, data });
  } catch (error) {
    cadenceFail(res, name, error);
  }
});

// A token pasted on the connect page is checked here before it goes any further.
router.post("/v1/agent/keys/check", async (req, res) => {
  try {
    const who: Record<string, any> = await invokeForToken(readBearer(req), "whoami", {});
    res.set("Cache-Control", "no-store").json({ ok: true, name: who.connection.name, access: grantsForScopes(who.scopes) });
  } catch (error) {
    fail(res, error);
  }
});

// For agents that can only send web requests. The person makes a token here and gives it to the agent.
const keyPage = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../public/connect-key.html");

router.get("/connect/api-key", (req, res) => {
  if (!req.accepts("html") && req.accepts("json")) {
    try {
      res.set("Cache-Control", "no-store").json({ ...discovery(req.query as Record<string, unknown>, req.get("host")), ...keyOptions() });
    } catch (error) {
      res.status(400).json({ ok: false, error: error instanceof SpecError ? error.message : "Bad request." });
    }
    return;
  }
  // The page shows a secret, so it is not cached and runs no inline code. A connector may show it
  // inside its own frame, as Cadence allows, and hears the result by postMessage.
  res.set({
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; frame-ancestors *; base-uri 'none'; form-action 'none'"
  }).sendFile(keyPage);
});

router.get("/tools", async (req, res) => {
  try {
    res.json(await listToolsForToken(readBearer(req)));
  } catch (error) {
    fail(res, error);
  }
});

router.post("/invoke", async (req, res) => {
  try {
    const body = req.body && typeof req.body === "object" ? req.body : {};
    const { name, args } = parseInvoke(body);
    res.json(await invokeForToken(readBearer(req), name, args));
  } catch (error) {
    fail(res, error);
  }
});

router.get("/v1/whoami", async (req, res) => {
  try {
    res.json(await invokeForToken(readBearer(req), "whoami", {}));
  } catch (error) {
    fail(res, error);
  }
});

const owner = (req: Request) => (req as Request & { user: AuthUser }).user.id;

// Revoked and replaced connections are gone for good, so they are not listed.
router.get("/v1/agent/connections", requireUser, async (req, res) => {
  const result = await query(
    `SELECT id, name, scopes, created_at, last_used_at, revoked_at
     FROM agent_connections c WHERE user_id = $1 AND revoked_at IS NULL
       AND (oauth_client_id IS NULL OR EXISTS (
         SELECT 1 FROM agent_oauth_refresh r WHERE r.connection_id = c.id AND r.used_at IS NULL AND r.expires_at > NOW()))
     ORDER BY created_at DESC`, [owner(req)]
  );
  res.set("Cache-Control", "no-store").json({
    connections: result.rows.map(row => ({ ...row, access: grantsForScopes(row.scopes) }))
  });
});

router.delete("/v1/agent/connections/:id", requireUser, async (req, res) => {
  const result = await query(
    `UPDATE agent_connections SET revoked_at = NOW(), revoked_reason = 'revoked'
     WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`,
    [req.params.id, owner(req)]
  );
  if (!result.rowCount) {
    res.status(404).json({ error: "not_found", message: "That connection is already gone." });
    return;
  }
  res.json({ ok: true });
});

// Pairing, person side. Session only: an agent can never start or approve its own access.
const pairing = (handler: (req: Request) => Promise<unknown>, status = 200) =>
  async (req: Request, res: import("express").Response) => {
    try {
      res.set("Cache-Control", "no-store").status(status).json(await handler(req));
    } catch (error) {
      fail(res, error);
    }
  };

router.post("/v1/agent/pairings", requireUser, pairing(req => startPairing(owner(req)), 201));
router.get("/v1/agent/pairings/:id", requireUser, pairing(req => pairingStatus(owner(req), String(req.params.id))));
router.post("/v1/agent/pairings/:id/approve", requireUser,
  pairing(req => approvePairing(owner(req), String(req.params.id), req.body?.grants)));
router.post("/v1/agent/pairings/:id/deny", requireUser, pairing(req => endPairing(owner(req), String(req.params.id))));
router.delete("/v1/agent/pairings/:id", requireUser, pairing(req => endPairing(owner(req), String(req.params.id))));

// A person makes a token for an agent. Session only: an agent's token cannot make another.
const KEY_WINDOW_MS = 10 * 60 * 1000;
const KEY_MAX = 20;
const keysMade = new Map<string, number[]>();
export const resetKeyLimit = () => keysMade.clear();

const keyLimit = (req: Request, res: Response, next: NextFunction) => {
  const who = owner(req);
  const recent = (keysMade.get(who) ?? []).filter(at => at > Date.now() - KEY_WINDOW_MS);
  if (recent.length >= KEY_MAX) {
    res.status(429).json({ error: "rate_limited", message: "Too many tokens made in a short time. Wait 10 minutes, then try again." });
    return;
  }
  if (keysMade.size > 10000) keysMade.clear();
  keysMade.set(who, [...recent, Date.now()]);
  next();
};

router.get("/v1/agent/keys/options", (_req, res) => {
  res.json(keyOptions());
});

router.post("/v1/agent/keys", requireUser, keyLimit,
  pairing(req => createKey(owner(req), { name: req.body?.name, grants: req.body?.grants }), 201));

// Pairing, agent side. Claiming needs no sign-in, so wrong codes are limited per address.
const CLAIM_WINDOW_MS = 10 * 60 * 1000;
const CLAIM_MAX_WRONG = 10;
const wrongCodes = new Map<string, number[]>();
export const resetClaimLimit = () => wrongCodes.clear();

const recentWrong = (address: string) => {
  const recent = (wrongCodes.get(address) ?? []).filter(at => at > Date.now() - CLAIM_WINDOW_MS);
  if (recent.length) wrongCodes.set(address, recent);
  else wrongCodes.delete(address);
  return recent;
};

router.post("/v1/agent/pair/claim", async (req, res) => {
  const address = req.ip || "unknown";
  try {
    if (recentWrong(address).length >= CLAIM_MAX_WRONG) throw failure("rate_limited");
    const body = req.body && typeof req.body === "object" ? req.body : {};
    res.set("Cache-Control", "no-store").json(await claimPairing(body));
  } catch (error) {
    if (error instanceof AgentHttpError && error.code === "code_invalid") {
      if (wrongCodes.size > 10000) wrongCodes.clear();
      wrongCodes.set(address, [...recentWrong(address), Date.now()]);
    }
    fail(res, error);
  }
});

router.post("/v1/agent/pair/status", async (req, res) => {
  try {
    res.set("Cache-Control", "no-store").json(await statusForToken(readBearer(req)));
  } catch (error) {
    fail(res, error);
  }
});

router.put("/v1/agent/snapshots/:app", requireUser, async (req, res) => {
  try {
    res.json({ ok: true, ...(await importLibrary(owner(req), String(req.params.app), req.body?.library ?? req.body)) });
  } catch (error) {
    fail(res, error);
  }
});

router.post("/v1/admin/agent/connections", requireAdmin, async (req, res) => {
  try {
    const email = String(req.body?.email || "").trim().toLowerCase();
    if (!email) {
      res.status(400).json({ error: "email required." });
      return;
    }
    const user = await query(`SELECT id FROM users WHERE lower(email) = $1`, [email]);
    if (!user.rows[0]) {
      res.status(404).json({ error: "User not found." });
      return;
    }
    const created = await createAgentConnection({
      userId: String(user.rows[0].id),
      apps: req.body?.apps,
      write: req.body?.write,
      name: typeof req.body?.name === "string" ? req.body.name : "VM agent"
    });
    res.set("Cache-Control", "no-store").status(201).json(created);
  } catch (error) {
    fail(res, error);
  }
});

export default router;
