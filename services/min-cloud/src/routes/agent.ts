import { Router, type Request } from "express";
import { requireAdmin, requireUser, type AuthUser } from "../auth.js";
import {
  AgentHttpError,
  createAgentConnection,
  describeTools,
  invokeForToken,
  listToolsForToken,
  parseInvoke
} from "../lib/agent.js";
import { query } from "../db.js";
import { importLibrary } from "../lib/agent-library.js";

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

router.get("/v1/agent/connections", requireUser, async (req, res) => {
  const result = await query(
    `SELECT id, name, scopes, created_at, last_used_at, revoked_at
     FROM agent_connections WHERE user_id = $1 ORDER BY created_at DESC`, [owner(req)]
  );
  res.json({ connections: result.rows });
});

router.delete("/v1/agent/connections/:id", requireUser, async (req, res) => {
  const result = await query(
    `UPDATE agent_connections SET revoked_at = NOW() WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`,
    [req.params.id, owner(req)]
  );
  if (!result.rowCount) {
    res.status(404).json({ error: "Connection not found." });
    return;
  }
  res.json({ ok: true });
});

router.put("/v1/agent/snapshots/:app", requireUser, async (req, res) => {
  try {
    await importLibrary(owner(req), String(req.params.app), req.body?.library ?? req.body);
    res.json({ ok: true });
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
