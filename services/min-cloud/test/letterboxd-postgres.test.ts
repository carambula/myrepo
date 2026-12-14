import { test } from "node:test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { randomBytes, randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";
import express from "express";
import pg from "pg";
import { hash } from "../src/lib/letterboxd.js";

// Opt-in only; never use the service DATABASE_URL. Use an isolated schema and
// intercept all partner I/O. The only real HTTP requests are to local Express.
const database = process.env.LETTERBOXD_TEST_DATABASE_URL;
test("Letterboxd account lifecycle, retries and isolation", { skip: !database }, async t => {
  const schema = "lb_" + randomBytes(8).toString("hex");
  const admin = new pg.Client({ connectionString: database });
  await admin.connect();
  await admin.query(`CREATE SCHEMA ${schema}`);
  const url = new URL(database!);
  url.searchParams.set("options", `-csearch_path=${schema}`);
  Object.assign(process.env, {
    DATABASE_URL: url.href,
    LETTERBOXD_ENABLED: "false", LETTERBOXD_PARTNER_APPROVED: "true",
    LETTERBOXD_CLIENT_ID: "test", LETTERBOXD_CLIENT_SECRET: "test-only",
    LETTERBOXD_TOKEN_KEY: randomBytes(32).toString("base64"),
    LETTERBOXD_REDIRECT_URI: "org.example.mov:/callback",
    LETTERBOXD_REVOKE_URL: "https://api.letterboxd.com/mock-revoke",
    LETTERBOXD_GRANTS: "profile,refresh,relationship,diary,write:rating,write:log,twoWay"
  });
  const { query, closePool } = await import("../src/db.js");
  t.after(async () => {
    await closePool();
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });
  assert.equal((await query("SELECT current_schema()")).rows[0].current_schema, schema);
  await query(`
    CREATE TABLE users(id uuid PRIMARY KEY, email text, handle text, display_name text, avatar_url text, bio text, is_admin bool);
    CREATE TABLE sessions(user_id uuid, token_hash text, expires_at timestamptz)`);
  const sql = await readFile(new URL("../db/migrations/051_letterboxd_partner.sql", import.meta.url), "utf8");
  await query(sql);
  await query(sql);
  const user = randomUUID(), other = randomUUID();
  for (const id of [user, other]) {
    await query("INSERT INTO users(id) VALUES ($1)", [id]);
    await query("INSERT INTO sessions VALUES ($1,$2,now()+interval '1 day')", [id, hash(id)]);
  }
  const { default: router } = await import("../src/routes/letterboxd.js");
  const { refreshDue } = await import("../src/lib/letterboxd-account.js");
  const server = express().use(router).listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => { server.close(); });
  const address = server.address();
  assert(address && typeof address === "object");
  const local = fetch;
  const run = async (path: string, body?: object, id = user, expected = 200) => {
    const response = await local(`http://127.0.0.1:${address.port}/${path}`, {
      headers: { Authorization: `Bearer ${id}`, "Content-Type": "application/json" },
      method: body ? "POST" : "GET", body: JSON.stringify(body)
    });
    const json = await response.json();
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.equal(response.status, expected, `${path}: ${JSON.stringify(json)}`);
    return json;
  };
  let calls = 0, refreshes = 0, lost = false, rating = 2, failRevoke = false;
  const mutations: object[] = [], revoked: string[] = [];
  t.mock.method(globalThis, "fetch", async (raw: string, init: RequestInit) => {
    calls++;
    const { origin, pathname } = new URL(raw);
    assert.equal(origin, "https://api.letterboxd.com");
    const form = init.body as URLSearchParams;
    if (pathname === "/mock-revoke") {
      revoked.push(form.get("token")!);
      return new Response(null, { status: failRevoke ? 500 : 200 });
    }
    if (pathname === "/api/v0/auth/token") {
      if (form.get("grant_type") === "refresh_token") {
        assert.equal(form.get("refresh_token"), "refresh1");
        if (++refreshes === 1) return new Response(null, { status: 503 });
        return Response.json({ access_token: "access2", refresh_token: "refresh2", expires_in: 3600 });
      }
      if (form.get("code") === "bad") return new Response(null, { status: 400 });
      return Response.json({ access_token: "access1", refresh_token: "refresh1", expires_in: 3600,
        scope: "user content:modify oauth:refresh" });
    }
    if (init.method === "GET" && pathname === "/api/v0/me") {
      return Response.json({ member: { id: "MEM", username: "username", privateWatchlist: false } });
    }
    if (init.method === "GET" && pathname === "/api/v0/films") {
      return Response.json({ items: [{ id: "abc", name: "Name", relationships: [{ relationship: {
        memberId: "MEM", productionId: "abc", privacyPolicy: "Anyone", watched: true, liked: false,
        inWatchlist: true, rating
      } }] }] });
    }
    mutations.push(JSON.parse(String(init.body)));
    if (lost) throw new Error("simulated timeout");
    assert.equal(pathname, "/api/v0/me/rate/abc");
    return new Response(null, { status: 204 });
  });

  await run("status", undefined, "invalid", 401);
  assert.equal((await run("status")).enabled, false);
  await run("authorize", {}, user, 503);
  assert.equal(calls, 0);
  process.env.LETTERBOXD_ENABLED = "true";
  const bad = { state: (await run("authorize", {})).state, code: "bad" };
  await run("exchange", bad, user, 409);
  await run("exchange", bad, user, 400);
  const start = await run("authorize", { write: true, refresh: true });
  const body = { state: start.state, code: "good" };
  await run("exchange", body, other, 400);
  const linked = await run("exchange", body);
  assert.equal(linked.memberId, "MEM");
  assert.equal((await run("status", undefined, other)).connected, false);
  await run("read/profile", undefined, other, 409);
  const box = (await query("SELECT token_box FROM letterboxd_links")).rows[0].token_box;
  assert(!box.includes("access1") && !box.includes("refresh1"));
  const relation = async () => (await run("read/relationship?filmId=abc")).items[0];
  const initial = await relation();
  const edit = { action: "rating", filmId: "abc", confirmed: true, baseVersion: initial.version,
    operationId: randomUUID(), origin: "local", value: 9 };
  await run("write", edit, user, 403);
  await run("sync", { twoWay: ["rating"] });
  rating = 3.5;
  assert.equal((await run("write", edit, user, 409)).error, "conflict");
  assert.equal(mutations.length, 0);
  const confirmed = { ...edit, operationId: randomUUID(), baseVersion: (await relation()).version };
  const receipt = await run("write", confirmed);
  assert.equal(receipt.watchlistMayChange, true);
  assert.deepEqual(await run("write", confirmed), receipt);
  await run("write", { ...confirmed, value: 2 }, user, 409);
  assert.deepEqual(mutations, [{ rating: 4.5 }]);
  lost = true;
  const log = { action: "log", filmId: "abc", confirmed: true, baseVersion: confirmed.baseVersion,
    operationId: randomUUID(), privacyPolicy: "Anyone", diaryDetails: { diaryDate: "2025-02-21", rewatch: true } };
  for (let i = 0; i < 2; i++) assert.equal((await run("write", log, user, 409)).error, "uncertain");
  assert.equal(mutations.length, 2);
  assert.equal((await run("status")).pendingChanges, 1);
  const checked = { operationId: log.operationId, confirmed: true };
  await run("acknowledge", checked, other, 409);
  assert.equal((await run("acknowledge", checked)).pendingChanges, 0);
  assert.equal((await run("write", log, user, 409)).error, "uncertain");
  assert.equal(mutations.length, 2);

  await query("UPDATE letterboxd_links SET expires_at=now()+interval '2 minutes'");
  await run("pause", { paused: true });
  await run("read/profile", undefined, user, 409);
  assert.deepEqual(await refreshDue(), { refreshed: 0, failed: 0 });
  await run("pause", { paused: false });
  assert.deepEqual(await refreshDue(), { refreshed: 0, failed: 1 });
  assert.deepEqual(await refreshDue(), { refreshed: 0, failed: 0 });
  await query("UPDATE letterboxd_links SET refresh_after=now()");
  assert.deepEqual(await refreshDue(), { refreshed: 1, failed: 0 });
  assert.equal((await run("disconnect", {})).revoked, true);
  assert.deepEqual(revoked.sort(), ["access2", "refresh2"]);
  assert.equal((await query("SELECT * FROM letterboxd_operations")).rowCount, 0);
  await run("exchange", body, user, 400);
  const second = await run("authorize", { write: true });
  await run("exchange", { code: "good", state: second.state });
  assert.equal((await run("write", log, user, 409)).error, "conflict");
  failRevoke = true;
  const result = await run("disconnect", {});
  assert.equal(result.revoked, false);
  assert.equal(result.connected, false);
});
