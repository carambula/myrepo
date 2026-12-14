import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { test } from "node:test";
import {
  authorize, decryptTokens, encryptTokens, partnerConfig, resources, tokenGrant
} from "../src/lib/letterboxd.js";
import { type Context, readInput, readPartner } from "../src/lib/letterboxd-read.js";
import { allowWrite, prepare, writeId, writeInput } from "../src/lib/letterboxd-write.js";

const env = {
  LETTERBOXD_ENABLED: "true", LETTERBOXD_PARTNER_APPROVED: "true",
  LETTERBOXD_CLIENT_ID: "test", LETTERBOXD_CLIENT_SECRET: "test-only",
  LETTERBOXD_TOKEN_KEY: randomBytes(32).toString("base64"),
  LETTERBOXD_REVOKE_URL: "https://api.letterboxd.com/mock-revoke",
  LETTERBOXD_REDIRECT_URI: "org.example.mov:/callback",
  LETTERBOXD_GRANTS: "profile,refresh,private,relationship,write:rating,twoWay"
};
const config = partnerConfig(env)!;
const film = { id: "abc", name: "Film", releaseYear: 2009, rating: 4.5, posterPickerUrl: "hidden" };
const me = { member: { id: "mine", username: "member", privateWatchlist: false, favoriteFilms: [film] },
  emailAddress: "hidden", devicesRegisteredForPushNotifications: ["hidden"] };
const rel = { memberId: "mine", productionId: film.id, watched: true, inWatchlist: false, liked: false,
  rating: 3.5, privacyPolicy: "Anyone", privateNote: { text: "hidden" } };
const list = { id: "List", owner: me.member, sharePolicy: "Anyone", published: true, name: "List",
  filmCount: 1, ranked: false, whenUpdated: "2025-12-01T00:00:00Z", version: 12 };
const context = (response: unknown, caps: string[] = [...resources]): Context => ({
  capabilities: caps, memberId: me.member.id, linkId: randomUUID(),
  call: async path => path === "/me" ? me : response
});

test("partner setup fails closed and authorization asks only for opted-in scopes", () => {
  for (const field of Object.keys(env)) assert.equal(partnerConfig({ ...env, [field]: "" }), null);
  for (const grants of ["*", "profile,write:*", "profile,client:firstparty", "private"]) {
    assert.equal(partnerConfig({ ...env, LETTERBOXD_GRANTS: grants }), null);
  }
  assert.equal(partnerConfig({ ...env, LETTERBOXD_REVOKE_URL: "https://other.example/revoke" }), null);
  const read = authorize(config, { write: false, private: false, refresh: false });
  assert.deepEqual(read.capabilities, ["profile", "relationship"]);
  assert.equal(new URL(read.response.authorizationUrl).searchParams.get("scope"), null);
  const { response } = authorize(config, { write: true, private: true, refresh: true });
  const url = new URL(response.authorizationUrl);
  assert.equal(url.pathname, "/api/v0/auth/authorize");
  assert.equal(url.searchParams.get("redirect_uri"), env.LETTERBOXD_REDIRECT_URI);
  assert.equal(url.searchParams.get("state"), response.state);
  assert.deepEqual(url.searchParams.get("scope")?.split(" ").sort(), ["content:modify", "oauth:refresh", "profile:private:view"]);
  assert(!url.href.includes(env.LETTERBOXD_CLIENT_SECRET));
});

test("server enforces scopes even when user consents to more", async t => {
  t.mock.method(globalThis, "fetch", async (_url: string, init: RequestInit) => {
    assert.equal(init.redirect, "error");
    assert.equal((init.body as URLSearchParams).get("code"), "c+&");
    return Response.json({ access_token: "a", refresh_token: "r", expires_in: 900, scope: "user oauth:refresh" });
  });
  const result = await tokenGrant(config, config.grants, { code: "c+&" });
  assert.deepEqual(result.capabilities, ["profile", "refresh", "relationship"]);
});

test("randomized token encryption binds both accounts and detects tampering", () => {
  const tokens = { access: "access", refresh: "refresh" };
  const box = encryptTokens(config.key, "A:a", tokens);
  assert.notEqual(box, encryptTokens(config.key, "A:a", tokens));
  assert.deepEqual(decryptTokens(config.key, "A:a", box), tokens);
  assert.throws(() => decryptTokens(config.key, "B:a", box));
  assert.throws(() => decryptTokens(config.key, "A:b", box));
  const bytes = Buffer.from(box, "base64");
  bytes[30] ^= 1;
  assert.throws(() => decryptTokens(config.key, "A:a", bytes.toString("base64")));
});

test("relationship validates member, privacy, half-stars, and hides unrelated fields", async () => {
  const input = readInput.parse({ resource: "relationship", filmId: film.id });
  const data = { items: [{ ...film, relationships: [
    { relationship: { ...rel, memberId: "other", rating: 1 } }, { relationship: rel }
  ] }] };
  const ctx = context(data);
  const page = await readPartner(ctx, input);
  const item = page.items[0] as typeof rel & { version: string };
  assert.equal(item.rating, 7);
  assert.ok(!JSON.stringify(page).includes("hidden"));
  assert.ok(!JSON.stringify(await readPartner(ctx, readInput.parse({ resource: "profile" }))).includes("hidden"));
  data.items[0].relationships.pop();
  await assert.rejects(readPartner(ctx, input), /relationship_unavailable/);
  data.items[0].relationships.push({ relationship: { ...rel, privacyPolicy: "You" } });
  await assert.rejects(readPartner(ctx, input), /relationship_unavailable/);
  await assert.rejects(readPartner(context(data, ["profile"]), input), /not_granted/);
  assert.throws(() => readInput.parse({ ...input, filmId: "../me" }));
});

test("diary is owner-only, paginated and does not leak private, draft or review text", async () => {
  const record = { owner: me.member, production: film, id: "L", privacyPolicy: "Anyone",
    whenUpdated: "2026-01-01", review: { text: "hidden" }, diaryDetails: { diaryDate: "2000-02-29", rewatch: true } };
  const ctx = context(undefined);
  ctx.call = async path => {
    if (path === "/me") return me;
    const u = new URL(path, "https://example.org");
    assert.equal(u.searchParams.get("member"), me.member.id);
    assert.equal(u.searchParams.get("memberRelationship"), "Owner");
    assert.equal(u.searchParams.get("cursor"), "a+b?&=");
    assert.deepEqual(u.searchParams.getAll("where"), ["HasDiaryDate", "NoDrafts"]);
    return { items: [record, { ...record, privacyPolicy: "You" }, { ...record, privacyPolicy: "Draft" },
      { ...record, owner: { id: "other" } }], next: "cursor2" };
  };
  const page = await readPartner(ctx, readInput.parse({ resource: "diary", cursor: "a+b?&=" }));
  assert.equal(page.items.length, 1);
  assert.equal(page.next, "cursor2");
  assert(!JSON.stringify(page).includes("hidden"));
  assert(JSON.stringify(page).includes("https://boxd.it/L"));
  assert.throws(() => readInput.parse({ resource: "diary", limit: "51" }));
  assert.throws(() => readInput.parse({ resource: "diary", member: "other" }));
});

test("discovery is grant-scoped, link-only and respects watchlist visibility and blocks", async () => {
  const ctx = context(undefined);
  let blocked = true;
  ctx.call = async path => {
    if (path === "/me") return me;
    if (path === "/member/friend/me") return { blocking: false, blockedBy: blocked, following: true };
    if (path.startsWith("/news?")) return { items: [
      { title: "Story", url: "https://letterboxd.com/journal/example/", longDescription: "hidden" },
      { title: "Offsite", url: "https://example.org" }
    ] };
    if (path.startsWith("/member/mine/activity?")) return { items: [
      { member: { id: "friend", username: "someone" }, whenCreated: "2026-01-01",
        type: "ReviewActivity", review: "hidden" }
    ] };
    assert(path.startsWith("/member/friend/watchlist?"));
    return { items: [true, false].map(inWatchlist => ({
      ...film, relationships: [{ relationship: { ...rel, inWatchlist } }]
    })) };
  };
  for (const resource of ["friends", "editorial"]) {
    const input = readInput.parse({ resource });
    await assert.rejects(readPartner(context(null, ["profile"]), input), /not_granted/);
    const page = await readPartner(ctx, input);
    assert.equal(page.items.length, 1);
    assert(!JSON.stringify(page).includes("hidden"));
  }
  const input = readInput.parse({ resource: "overlap", friendId: "friend" });
  await assert.rejects(readPartner(ctx, input), /not_available/);
  blocked = false;
  assert.deepEqual((await readPartner(ctx, input)).items, [{ id: "abc", title: "Film", url: "https://boxd.it/abc" }]);
});

test("list ownership, entry spoilers, positions and native version are enforced", async () => {
  const ctx = context(undefined);
  ctx.call = async path => {
    if (path === "/me") return me;
    if (path === "/list/List") return list;
    if (path.startsWith("/lists?")) return { items: [list] };
    return { items: [{ entryId: "e", production: film, notesLbml: "hidden", containsSpoilers: true }] };
  };
  const lists = await readPartner(ctx, readInput.parse({ resource: "lists" }));
  const version = (lists.items[0] as { version: string }).version;
  const entries = readInput.parse({ resource: "listEntries", listId: list.id });
  assert(!JSON.stringify(await readPartner(ctx, entries)).includes("hidden"));
  const raw = { action: "editList", listId: list.id, confirmed: true, operationId: randomUUID(),
    baseVersion: version, entries: [{ action: "UPDATE", position: 0, newPosition: 1 }] };
  const input = writeInput.parse(raw);
  const plan = await prepare(ctx, input);
  assert.equal((plan.body as {version:number}).version, 12);
  assert.throws(() => writeId(input, plan, { messages: [{ type: "Error" }] }), /partner_rejected/);
  assert.throws(() => writeInput.parse({ ...raw, entries: [{ action: "CLEAR" }] }));
  await assert.rejects(readPartner(context({ ...list, owner: { id: "other" } }), entries), /not_available/);
});

test("writes reject unconfirmed, out-of-range, off-grant, extra and echo inputs", () => {
  const raw = { action: "rating", operationId: randomUUID(), confirmed: true, baseVersion: "a".repeat(64),
    filmId: film.id, value: 9 };
  for (const override of [{ confirmed: false }, { origin: "remote" }, { value: 11 },
    { value: 2.5 }, { notes: "private" }, { operationId: "abc" }, { action: "delete" }]) {
    assert.throws(() => writeInput.parse({ ...raw, ...override }));
  }
  const local = writeInput.parse({ ...raw, origin: "local" });
  assert.throws(() => allowWrite(config.grants, ["like"], local), /not_granted/);
  assert.throws(() => allowWrite(["twoWay"], ["rating"], local), /not_granted/);
  allowWrite(config.grants, ["rating"], local);
  const { value, ...base } = raw;
  const review = writeInput.parse({ ...base, action: "log", privacyPolicy: "Anyone",
    review: { text: "I wrote this", containsSpoilers: true } });
  assert.throws(() => allowWrite(["write:log"], [], review), /not_granted/);
});

test("confirmed film mutations use dedicated endpoints, calendar days and exact half-stars", async () => {
  const ctx = context({ items: [{ ...film, relationships: [{ relationship: rel }] }] });
  const page = await readPartner(ctx, readInput.parse({ resource: "relationship", filmId: film.id }));
  const base = { operationId: randomUUID(), confirmed: true, filmId: film.id,
    baseVersion: (page.items[0] as { version: string }).version };
  for (const [action, value, path, body] of [
    ["watched", false, "watch", { watched: false }],
    ["like", true, "like", { liked: true }],
    ["watchlist", true, "watchlist", { inWatchlist: true }],
    ["rating", null, "rate", { rating: null }],
    ["rating", 1, "rate", { rating: 0.5 }]
  ]) {
    const input = writeInput.parse({ ...base, action, value });
    const plan = await prepare(ctx, input);
    assert.deepEqual(plan, { method: "PATCH", path: `/me/${path}/abc`, body, remoteId: film.id });
  }
  const diaryDetails = { diaryDate: "2024-02-29", rewatch: true };
  const review = { text: "Explicit review", containsSpoilers: true };
  const input = writeInput.parse({ ...base, action: "log", privacyPolicy: "You", diaryDetails, rating: 7, review });
  assert.throws(() => allowWrite(["write:log", "write:review"], [], input), /not_granted/);
  const plan = await prepare(ctx, input);
  assert.equal(plan.path, "/log-entries");
  assert.deepEqual(JSON.parse(JSON.stringify(plan.body)), { filmId: film.id, diaryDetails, review,
    rating: 3.5, privacyPolicy: "You" });
  assert.equal(writeId(input, plan, { id: "newLog" }), "newLog");
  assert.throws(() => writeInput.parse({ ...input, diaryDetails: { diaryDate: "2025-02-29", rewatch: true } }));
});

test("visibility changes invalidate a previously previewed diary edit even if timestamp is unchanged", async () => {
  const item = { id: "Log", production: film, owner: me.member, whenUpdated: "2026-01-01",
    privacyPolicy: "You", diaryDetails: { diaryDate: "2025-02-02", rewatch: false } };
  const ctx = context(undefined, [...resources, "private"]);
  ctx.call = async path => path === "/me" ? me : path === "/log-entry/Log" ? item : { items: [item] };
  const page = await readPartner(ctx, readInput.parse({ resource: "diary" }));
  const edit = writeInput.parse({ action: "editLog", logId: item.id, operationId: randomUUID(),
    confirmed: true, baseVersion: (page.items[0] as { version: string }).version, tags: ["personal"] });
  assert.equal((await prepare(ctx, edit)).path, "/log-entry/Log");
  item.privacyPolicy = "Anyone";
  await assert.rejects(prepare(ctx, edit), /conflict/);
});
