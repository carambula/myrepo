import type { PoolClient } from "pg";
import { z } from "zod";
import { AgentError } from "./agent-protocol.js";
import { matchItems } from "./user-list-match.js";
import {
  addEntries, captureState, changeList, createList, deleteList, entryOrder, entryPatch, getList, listId, listLists,
  listPatch, namesFilm, newEntries, newList, parse, requireOwnedList, undoPatches, type Changes, type Duplicate,
  type Unmatched, type UserList
} from "./user-lists.js";

type Input = Record<string, unknown>;
type Connection = { id: string; userId: string };
type Outcome = {
  result: Input;
  /** Present when the call changed something. */
  change?: { summary: string; before: object; after: object };
};
type Run = (db: PoolClient) => Promise<Outcome>;

const entryId = z.uuid("Expected an entry id from get_movie_list").transform(value => value.toLowerCase());
const entryEdits = z.array(z.looseObject({ id: entryId }));
const entryIds = z.array(entryId);

const films = (count: number) => `${count} ${count === 1 ? "film" : "films"}`;
const describe = (list: UserList, outcome: { added: string[]; duplicates: Duplicate[]; unmatched: Unmatched[] }) => ({
  list, addedCount: outcome.added.length, duplicates: outcome.duplicates, unmatched: outcome.unmatched
});

/**
 * Check a list call and look up the films it names, then return the part that needs the
 * database transaction. Looking films up can wait on TMDB, so no lock may be held yet.
 */
const calls: Record<string, (connection: Connection, input: Input) => Promise<Run> | Run> = {
  list_movie_lists: ({ userId }) => async db => ({
    result: { lists: (await listLists(db, userId)).filter(list => !list.deletedAt) }
  }),

  get_movie_list: ({ userId }, { id, limit = 200, offset = 0 }) => async db => {
    const { list, entries } = await getList(db, userId, listId(id));
    const end = Number(offset) + Number(limit);
    return {
      result: { list, entries: entries.slice(Number(offset), end), total: entries.length,
        nextOffset: end < entries.length ? end : null }
    };
  },

  create_movie_list: async ({ id: connectionId, userId }, { idempotencyKey, ...input }) => {
    const wanted = parse(newList, input);
    const items = await matchItems(wanted.entries ?? []);
    return async db => {
      const { id, created, ...outcome } = await createList(
        db, userId, wanted, items, { kind: "agent", connectionId }, idempotencyKey ? String(idempotencyKey).slice(0, 200) : null
      );
      const { list } = await getList(db, userId, id, true);
      if (list.deletedAt) {
        throw new AgentError("conflict", "The list made with that idempotencyKey was deleted. Use a new key to make another.", 409);
      }
      const result = { created, ...describe(list, outcome) };
      if (!created) return { result };
      return {
        result,
        change: { summary: `Created list ${list.title}`, ...undoPatches(id, null, (await captureState(db, userId, id))!) }
      };
    };
  },

  add_movie_list_entries: async ({ id: connectionId, userId }, input) => {
    const id = listId(input.id);
    const entries = parse(newEntries, input.entries);
    await requireOwnedList(userId, id);
    const items = await matchItems(entries);
    return edit(userId, id, async db => {
      const outcome = await addEntries(db, userId, id, entries, items, { kind: "agent", connectionId });
      return list => ({ result: describe(list, outcome), summary: `Added ${films(outcome.added.length)} to ${list.title}` });
    });
  },

  update_movie_list: async ({ userId }, input) => {
    const id = listId(input.id);
    const { id: _, entries, removeEntryIds, entryOrder: order, ...fields } = input;
    const changes: Changes = { list: parse(listPatch, fields) };
    if (removeEntryIds) changes.remove = parse(entryIds, removeEntryIds);
    if (order) changes.order = parse(entryOrder, order);
    await requireOwnedList(userId, id);
    const unmatched: Unmatched[] = [];
    if (entries) {
      const edits = parse(entryEdits, entries).map(({ id, ...patch }) => ({ id, patch: parse(entryPatch, patch) }));
      const renamed = edits.filter(({ patch }) => namesFilm(patch));
      const items = await matchItems(renamed.map(({ patch }) => patch));
      const found = new Map(renamed.map((edit, index) => [edit, items[index]]));
      changes.entries = edits.map(edit => ({ ...edit, item: found.get(edit) }));
      for (const [edit, item] of found) {
        if (item.unmatched) unmatched.push({ id: edit.id, title: item.snapshot.title, year: item.snapshot.year, ...item.unmatched });
      }
    }
    return edit(userId, id, async db => {
      await changeList(db, userId, id, changes);
      return list => ({ result: { list, unmatched }, summary: `Updated list ${list.title}` });
    });
  },

  delete_movie_list: ({ userId }, input) => {
    const id = listId(input.id);
    return edit(userId, id, async db => {
      await getList(db, userId, id);
      await deleteList(db, userId, id);
      return list => ({ result: { deleted: { id, title: list.title } }, summary: `Deleted list ${list.title}` });
    });
  }
};

/** Run a write between two snapshots of the list, so undo gets exactly the rows that changed. */
const edit = (
  userId: string, id: string, write: (db: PoolClient) => Promise<(list: UserList) => { result: Input; summary: string }>
): Run => async db => {
  const before = await captureState(db, userId, id);
  const finish = await write(db);
  const after = (await captureState(db, userId, id))!;
  const { result, summary } = finish((await getList(db, userId, id, true)).list);
  if (after.revision === before?.revision) return { result };
  return { result, change: { summary, ...undoPatches(id, before, after) } };
};

export const isListTool = (name: string) => Object.hasOwn(calls, name);
export const prepareListCall = async (connection: Connection, name: string, input: Input) => calls[name](connection, input);
