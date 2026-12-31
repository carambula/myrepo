import { Router, type Request, type Response } from "express";
import { requireUser, type AuthUser } from "../auth.js";
import { query, withTransaction } from "../db.js";
import { AgentError } from "../lib/agent-protocol.js";
import { matchItems } from "../lib/user-list-match.js";
import {
  addEntries, changeList, createList, deleteList, entryOrder, entryPatch, getList, listId, listLists, listPatch,
  namesFilm, newEntries, newEntry, newList, parse, requireOwnedList, type Actor
} from "../lib/user-lists.js";

// A signed-in person's own lists. Agents use the movie list tools, which call the same module.
const router = Router();
router.use(requireUser);

const user: Actor = { kind: "user" };
const owner = (req: Request) => (req as Request & { user: AuthUser }).user.id;

const handle = (run: (req: Request, res: Response) => Promise<unknown>) => async (req: Request, res: Response) => {
  try {
    const body = await run(req, res);
    res.set("Cache-Control", "no-store").json(body);
  } catch (error) {
    if (!(error instanceof AgentError)) throw error;
    res.status(error.status).json(error.toJSON());
  }
};

router.get("/", handle(async req => {
  if (req.query.app !== undefined && req.query.app !== "mov") {
    throw new AgentError("invalid_input", "Lists are available for mov only.");
  }
  return { lists: await listLists({ query }, owner(req)) };
}));

router.post("/", handle(async (req, res) => {
  const input = parse(newList, req.body);
  const key = req.header("idempotency-key")?.trim().slice(0, 200) || null;
  const items = await matchItems(input.entries ?? []);
  const { id, created, ...outcome } = await withTransaction(db => createList(db, owner(req), input, items, user, key));
  res.status(created ? 201 : 200);
  return { created, ...await getList({ query }, owner(req), id, true), ...outcome };
}));

router.get("/:id", handle(req => getList({ query }, owner(req), listId(req.params.id))));

router.patch("/:id", handle(async req => {
  const id = listId(req.params.id);
  const patch = parse(listPatch, req.body);
  const changed = await withTransaction(db => changeList(db, owner(req), id, { list: patch }));
  return { changed, list: (await getList({ query }, owner(req), id)).list };
}));

router.delete("/:id", handle(async req => {
  const id = listId(req.params.id);
  return { ok: true, deleted: await withTransaction(db => deleteList(db, owner(req), id)) };
}));

router.post("/:id/entries", handle(async req => {
  const id = listId(req.params.id);
  const entries = Array.isArray(req.body?.entries) ? parse(newEntries, req.body.entries) : [parse(newEntry, req.body)];
  await requireOwnedList(owner(req), id);
  const items = await matchItems(entries);
  const outcome = await withTransaction(db => addEntries(db, owner(req), id, entries, items, user));
  return { ...outcome, list: (await getList({ query }, owner(req), id)).list };
}));

// Before "/:entryId", or "order" would be read as an entry id.
router.put("/:id/entries/order", handle(async req => {
  const id = listId(req.params.id);
  const order = parse(entryOrder, req.body?.entryIds);
  return { changed: await withTransaction(db => changeList(db, owner(req), id, { order })) };
}));

router.patch("/:id/entries/:entryId", handle(async req => {
  const id = listId(req.params.id);
  const entryId = listId(req.params.entryId);
  const patch = parse(entryPatch, req.body);
  await requireOwnedList(owner(req), id);
  const item = namesFilm(patch) ? (await matchItems([patch]))[0] : undefined;
  return { changed: await withTransaction(db => changeList(db, owner(req), id, { entries: [{ id: entryId, patch, item }] })) };
}));

router.delete("/:id/entries/:entryId", handle(async req => {
  const id = listId(req.params.id);
  const entryId = listId(req.params.entryId);
  return { changed: await withTransaction(db => changeList(db, owner(req), id, { remove: [entryId] })) };
}));

export default router;
