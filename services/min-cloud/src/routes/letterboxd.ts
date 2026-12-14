import express, { type Request, type Response, type NextFunction } from "express";
import { z } from "zod";
import { requireUser, type AuthUser } from "../auth.js";
import { check, consent, partnerConfig, PartnerError, syncActions } from "../lib/letterboxd.js";
import {
  acknowledge, disconnect, exchange, read, settings, startLink, status, write
} from "../lib/letterboxd-account.js";
import { readInput } from "../lib/letterboxd-read.js";
import { writeInput } from "../lib/letterboxd-write.js";

const router = express.Router();
router.use((_req, res, next) => {
  res.set("Cache-Control", "no-store");
  next();
});
router.use(requireUser, express.json({ limit: "512kb" }));

const user = (req: Request) => (req as Request & { user: AuthUser }).user.id;
const enabled = () => {
  const config = partnerConfig();
  check(config, 503, "disabled");
  return config;
};

router.get("/status", async (req, res) => {
  res.json(await status(user(req), partnerConfig()));
});
router.post("/authorize", async (req, res) => {
  res.json(await startLink(user(req), enabled(), consent.parse(req.body)));
});
router.post("/exchange", async (req, res) => {
  const { state, code } = z.strictObject({
    state: z.string().regex(/^[a-zA-Z0-9_-]{43}$/), code: z.string().min(1).max(4096)
  }).parse(req.body);
  res.json(await exchange(user(req), enabled(), state, code));
});
router.post("/pause", async (req, res) => {
  const input = z.strictObject({ paused: z.boolean() }).parse(req.body);
  res.json(await settings(user(req), partnerConfig(), input));
});
router.post("/disconnect", async (req, res) => {
  res.json(await disconnect(user(req), partnerConfig()));
});
router.post("/sync", async (req, res) => {
  const input = z.strictObject({ twoWay: z.array(z.enum(syncActions)).max(4) }).parse(req.body);
  res.json(await settings(user(req), partnerConfig(), input));
});
router.get("/read/:resource", async (req, res) => {
  const input = readInput.parse({ ...req.query, resource: req.params.resource });
  res.json(await read(user(req), enabled(), input));
});
router.post("/write", async (req, res) => {
  res.json(await write(user(req), enabled(), writeInput.parse(req.body)));
});
router.post("/acknowledge", async (req, res) => {
  const input = z.strictObject({ operationId: z.uuid(), confirmed: z.literal(true) }).parse(req.body);
  res.json(await acknowledge(user(req), partnerConfig(), input.operationId));
});

// Body-parser errors can contain the raw authorization code. Never forward
// partner exceptions, upstream data or request bodies to the global logger.
router.use((error: unknown, _req: Request, res: Response, _next: NextFunction) => {
  if (error instanceof PartnerError) res.status(error.status).json({ error: error.message });
  else if (error instanceof z.ZodError || error instanceof SyntaxError ||
      (error as { status?: number })?.status === 413) res.status(400).json({ error: "invalid_request" });
  else res.status(503).json({ error: "unavailable" });
});
export default router;
