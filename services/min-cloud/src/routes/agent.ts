import { Router, type Request } from "express";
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
  res.json({ cli: "/min-agent.mjs", account: "/#account", catalog: "/tools", invoke: "/invoke", tools: describeTools() });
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
     FROM agent_connections WHERE user_id = $1 AND revoked_at IS NULL ORDER BY created_at DESC`, [owner(req)]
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

router.post("/v1/agent/connections", requireUser, async (req, res) => {
  try {
    const created = await createAgentConnection({
      userId: owner(req),
      apps: req.body?.apps,
      write: req.body?.write,
      name: typeof req.body?.name === "string" ? req.body.name : "VM agent"
    });
    res.set("Cache-Control", "no-store").status(201).json(created);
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
