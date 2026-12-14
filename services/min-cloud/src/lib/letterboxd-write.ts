import { z } from "zod";
import { check, grant, lid, type Mutation } from "./letterboxd.js";
import { type Context, currentList, currentLog, currentRelationship, decode, profile } from "./letterboxd-read.js";

const halfStars = z.int().min(1).max(10);
const text = z.string().min(1).max(100_000).refine(t => t.trim().length > 0);
const common = {
  operationId: z.uuid(), confirmed: z.literal(true),
  baseVersion: z.string().regex(/^[a-f0-9]{64}$/)
};
const relation = {
  ...common, filmId: lid, origin: z.enum(["manual", "local"]).default("manual")
};
const logFields = {
  diaryDetails: z.strictObject({ diaryDate: z.iso.date(), rewatch: z.boolean() }).optional(),
  review: z.strictObject({ text, containsSpoilers: z.boolean() }).optional(),
  tags: z.array(z.string().min(1).max(128)).max(50).optional(),
  rating: halfStars.optional()
};
const visibility = z.enum(["Anyone", "Friends", "You"]);
const position = z.int().min(0).max(100_000);
const entry = {
  newPosition: position.optional(), notes: text.optional(), containsSpoilers: z.boolean().optional()
};
const add = z.strictObject({ action: z.literal("ADD"), film: lid, ...entry });
const update = z.strictObject({ action: z.literal("UPDATE"), position, ...entry });
const title = z.string().trim().min(1).max(200);
export const writeInput = z.discriminatedUnion("action", [
  z.strictObject({ ...relation, action: z.enum(["watched", "watchlist", "like"]), value: z.boolean() }),
  z.strictObject({ ...relation, action: z.literal("rating"), value: halfStars.nullable() }),
  z.strictObject({ ...common, action: z.literal("log"), filmId: lid, privacyPolicy: visibility, ...logFields }),
  z.strictObject({ ...common, action: z.literal("editLog"), logId: lid, ...logFields }),
  z.strictObject({ ...common, action: z.literal("favorites"), filmIds: z.array(lid).max(4) }),
  z.strictObject({
    ...common, action: z.literal("createList"), name: title, ranked: z.boolean(), sharePolicy: visibility,
    entries: z.array(add).min(1).max(100)
  }),
  z.strictObject({
    ...common, action: z.literal("editList"), listId: lid, name: title.optional(),
    ranked: z.boolean().optional(), entries: z.array(z.union([add, update])).min(1).max(100).optional()
  })
]);
export type Write = z.infer<typeof writeInput>;

export function allowWrite(caps: string[], twoWay: string[], input: Write) {
  grant(caps, `write:${input.action}`);
  if ("origin" in input && input.origin === "local") {
    grant(caps, "twoWay");
    grant(twoWay, input.action);
  }
  if ("review" in input && input.review) grant(caps, "write:review");
  if ((input.action === "log" && input.privacyPolicy !== "Anyone") ||
      (input.action === "createList" && input.sharePolicy !== "Anyone")) grant(caps, "private");
}

type Plan = Mutation & { path: string; remoteId?: string };

// The read is repeated immediately before dispatch. Only list updates have
// provider-side compare-and-set; never invent an If-Match for the other APIs.
export async function prepare(ctx: Context, input: Write): Promise<Plan> {
  const me = await profile(ctx);
  const compare = (current: string) => check(current === input.baseVersion, 409, "conflict");
  const patch = (path: string, body: object, remoteId: string): Plan => ({ path, body, remoteId, method: "PATCH" });
  if ("filmId" in input) compare((await currentRelationship(ctx, input.filmId, me.watchlistAllowed)).version);
  switch (input.action) {
    case "watched":
      return patch(`/me/watch/${input.filmId}`, { watched: input.value }, input.filmId);
    case "like":
      return patch(`/me/like/${input.filmId}`, { liked: input.value }, input.filmId);
    case "watchlist":
      return patch(`/me/watchlist/${input.filmId}`, { inWatchlist: input.value }, input.filmId);
    case "rating":
      return patch(`/me/rate/${input.filmId}`, { rating: input.value === null ? null : input.value / 2 }, input.filmId);
    case "favorites":
      compare(me.item.version);
      check(new Set(input.filmIds).size === input.filmIds.length, 400, "duplicate_favorite");
      return patch("/me/favorite-films", { favoriteFilms: input.filmIds }, ctx.memberId);
    case "log":
    case "editLog": {
      const { diaryDetails, review, tags, rating } = input;
      const body = { diaryDetails, review, tags, rating: rating === undefined ? undefined : rating / 2 };
      if (input.action === "log") {
        check(diaryDetails || review, 400, "date_or_review_required");
        return { path: "/log-entries", method: "POST",
          body: { ...body, filmId: input.filmId, privacyPolicy: input.privacyPolicy } };
      }
      check(diaryDetails || review || tags || rating, 400, "empty_change");
      compare((await currentLog(ctx, input.logId)).version);
      return patch(`/log-entry/${input.logId}`, body, input.logId);
    }
    case "createList": {
      compare(me.item.version);
      const { name, ranked, sharePolicy, entries } = input;
      return { method: "POST", path: "/lists",
        body: { name, ranked, sharePolicy, published: sharePolicy === "Anyone", entries } };
    }
    case "editList": {
      const { listId, name, ranked, entries } = input;
      check(name || ranked !== undefined || entries, 400, "empty_change");
      const current = await currentList(ctx, listId);
      compare(current.version);
      check(current.revision !== undefined, 409, "missing_revision");
      return patch(`/list/${listId}`, { name, ranked, entries, version: current.revision }, listId);
    }
  }
}

export function writeId(input: Write, plan: Plan, raw: unknown) {
  if (input.action === "log") return decode(z.object({ id: lid }), raw).id;
  if (["editLog", "editList", "createList"].includes(input.action)) {
    const response = decode(z.object({
      messages: z.array(z.object({ type: z.enum(["Success", "Error"]) })),
      data: z.object({ id: lid }).nullish()
    }), raw);
    check(!response.messages.some(m => m.type === "Error"), 409, "partner_rejected");
    check(response.data && (!plan.remoteId || plan.remoteId === response.data.id), 503, "partner_response");
    return response.data.id;
  }
  check(plan.remoteId, 503, "partner_response");
  return plan.remoteId;
}

export function receipt(input: Write, remoteId: string) {
  const { action, operationId } = input;
  const watchlistMayChange = action === "log" || action === "editLog" ||
    (action === "watched" && input.value) || (action === "rating" && input.value !== null);
  return { action, operationId, remoteId, watchlistMayChange };
}
