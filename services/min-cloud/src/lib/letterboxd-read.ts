import { z } from "zod";
import { type Call, check, grant, hash, lid, resources } from "./letterboxd.js";

export const readInput = z.strictObject({
  resource: z.enum(resources), filmId: lid.optional(), listId: lid.optional(), friendId: lid.optional(),
  tmdbId: z.string().regex(/^[1-9]\d{0,9}$/).optional(),
  limit: z.coerce.number().int().min(1).max(50).default(25),
  cursor: z.string().min(1).max(2048).optional()
});

export type Context = {
  call: Call; memberId: string; linkId: string; capabilities: string[];
};

// Only the fields below can cross the proxy. In particular /me also returns
// email, device and security settings; relationships may include private notes.
const film = z.object({ id: lid, name: z.string(), releaseYear: z.int().nullish() });
const production = film.extend({ name: z.string().optional() });
const favorite = z.object({ production });
const account = z.object({
  privateAccount: z.boolean().optional(), privateWatchlist: z.boolean().optional(),
  member: z.object({
    id: lid, username: z.string().min(1), privateWatchlist: z.boolean().optional(),
    favoriteFilmProductions: z.array(favorite).optional(), favoriteFilms: z.array(film).optional()
  })
});
const rating = z.number().min(0.5).max(5).multipleOf(0.5).nullish();
const relationship = z.object({
  memberId: lid, productionId: lid, watched: z.boolean(), liked: z.boolean(),
  inWatchlist: z.boolean(), rating, privacyPolicy: z.string(),
  whenWatched: z.string().nullish(), whenLiked: z.string().nullish(),
  whenAddedToWatchlist: z.string().nullish(), diaryEntries: z.array(lid).optional(),
  reviews: z.array(lid).optional()
});
const filmWithRelationships = film.extend({
  relationships: z.array(z.object({ relationship })).optional()
});
const owner = z.object({ id: lid });
const log = z.object({
  id: lid, owner, privacyPolicy: z.string(), whenUpdated: z.string(),
  film: film.optional(), production, rating,
  diaryDetails: z.object({ diaryDate: z.iso.date(), rewatch: z.boolean() }).nullish(),
  review: z.object({}).nullish(), tags2: z.array(z.object({ displayTag: z.string() })).optional()
});
const list = z.object({
  id: lid, owner, name: z.string(), published: z.boolean(), sharePolicy: z.string(),
  ranked: z.boolean(), filmCount: z.int(), version: z.int().optional(), whenUpdated: z.string()
});
const entry = z.object({
  entryId: z.string(), rank: z.int().optional(), production, film: film.optional(),
  notesLbml: z.string().nullish(), containsSpoilers: z.boolean().optional()
});
const page = z.object({ items: z.array(z.unknown()), next: z.string().nullish() });
const news = z.object({ title: z.string(), url: z.url() });
const activity = z.object({
  member: z.object({ id: lid, username: z.string().regex(/^[a-zA-Z0-9_]{2,15}$/) }),
  whenCreated: z.string(), type: z.string()
});
const friendship = z.object({ blocking: z.boolean(), blockedBy: z.boolean(), following: z.boolean() });

export function decode<T>(schema: z.ZodType<T>, raw: unknown) {
  const parsed = schema.safeParse(raw);
  check(parsed.success, 503, "partner_response");
  return parsed.data;
}

export const who = async (call: Call) => decode(account, await call("/me"));
const version = (ctx: Context, object: unknown) => hash(JSON.stringify([ctx.linkId, object]));
const summary = (f: z.infer<typeof production>) => ({
  id: f.id, name: f.name ?? "", releaseYear: f.releaseYear ?? null
});
const halfStars = (stars: number | null | undefined) => stars == null ? null : stars * 2;

export async function profile(ctx: Context) {
  const me = await who(ctx.call);
  check(me.member.id === ctx.memberId, 409, "needs_reconnect");
  const privateAccess = ctx.capabilities.includes("private");
  check(!me.privateAccount || privateAccess, 403, "private");
  const favorites = (me.member.favoriteFilmProductions?.map(f => f.production) ??
    me.member.favoriteFilms ?? []).slice(0, 4).map(summary);
  return {
    watchlistAllowed: privateAccess || (me.member.privateWatchlist ?? me.privateWatchlist) === false,
    item: {
      id: me.member.id, username: me.member.username, favorites,
      version: version(ctx, ["profile", favorites.map(f => f.id)])
    }
  };
}

function ownRelationship(ctx: Context, f: z.infer<typeof filmWithRelationships>) {
  const row = f.relationships?.find(r => r.relationship.memberId === ctx.memberId)?.relationship;
  if (row?.productionId !== f.id || (row.privacyPolicy !== "Anyone" && !ctx.capabilities.includes("private"))) return;
  return { filmId: f.id, watched: row.watched, inWatchlist: row.inWatchlist, liked: row.liked,
    rating: halfStars(row.rating), version: version(ctx, row) };
}

export async function currentRelationship(ctx: Context, id: string, watchlistAllowed: boolean) {
  check(watchlistAllowed, 403, "private");
  const data = decode(page, await ctx.call(`/films?filmId=${encodeURIComponent(id)}`));
  check(data.items.length === 1, 409, "film_unavailable");
  const f = decode(filmWithRelationships, data.items[0]);
  check(id.startsWith("tmdb:") || f.id === id, 409, "film_mismatch");
  const result = ownRelationship(ctx, f);
  check(result, 403, "relationship_unavailable");
  return result;
}

function logItem(ctx: Context, raw: unknown) {
  const l = decode(log, raw);
  if (l.owner.id !== ctx.memberId || l.privacyPolicy === "Draft" ||
      (l.privacyPolicy !== "Anyone" && !ctx.capabilities.includes("private"))) return;
  return {
    id: l.id, film: summary(l.film ?? l.production),
    version: version(ctx, ["log", l.id, l.whenUpdated, l.privacyPolicy]),
    privacyPolicy: l.privacyPolicy, rating: halfStars(l.rating),
    ...(ctx.capabilities.includes("diary") && { diaryDetails: l.diaryDetails ?? null }),
    ...(ctx.capabilities.includes("reviews") && { reviewUrl: l.review ? `https://boxd.it/${l.id}` : null }),
    tags: l.tags2?.map(t => t.displayTag) ?? []
  };
}

function listItem(ctx: Context, raw: unknown) {
  const l = decode(list, raw);
  if (l.owner.id !== ctx.memberId ||
      ((!l.published || l.sharePolicy !== "Anyone") && !ctx.capabilities.includes("private"))) return;
  return {
    id: l.id, name: l.name, ranked: l.ranked, filmCount: l.filmCount,
    published: l.published, sharePolicy: l.sharePolicy,
    version: version(ctx, ["list", l.id, l.version, l.whenUpdated, l.published, l.sharePolicy])
  };
}

export async function currentLog(ctx: Context, id: string) {
  const item = logItem(ctx, await ctx.call(`/log-entry/${id}`));
  check(item && item.id === id, 403, "not_available");
  return item;
}

export async function currentList(ctx: Context, id: string) {
  const raw = decode(list, await ctx.call(`/list/${id}`));
  const item = listItem(ctx, raw);
  check(item && item.id === id, 403, "not_available");
  return { ...item, revision: raw.version };
}

export async function readPartner(ctx: Context, input: z.infer<typeof readInput>) {
  const { resource, limit, cursor, filmId, tmdbId, listId } = input;
  grant(ctx.capabilities, resource);
  const me = await profile(ctx);
  if (resource === "profile") return { items: [me.item], next: null };
  if (resource === "relationship") {
    check(!!filmId !== !!tmdbId, 400, "film_required");
    return { items: [await currentRelationship(ctx, filmId ?? `tmdb:${tmdbId}`, me.watchlistAllowed)], next: null };
  }
  const params = new URLSearchParams({ perPage: String(limit) });
  if (cursor) params.set("cursor", cursor);
  if (resource === "editorial") {
    const data = decode(page, await ctx.call(`/news?${params}`));
    const items = data.items.flatMap(raw => {
      const { title, url } = decode(news, raw);
      const link = new URL(url);
      if (link.origin !== "https://letterboxd.com" || link.username || link.password) return [];
      return [{ id: hash(url), title, url }];
    });
    return { items, next: data.next ?? null };
  }
  if (resource === "friends") {
    // Only authenticated network activity, without paid filters, text, ratings or a local copy.
    params.append("where", "NotIncomingActivity");
    params.append("where", "NotOwnActivity");
    params.set("excludeMemberFilmRelationships", "true");
    const data = decode(page, await ctx.call(`/member/${ctx.memberId}/activity?${params}`));
    const items = data.items.flatMap(raw => {
      const result = activity.safeParse(raw);
      if (!result.success || result.data.member.id === ctx.memberId) return [];
      const { member, whenCreated, type } = result.data;
      return [{ id: hash(JSON.stringify([member.id, type, whenCreated])), friendId: member.id,
        title: `@${member.username}`, type, whenCreated, url: `https://letterboxd.com/${member.username}/` }];
    });
    return { items, next: data.next ?? null };
  }
  if (resource === "overlap") {
    grant(ctx.capabilities, "watchlist");
    const { friendId } = input;
    check(friendId && friendId !== ctx.memberId, 400, "friend_required");
    check(me.watchlistAllowed, 403, "private");
    const friend = decode(friendship, await ctx.call(`/member/${friendId}/me`));
    check(friend.following && !friend.blocking && !friend.blockedBy, 403, "not_available");
    params.set("member", ctx.memberId);
    params.set("memberRelationship", "InWatchlist");
    const data = decode(page, await ctx.call(`/member/${friendId}/watchlist?${params}`));
    const items = data.items.flatMap(raw => {
      const f = decode(filmWithRelationships, raw);
      return ownRelationship(ctx, f)?.inWatchlist ?
        [{ id: f.id, title: f.name, url: `https://boxd.it/${f.id}` }] : [];
    });
    return { items, next: data.next ?? null };
  }
  let path: string;
  let project: (raw: unknown) => object | undefined;
  if (resource === "listEntries") {
    check(listId, 400, "list_required");
    await currentList(ctx, listId);
    path = `/list/${listId}/entries`;
    project = raw => {
      const e = decode(entry, raw);
      return {
        id: e.entryId, rank: e.rank ?? null, film: summary(e.film ?? e.production),
        notes: e.containsSpoilers ? null : e.notesLbml ?? null, containsSpoilers: !!e.containsSpoilers
      };
    };
  } else if (resource === "lists") {
    path = "/lists";
    params.set("member", ctx.memberId);
    params.set("memberRelationship", "Owner");
    if (!ctx.capabilities.includes("private")) params.set("where", "Published");
    project = raw => listItem(ctx, raw);
  } else if (resource === "diary" || resource === "reviews") {
    path = "/log-entries";
    params.set("member", ctx.memberId);
    params.set("memberRelationship", "Owner");
    params.append("where", resource === "diary" ? "HasDiaryDate" : "HasReview");
    params.append("where", "NoDrafts");
    project = raw => logItem(ctx, raw);
  } else {
    if (resource === "watchlist") check(me.watchlistAllowed, 403, "private");
    path = "/films";
    params.set("member", ctx.memberId);
    params.set("memberRelationship", {
      watchlist: "InWatchlist", watched: "Watched", likes: "Liked", ratings: "Rated"
    }[resource]);
    project = raw => {
      const f = decode(filmWithRelationships, raw);
      const rel = ownRelationship(ctx, f);
      if (!rel || (resource === "watchlist" && !rel.inWatchlist) || (resource === "watched" && !rel.watched) ||
          (resource === "likes" && !rel.liked) || (resource === "ratings" && rel.rating === null)) return;
      if (resource === "ratings") return { ...summary(f), rating: rel.rating };
      return summary(f);
    };
  }
  const data = decode(page, await ctx.call(`${path}?${params}`));
  return { items: data.items.map(project).filter(Boolean), next: data.next ?? null };
}
