import { z } from "zod";

const moviePatch = z.object({
  movieId: z.string().trim().min(1),
  isWatched: z.boolean().optional(),
  isSaved: z.boolean().optional(),
  isRewatched: z.boolean().optional(),
  isListened: z.boolean().optional(),
  isOwnedDisc: z.boolean().optional(),
  rating: z.number().int().min(1).max(10).nullable().optional(),
  notes: z.string().nullable().optional()
});

export const movieLibraryRequest = z.object({ items: z.array(moviePatch) });

const columns = {
  isWatched: "is_watched",
  isSaved: "is_saved",
  isRewatched: "is_rewatched",
  isListened: "is_listened",
  isOwnedDisc: "is_owned_disc",
  rating: "rating",
  notes: "notes"
} as const;

// Only identifiers from this allowlist enter the SQL. Omitted keys use the
// table defaults on insert and never participate in an update (even on retry).
export function movieLibraryUpsert(userId: string, item: z.infer<typeof moviePatch>) {
  const keys = (Object.keys(columns) as (keyof typeof columns)[]).filter(key => item[key] !== undefined);
  if (!keys.length) return null;
  const fields = keys.map(key => columns[key]);
  const params = [userId, item.movieId, ...keys.map(key => item[key])];
  const text = `
    INSERT INTO user_library_mov (user_id, movie_id, ${fields.join(", ")})
    VALUES (${params.map((_, i) => `$${i + 1}`).join(", ")})
    ON CONFLICT (user_id, movie_id) DO UPDATE SET
      ${fields.map(field => `${field} = EXCLUDED.${field}`).join(", ")},
      updated_at = NOW()
    WHERE ${fields.map(field => `user_library_mov.${field} IS DISTINCT FROM EXCLUDED.${field}`).join(" OR ")}
  `;
  return { text, params };
}
