import { createHash } from "node:crypto";
import type { PoolClient } from "pg";
import { withTransaction } from "../db.js";
import { AgentError, APP_FIELDS, snapshotMissingNote } from "./agent-protocol.js";
import { emptyLibrary, importSnapshot } from "./agent-tools.js";
import { movieLibraryUpsert } from "./mov-library.js";
import { podcastIdFromFeed } from "./passwords.js";

type Input = Record<string, unknown>;
type Library = ReturnType<typeof emptyLibrary>;
export const snapshotApps = Object.keys(APP_FIELDS).filter(app => app !== "mov" && app !== "pod");
/** Changes to the device-only apps would never reach the device, so they are offered read-only. */
export const mostAccess = (app: string) => (snapshotApps.includes(app) ? "read" : "write");

// Serialize a user's read-modify-write and undo operations, including the first
// write when no library row exists yet. The caller owns the transaction.
export async function lockLibrary(db: PoolClient, userId: string) {
  await db.query("SELECT id FROM users WHERE id = $1 FOR UPDATE", [userId]);
}

export async function loadLibrary(db: PoolClient, userId: string, app: string, writing: boolean) {
  const library = emptyLibrary();
  const lock = writing ? " FOR UPDATE OF l" : "";
  if (app === "mov") {
    library.movies = (await db.query(
      `SELECT l.movie_id AS id, l.is_watched AS "isWatched", l.is_saved AS "isSaved",
              l.is_rewatched AS "isRewatched", l.is_listened AS "isListened", l.is_owned_disc AS "isOwnedDisc",
              l.rating, l.notes, COALESCE(l.agent_metadata->>'title', m.title, l.movie_id) AS title,
              COALESCE((l.agent_metadata->>'year')::int, m.year) AS year,
              COALESCE((l.agent_metadata->>'tmdbId')::int, m.tmdb_id) AS "tmdbId",
              COALESCE(l.agent_metadata->>'overview', m.overview, '') AS overview
       FROM user_library_mov l LEFT JOIN mov_movies m ON m.id = l.movie_id
       WHERE l.user_id = $1 ORDER BY l.movie_id${lock}`, [userId]
    )).rows;
  } else if (app === "pod") {
    library.podcasts = (await db.query(
      `SELECT l.podcast_id AS id, COALESCE(l.title, p.title, l.podcast_id) AS title,
              COALESCE(l.agent_author, p.author, '') AS author, COALESCE(l.feed_url, p.feed_url, '') AS "feedURL",
              COALESCE(l.artwork_url, p.artwork_url) AS "artworkURL", l.is_followed AS "isFollowed",
              l.notifications_enabled AS "notificationsEnabled", l.playback
       FROM user_library_pod l LEFT JOIN pod_podcasts p ON p.id = l.podcast_id
       WHERE l.user_id = $1 ORDER BY l.podcast_id${lock}`, [userId]
    )).rows;
    library.listeningHistory = (await db.query(
      "SELECT listening_history FROM agent_user_state WHERE user_id = $1", [userId]
    )).rows[0]?.listening_history ?? [];
  } else {
    const row = (await db.query(
      "SELECT library FROM agent_app_libraries WHERE user_id = $1 AND app = $2", [userId, app]
    )).rows[0];
    Object.assign(library, row?.library);
  }
  return library;
}

// Resolve external ids before calling the same engine as the local gateway.
// Looking up a catalog entry must not itself put it into a user's library.
export async function resolveInput(db: PoolClient, library: Library, name: string, input: Input) {
  if (name === "follow_podcast") {
    const known = library.podcasts.find(p => (input.feedURL && p.feedURL === input.feedURL) || p.id === input.id);
    if (known) return { ...input, id: known.id };
    const { rows } = await db.query(
      `SELECT id, title, author, artwork_url, feed_url FROM pod_podcasts
       WHERE feed_url = $1 OR ($1 IS NULL AND id = $2)
         OR ($1 IS NULL AND $2 IS NULL AND lower(title) = lower($3)) ORDER BY id LIMIT 8`,
      [input.feedURL ?? null, input.id ?? null, input.title ?? null]
    );
    if (rows.length > 1) throw new AgentError("ambiguous", "Specify a podcast id or feed URL.", 409, { candidates: rows });
    const podcast = rows[0];
    if (!podcast && !input.feedURL) return input;
    return {
      title: podcast?.title, author: podcast?.author, artworkURL: podcast?.artwork_url, feedURL: podcast?.feed_url,
      ...input, id: podcast?.id ?? input.id ?? podcastIdFromFeed(String(input.feedURL))
    };
  }
  if (name !== "get_movie" && !name.startsWith("set_movie_") && name !== "upsert_movie") return input;
  const id = input.id ?? input.tmdbId;
  if (!id && !input.title) return input;
  const local = library.movies.find(m => id != null
    ? m.id === id || (m.tmdbId != null && String(m.tmdbId) === String(id))
    : (name === "upsert_movie"
      ? m.title.toLowerCase() === String(input.title).toLowerCase()
      : m.title.toLowerCase().includes(String(input.title).toLowerCase())) && (!input.year || m.year === input.year));
  if (local) return id != null ? { ...input, id: local.id } : input;
  const { rows } = await db.query(
    `SELECT id, title, year, tmdb_id AS "tmdbId", COALESCE(overview, '') AS overview
     FROM mov_movies
     WHERE (id = $1 OR tmdb_id::text = $1 OR ($1 IS NULL AND starts_with(lower(title), lower($2))))
       AND ($3::int IS NULL OR year = $3)
     ORDER BY lower(title) = lower($2) DESC, id LIMIT 8`,
    [id ?? null, input.title ?? null, input.year ?? null]
  );
  const exact = rows.filter(row => row.title.toLowerCase() === String(input.title).toLowerCase());
  const matches = id == null && (exact.length || name === "upsert_movie") ? exact : rows;
  if (matches.length > 1) throw new AgentError("ambiguous", "Specify a movie id or year.", 409, { candidates: matches });
  const movie = matches[0];
  if (!movie) return input;
  if (name === "upsert_movie") return { ...movie, ...input, id: movie.id };
  library.movies.push({ ...movie, isWatched: false, isSaved: false, isRewatched: false, isListened: false,
    isOwnedDisc: false, notes: null, rating: null });
  return { ...input, id: movie.id };
}

export async function saveLibrary(db: PoolClient, userId: string, app: string, library: Library, changes: string[]) {
  if (app === "mov") {
    for (const id of changes) {
      const movie = library.movies.find((item: Input) => item.id === id);
      if (!movie) {
        await db.query("DELETE FROM user_library_mov WHERE user_id = $1 AND movie_id = $2", [userId, id]);
        continue;
      }
      const { title, year, tmdbId, overview } = movie;
      const upsert = movieLibraryUpsert(userId, { movieId: id, ...movie });
      if (upsert) await db.query(upsert.text, upsert.params);
      await db.query("UPDATE user_library_mov SET agent_metadata = $3 WHERE user_id = $1 AND movie_id = $2",
        [userId, id, { title, year, tmdbId, overview }]);
    }
  } else if (app === "pod") {
    for (const id of changes) {
      const podcast = library.podcasts.find((item: Input) => item.id === id);
      if (!podcast) {
        await db.query("DELETE FROM user_library_pod WHERE user_id = $1 AND podcast_id = $2", [userId, id]);
        continue;
      }
      await db.query(
        `INSERT INTO user_library_pod (user_id, podcast_id, feed_url, title, artwork_url, is_followed,
                                       notifications_enabled, playback, agent_author)
         VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
         ON CONFLICT (user_id, podcast_id) DO UPDATE SET
           is_followed = EXCLUDED.is_followed, notifications_enabled = EXCLUDED.notifications_enabled,
           playback = EXCLUDED.playback, updated_at = NOW()`,
        [userId, id, podcast.feedURL || null, podcast.title, podcast.artworkURL, podcast.isFollowed,
          podcast.notificationsEnabled, podcast.playback, podcast.author]
      );
    }
    if (!changes.length) {
      await db.query(
        `INSERT INTO agent_user_state (user_id, listening_history) VALUES ($1,$2)
         ON CONFLICT (user_id) DO UPDATE SET listening_history = EXCLUDED.listening_history, updated_at = NOW()`,
        [userId, JSON.stringify(library.listeningHistory)]
      );
    }
  } else {
    const keys = APP_FIELDS[app as keyof typeof APP_FIELDS];
    const snapshot = Object.fromEntries(keys.map(key => [key, library[key]]));
    await db.query(
      `INSERT INTO agent_app_libraries (user_id, app, library) VALUES ($1,$2,$3)
       ON CONFLICT (user_id, app) DO UPDATE SET library = EXCLUDED.library, updated_at = NOW()`,
      [userId, app, snapshot]
    );
  }
}

/** The same text for the same content, whatever order a device wrote the keys in. */
const stable = (value: unknown): string => {
  if (Array.isArray(value)) return `[${value.map(stable).join(",")}]`;
  if (value && typeof value === "object") {
    const record = value as Input;
    return `{${Object.keys(record).sort().map(key => `${JSON.stringify(key)}:${stable(record[key])}`).join(",")}}`;
  }
  return JSON.stringify(value) ?? "null";
};

/**
 * Replace the cloud copy of a device-only app with what the device has now.
 * A device that sends what it sent last time only confirms the copy is current: what agents
 * changed in the copy since, and their undo history, stay.
 */
export async function importLibrary(userId: string, app: string, data: unknown) {
  if (!snapshotApps.includes(app)) throw new AgentError("invalid_input", "Expected a snapshot app.");
  const hash = createHash("sha256").update(stable(data)).digest("hex");
  return withTransaction(async db => {
    await lockLibrary(db, userId);
    const last = await db.query(
      "SELECT uploaded_hash FROM agent_app_libraries WHERE user_id = $1 AND app = $2", [userId, app]
    );
    const changed = last.rows[0]?.uploaded_hash !== hash;
    if (changed) {
      const library = await loadLibrary(db, userId, app, true);
      await saveLibrary(db, userId, app, importSnapshot(library, data, [app]), []);
      await db.query(`UPDATE agent_undo SET expires_at = NOW() WHERE app = $1 AND expires_at > NOW()
                      AND connection_id IN (SELECT id FROM agent_connections WHERE user_id = $2)`, [app, userId]);
    }
    const sent = await db.query(
      `UPDATE agent_app_libraries SET uploaded_at = NOW(), uploaded_hash = $3
       WHERE user_id = $1 AND app = $2 RETURNING uploaded_at`,
      [userId, app, hash]
    );
    return { app, changed, refreshedAt: sent.rows[0].uploaded_at as Date };
  });
}

type Reader = { query: (text: string, params?: unknown[]) => Promise<{ rows: Input[] }> };

/**
 * When a device last sent its copy of each device-only app asked about.
 * Agents read a copy of these apps, so every answer says how old the copy is.
 */
export async function snapshotFreshness(db: Reader, userId: string, apps: string[]) {
  const wanted = snapshotApps.filter(app => apps.includes(app));
  if (!wanted.length) return {};
  const { rows } = await db.query(
    "SELECT app, uploaded_at FROM agent_app_libraries WHERE user_id = $1 AND app = ANY($2)", [userId, wanted]
  );
  const sent = new Map(rows.map(row => [row.app as string, row.uploaded_at as Date | null]));
  return Object.fromEntries(wanted.map(app => {
    const refreshedAt = sent.get(app) ?? null;
    return [app, refreshedAt ? { refreshedAt } : { refreshedAt, note: snapshotMissingNote(app) }];
  }));
}
