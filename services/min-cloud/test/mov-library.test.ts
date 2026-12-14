import assert from "node:assert/strict";
import { describe, it } from "node:test";
import pg from "pg";
import { movieLibraryRequest, movieLibraryUpsert } from "../src/lib/mov-library.js";

const statement = (patch: Record<string, unknown>) => {
  const { items } = movieLibraryRequest.parse({ items: [{ movieId: "tmdb-1", ...patch }] });
  return movieLibraryUpsert("user", items[0]);
};

describe("mov library patches", () => {
  it("legacy flag-only requests preserve every other field, including owned disc and rating", () => {
    const update = statement({ isSaved: false, updatedAt: "ignored" })!;
    assert.deepEqual(update.params, ["user", "tmdb-1", false]);
    assert.match(update.text, /is_saved = EXCLUDED.is_saved/);
    assert.match(update.text, /is_saved IS DISTINCT FROM EXCLUDED.is_saved/);
    assert.doesNotMatch(update.text, /is_owned_disc|is_watched|is_rewatched|is_listened|rating|notes/);
    assert.equal(statement({}), null);
  });

  it("distinguishes explicit clears, values and omissions", () => {
    assert.deepEqual(statement({ rating: null })!.params, ["user", "tmdb-1", null]);
    assert.doesNotMatch(statement({ rating: null })!.text, /notes/);
    assert.deepEqual(statement({ rating: 10, notes: "" })!.params, ["user", "tmdb-1", 10, ""]);
    assert.deepEqual(statement({ notes: null })!.params, ["user", "tmdb-1", null]);
    assert.doesNotMatch(statement({ notes: null })!.text, /rating/);
  });

  it("rejects invalid field types or ratings before applying any item", () => {
    for (const patch of [{ isSaved: "false" }, { isWatched: null }, { notes: 0 },
      { rating: 0 }, { rating: 1.5 }, { rating: 11 }, { movieId: " " }]) {
      assert.equal(movieLibraryRequest.safeParse({
        items: [{ movieId: "tmdb-2", isSaved: true }, { movieId: "tmdb-1", ...patch }]
      }).success, false);
    }
  });

  const connectionString = process.env.MOV_LIBRARY_TEST_DATABASE_URL;
  it("applies partial changes without bumping the timestamp on replay", { skip: !connectionString }, async () => {
    const client = new pg.Client({ connectionString });
    await client.connect();
    try {
      await client.query(`CREATE TEMP TABLE user_library_mov (
        user_id text, movie_id text, is_saved boolean NOT NULL DEFAULT false,
        is_rewatched boolean NOT NULL DEFAULT false, is_listened boolean NOT NULL DEFAULT false,
        is_owned_disc boolean NOT NULL DEFAULT false,
        is_watched boolean NOT NULL DEFAULT false, rating int, notes text,
        updated_at timestamptz DEFAULT now(), PRIMARY KEY (user_id, movie_id))`);
      const apply = (patch: Record<string, unknown>) => {
        const { text, params } = statement(patch)!;
        return client.query(text, params);
      };
      const read = async () => (await client.query("SELECT * FROM user_library_mov")).rows[0];
      await apply({ isSaved: true, isRewatched: true, isListened: true, isOwnedDisc: true });
      assert.equal((await read()).is_watched, false);
      await apply({ rating: 8, notes: "keep", isWatched: true });
      await apply({ isSaved: false, isRewatched: false, isListened: false, isOwnedDisc: false });
      const before = await read();
      assert.equal(before.is_watched, true);
      assert.equal(before.rating, 8);
      assert.equal(before.is_saved, false);
      assert.equal((await apply({ isSaved: false })).rowCount, 0);
      assert.deepEqual(await read(), before);
      await apply({ rating: null });
      const cleared = await read();
      assert.equal(cleared.rating, null);
      assert.equal(cleared.notes, "keep");
      assert.equal(cleared.is_watched, true);
    } finally {
      await client.end();
    }
  });
});
