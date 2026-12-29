import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { test } from "node:test";
import express from "express";
import pg from "pg";
import { remoteClient, runAction } from "../public/min-agent.mjs";

const database = process.env.MIN_AGENT_TEST_DATABASE_URL;
test("standalone CLI against the agent router and PostgreSQL", { skip: !database }, async t => {
  const schema = `agent_${randomUUID().replaceAll("-", "")}`;
  const admin = new pg.Client({ connectionString: database });
  await admin.connect();
  await admin.query(`CREATE SCHEMA ${schema}`);
  const url = new URL(database!);
  url.searchParams.set("options", `-csearch_path=${schema}`);
  process.env.DATABASE_URL = url.href;
  const { query, closePool } = await import("../src/db.js");
  t.after(async () => {
    await closePool();
    await admin.query(`DROP SCHEMA ${schema} CASCADE`);
    await admin.end();
  });
  assert.equal((await query("SELECT current_schema()")).rows[0].current_schema, schema);
  const { runMigrations, defaultMigrationsDir } = await import("../src/migrate.js");
  // Test files run in parallel and CREATE EXTENSION races across schemas of one database.
  await admin.query("SELECT pg_advisory_lock(4732)");
  await runMigrations(defaultMigrationsDir()).finally(() => admin.query("SELECT pg_advisory_unlock(4732)"));
  const { createSession, createUser } = await import("../src/auth.js");
  const { default: router } = await import("../src/routes/agent.js");
  const server = express().use(express.json()).use(router).listen(0, "127.0.0.1");
  const catalogId = randomUUID();
  t.after(() => { server.close(); });
  await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const base = `http://127.0.0.1:${address.port}`;
  async function account() {
    const user = await createUser({ email: `${randomUUID()}@example.invalid`, password: randomUUID() });
    return (await createSession(user.id)).token;
  }
  const owner = await account();
  const other = await account();
  const request = (token: string, path: string, method = "GET", body?: unknown) => fetch(base + path, {
    method, headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body)
  });
  const connections = "/v1/agent/connections";
  const apps = ["mov", "pod", "vid", "cyc", "spin", "fit"];
  // Connect the way an agent does: the person gets a code, the agent claims it with the hash
  // of a token it made up, and the person approves. There is no other way to get a connection.
  const mint = async (session: string, name: string, apps: string[], write: boolean) => {
    const started = await (await request(session, "/v1/agent/pairings", "POST")).json();
    const token = `minagt_${randomBytes(32).toString("base64url")}`;
    const claim = await fetch(`${base}/v1/agent/pair/claim`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        code: started.code, name, apps, write, tokenHash: createHash("sha256").update(token).digest("hex")
      })
    });
    assert.equal(claim.status, 200);
    const grants = Object.fromEntries(apps.map(app => [app, write ? "write" : "read"]));
    const approved = await request(session, `/v1/agent/pairings/${started.id}/approve`, "POST", { grants });
    assert.equal(approved.status, 200);
    return { token, connection: (await approved.json()).connection };
  };
  // Min Cloud no longer hands a token to anyone, signed in or not.
  assert.equal((await request(owner, connections, "POST", { apps: ["mov"] })).status, 404);
  const writer = await mint(owner, "Writer", apps, true);
  const reader = await mint(owner, "Reader", ["mov"], false);
  const otherAgent = await mint(other, "Writer", apps, true);
  const client = remoteClient(base, writer.token);
  const read = remoteClient(base, reader.token);
  const otherClient = remoteClient(base, otherAgent.token);
  const run = (...argv: string[]) => runAction(client, argv);
  const { listToolsForToken } = await import("../src/lib/agent.js");
  const tools = await listToolsForToken(writer.token);
  assert.equal(tools.ok, true);
  assert.ok(tools.tools.some((tool: { name: string }) => tool.name === "whoami"));
  const whoami = await client.call("whoami", {});
  assert.ok(Array.isArray(whoami.scopes) && whoami.scopes.includes("mov.write"));
  const { stdout } = await promisify(execFile)(process.execPath, [
    fileURLToPath(new URL("../public/min-agent.mjs", import.meta.url)), "catalog", "mov"
  ], { env: { MIN_AGENT_TOKEN: reader.token, MIN_AGENT_URL: base } });
  assert.ok(JSON.parse(stdout).tools.every(tool => tool.kind === "read" && tool.app === "mov"));
  // An agent's token manages nothing: it cannot list connections or start a code.
  assert.equal((await request(writer.token, connections)).status, 401);
  assert.equal((await request(writer.token, "/v1/agent/pairings", "POST")).status, 401);
  assert.equal((await request(other, `${connections}/${writer.connection.id}`, "DELETE")).status, 404);
  assert.equal((await request(owner, connections).then(r => r.text())).includes(writer.token), false);
  assert.ok((await read.catalog()).every(tool => tool.kind === "read" && (!tool.app || tool.app === "mov")));
  await assert.rejects(read.call("upsert_movie", { title: "Heat" }), { code: "forbidden" });
  await assert.rejects(read.call("list_timers", {}), { code: "forbidden" });
  const movie = await run("mov", "upsert-movie", "--title", "Heat", "--year", "1995", "--rating", "8", "--watched", "true");
  assert.equal((await read.call("get_movie", { id: movie.movie.id })).movie.rating, 8);
  assert.equal((await otherClient.call("list_movies", {})).total, 0);
  await assert.rejects(otherClient.call("undo", { undoId: movie.undoId }), { code: "not_found" });
  await assert.rejects(client.call("set_movie_saved", { id: movie.movie.id, saved: "false" }), { code: "invalid_input" });
  const saved = await run("mov", "set-movie-saved", "--id", movie.movie.id, "--saved", "false");
  assert.equal(saved.movie.isWatched, true);
  await run("undo", "--undo-id", saved.undoId);
  await run("undo", "--undo-id", movie.undoId);
  await query("INSERT INTO mov_movies(id,title) VALUES ($1,$2)", [catalogId, "Catalog movie"]);
  const fromCatalog = await run("mov", "set-movie-saved", "--id", catalogId, "--saved", "true");
  assert.equal(fromCatalog.movie.isSaved, true);
  await run("undo", "--undo-id", fromCatalog.undoId);
  assert.equal((await run("mov", "export-mov-library")).library.movies.length, 0);
  const follow = await run("pod", "follow-podcast", "--feed-url", "https://example.invalid/feed", "--title", "Show");
  await run("pod", "update-podcast", "--id", follow.podcast.id, "--notifications-enabled", "true");
  await assert.rejects(run("undo", "--undo-id", follow.undoId), { code: "conflict" });
  assert.equal((await run("pod", "list-podcasts")).podcasts[0].notificationsEnabled, true);
  await run("pod", "record-podcast-listen", "--episode-title", "Pilot", "--playback-position", "13");
  assert.equal((await run("pod", "list-listening-history")).history[0].playbackPosition, 13);
  const snapshot = "/v1/agent/snapshots/fit";
  assert.equal((await request(writer.token, snapshot, "PUT", {})).status, 401);
  assert.equal((await request(owner, snapshot, "PUT", { channels: [] })).status, 400);
  // Before a device sends anything, the agent is told there is no copy instead of seeing an empty library.
  const unsent = await run("fit", "list-timers");
  assert.equal(unsent.snapshot.refreshedAt, null);
  assert.match(unsent.snapshot.note, /no copy of fit min yet/);
  assert.equal((await client.call("whoami", {})).snapshots.fit.refreshedAt, null);
  const sent = await request(owner, snapshot, "PUT", { timers: [{ title: "Test" }] });
  assert.equal(sent.status, 200);
  const first = await sent.json();
  assert.equal(first.changed, true);
  assert.ok(Date.now() - Date.parse(first.refreshedAt) < 60_000);
  const listed = await run("fit", "list-timers");
  const timer = listed.timers[0];
  assert.ok(timer.id);
  assert.deepEqual(listed.snapshot, { refreshedAt: first.refreshedAt });
  assert.equal((await run("mov", "list-movies")).snapshot, undefined);
  assert.equal((await run("fit", "start-timer", "--id", timer.id)).storage, "snapshot");
  // An agent's own write changes the copy but not when the device last sent it.
  const who = await client.call("whoami", {});
  assert.equal(who.snapshots.fit.refreshedAt, first.refreshedAt);
  assert.match(who.snapshots.vid.note, /no copy of vid min yet/);
  assert.equal(who.snapshots.mov, undefined);
  // The device sending the same library again confirms the copy; the agent's change and its undo stay.
  const again = await (await request(owner, snapshot, "PUT", { library: { timers: [{ title: "Test", id: timer.id }] } })).json();
  assert.equal(again.changed, true);
  const started = await run("fit", "start-timer", "--id", timer.id);
  const confirmed = await (await request(owner, snapshot, "PUT", { timers: [{ id: timer.id, title: "Test" }] })).json();
  assert.equal(confirmed.changed, false);
  assert.ok(Date.parse(confirmed.refreshedAt) >= Date.parse(again.refreshedAt));
  assert.equal((await run("fit", "list-timers")).snapshot.refreshedAt, confirmed.refreshedAt);
  assert.equal((await run("undo", "--undo-id", started.undoId)).ok, true);
  const refreshedAt = confirmed.refreshedAt;
  const { statusForToken } = await import("../src/lib/agent.js");
  const status = await statusForToken(writer.token);
  assert.equal(new Date(status.snapshots.fit.refreshedAt).toISOString(), refreshedAt);
  assert.equal((await statusForToken(reader.token)).snapshots, undefined);
  assert.equal((await otherClient.call("list_timers", {})).timers.length, 0);
  await run("vid", "set-video-watch-state", "--video-id", "01", "--progress-seconds", "12");
  assert.equal((await run("vid", "list-video-watch-state")).watchState[0].progressSeconds, 12);
  await run("cyc", "set-race-status", "--race-id", "tour", "--saved", "true");
  assert.equal((await run("cyc", "list-races")).total, 1);
  await Promise.all([1, 2].map(() => run("spin", "log-ride", "--distance-km", "45")));
  assert.equal((await run("spin", "list-rides")).total, 2);
  await run("undo");
  assert.equal((await run("spin", "list-rides")).total, 1);
  await query("UPDATE agent_undo SET expires_at = NOW() WHERE connection_id = $1", [writer.connection.id]);
  await assert.rejects(run("undo"), { code: "not_found" });
  assert.equal((await request(owner, `${connections}/${writer.connection.id}`, "DELETE")).status, 200);
  await assert.rejects(client.catalog(), { code: "revoked" });
});
