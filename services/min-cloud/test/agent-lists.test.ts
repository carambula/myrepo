import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import express from "express";
import pg from "pg";
import { remoteClient } from "../public/min-agent.mjs";
import { toolByName, validateInput } from "../src/lib/agent-protocol.js";
import type { FilmLookup } from "../src/lib/user-list-match.js";

const bigPicture = {
  title: "The Big Picture — Underseen & Underrated Movies of 2026",
  description: "Sean Fennessey and Amanda Dobbins' underseen and underrated picks.",
  isRanked: true,
  seriesId: "big-picture-underseen",
  editionLabel: "2026",
  sourceUrl: "https://letterboxd.com/carambula/list/the-big-picture-underseen-underrated-movies/",
  entries: [
    { title: "NAZA", year: 2026, picker: "Amanda Dobbins", category: "underseen", rank: 1, position: 1 },
    { title: "Teenage Sex and Death at Camp Miasma", year: 2026, picker: "Amanda Dobbins", category: "underseen", rank: 2, position: 2 },
    { title: "Queen at Sea", year: 2026, picker: "Sean Fennessey + Amanda Dobbins", category: "honorable-mention", position: 21 }
  ]
};

test("list tools check nested entries and name the bad field", () => {
  const create = toolByName("create_movie_list")!;
  validateInput(create, bigPicture);
  const refuses = (entries: unknown, message: RegExp) =>
    assert.throws(() => validateInput(create, { title: "x", entries }), message);
  refuses("Heat", /Invalid entries\. Expected array/);
  refuses([], /Invalid entries/);
  refuses(["Heat"], /Invalid entries\[0\]/);
  refuses([{ title: "Heat" }, { title: "Heat", rank: "1" }], /Invalid entries\[1\]\.rank/);
  refuses([{ title: "Heat", stars: 5 }], /Unknown field: entries\[0\]\.stars/);
  assert.throws(() => validateInput(toolByName("update_movie_list")!, { id: "x", entries: [{ rank: 1 }] }), /Missing entries\[0\]\.id/);
  assert.throws(() => validateInput(toolByName("update_movie_list")!, { id: "x" }), /Supply a change/);
  assert.throws(() => validateInput(toolByName("delete_movie_list")!, { id: "x", confirm: false }), { code: "confirmation_required" });
});

const database = process.env.MIN_AGENT_TEST_DATABASE_URL;
const dbTest = (name: string, run: () => Promise<void>) => test(name, { skip: !database }, run);

let base: string;
let query: typeof import("../src/db.js").query;
let matchItems: typeof import("../src/lib/user-list-match.js").matchItems;
let owner: string;
let stranger: string;
let writer: ReturnType<typeof remoteClient>;
let reader: ReturnType<typeof remoteClient>;
let otherAgent: ReturnType<typeof remoteClient>;
let writerToken: string;
let cleanup = async () => {};

const api = async (token: string, method: string, path: string, body?: unknown, headers: Record<string, string> = {}) => {
  const response = await fetch(`${base}/v1/me/lists${path}`, {
    method, headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", ...headers },
    body: body === undefined ? undefined : JSON.stringify(body)
  });
  return { status: response.status, body: await response.json() as any };
};

before(async () => {
  if (!database) return;
  const schema = `lists_${randomUUID().replaceAll("-", "")}`;
  const admin = new pg.Client({ connectionString: database });
  await admin.connect();
  await admin.query(`CREATE SCHEMA ${schema}`);
  const url = new URL(database);
  url.searchParams.set("options", `-csearch_path=${schema}`);
  process.env.DATABASE_URL = url.href;
  delete process.env.TMDB_API_KEY;
  const db = await import("../src/db.js");
  query = db.query;
  const { runMigrations, defaultMigrationsDir } = await import("../src/migrate.js");
  // Test files run in parallel and CREATE EXTENSION races across schemas of one database.
  await admin.query("SELECT pg_advisory_lock(4732)");
  await runMigrations(defaultMigrationsDir()).finally(() => admin.query("SELECT pg_advisory_unlock(4732)"));
  const { createSession, createUser } = await import("../src/auth.js");
  const { default: agentRouter } = await import("../src/routes/agent.js");
  const { default: listsRouter } = await import("../src/routes/lists.js");
  ({ matchItems } = await import("../src/lib/user-list-match.js"));
  const server = express().use(express.json({ limit: "20mb" })).use(agentRouter).use("/v1/me/lists", listsRouter)
    .listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  base = `http://127.0.0.1:${address.port}`;
  cleanup = async () => {
    server.close();
    await db.closePool();
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  };

  const account = async () => {
    const user = await createUser({ email: `${randomUUID()}@example.invalid`, password: randomUUID() });
    return (await createSession(user.id)).token;
  };
  owner = await account();
  stranger = await account();
  const pair = async (session: string, name: string, write: boolean) => {
    const send = async (path: string, token: string | null, body: unknown = {}) => (await fetch(base + path, {
      method: "POST", body: JSON.stringify(body),
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) }
    })).json() as any;
    const started = await send("/v1/agent/pairings", session);
    const token = `minagt_${randomBytes(32).toString("base64url")}`;
    const tokenHash = createHash("sha256").update(token).digest("hex");
    await send("/v1/agent/pair/claim", null, { code: started.code, name, apps: ["mov"], write, tokenHash });
    await send(`/v1/agent/pairings/${started.id}/approve`, session, { grants: { mov: write ? "write" : "read" } });
    return token;
  };
  writerToken = await pair(owner, "Writer", true);
  writer = remoteClient(base, writerToken);
  reader = remoteClient(base, await pair(owner, "Reader", false));
  otherAgent = remoteClient(base, await pair(stranger, "Writer", true));
  await query(`INSERT INTO mov_movies (id, tmdb_id, title, year, poster_path) VALUES
    ('tmdb-949', 949, 'Heat', 1995, '/heat.jpg'), ('imdb-tt0093940', 11167, 'Heat', 1986, '/heat86.jpg'),
    ('tmdb-1', 1, 'NAZA', 2026, '/naza.jpg'), ('tmdb-2', 2, 'Twins', 2001, '/a.jpg'), ('tmdb-3', 3, 'Twins', 2001, '/b.jpg'),
    ('stub', NULL, 'Queen at Sea', 2026, NULL)`);
});
after(() => cleanup());

dbTest("films are matched by id or by one exact title and year, and never guessed", async () => {
  const asked: string[] = [];
  const film = (tmdbId: number, title: string, year: number) =>
    ({ id: `tmdb-${tmdbId}`, tmdbId, title, year, posterPath: `/${tmdbId}.jpg`, backdropPath: null, overview: "About it" });
  const lookup: FilmLookup = {
    search: async (title, year) => {
      asked.push(`${title} ${year ?? ""}`.trim());
      if (title === "Down") throw new Error("TMDB is down");
      if (title === "Same") return [film(20, "Same", 2026), film(21, "Same", 2026)];
      return [film(10, "Queen at Sea", 2026), film(11, "Queen at Sea", 1990)].filter(item => item.title === title);
    },
    find: async id => {
      if (id === 500) throw new Error("TMDB is down");
      return id === 30 ? film(30, "Thirty", 2020) : null;
    }
  };
  const one = async (item: Parameters<typeof matchItems>[0][number]) => (await matchItems([item], lookup))[0];

  assert.equal((await one({ movieId: "tmdb-949" })).tmdbId, 949);
  assert.equal((await one({ tmdbId: 11167 })).movieId, "imdb-tt0093940");
  assert.equal((await one({ title: "heat", year: 1995 })).tmdbId, 949);
  assert.deepEqual(asked, [], "the catalog answers first");

  const queen = await one({ title: "Queen At Sea", year: 2026 });
  assert.equal(queen.unmatched?.reason, "not_found", "TMDB found nothing under that spelling");
  assert.equal((await one({ title: "Queen at Sea", year: 2026 })).itemKey, "tmdb:10");
  assert.equal((await one({ tmdbId: 30 })).snapshot.title, "Thirty");

  const reasons = async (item: Parameters<typeof matchItems>[0][number]) => {
    const { unmatched, tmdbId } = await one(item);
    assert.equal(tmdbId, null);
    return [unmatched?.reason, unmatched?.candidates.map(candidate => candidate.tmdbId)];
  };
  assert.deepEqual(await reasons({ title: "Heat" }), ["no_year", [949, 11167]]);
  assert.deepEqual(await reasons({ title: "Heat", year: 2010 }), ["not_found", [949, 11167]]);
  assert.deepEqual(await reasons({ title: "Twins", year: 2001 }), ["ambiguous", [2, 3]]);
  assert.deepEqual(await reasons({ title: "Same", year: 2026 }), ["ambiguous", [20, 21]]);
  assert.deepEqual(await reasons({ title: "Down", year: 2026 }), ["not_checked", []]);
  assert.deepEqual(await reasons({ tmdbId: 404, title: "Nope" }), ["unknown_id", []]);

  const offline = await one({ tmdbId: 500, title: "Later", year: 2027 });
  assert.deepEqual([offline.movieId, offline.unmatched], ["tmdb-500", null], "an id outlives a TMDB outage");
  const deviceOnly = await one({ movieId: "episode-9", title: "Podcast film" });
  assert.deepEqual([deviceOnly.movieId, deviceOnly.unmatched?.reason], ["episode-9", "unknown_id"]);
  const keys = await matchItems([{ title: "千と千尋", year: 2001 }, { title: "羅生門", year: 2001 }], lookup);
  assert.notEqual(keys[0].itemKey, keys[1].itemKey);
});

dbTest("an agent makes the Big Picture list and its person sees it", async () => {
  const catalog = (await query("SELECT COUNT(*)::int AS n FROM mov_movies")).rows[0].n;
  const revision = (await query("SELECT revision FROM catalog_revisions WHERE app = 'watchedit'")).rows[0].revision;
  const input = { ...bigPicture, idempotencyKey: "big-picture-2026-v1" };
  const made = await writer.call("create_movie_list", input);
  assert.deepEqual([made.created, made.addedCount, made.storage], [true, 3, "cloud"]);
  assert.deepEqual([made.list.visibility, made.list.createdBy, made.list.revision], ["private", "agent", 1]);
  assert.deepEqual(made.unmatched.map((entry: any) => entry.title), ["Teenage Sex and Death at Camp Miasma", "Queen at Sea"]);

  const again = await writer.call("create_movie_list", input);
  assert.deepEqual([again.created, again.list.id, again.undoId], [false, made.list.id, undefined]);

  const seen = await api(owner, "GET", `/${made.list.id}`);
  assert.equal(seen.body.entries[0].posterPath, "/naza.jpg");
  assert.deepEqual(seen.body.entries.map((entry: any) => [entry.rank, entry.picker, entry.matched]),
    [[1, "Amanda Dobbins", true], [2, "Amanda Dobbins", false], [null, "Sean Fennessey + Amanda Dobbins", false]]);
  assert.equal(seen.body.list.unmatchedCount, 2);
  assert.ok(seen.body.list.createdByAgentId);

  // Identify one of them, remove one and reorder, as one change.
  const [naza, camp, queen] = seen.body.entries;
  const edited = await writer.call("update_movie_list", {
    id: made.list.id, title: "Underseen 2026", entries: [{ id: camp.id, tmdbId: 777, title: camp.title, year: 2026 }],
    removeEntryIds: [queen.id], entryOrder: [camp.id]
  });
  assert.equal(edited.list.revision, 2);
  const after = await writer.call("get_movie_list", { id: made.list.id });
  assert.deepEqual(after.entries.map((entry: any) => entry.id), [camp.id, naza.id]);
  assert.deepEqual([after.entries[0].movieId, after.entries[0].inCatalog], ["tmdb-777", false]);

  // Undo in turn: each one opens the way to the one before it.
  await writer.call("undo", { undoId: edited.undoId });
  const restored = (await api(owner, "GET", `/${made.list.id}`)).body;
  assert.equal(restored.list.title, bigPicture.title);
  assert.deepEqual(restored.entries.map((entry: any) => entry.title), seen.body.entries.map((entry: any) => entry.title));
  await writer.call("undo", { undoId: made.undoId });
  assert.equal((await api(owner, "GET", `/${made.list.id}`)).status, 404);
  await assert.rejects(writer.call("create_movie_list", input), { code: "conflict" });

  assert.equal((await query("SELECT COUNT(*)::int AS n FROM mov_movies")).rows[0].n, catalog, "nothing joins the catalog");
  assert.equal((await query("SELECT revision FROM catalog_revisions WHERE app = 'watchedit'")).rows[0].revision, revision);
});

dbTest("undo is refused once the person has edited the list", async () => {
  const made = await writer.call("create_movie_list", { title: "Shared work", entries: [{ tmdbId: 949 }] });
  const added = await writer.call("add_movie_list_entries", { id: made.list.id, entries: [{ tmdbId: 1 }, { tmdbId: 949 }] });
  assert.deepEqual([added.addedCount, added.duplicates.length], [1, 1]);
  await api(owner, "PATCH", `/${made.list.id}`, { title: "Mine now" });
  await assert.rejects(writer.call("undo", { undoId: added.undoId }), { code: "conflict" });
  assert.equal((await api(owner, "GET", `/${made.list.id}`)).body.entries.length, 2);

  const deleted = await writer.call("delete_movie_list", { id: made.list.id, confirm: true });
  assert.equal((await writer.call("list_movie_lists", {})).lists.some((list: any) => list.id === made.list.id), false);
  await writer.call("undo", { undoId: deleted.undoId });
  assert.equal((await api(owner, "GET", `/${made.list.id}`)).body.entries.length, 2);

  // Adding only films it already has is not a change, so there is nothing to undo.
  const nothing = await writer.call("add_movie_list_entries", { id: made.list.id, entries: [{ tmdbId: 949 }] });
  assert.deepEqual([nothing.addedCount, nothing.undoId], [0, undefined]);
});

dbTest("nobody else can read or change a list, and read-only agents cannot write", async () => {
  const { body } = await api(owner, "POST", "", { title: "Private", entries: [{ tmdbId: 949 }] });
  const id = body.list.id;
  const entry = body.entries[0].id;
  const attempts: [string, string, unknown?][] = [
    ["GET", `/${id}`], ["PATCH", `/${id}`, { title: "Taken" }], ["DELETE", `/${id}`],
    ["POST", `/${id}/entries`, { tmdbId: 1 }], ["PUT", `/${id}/entries/order`, { entryIds: [entry] }],
    ["PATCH", `/${id}/entries/${entry}`, { rank: 9 }], ["DELETE", `/${id}/entries/${entry}`]
  ];
  for (const [method, path, payload] of attempts) {
    assert.equal((await api(stranger, method, path, payload)).status, 404, `${method} ${path}`);
    assert.equal((await api("nonsense", method, path, payload)).status, 401, `${method} ${path}`);
    assert.equal((await api(writerToken, method, path, payload)).status, 401, "an agent token is not a sign-in");
  }
  assert.deepEqual((await api(stranger, "GET", "")).body.lists, []);
  assert.equal((await api(stranger, "POST", "", { id, title: "Same id" })).status, 409);
  assert.equal((await api(owner, "GET", "/not-a-uuid")).status, 404);

  // An entry of one list cannot be reached through another list, even by the same owner.
  const other = (await api(owner, "POST", "", { title: "Other", entries: [{ tmdbId: 1 }] })).body;
  assert.equal((await api(owner, "PATCH", `/${other.list.id}/entries/${entry}`, { rank: 9 })).status, 404);
  assert.equal((await api(owner, "DELETE", `/${other.list.id}/entries/${entry}`)).status, 404);

  for (const [name, args] of [
    ["get_movie_list", { id }], ["add_movie_list_entries", { id, entries: [{ tmdbId: 1 }] }],
    ["update_movie_list", { id, title: "Taken" }], ["delete_movie_list", { id, confirm: true }]
  ] as const) await assert.rejects(otherAgent.call(name, args), { code: "not_found" });
  assert.equal((await reader.call("get_movie_list", { id })).total, 1);
  for (const [name, args] of [
    ["create_movie_list", { title: "No" }], ["add_movie_list_entries", { id, entries: [{ tmdbId: 1 }] }],
    ["update_movie_list", { id, title: "No" }], ["delete_movie_list", { id, confirm: true }]
  ] as const) await assert.rejects(reader.call(name, args), { code: "forbidden" });

  const unchanged = (await api(owner, "GET", `/${id}`)).body;
  assert.deepEqual([unchanged.list.title, unchanged.list.revision, unchanged.entries.length], ["Private", 1, 1]);
});

dbTest("a device can repeat any request without doubling or losing anything", async () => {
  const id = randomUUID().toUpperCase();
  const first = randomUUID().toUpperCase();
  const payload = { id, title: "Offline", entries: [{ id: first, tmdbId: 949 }] };
  const made = await api(owner, "POST", "", payload);
  assert.deepEqual([made.status, made.body.list.id, made.body.entries[0].id], [201, id.toLowerCase(), first.toLowerCase()]);
  assert.equal((await api(owner, "POST", "", payload)).status, 200);
  const twins = await Promise.all([1, 2, 3].map(() => api(owner, "POST", "", { title: "Once" }, { "Idempotency-Key": "once" })));
  assert.equal(new Set(twins.map(reply => reply.body.list.id)).size, 1);

  const second = randomUUID();
  for (const expected of [1, 0]) {
    const added = await api(owner, "POST", `/${id}/entries`, { id: second, tmdbId: 1 });
    assert.equal(added.body.added.length, expected);
  }
  for (const changed of [true, false]) {
    assert.equal((await api(owner, "PATCH", `/${id}/entries/${second}`, { note: "Good" })).body.changed, changed);
  }
  for (const changed of [true, false]) {
    assert.equal((await api(owner, "PUT", `/${id}/entries/order`, { entryIds: [second, first] })).body.changed, changed);
  }
  for (const changed of [true, false]) {
    assert.equal((await api(owner, "DELETE", `/${id}/entries/${first}`)).body.changed, changed);
  }
  const list = (await api(owner, "GET", `/${id}`)).body;
  assert.deepEqual([list.list.revision, list.entries.map((entry: any) => entry.id)], [5, [second]]);
  assert.equal((await api(owner, "PATCH", `/${id}/entries/${first}`, { rank: 1 })).status, 404);

  for (const deleted of [true, false]) assert.equal((await api(owner, "DELETE", `/${id}`)).body.deleted, deleted);
  const tombstone = (await api(owner, "GET", "?app=mov")).body.lists.find((item: any) => item.id === id.toLowerCase());
  assert.ok(tombstone.deletedAt);
  assert.equal(tombstone.revision, 6);
  // The reply to a repeated create says the list is gone instead of bringing it back.
  assert.ok((await api(owner, "POST", "", payload)).body.list.deletedAt);
});

dbTest("a film repeats across pickers and categories but not within one", async () => {
  const pick = (picker?: string, category?: string) => ({ tmdbId: 949, picker, category });
  const made = (await api(owner, "POST", "", {
    title: "Picks", isRanked: true,
    entries: [pick("Sean", "underseen"), pick("Amanda", "underseen"), pick("Sean", "underrated"), pick("Sean", "underseen"), pick(),
      { movieId: "tmdb-949" }, { title: "Heat", year: 1995 }, { title: "Untitled", year: 2030 }, { title: "UNTITLED", year: 2030 }]
  })).body;
  assert.deepEqual([made.added.length, made.duplicates.length], [5, 4]);
  const clash = await api(owner, "PATCH", `/${made.list.id}/entries/${made.added[1]}`, { picker: "Sean" });
  assert.deepEqual([clash.status, clash.body.error], [409, "conflict"]);

  // Once removed, a film can come back.
  await api(owner, "DELETE", `/${made.list.id}/entries/${made.added[3]}`);
  assert.equal((await api(owner, "POST", `/${made.list.id}/entries`, { tmdbId: 949 })).body.added.length, 1);

  assert.equal((await api(owner, "PATCH", `/${made.list.id}`, { sourceUrl: "javascript:alert(1)" })).status, 400);
  assert.equal((await api(owner, "PATCH", `/${made.list.id}`, { visibility: "public" })).status, 400);
  assert.equal((await api(owner, "POST", `/${made.list.id}/entries`, { rank: 1 })).status, 400);
  const full = await api(owner, "POST", "", { title: "Full", entries: Array.from({ length: 2000 }, (_, i) => ({ title: `Film ${i}` })) });
  assert.equal(full.body.added.length, 2000);
  assert.equal((await api(owner, "POST", `/${full.body.list.id}/entries`, { tmdbId: 1 })).status, 400);
});

dbTest("entries outlive a catalog restore", async () => {
  await query("INSERT INTO mov_movies (id, tmdb_id, title, year, poster_path) VALUES ('tmdb-60', 60, 'Sixty', 1960, '/60.jpg')");
  const { list } = (await api(owner, "POST", "", { title: "Durable", entries: [{ title: "Sixty", year: 1960 }] })).body;
  await query("DELETE FROM mov_movies WHERE id = 'tmdb-60'");
  const [entry] = (await api(owner, "GET", `/${list.id}`)).body.entries;
  assert.deepEqual([entry.movieId, entry.title, entry.posterPath, entry.inCatalog, entry.matched], ["tmdb-60", "Sixty", "/60.jpg", false, true]);
});

dbTest("the CLI creates a list from a file, then undoes it", async () => {
  const dir = mkdtempSync(join(tmpdir(), "min-lists-"));
  const file = join(dir, "list.json");
  writeFileSync(file, JSON.stringify({ ...bigPicture, title: "From a file" }));
  const cli = async (...args: string[]) => JSON.parse((await promisify(execFile)(process.execPath, [
    fileURLToPath(new URL("../public/min-agent.mjs", import.meta.url)), ...args
  ], { env: { MIN_AGENT_TOKEN: writerToken, MIN_AGENT_URL: base } })).stdout);
  try {
    const made = await cli("mov", "create-movie-list", "--json", `@${file}`);
    assert.equal(made.list.entryCount, 3);
    const titles = async () => (await cli("mov", "list-movie-lists")).lists.map((list: any) => list.title);
    assert.ok((await titles()).includes("From a file"));
    await cli("undo", "--undo-id", made.undoId);
    assert.ok(!(await titles()).includes("From a file"));
    await assert.rejects(cli("mov", "create-movie-list", "--json", `@${file}.missing`), /Couldn't read/);
  } finally {
    rmSync(dir, { recursive: true });
  }
});
