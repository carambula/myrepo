import { config } from "../config.js";
import { query } from "../db.js";
import { movieIdFromTmdb } from "./passwords.js";
import { foldTitle } from "./title-match.js";
import { catalogMovieFromTmdb, fetchTmdbMovie, searchTmdbMovies } from "./tmdb.js";

export type ItemInput = {
  movieId?: string | null;
  tmdbId?: number | null;
  title?: string | null;
  year?: number | null;
  posterPath?: string | null;
};

type Film = {
  id: string;
  tmdbId: number | null;
  title: string;
  year: number | null;
  posterPath: string | null;
  backdropPath: string | null;
  overview: string | null;
};

export type Candidate = { movieId: string; tmdbId: number | null; title: string; year: number | null };
export type UnmatchedReason = "ambiguous" | "no_year" | "not_found" | "unknown_id" | "not_checked";

export type MatchedItem = {
  movieId: string | null;
  tmdbId: number | null;
  itemKey: string;
  snapshot: Omit<Film, "id" | "tmdbId">;
  unmatched: { reason: UnmatchedReason; candidates: Candidate[] } | null;
};

export type FilmLookup = {
  search: (title: string, year?: number) => Promise<Film[]>;
  /** Null when TMDB has no such film. Throws when TMDB could not be asked. */
  find: (tmdbId: number) => Promise<Film | null>;
};

const tmdbLookup = (apiKey: string): FilmLookup => ({
  search: async (title, year) => (await searchTmdbMovies(title, year, apiKey)).map(catalogMovieFromTmdb),
  find: async tmdbId => {
    try {
      return catalogMovieFromTmdb(await fetchTmdbMovie(tmdbId, apiKey));
    } catch (error) {
      if (error instanceof Error && error.message.startsWith("Request failed (404)")) return null;
      throw error;
    }
  }
});

const defaultLookup = () => (config.tmdbApiKey ? tmdbLookup(config.tmdbApiKey) : null);

// foldTitle keeps Latin letters and digits only, so a title in another script needs its own key.
const titleKey = (title: string) => foldTitle(title) || title.trim().toLowerCase();

const itemKey = (item: { tmdbId: number | null; movieId: string | null; title: string; year: number | null }) =>
  item.tmdbId != null ? `tmdb:${item.tmdbId}`
    : item.movieId ? `movie:${item.movieId}`
      : `title:${titleKey(item.title)}|${item.year ?? ""}`;

const candidate = (film: Film): Candidate =>
  ({ movieId: film.id, tmdbId: film.tmdbId, title: film.title, year: film.year });

const matched = (film: Film): MatchedItem => {
  const { id, tmdbId, ...snapshot } = film;
  return {
    movieId: id, tmdbId, snapshot, unmatched: null,
    itemKey: itemKey({ tmdbId, movieId: id, title: film.title, year: film.year })
  };
};

const LOOKUPS_AT_ONCE = 8;
// Agents give up on a call after 30 seconds, and the list still has to be written after matching.
const LOOKUP_BUDGET_MS = 12_000;

const FILM_COLUMNS = `id, tmdb_id AS "tmdbId", title, year, poster_path AS "posterPath",
  backdrop_path AS "backdropPath", overview`;

/**
 * Work out which film each entry means. An id wins; otherwise the title and year must name
 * exactly one film. Anything less certain is kept as written, with the candidates, and never
 * guessed. Reads the shared catalog but adds nothing to it.
 *
 * Call this before opening a transaction: it may wait on TMDB.
 */
export async function matchItems(items: ItemInput[], lookup: FilmLookup | null = defaultLookup()): Promise<MatchedItem[]> {
  const tmdbIdFrom = (item: ItemInput) =>
    item.tmdbId ?? (/^tmdb-\d{1,9}$/.test(item.movieId ?? "") ? Number(item.movieId!.slice(5)) : null);
  const named = (item: ItemInput) => !item.movieId && item.tmdbId == null;
  const titled = items.filter(named);
  const { rows } = await query(
    `SELECT ${FILM_COLUMNS} FROM mov_movies
     WHERE id = ANY($1) OR tmdb_id = ANY($2)
       OR (tmdb_id IS NOT NULL AND (year = ANY($3) OR lower(title) = ANY($4)))`,
    [
      items.map(item => item.movieId).filter(Boolean),
      items.map(tmdbIdFrom).filter(id => id != null),
      [...new Set(titled.map(item => item.year).filter(year => year != null))],
      titled.map(item => item.title!.trim().toLowerCase())
    ]
  );
  const films = rows as Film[];
  const byId = new Map(films.map(film => [film.id, film]));
  const byTmdb = new Map(films.filter(film => film.tmdbId != null).map(film => [film.tmdbId, film]));
  const byTitle = new Map<string, Film[]>();
  for (const film of films) {
    if (film.tmdbId == null) continue;
    const key = titleKey(film.title);
    byTitle.set(key, [...(byTitle.get(key) ?? []), film]);
  }

  const deadline = Date.now() + LOOKUP_BUDGET_MS;
  const ask = async <T>(run: (lookup: FilmLookup) => Promise<T>): Promise<{ answer: T } | null> => {
    if (!lookup || Date.now() > deadline) return null;
    try {
      return { answer: await run(lookup) };
    } catch {
      return null;
    }
  };

  const unmatched = (item: ItemInput, reason: UnmatchedReason, candidates: Film[] = []): MatchedItem => {
    const title = item.title?.trim() || item.movieId || `TMDB ${item.tmdbId}`;
    const year = item.year ?? null;
    // A device can hold films the catalog has never had. Keep its id so that device still finds the film.
    const movieId = item.movieId || null;
    const distinct = [...new Map(candidates.map(film => [film.id, film])).values()];
    return {
      movieId, tmdbId: null, itemKey: itemKey({ tmdbId: null, movieId, title, year }),
      snapshot: { title, year, posterPath: item.posterPath ?? null, backdropPath: null, overview: null },
      unmatched: { reason, candidates: distinct.slice(0, 5).map(candidate) }
    };
  };

  const byIdentifier = async (item: ItemInput): Promise<MatchedItem> => {
    const tmdbId = tmdbIdFrom(item);
    const known = (item.movieId && byId.get(item.movieId)) || (tmdbId != null && byTmdb.get(tmdbId));
    if (known) return matched(known);
    if (tmdbId == null) return unmatched(item, "unknown_id");
    const found = await ask(source => source.find(tmdbId));
    if (found?.answer) return matched(found.answer);
    if (found) return unmatched(item, "unknown_id");
    // TMDB could not be asked. The id is still the best thing to keep.
    if (!item.title) return unmatched(item, "not_checked");
    return matched({
      id: movieIdFromTmdb(tmdbId), tmdbId, title: item.title.trim(), year: item.year ?? null,
      posterPath: item.posterPath ?? null, backdropPath: null, overview: null
    });
  };

  const byName = async (item: ItemInput): Promise<MatchedItem> => {
    const key = titleKey(item.title!);
    const sameTitle = byTitle.get(key) ?? [];
    if (item.year == null) {
      const found = await ask(source => source.search(item.title!));
      const others = (found?.answer ?? []).filter(film => titleKey(film.title) === key && !byTmdb.has(film.tmdbId));
      return unmatched(item, "no_year", [...sameTitle, ...others]);
    }
    const inCatalog = sameTitle.filter(film => film.year === item.year);
    if (inCatalog.length === 1) return matched(inCatalog[0]);
    if (inCatalog.length > 1) return unmatched(item, "ambiguous", inCatalog);
    const found = await ask(source => source.search(item.title!, item.year!));
    if (!found) return unmatched(item, "not_checked", sameTitle);
    const titleMatches = found.answer.filter(film => titleKey(film.title) === key);
    const exact = titleMatches.filter(film => film.year === item.year);
    if (exact.length === 1) return matched(exact[0]);
    if (exact.length > 1) return unmatched(item, "ambiguous", exact);
    return unmatched(item, "not_found", [...sameTitle, ...(titleMatches.length ? titleMatches : found.answer)]);
  };

  const results = new Array<MatchedItem>(items.length);
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(LOOKUPS_AT_ONCE, items.length) }, async () => {
    while (next < items.length) {
      const index = next++;
      const item = items[index];
      results[index] = named(item) ? await byName(item) : await byIdentifier(item);
    }
  }));
  return results;
}
