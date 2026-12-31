import { isDeepStrictEqual } from "node:util";
import type { PoolClient } from "pg";
import { z } from "zod";
import { query } from "../db.js";
import { AgentError } from "./agent-protocol.js";
import { movieIdFromTmdb } from "./passwords.js";
import type { ItemInput, MatchedItem } from "./user-list-match.js";

// Every list read and write, for the app's endpoints and the agent tools alike. Each function
// takes the owner and answers "not found" for anyone else's list, so callers cannot forget to check.

export const MAX_LIST_ENTRIES = 2000;

type Reader = { query: (text: string, params?: unknown[]) => Promise<{ rows: any[]; rowCount: number | null }> };
export type Actor = { kind: "user" } | { kind: "agent"; connectionId: string };

const notFound = () => new AgentError("not_found", "That list wasn't found.", 404);
const invalid = (message: string) => new AgentError("invalid_input", message);

const text = (max: number) => z.string().trim().min(1).max(max);
const optionalText = (max: number) => text(max).nullable().optional();
const link = z.string().trim().max(2000).refine(value => {
  try {
    return ["http:", "https:"].includes(new URL(value).protocol);
  } catch {
    return false;
  }
}, "Expected an http or https link").nullable().optional();
const uuid = z.uuid().transform(value => value.toLowerCase());
const tmdbId = z.number().int().positive().max(2_147_483_647);
const year = z.number().int().min(1870).max(2200);

const entryFields = {
  rank: z.number().int().min(1).max(100_000).nullable().optional(),
  position: z.number().finite().optional(),
  picker: optionalText(200),
  category: optionalText(200),
  note: optionalText(5000),
  sourceTitle: optionalText(500),
  sourceUrl: link
};
const film = {
  movieId: optionalText(200),
  tmdbId: tmdbId.nullable().optional(),
  title: optionalText(300),
  year: year.nullable().optional(),
  posterPath: optionalText(500)
};

export const newEntry = z.strictObject({ id: uuid.optional(), ...film, ...entryFields })
  .refine(entry => entry.movieId || entry.tmdbId != null || entry.title, "Give a movieId, tmdbId or title");
export const newEntries = z.array(newEntry).min(1).max(MAX_LIST_ENTRIES);

const listFields = {
  description: optionalText(5000),
  isRanked: z.boolean().optional(),
  seriesId: optionalText(120),
  editionLabel: optionalText(60),
  sourceUrl: link
};
export const newList = z.strictObject({
  id: uuid.optional(),
  app: z.literal("mov").optional(),
  title: text(200),
  ...listFields,
  entries: z.array(newEntry).max(MAX_LIST_ENTRIES).optional()
});
export const listPatch = z.strictObject({ title: text(200).optional(), ...listFields });
export const entryPatch = z.strictObject({ ...film, ...entryFields })
  .refine(patch => Object.keys(patch).length > 0, "Supply a change")
  .refine(patch => patch.movieId || patch.tmdbId != null || patch.title || (patch.year == null && patch.posterPath == null),
    "Give a movieId, tmdbId or title to change the film");
export const entryOrder = z.array(uuid).min(1).max(MAX_LIST_ENTRIES);

export type NewEntry = z.infer<typeof newEntry>;
export type NewList = z.infer<typeof newList>;
export type ListPatch = z.infer<typeof listPatch>;
export type EntryPatch = z.infer<typeof entryPatch>;

/** Validate with a message that names the field, in the error shape agents and apps already read. */
export function parse<T>(schema: z.ZodType<T>, value: unknown): T {
  const result = schema.safeParse(value);
  if (result.success) return result.data;
  const issue = result.error.issues[0];
  const where = issue.path.join(".");
  throw invalid(`${where ? `${where}: ` : ""}${issue.message}.`);
}

/** A list id from a URL or an agent. Anything that is not a UUID cannot be a list. */
export function listId(value: unknown) {
  const result = uuid.safeParse(value);
  if (!result.success) throw notFound();
  return result.data;
}

const LIST_COLUMNS = `l.id, l.app, l.title, l.description, l.visibility, l.is_ranked, l.series_id, l.edition_label,
  l.source_url, l.created_by, l.created_by_agent_id, l.revision, l.created_at, l.updated_at, l.deleted_at`;
const LIST_COUNTS = `
  (SELECT COUNT(*)::int FROM user_list_entries e WHERE e.list_id = l.id AND e.deleted_at IS NULL) AS entry_count,
  (SELECT COUNT(*)::int FROM user_list_entries e
    WHERE e.list_id = l.id AND e.deleted_at IS NULL AND e.tmdb_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM mov_movies m WHERE m.id = e.movie_id)) AS unmatched_count`;

const mapList = (row: Record<string, any>) => ({
  id: row.id as string,
  app: row.app as string,
  title: row.title as string,
  description: row.description as string | null,
  visibility: row.visibility as string,
  isRanked: row.is_ranked as boolean,
  seriesId: row.series_id as string | null,
  editionLabel: row.edition_label as string | null,
  sourceUrl: row.source_url as string | null,
  createdBy: row.created_by as string,
  createdByAgentId: row.created_by_agent_id as string | null,
  revision: Number(row.revision),
  entryCount: Number(row.entry_count),
  unmatchedCount: Number(row.unmatched_count),
  createdAt: row.created_at as Date,
  updatedAt: row.updated_at as Date,
  deletedAt: row.deleted_at as Date | null
});
export type UserList = ReturnType<typeof mapList>;

const mapEntry = (row: Record<string, any>) => {
  const snapshot = row.item_snapshot;
  const tmdb = row.catalog_tmdb_id ?? row.tmdb_id;
  return {
    id: row.id as string,
    movieId: (row.catalog_id ?? (tmdb == null ? row.movie_id : movieIdFromTmdb(tmdb))) as string | null,
    tmdbId: tmdb as number | null,
    inCatalog: row.catalog_id != null,
    matched: row.catalog_id != null || tmdb != null,
    title: (row.catalog_title ?? snapshot.title) as string,
    year: (row.catalog_year ?? snapshot.year ?? null) as number | null,
    posterPath: (row.catalog_poster ?? snapshot.posterPath ?? null) as string | null,
    backdropPath: (row.catalog_backdrop ?? snapshot.backdropPath ?? null) as string | null,
    overview: (row.catalog_overview ?? snapshot.overview ?? null) as string | null,
    rank: row.rank as number | null,
    position: Number(row.position),
    picker: row.picker as string | null,
    category: row.category as string | null,
    note: row.note as string | null,
    sourceTitle: row.source_title as string | null,
    sourceUrl: row.source_url as string | null,
    addedBy: row.added_by as string,
    createdAt: row.created_at as Date,
    updatedAt: row.updated_at as Date
  };
};
export type UserListEntry = ReturnType<typeof mapEntry>;

/** Every list of this owner, deleted ones included, so a device can compare revisions and drop what is gone. */
export async function listLists(db: Reader, ownerId: string, app = "mov") {
  const { rows } = await db.query(
    `SELECT ${LIST_COLUMNS}, ${LIST_COUNTS} FROM user_lists l
     WHERE l.owner_id = $1 AND l.app = $2 ORDER BY l.created_at, l.id`, [ownerId, app]
  );
  return rows.map(mapList);
}

async function readList(db: Reader, ownerId: string, id: string, includeDeleted = false) {
  const { rows } = await db.query(
    `SELECT ${LIST_COLUMNS}, ${LIST_COUNTS} FROM user_lists l
     WHERE l.id = $1 AND l.owner_id = $2 AND ($3 OR l.deleted_at IS NULL)`, [id, ownerId, includeDeleted]
  );
  if (!rows[0]) throw notFound();
  return mapList(rows[0]);
}

/** Refuse someone else's list before doing slower work for it, such as asking TMDB. */
export async function requireOwnedList(ownerId: string, id: string) {
  const { rowCount } = await query(
    "SELECT 1 FROM user_lists WHERE id = $1 AND owner_id = $2 AND deleted_at IS NULL", [id, ownerId]
  );
  if (!rowCount) throw notFound();
}

export async function getList(db: Reader, ownerId: string, id: string, includeDeleted = false) {
  // The list is read before its entries. A write between the two leaves an older revision with
  // newer entries, which a device corrects on its next pull; the other order would hide the change.
  const list = await readList(db, ownerId, id, includeDeleted);
  const { rows } = await db.query(
    `SELECT e.*, m.id AS catalog_id, m.tmdb_id AS catalog_tmdb_id, m.title AS catalog_title, m.year AS catalog_year,
            m.poster_path AS catalog_poster, m.backdrop_path AS catalog_backdrop, m.overview AS catalog_overview
     FROM user_list_entries e
     LEFT JOIN mov_movies m ON m.id = CASE WHEN e.tmdb_id IS NULL THEN e.movie_id
       ELSE (SELECT t.id FROM mov_movies t WHERE t.tmdb_id = e.tmdb_id) END
     WHERE e.list_id = $1 AND e.deleted_at IS NULL ORDER BY e.position, e.created_at, e.id`, [id]
  );
  return { list, entries: rows.map(mapEntry) };
}

async function lockList(db: PoolClient, ownerId: string, id: string) {
  const { rows } = await db.query(
    "SELECT revision FROM user_lists WHERE id = $1 AND owner_id = $2 AND deleted_at IS NULL FOR UPDATE", [id, ownerId]
  );
  if (!rows[0]) throw notFound();
}

const bump = (db: PoolClient, id: string) =>
  db.query("UPDATE user_lists SET revision = revision + 1, updated_at = NOW() WHERE id = $1", [id]);

export type Duplicate = { id: string | null; existingId: string; title: string };
export type Unmatched = { id: string; title: string; year: number | null } & NonNullable<MatchedItem["unmatched"]>;

type Added = { added: string[]; duplicates: Duplicate[]; unmatched: Unmatched[] };

async function insertEntries(
  db: PoolClient, id: string, entries: NewEntry[], items: MatchedItem[], actor: Actor
): Promise<Added> {
  const known = await db.query(
    `SELECT id, item_key, COALESCE(picker, '') AS picker, COALESCE(category, '') AS category, position, deleted_at
     FROM user_list_entries WHERE list_id = $1`, [id]
  );
  const slot = (key: string, picker?: string | null, category?: string | null) =>
    JSON.stringify([key, picker ?? "", category ?? ""]);
  const ids = new Set<string>(known.rows.map(row => row.id));
  const live = known.rows.filter(row => !row.deleted_at);
  const taken = new Map<string, string>(live.map(row => [slot(row.item_key, row.picker, row.category), row.id]));
  let last = live.reduce((max, row) => Math.max(max, Number(row.position)), 0);
  let count = live.length;

  const result: Added = { added: [], duplicates: [], unmatched: [] };
  for (const [index, entry] of entries.entries()) {
    const item = items[index];
    // The same entry sent again after a lost reply.
    if (entry.id && ids.has(entry.id)) {
      result.duplicates.push({ id: entry.id, existingId: entry.id, title: item.snapshot.title });
      continue;
    }
    const key = slot(item.itemKey, entry.picker, entry.category);
    const existing = taken.get(key);
    if (existing) {
      result.duplicates.push({ id: entry.id ?? null, existingId: existing, title: item.snapshot.title });
      continue;
    }
    if (++count > MAX_LIST_ENTRIES) throw invalid(`A list holds at most ${MAX_LIST_ENTRIES} entries.`);
    const position = entry.position ?? last + 1;
    last = Math.max(last, position);
    const inserted = await db.query(
      `INSERT INTO user_list_entries (id, list_id, item_key, movie_id, tmdb_id, item_snapshot, rank, position,
                                      picker, category, note, source_title, source_url, added_by)
       VALUES (COALESCE($1::uuid, gen_random_uuid()),$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14)
       ON CONFLICT (id) DO NOTHING RETURNING id`,
      [
        entry.id ?? null, id, item.itemKey, item.movieId, item.tmdbId, item.snapshot, entry.rank ?? null, position,
        entry.picker ?? null, entry.category ?? null, entry.note ?? null, entry.sourceTitle ?? null,
        entry.sourceUrl ?? null, actor.kind
      ]
    );
    const entryId = inserted.rows[0]?.id as string | undefined;
    if (!entryId) throw new AgentError("conflict", "That entry id is already in use. Send a new one.", 409);
    ids.add(entryId);
    taken.set(key, entryId);
    result.added.push(entryId);
    if (item.unmatched) {
      result.unmatched.push({ id: entryId, title: item.snapshot.title, year: item.snapshot.year, ...item.unmatched });
    }
  }
  return result;
}

/**
 * Make a list with its entries, all or nothing. Sending the same id or key again returns the
 * list it made the first time, even if that list has since been deleted.
 */
export async function createList(
  db: PoolClient, ownerId: string, input: NewList, items: MatchedItem[], actor: Actor, idempotencyKey: string | null = null
) {
  // Two copies of one request arriving together must not both find nothing.
  await db.query("SELECT id FROM users WHERE id = $1 FOR UPDATE", [ownerId]);
  const again = await db.query(
    `SELECT id FROM user_lists WHERE owner_id = $1 AND (id = $2 OR idempotency_key = $3) LIMIT 1`,
    [ownerId, input.id ?? null, idempotencyKey]
  );
  if (again.rows[0]) {
    return { created: false, id: again.rows[0].id as string, added: [], duplicates: [], unmatched: [] };
  }
  const inserted = await db.query(
    `INSERT INTO user_lists (id, owner_id, app, title, description, is_ranked, series_id, edition_label, source_url,
                             created_by, created_by_agent_id, idempotency_key)
     VALUES (COALESCE($1::uuid, gen_random_uuid()),$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
     ON CONFLICT (id) DO NOTHING RETURNING id`,
    [
      input.id ?? null, ownerId, input.app ?? "mov", input.title, input.description ?? null, input.isRanked ?? false,
      input.seriesId ?? null, input.editionLabel ?? null, input.sourceUrl ?? null, actor.kind,
      actor.kind === "agent" ? actor.connectionId : null, idempotencyKey
    ]
  );
  const id = inserted.rows[0]?.id as string | undefined;
  if (!id) throw new AgentError("conflict", "That list id is already in use. Send a new one.", 409);
  return { created: true, id, ...await insertEntries(db, id, input.entries ?? [], items, actor) };
}

export async function addEntries(
  db: PoolClient, ownerId: string, id: string, entries: NewEntry[], items: MatchedItem[], actor: Actor
) {
  await lockList(db, ownerId, id);
  const result = await insertEntries(db, id, entries, items, actor);
  if (result.added.length) await bump(db, id);
  return result;
}

const listColumns: Record<keyof ListPatch, string> = {
  title: "title", description: "description", isRanked: "is_ranked", seriesId: "series_id",
  editionLabel: "edition_label", sourceUrl: "source_url"
};
const entryColumns = {
  rank: "rank", position: "position", picker: "picker", category: "category", note: "note",
  sourceTitle: "source_title", sourceUrl: "source_url"
} as const;

/** Set only the columns that differ, so replaying a patch does not count as a change. */
async function setColumns(db: PoolClient, table: string, id: string, values: Record<string, unknown>) {
  const columns = Object.keys(values);
  if (!columns.length) return false;
  const { rowCount } = await db.query(
    `UPDATE ${table} SET ${columns.map((column, i) => `${column} = $${i + 2}`).join(", ")}, updated_at = NOW()
     WHERE id = $1 AND (${columns.map((column, i) => `${column} IS DISTINCT FROM $${i + 2}`).join(" OR ")})`,
    [id, ...Object.values(values)]
  );
  return Boolean(rowCount);
}

const pick = (columns: Record<string, string>, patch: Record<string, unknown>) => Object.fromEntries(
  Object.entries(columns).filter(([key]) => patch[key] !== undefined).map(([key, column]) => [column, patch[key]])
);

/** Whether a patch names a film, which means the entry has to be matched again. */
export const namesFilm = (patch: EntryPatch): patch is EntryPatch & ItemInput =>
  Boolean(patch.movieId || patch.tmdbId != null || patch.title);

export type Changes = {
  list?: ListPatch;
  /** `item` is the matched film when the patch names one. */
  entries?: { id: string; patch: EntryPatch; item?: MatchedItem }[];
  remove?: string[];
  order?: string[];
};

/** Apply any mix of edits as one change: all of it lands, with one new revision, or none does. */
export async function changeList(db: PoolClient, ownerId: string, id: string, changes: Changes) {
  await lockList(db, ownerId, id);
  let changed = await setColumns(db, "user_lists", id, pick(listColumns, changes.list ?? {}));

  const { rows } = await db.query(
    "SELECT id, deleted_at FROM user_list_entries WHERE list_id = $1 ORDER BY position, created_at, id", [id]
  );
  const all = new Set<string>(rows.map(row => row.id));
  const live = new Set<string>(rows.filter(row => !row.deleted_at).map(row => row.id));
  const missing = () => new AgentError("not_found", "That entry wasn't found in this list.", 404);

  for (const entryId of changes.remove ?? []) {
    if (!all.has(entryId)) throw missing();
    if (!live.delete(entryId)) continue;
    await db.query("UPDATE user_list_entries SET deleted_at = NOW(), updated_at = NOW() WHERE id = $1", [entryId]);
    changed = true;
  }
  for (const { id: entryId, patch, item } of changes.entries ?? []) {
    if (!live.has(entryId)) throw missing();
    const values: Record<string, unknown> = pick(entryColumns, patch);
    if (item) {
      Object.assign(values, {
        item_key: item.itemKey, movie_id: item.movieId, tmdb_id: item.tmdbId, item_snapshot: item.snapshot
      });
    }
    try {
      if (await setColumns(db, "user_list_entries", entryId, values)) changed = true;
    } catch (error) {
      if ((error as { code?: string }).code !== "23505") throw error;
      throw new AgentError("conflict", "That film is already in this list for that picker and category.", 409);
    }
  }
  if (changes.order) {
    if (changes.order.some(entryId => !all.has(entryId))) throw missing();
    // Entries the caller did not know about, such as ones an agent just added, keep their order at the end.
    const order = [...new Set([...changes.order, ...rows.map(row => row.id as string)])].filter(entryId => live.has(entryId));
    const moved = await db.query(
      `UPDATE user_list_entries e SET position = o.position, updated_at = NOW()
       FROM unnest($1::uuid[]) WITH ORDINALITY AS o(id, position)
       WHERE e.id = o.id AND e.position IS DISTINCT FROM o.position`, [order]
    );
    if (moved.rowCount) changed = true;
  }
  if (changed) await bump(db, id);
  return changed;
}

export async function deleteList(db: PoolClient, ownerId: string, id: string) {
  const { rows } = await db.query(
    "SELECT deleted_at FROM user_lists WHERE id = $1 AND owner_id = $2 FOR UPDATE", [id, ownerId]
  );
  if (!rows[0]) throw notFound();
  if (rows[0].deleted_at) return false;
  await db.query("UPDATE user_lists SET deleted_at = NOW() WHERE id = $1", [id]);
  await bump(db, id);
  return true;
}

// Undo for agent writes. A write records the rows it changed as they were, plus the revision it
// left behind; undoing puts those rows back as long as nothing has changed the list since.

const STATE_COLUMNS = ["item_key", "movie_id", "tmdb_id", "item_snapshot", "rank", "position", "picker", "category",
  "note", "source_title", "source_url", "deleted_at"];
const LIST_STATE_COLUMNS = [...Object.values(listColumns), "deleted_at"];

type Row = Record<string, unknown> & { id: string };
export type ListState = { revision: number; list: Record<string, unknown>; entries: Map<string, Row> };

/** Locks the list, so what is captured is still true when the caller writes. */
export async function captureState(db: PoolClient, ownerId: string, id: string): Promise<ListState | null> {
  const list = await db.query(
    `SELECT revision, ${LIST_STATE_COLUMNS.join(", ")} FROM user_lists WHERE id = $1 AND owner_id = $2 FOR UPDATE`,
    [id, ownerId]
  );
  if (!list.rows[0]) return null;
  const { revision, ...fields } = list.rows[0];
  const entries = await db.query(
    `SELECT id, ${STATE_COLUMNS.join(", ")} FROM user_list_entries WHERE list_id = $1`, [id]
  );
  return { revision: Number(revision), list: fields, entries: new Map(entries.rows.map(row => [row.id, row])) };
}

/** What undo needs, from the state on each side of a write. `before` is null when the write made the list. */
export function undoPatches(id: string, before: ListState | null, after: ListState) {
  const changedEntries = before
    ? [...before.entries.values()].filter(row => !isDeepStrictEqual(row, after.entries.get(row.id))) : [];
  return {
    before: {
      listId: id, revision: before?.revision ?? null, list: before?.list ?? null, entries: changedEntries,
      added: before ? [...after.entries.keys()].filter(entryId => !before.entries.has(entryId)) : []
    },
    after: { listId: id, revision: after.revision }
  };
}

type UndoRecord = {
  id: string;
  before: { listId: string; revision: number | null; list: Record<string, unknown> | null; entries: Row[]; added: string[] };
  after: { listId: string; revision: number };
};

export async function undoListWrite(db: PoolClient, ownerId: string, record: UndoRecord) {
  const { before, after } = record;
  const id = after.listId;
  const current = await db.query(
    "SELECT revision FROM user_lists WHERE id = $1 AND owner_id = $2 FOR UPDATE", [id, ownerId]
  );
  if (!current.rows[0]) throw notFound();
  if (Number(current.rows[0].revision) !== after.revision) {
    throw new AgentError("conflict", "That list changed since this write, so it can't be undone.", 409);
  }
  if (!before.list) {
    await db.query("UPDATE user_lists SET deleted_at = NOW() WHERE id = $1", [id]);
  } else {
    await db.query(
      `UPDATE user_lists SET ${LIST_STATE_COLUMNS.map((column, i) => `${column} = $${i + 2}`).join(", ")} WHERE id = $1`,
      [id, ...LIST_STATE_COLUMNS.map(column => before.list![column])]
    );
    // Clear every affected row first: restored rows may trade places under the one-per-film index.
    await db.query(
      "UPDATE user_list_entries SET deleted_at = NOW(), updated_at = NOW() WHERE list_id = $1 AND id = ANY($2)",
      [id, [...before.added, ...before.entries.map(row => row.id)]]
    );
    for (const row of before.entries) {
      await db.query(
        `UPDATE user_list_entries SET ${STATE_COLUMNS.map((column, i) => `${column} = $${i + 3}`).join(", ")}
         WHERE id = $1 AND list_id = $2`, [row.id, id, ...STATE_COLUMNS.map(column => row[column])]
      );
    }
  }
  await bump(db, id);
  // The list now reads as it did before that write, so the write before it can be undone next.
  if (before.revision != null) {
    await db.query(
      `UPDATE agent_undo SET after = jsonb_set(after, '{revision}', to_jsonb($3::bigint))
       WHERE after->>'listId' = $1 AND (after->>'revision')::bigint = $2 AND undone_at IS NULL AND id <> $4`,
      [id, before.revision, after.revision + 1, record.id]
    );
  }
}
