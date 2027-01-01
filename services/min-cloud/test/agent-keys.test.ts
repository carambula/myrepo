import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { readFile } from "node:fs/promises";
import { after, before, test } from "node:test";
import express from "express";
import pg from "pg";

const database = process.env.MIN_AGENT_TEST_DATABASE_URL;
const dbTest = (name: string, run: () => Promise<void>) => test(name, { skip: !database }, run);

let base: string;
let session: string;
let query: typeof import("../src/db.js").query;
let resetKeyLimit: () => void;
let cleanup = async () => {};

before(async () => {
  if (!database) return;
  const schema = `keys_${randomUUID().replaceAll("-", "")}`;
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
  const routes = await import("../src/routes/agent.js");
  resetKeyLimit = routes.resetKeyLimit;
  const server = express().use(express.json()).use(routes.default).listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  base = `http://127.0.0.1:${address.port}`;
  cleanup = async () => {
    server.closeAllConnections();
    server.close();
    await db.closePool();
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  };
  const user = await createUser({ email: `${randomUUID()}@example.invalid`, password: randomUUID() });
  session = (await createSession(user.id)).token;
});
after(() => cleanup());

const reply = async (response: Response) => ({ status: response.status, body: await response.json() as any });
const call = async (method: string, path: string, token?: string, body?: unknown) => reply(await fetch(base + path, {
  method, body: body === undefined ? undefined : JSON.stringify(body),
  headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) }
}));
const make = (name: string, grants: object, token = session) => call("POST", "/v1/agent/keys", token, { name, grants });

test("the connector spec is read the way Cadence reads it", async () => {
  const { decodeSpec, discovery, isSafeRedirect } = await import("../src/lib/agent-connect.js");
  // The production connect URL Cadence recorded when its page was 404ing, with the host and name changed.
  const spec = Buffer.from(JSON.stringify({
    version: 2,
    connector: { name: "custom.min-cloud", mode: "api_key", hosts: ["min-cloud-production.up.railway.app"],
      token_proxy: [{ field: "access_token", placement: "bearer_header" }] }
  })).toString("base64");
  const found = discovery({ service: "min-cloud", spec, redirect_uri: "https://min-cloud-production.up.railway.app/done" },
    "min-cloud-production.up.railway.app");
  assert.deepEqual(
    [found.ok, found.connector, found.mode, found.token_field, found.placement, found.token_prefix, found.hosts_match, found.redirect_ok],
    [true, "custom.min-cloud", "api_key", "access_token", "bearer_header", "minagt_", true, true]);
  assert.equal(discovery({ spec }, "elsewhere.example").hosts_match, false);
  assert.deepEqual(decodeSpec(""), {});
  assert.throws(() => decodeSpec("%%%not-base64%%%"));
  const connector = { hosts: ["listed.example"] };
  assert.equal(isSafeRedirect("https://listed.example/cb", connector, "elsewhere.example"), true);
  assert.equal(isSafeRedirect("http://localhost:8000/done", {}, "localhost:4000"), true);
  assert.equal(isSafeRedirect("http://localhost:8000/done", {}, "min.example"), false);
  assert.equal(isSafeRedirect("https://evil.example/steal", connector, "min.example"), false);
  assert.equal(isSafeRedirect("javascript:alert(1)", connector, "min.example"), false);
  assert.equal(isSafeRedirect("http://evil.example/x", connector, "min.example"), false);
});

dbTest("the guide and the catalog read like Cadence's, and the Cadence-style calls work", async () => {
  const guide = await fetch(`${base}/agent`);
  assert.equal(guide.status, 200);
  assert.match(guide.headers.get("content-type") ?? "", /^text\/markdown/);
  const text = await guide.text();
  for (const part of [`GET ${base}/agent.json`, `POST ${base}/agent/whoami`, `POST ${base}/agent/actions/{name}`,
    `${base}/connect/api-key`, "Authorization: Bearer minagt_", "connect_complete", "### `list_movies`"]) {
    assert.ok(text.includes(part), part);
  }
  const catalog = (await call("GET", "/agent.json")).body;
  assert.deepEqual([catalog.guide, catalog.connect, catalog.whoami], ["/agent", "/connect/api-key", "/agent/whoami"]);
  assert.ok(catalog.actions_catalog.some((action: any) => action.name === "list_movies" && action.input));

  const missing = await call("POST", "/agent/whoami", undefined, {});
  assert.deepEqual([missing.status, missing.body.ok, missing.body.error.code], [401, false, "unauthorized"]);

  const token = (await make("Cadence style", { mov: "write", fit: "read" })).body.token;
  const who = await call("POST", "/agent/whoami", token, {});
  assert.equal(who.status, 200, JSON.stringify(who.body));
  assert.deepEqual([who.body.ok, who.body.data.name, who.body.data.access], [true, "Cadence style", { mov: "write", fit: "read" }]);
  assert.ok(who.body.data.user_id);

  const listed = await call("POST", "/agent/catalog", token, {});
  assert.ok(listed.body.data.actions.some((action: any) => action.name === "list_movies"));
  assert.ok(!listed.body.data.actions.some((action: any) => action.name === "export_vid_library"));

  const read = await call("POST", "/agent/actions/list_movies", token, { query: "Heat" });
  assert.deepEqual([read.status, read.body.ok, read.body.action, Array.isArray(read.body.data.movies)], [200, true, "list_movies", true]);
  const refused = await call("POST", "/agent/actions/export_vid_library", token, {});
  assert.deepEqual([refused.status, refused.body.ok, refused.body.error.code, refused.body.reason], [403, false, "forbidden", "wrong_app"]);
  assert.match(refused.body.error.message, /isn't allowed to read vid min/);
  const unknown = await call("POST", "/agent/actions/no_such_action", token, {});
  assert.deepEqual([unknown.body.ok, unknown.body.action], [false, "no_such_action"]);
  assert.equal((await call("POST", "/agent/actions/list_movies", token, ["not", "an", "object"])).status, 400);

  const checked = await call("POST", "/v1/agent/keys/check", token, {});
  assert.deepEqual([checked.status, checked.body.name], [200, "Cadence style"]);
  assert.equal((await call("POST", "/v1/agent/keys/check", "minagt_not_a_real_token", {})).status, 401);
});

dbTest("the token page is not cached, answers the connector discovery, and offers the apps", async () => {
  const page = await fetch(`${base}/connect/api-key?service=Tobo`, { headers: { Accept: "text/html" } });
  assert.equal(page.status, 200);
  assert.equal(page.headers.get("cache-control"), "no-store");
  assert.equal(page.headers.get("referrer-policy"), "no-referrer");
  assert.match(page.headers.get("content-security-policy") ?? "", /default-src 'self'/);
  assert.match(await page.text(), /<script src="\/connect-key\.js"><\/script>/);

  const described = await reply(await fetch(`${base}/connect/api-key?service=min-cloud`, { headers: { Accept: "application/json" } }));
  assert.deepEqual([described.body.ok, described.body.token_prefix, described.body.tokenPrefix, described.body.guide],
    [true, "minagt_", "minagt_", "/agent"]);
  assert.deepEqual(
    Object.fromEntries(described.body.apps.map((app: any) => [app.id, app.most])),
    { mov: "write", pod: "write", vid: "read", cyc: "read", spin: "read", fit: "read" }
  );
  assert.deepEqual((await call("GET", "/v1/agent/keys/options")).body.apps, described.body.apps);
  const bad = await fetch(`${base}/connect/api-key?spec=%%%`, { headers: { Accept: "application/json" } });
  assert.equal(bad.status, 400);
});

dbTest("every element the page script looks up exists in the page", async () => {
  const [html, script] = await Promise.all(["connect-key.html", "connect-key.js"].map(file =>
    readFile(new URL(`../public/${file}`, import.meta.url), "utf8")));
  const ids = new Set([...script.matchAll(/\$\("([A-Za-z]+)"\)/g)].map(match => match[1]));
  assert.ok(ids.size > 10, String(ids.size));
  for (const id of ids) assert.ok(html.includes(`id="${id}"`), id);
  assert.doesNotMatch(html, /<script>|onclick=|style=/, "inline code would be blocked by the page's policy");
});

dbTest("a signed-in person makes a token, and it works as chosen", async () => {
  resetKeyLimit();
  const made = await make("  Tobo\n ", { mov: "write", pod: "read", fit: "read", vid: "none" });
  assert.equal(made.status, 201, JSON.stringify(made.body));
  const { token, connection, replaced } = made.body;
  assert.match(token, /^minagt_[A-Za-z0-9_-]{43}$/);
  assert.deepEqual([connection.name, connection.access, replaced], ["Tobo", { mov: "write", pod: "read", fit: "read" }, 0]);

  const stored = await query("SELECT token_hash, name, scopes::text AS scopes FROM agent_connections WHERE id = $1", [connection.id]);
  assert.ok(!JSON.stringify(stored.rows).includes(token), "only the hash is kept");

  const who = await call("GET", "/v1/whoami", token);
  assert.equal(who.status, 200);
  assert.equal(who.body.connection.name, "Tobo");
  assert.match(who.body.snapshots.fit.note, /no copy of fit min yet/);
  assert.equal((await call("POST", "/invoke", token, { name: "list_movies", arguments: {} })).status, 200);

  const refused = await call("POST", "/invoke", token, { name: "export_vid_library", arguments: {} });
  assert.deepEqual([refused.status, refused.body.reason], [403, "wrong_app"]);
  assert.match(refused.body.message, /Tobo isn't allowed to read vid min/);

  const listed = (await call("GET", "/v1/agent/connections", session)).body.connections;
  assert.deepEqual(listed.filter((row: any) => row.name === "Tobo").map((row: any) => [row.name, row.access]), [["Tobo", { mov: "write", pod: "read", fit: "read" }]]);
});

dbTest("only a signed-in person can make a token", async () => {
  resetKeyLimit();
  assert.equal((await make("Nobody", { mov: "read" }, "")).status, 401);
  const agent = (await make("Maker", { mov: "write" })).body.token;
  assert.equal((await make("Second", { mov: "read" }, agent)).status, 401);
  assert.equal((await call("GET", "/v1/agent/connections", agent)).status, 401);
});

dbTest("choices that cannot be honoured are refused in plain words", async () => {
  resetKeyLimit();
  const copy = await make("Writer", { fit: "write" });
  assert.deepEqual([copy.status, copy.body.message], [403, "fit min can only be read. Changes there would not reach your device."]);
  const nothing = await make("Empty", { mov: "none" });
  assert.deepEqual([nothing.status, nothing.body.message], [400, "Choose read or write for at least one app."]);
  assert.equal((await make("Unknown", { nope: "read" })).status, 400);
  assert.equal((await make("Missing", undefined as unknown as object)).status, 400);
  const named = await make("", { pod: "read" });
  assert.equal(named.body.connection.name, "Agent");
});

dbTest("making a token with the same name replaces the earlier one, and revoking ends it", async () => {
  resetKeyLimit();
  const first = (await make("Helper", { mov: "read" })).body;
  const second = (await make("helper", { mov: "write" })).body;
  assert.equal(second.replaced, 1);

  const old = await call("GET", "/v1/whoami", first.token);
  assert.deepEqual([old.status, old.body.reason], [403, "replaced"]);
  assert.equal((await call("GET", "/v1/whoami", second.token)).status, 200);
  const listed = (await call("GET", "/v1/agent/connections", session)).body.connections;
  assert.equal(listed.filter((row: any) => row.name.toLowerCase() === "helper").length, 1);

  assert.equal((await call("DELETE", `/v1/agent/connections/${second.connection.id}`, session)).status, 200);
  const ended = await call("GET", "/v1/whoami", second.token);
  assert.deepEqual([ended.status, ended.body.reason], [403, "revoked"]);
});

dbTest("one account cannot make tokens without limit", async () => {
  resetKeyLimit();
  for (let made = 0; made < 20; made += 1) {
    assert.equal((await make("Burst", { mov: "read" })).status, 201);
  }
  const over = await make("Burst", { mov: "read" });
  assert.deepEqual([over.status, over.body.error], [429, "rate_limited"]);
  resetKeyLimit();
});
