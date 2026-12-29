import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import express from "express";
import pg from "pg";

const database = process.env.MIN_AGENT_TEST_DATABASE_URL;
const cliPath = fileURLToPath(new URL("../public/min-agent.mjs", import.meta.url));
const sha256 = (value: string) => createHash("sha256").update(value).digest("hex");
const CODE = /^[2-9A-HJKMNP-TV-Z]{4}-[2-9A-HJKMNP-TV-Z]{4}$/;

test("pairing: a code, an approval and no token in anyone's hands", { skip: !database }, async t => {
  const schema = `pairing_${randomUUID().replaceAll("-", "")}`;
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
  const { runMigrations, defaultMigrationsDir } = await import("../src/migrate.js");
  // Test files run in parallel and CREATE EXTENSION races across schemas of one database.
  await admin.query("SELECT pg_advisory_lock(4732)");
  await runMigrations(defaultMigrationsDir()).finally(() => admin.query("SELECT pg_advisory_unlock(4732)"));
  const { createSession, createUser } = await import("../src/auth.js");
  const { default: router, resetClaimLimit } = await import("../src/routes/agent.js");
  const { checkNumberFor } = await import("../src/lib/agent-pairing.js");
  const server = express().use(express.json()).use(router).listen(0, "127.0.0.1");
  t.after(() => { server.close(); });
  await once(server, "listening");
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const base = `http://127.0.0.1:${address.port}`;

  const account = async () => {
    const user = await createUser({ email: `${randomUUID()}@example.invalid`, password: randomUUID() });
    return (await createSession(user.id)).token;
  };
  const owner = await account();
  const stranger = await account();
  const http = async (token: string | null, path: string, method = "GET", body?: unknown) => {
    const response = await fetch(base + path, {
      method,
      headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body)
    });
    return { status: response.status, body: await response.json() };
  };
  const pairings = "/v1/agent/pairings";
  const connections = "/v1/agent/connections";
  const start = async (session = owner) => {
    const started = await http(session, pairings, "POST");
    assert.equal(started.status, 201);
    assert.match(started.body.code, CODE);
    return started.body as { id: string; code: string; expiresAt: string };
  };
  const claim = (code: string, token: string, extra: object = {}) =>
    http(null, "/v1/agent/pair/claim", "POST", { code, name: "Tobo", tokenHash: sha256(token), ...extra });
  const view = async (id: string, session = owner) => (await http(session, `${pairings}/${id}`)).body;
  const approve = (id: string, grants?: object, session = owner) =>
    http(session, `${pairings}/${id}/approve`, "POST", grants ? { grants } : {});
  const untilClaimed = async (id: string) => {
    for (let attempt = 0; attempt < 100; attempt += 1) {
      const current = await view(id);
      if (current.status === "claimed") return current;
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    throw new Error("The agent never claimed the code.");
  };
  const active = async (session = owner) => (await http(session, connections)).body.connections as any[];
  const newToken = () => `minagt_${randomBytes(32).toString("base64url")}`;

  // Each agent is its own machine: a private credentials file and no injected token.
  const machine = () => join(mkdtempSync(join(tmpdir(), "min-agent-pairing-")), "config", "credentials.json");
  const cli = async (file: string, args: string[], env: Record<string, string> = {}) => {
    try {
      const { stdout, stderr } = await new Promise<{ stdout: string; stderr: string }>((resolve, reject) => {
        execFile(process.execPath, [cliPath, ...args], {
          env: { PATH: process.env.PATH ?? "", MIN_AGENT_URL: base, MIN_AGENT_CREDENTIALS: file, ...env }
        }, (error, stdout, stderr) => (error ? reject(Object.assign(error, { stdout, stderr })) : resolve({ stdout, stderr })));
      });
      return { ok: true, json: JSON.parse(stdout), stdout, stderr };
    } catch (error: any) {
      assert.equal(error.stdout, "", "a failed command prints nothing on stdout");
      // Progress lines, such as the check number, come before the failure on stderr.
      const stderr = String(error.stderr);
      return { ok: false, json: JSON.parse(stderr.trim().split("\n").at(-1) ?? "{}"), stdout: "", stderr };
    }
  };
  const savedToken = (file: string) => {
    const saved = JSON.parse(readFileSync(file, "utf8"));
    return (saved.servers[base].token ?? saved.servers[base].pending.token) as string;
  };

  const tobo = machine();
  let toboConnection = "";

  await t.test("only a signed-in person can start, see, approve or deny", async () => {
    assert.equal((await http(null, pairings, "POST")).status, 401);
    const mine = await start();
    for (const [method, path] of [["GET", ""], ["POST", "/approve"], ["POST", "/deny"], ["DELETE", ""]]) {
      assert.equal((await http(stranger, `${pairings}/${mine.id}${path}`, method)).status, 404, `${method} ${path}`);
      assert.equal((await http(null, `${pairings}/${mine.id}${path}`, method)).status, 401, `${method} ${path}`);
    }
    assert.equal((await view(mine.id)).status, "waiting");
    assert.equal((await approve(mine.id)).body.error, "not_claimed");
    // Leaving the sheet cancels the code.
    assert.equal((await http(owner, `${pairings}/${mine.id}`, "DELETE")).body.status, "cancelled");
    assert.equal((await claim(mine.code, newToken())).body.reason, "code_cancelled");
  });

  await t.test("connect waits, the person approves a trimmed grant, the token stays on the agent", async () => {
    const pairing = await start();
    const running = cli(tobo, ["connect", pairing.code.toLowerCase().replace("-", " "), "--name", "Tobo"]);
    const claimed = await untilClaimed(pairing.id);
    assert.equal(claimed.agent.name, "Tobo");
    assert.match(claimed.agent.checkNumber, /^\d{4}$/);
    assert.deepEqual(claimed.agent.requested,
      { mov: "write", pod: "write", vid: "write", cyc: "write", spin: "write", fit: "write" });
    assert.equal(claimed.replaces, null);
    const token = savedToken(tobo);
    assert.match(token, /^minagt_/);
    assert.equal(claimed.agent.checkNumber, checkNumberFor(sha256(token)));
    // Before approval the token opens nothing, and says why.
    const early = await http(token, "/tools");
    assert.equal(early.status, 401);
    assert.equal(early.body.reason, "pending_approval");
    assert.ok(early.body.message.includes(claimed.agent.checkNumber));

    const approved = await approve(pairing.id, { mov: "write", pod: "read", vid: "none" });
    assert.equal(approved.status, 200);
    assert.equal(approved.body.status, "approved");
    assert.equal(approved.body.replaced, 0);
    toboConnection = approved.body.connection.id;
    // Approving twice changes nothing.
    assert.equal((await approve(pairing.id, { mov: "read" })).body.connection.id, toboConnection);
    assert.deepEqual((await view(pairing.id)).connection.access, { mov: "write", pod: "read" });

    const done = await running;
    assert.ok(done.ok, done.stderr);
    assert.equal(done.json.connected, true);
    assert.equal(done.json.name, "Tobo");
    assert.deepEqual(done.json.access, { mov: "write", pod: "read" });
    assert.ok(done.stderr.includes(`Check number: ${claimed.agent.checkNumber}`));
    for (const shown of [done.stdout, done.stderr, JSON.stringify(approved.body), JSON.stringify(await view(pairing.id))]) {
      assert.equal(shown.includes(token), false, "the token is never shown");
      assert.equal(shown.includes(sha256(token)), false);
    }
    assert.equal(statSync(tobo).mode & 0o777, 0o600);
    assert.equal(JSON.parse(readFileSync(tobo, "utf8")).servers[base].pending, undefined);

    const listed = await active();
    assert.equal(listed.length, 1);
    assert.equal(listed[0].name, "Tobo");
    assert.ok(listed[0].last_used_at, "picking up the approval counts as use");
    assert.deepEqual(listed[0].access, { mov: "write", pod: "read" });

    // Running connect again with the same code is not an error.
    assert.equal((await cli(tobo, ["connect", pairing.code])).json.connected, true);
    assert.equal((await active()).length, 1);
  });

  await t.test("the saved connection works, and a missing grant names the app", async () => {
    const status = await cli(tobo, ["status"]);
    assert.ok(status.ok, status.stderr);
    assert.equal(status.json.connected, true);
    assert.equal(status.json.tokenFrom, tobo);
    assert.deepEqual(status.json.access, { mov: "write", pod: "read" });
    const added = await cli(tobo, ["mov", "upsert-movie", "--title", "Heat", "--year", "1995"]);
    assert.ok(added.ok, added.stderr);
    assert.equal((await cli(tobo, ["pod", "list-podcasts"])).json.total, 0);
    const refused = await cli(tobo, ["pod", "follow-podcast", "--feed-url", "https://example.invalid/feed", "--title", "Show"]);
    assert.equal(refused.ok, false);
    assert.equal(refused.json.error, "forbidden");
    assert.equal(refused.json.reason, "wrong_app");
    assert.equal(refused.json.message,
      "Tobo isn't allowed to change pod min. Granted: mov min (read and write), pod min (read).");
    assert.deepEqual(refused.json.granted, { mov: "write", pod: "read" });
    assert.equal((await cli(tobo, ["pod", "list-podcasts"])).json.total, 0, "the refused change did nothing");
    assert.equal((await cli(tobo, ["mov", "no-such-action"])).json.error, "unknown_tool");
    const other = await http(savedToken(tobo), "/invoke", "POST", { name: "list_timers", arguments: {} });
    assert.equal(other.body.message,
      "Tobo isn't allowed to read fit min. Granted: mov min (read and write), pod min (read).");
  });

  await t.test("a code works once: repeats are safe, a second agent is refused", async () => {
    const pairing = await start();
    const token = newToken();
    const first = await claim(pairing.code, token);
    assert.equal(first.status, 200);
    assert.equal(first.body.status, "pending");
    const again = await claim(pairing.code, token, { name: "Someone else" });
    assert.equal(again.body.checkNumber, first.body.checkNumber);
    assert.equal(again.body.name, "Tobo");
    const thief = await claim(pairing.code, newToken(), { name: "Tobo" });
    assert.equal(thief.status, 409);
    assert.equal(thief.body.error, "code_used");
    const seen = await view(pairing.id);
    assert.equal(seen.agent.checkNumber, first.body.checkNumber);
    assert.equal((await http(token, "/v1/agent/pair/status", "POST")).body.status, "pending");
    await http(owner, `${pairings}/${pairing.id}/deny`, "POST");
  });

  await t.test("wrong, expired and replaced codes each say so", async () => {
    const wrong = await cli(machine(), ["connect", "ZZZZ-ZZZZ"]);
    assert.equal(wrong.ok, false);
    assert.equal(wrong.json.error, "code_invalid");
    assert.equal((await cli(machine(), ["connect", "nope"])).json.error, "code_invalid");
    assert.equal((await http(null, "/v1/agent/pair/claim", "POST", { code: "ZZZZ-ZZZZ", tokenHash: "abc" })).status, 400);

    const stale = await start();
    await query("UPDATE agent_pairings SET expires_at = NOW() - INTERVAL '1 second' WHERE id = $1", [stale.id]);
    const late = machine();
    const expired = await cli(late, ["connect", stale.code]);
    assert.equal(expired.json.error, "code_expired");
    assert.equal(expired.json.message, "That code expired. Codes last 10 minutes.");
    assert.ok(expired.json.hint);
    assert.equal((await view(stale.id)).status, "expired");
    assert.equal(JSON.parse(readFileSync(late, "utf8")).servers[base], undefined, "a dead code leaves nothing behind");
    assert.equal((await cli(late, ["whoami"])).json.reason, "not_connected");

    // One live code per account.
    const older = await start();
    const newer = await start();
    assert.equal((await claim(older.code, newToken())).status, 410);
    assert.equal((await claim(newer.code, newToken())).status, 200);
  });

  await t.test("claiming leaves time to approve; an unanswered request expires", async () => {
    const pairing = await start();
    await query("UPDATE agent_pairings SET expires_at = NOW() + INTERVAL '5 seconds' WHERE id = $1", [pairing.id]);
    const token = newToken();
    const claimed = await claim(pairing.code, token);
    assert.ok(new Date(claimed.body.expiresAt).getTime() > Date.now() + 4 * 60 * 1000);
    await query("UPDATE agent_pairings SET expires_at = NOW() - INTERVAL '1 second' WHERE id = $1", [pairing.id]);
    assert.equal((await approve(pairing.id)).status, 410);
    const status = await http(token, "/v1/agent/pair/status", "POST");
    assert.equal(status.status, 401);
    assert.equal(status.body.reason, "approval_expired");
    assert.equal((await active()).length, 1);
  });

  await t.test("deny: the agent is told, and nothing is saved", async () => {
    const pairing = await start();
    const file = machine();
    const waiting = await cli(file, ["connect", pairing.code, "--name", "Nosy", "--no-wait"]);
    assert.ok(waiting.ok, waiting.stderr);
    assert.equal(waiting.json.pending, true);
    const pending = await cli(file, ["whoami"]);
    assert.equal(pending.json.reason, "pending_approval");
    assert.ok(pending.json.message.includes(waiting.json.checkNumber));
    assert.equal((await http(owner, `${pairings}/${pairing.id}/deny`, "POST")).body.status, "denied");
    assert.equal((await approve(pairing.id)).status, 409);
    const denied = await cli(file, ["status"]);
    assert.equal(denied.ok, false);
    assert.equal(denied.json.reason, "declined");
    assert.equal(denied.json.message, "Nosy was declined in the app.");
    assert.equal(JSON.parse(readFileSync(file, "utf8")).servers[base], undefined);
    assert.equal((await active()).length, 1);
  });

  await t.test("an approval can shrink the request but never grow it", async () => {
    const pairing = await start();
    const file = machine();
    const asked = await cli(file, ["connect", pairing.code, "--name", "Reader", "--apps", "mov,pod", "--read-only", "--no-wait"]);
    assert.ok(asked.ok, asked.stderr);
    assert.deepEqual((await view(pairing.id)).agent.requested, { mov: "read", pod: "read" });
    for (const grants of [{ mov: "write" }, { vid: "read" }, { mov: "read", fit: "read" }]) {
      const refused = await approve(pairing.id, grants);
      assert.equal(refused.status, 403, JSON.stringify(grants));
      assert.equal(refused.body.reason, "not_requested");
    }
    assert.equal((await approve(pairing.id, {})).status, 400);
    assert.equal((await approve(pairing.id, { mov: "none", pod: "none" })).status, 400);
    assert.equal((await approve(pairing.id, { nope: "read" })).status, 400);
    const approved = await approve(pairing.id, { mov: "read" });
    assert.equal(approved.status, 200);
    assert.deepEqual([...approved.body.connection.scopes].sort(), ["audit", "mov.read"]);
    // The interrupted connect finishes on the next command.
    const status = await cli(file, ["status"]);
    assert.ok(status.ok, status.stderr);
    assert.deepEqual(status.json.access, { mov: "read" });
    assert.equal((await cli(file, ["mov", "list-movies"])).json.total, 1);
    assert.equal((await cli(file, ["catalog"])).json.tools.every((tool: { kind: string }) => tool.kind === "read"), true);
  });

  await t.test("reconnecting with the same name replaces the old connection", async () => {
    const pairing = await start();
    const second = machine();
    const asked = await cli(second, ["connect", pairing.code, "--name", "tobo", "--no-wait"]);
    assert.ok(asked.ok, asked.stderr);
    const claimed = await view(pairing.id);
    assert.equal(claimed.replaces.id, toboConnection, "the approval sheet can say what it replaces");
    // Until it is approved, the old connection keeps working.
    assert.ok((await cli(tobo, ["whoami"])).ok);
    const approved = await approve(pairing.id, { mov: "write" });
    assert.equal(approved.body.replaced, 1);
    const names = (await active()).map(connection => connection.name).sort();
    assert.deepEqual(names, ["Reader", "tobo"]);
    assert.ok((await cli(second, ["whoami"])).ok);
    const old = await cli(tobo, ["whoami"]);
    assert.equal(old.ok, false);
    assert.equal(old.json.error, "revoked");
    assert.equal(old.json.reason, "replaced");
    assert.match(old.json.message, /^This token was replaced when Tobo reconnected on [A-Z][a-z]{2} \d{1,2}\.$/);

    // Revoke actually revokes, and the row is gone from the list.
    const current = (await active()).find(connection => connection.name === "tobo");
    assert.equal((await http(stranger, `${connections}/${current.id}`, "DELETE")).status, 404);
    assert.equal((await http(owner, `${connections}/${current.id}`, "DELETE")).status, 200);
    assert.equal((await http(owner, `${connections}/${current.id}`, "DELETE")).status, 404);
    assert.deepEqual((await active()).map(connection => connection.name), ["Reader"]);
    const revoked = await cli(second, ["whoami"]);
    assert.equal(revoked.json.error, "revoked");
    assert.equal(revoked.json.reason, "revoked");
    assert.match(revoked.json.message, /^tobo was revoked on [A-Z][a-z]{2} \d{1,2}\.$/);
    assert.equal((await cli(second, ["status"])).json.reason, "revoked");
  });

  await t.test("a token this server does not know, or an account sign-in, is named as such", async () => {
    const unknown = await cli(machine(), ["whoami"], { MIN_AGENT_TOKEN: newToken() });
    assert.equal(unknown.json.error, "unauthorized");
    assert.equal(unknown.json.reason, "token_unknown");
    assert.equal(unknown.json.message,
      "This server doesn't know this token. It may belong to another server or was deleted. Reconnect with a new code.");
    const session = await cli(machine(), ["status"], { MIN_AGENT_TOKEN: owner });
    assert.equal(session.json.reason, "session_token");
    assert.equal(session.json.tokenFrom, "MIN_AGENT_TOKEN");
    assert.equal((await http(null, "/tools")).body.reason, "token_missing");
    // An agent token cannot manage connections or start pairings.
    const reader = (await active())[0];
    assert.equal((await http(newToken(), pairings, "POST")).status, 401);
    assert.equal((await http(newToken(), `${connections}/${reader.id}`, "DELETE")).status, 401);
  });

  await t.test("a check that lands while the person approves never calls the token unknown", async () => {
    // The agent polls while the person taps Approve. If a poll reads "no connection yet" and then
    // "no longer pending", it must not conclude the token is unknown: the CLI would throw it away.
    const pause = (ms: number) => new Promise(resolve => setTimeout(resolve, ms));
    for (let round = 0; round < 20; round += 1) {
      const pairing = await start();
      const token = newToken();
      const name = `Racer ${round}`;
      assert.equal((await claim(pairing.code, token, { name })).status, 200);
      // Spread the agent's requests across the few milliseconds the approval takes.
      const agent = Array.from({ length: 24 }, async (_, index) => {
        await pause(index / 4);
        return index % 3 ? http(token, "/v1/agent/pair/status", "POST") : http(token, "/tools");
      });
      const [approved, ...seen] = await Promise.all([approve(pairing.id), ...agent]);
      assert.equal(approved.status, 200);
      for (const reply of seen) {
        const settled = reply.status === 200 || reply.body.reason === "pending_approval";
        assert.ok(settled, `${name}: ${JSON.stringify(reply.body)}`);
      }
      assert.equal((await http(owner, `${connections}/${approved.body.connection.id}`, "DELETE")).status, 200);
    }
  });

  await t.test("wrong codes are limited per address", async () => {
    resetClaimLimit();
    for (let attempt = 0; attempt < 10; attempt += 1) {
      assert.equal((await claim("ZZZZ-ZZZZ", newToken())).status, 404);
    }
    const real = await start();
    const limited = await claim(real.code, newToken());
    assert.equal(limited.status, 429);
    assert.equal(limited.body.error, "rate_limited");
    resetClaimLimit();
    assert.equal((await claim(real.code, newToken())).status, 200);
  });
});
