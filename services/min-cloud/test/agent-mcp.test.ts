import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { after, before, test } from "node:test";
import { Client, StreamableHTTPClientTransport, UnauthorizedError } from "@modelcontextprotocol/client";
import express from "express";
import pg from "pg";

const database = process.env.MIN_AGENT_TEST_DATABASE_URL;
const dbTest = (name: string, run: () => Promise<void>) => test(name, { skip: !database }, run);

let base: string;
let session: string;
let query: typeof import("../src/db.js").query;
let clients: typeof import("../src/lib/oauth-clients.js");
let cleanup = async () => {};
const documents = new Map<string, unknown>();

before(async () => {
  if (!database) return;
  const schema = `mcp_${randomUUID().replaceAll("-", "")}`;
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
  clients = await import("../src/lib/oauth-clients.js");
  clients.setDocumentLoaderForTests(async target => {
    if (!documents.has(target.href)) throw new Error("missing");
    return documents.get(target.href);
  });
  const { createSession, createUser } = await import("../src/auth.js");
  const { default: mcp } = await import("../src/routes/mcp.js");
  const { default: agent } = await import("../src/routes/agent.js");
  const server = express().use(express.json()).use(mcp).use(agent).listen(0, "127.0.0.1");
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
const post = async (path: string, body: unknown, token?: string) => reply(await fetch(base + path, {
  method: "POST", body: JSON.stringify(body),
  headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) }
}));
const form = async (path: string, body: Record<string, string>, headers: Record<string, string> = {}) =>
  reply(await fetch(base + path, { method: "POST", body: new URLSearchParams(body), headers }));
const mcpStatus = async (token?: string) => (await fetch(`${base}/mcp`, {
  method: "POST", body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }),
  headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream", ...(token ? { Authorization: `Bearer ${token}` } : {}) }
})).status;

const callback = "https://assistant.example/callback";
const register = async (extra: object = {}) =>
  (await post("/oauth/register", { client_name: "Helper", redirect_uris: [callback], token_endpoint_auth_method: "none", ...extra })).body;

function authRequest(clientId: string, extra: Record<string, string> = {}) {
  const verifier = randomBytes(32).toString("base64url");
  const params = new URLSearchParams({
    response_type: "code", client_id: clientId, redirect_uri: callback, state: "xyz", resource: `${base}/mcp`,
    code_challenge: createHash("sha256").update(verifier).digest("base64url"), code_challenge_method: "S256", ...extra
  });
  return { verifier, query: params.toString() };
}

async function approve(clientId: string, grants: object = { mov: "write" }) {
  const { verifier, query } = authRequest(clientId);
  const approved = await post("/oauth/approve", { query, grants }, session);
  assert.equal(approved.status, 200, JSON.stringify(approved.body));
  const back = new URL(approved.body.redirect);
  assert.deepEqual([back.searchParams.get("state"), back.searchParams.get("iss")], ["xyz", base]);
  return { grant_type: "authorization_code", client_id: clientId, code: back.searchParams.get("code")!, code_verifier: verifier, redirect_uri: callback };
}

async function connect(grants?: object) {
  const { client_id } = await register();
  const tokens = await form("/oauth/token", await approve(client_id, grants));
  assert.equal(tokens.status, 200, JSON.stringify(tokens.body));
  return { client_id, ...tokens.body } as { client_id: string; access_token: string; refresh_token: string };
}

const refresh = (grant: { client_id: string; refresh_token: string }) =>
  form("/oauth/token", { grant_type: "refresh_token", client_id: grant.client_id, refresh_token: grant.refresh_token });

for (const mode of ["legacy", "auto"] as const) {
  dbTest(`the official MCP client signs in and uses tools (${mode})`, async () => {
    const store: Record<string, any> = {};
    const authProvider: any = {
      redirectUrl: "http://localhost:9999/callback",
      clientMetadata: { client_name: `SDK ${mode}`, redirect_uris: ["http://localhost:9999/callback"], token_endpoint_auth_method: "none" },
      clientInformation: () => store.client, saveClientInformation: (value: unknown) => { store.client = value; },
      tokens: () => store.tokens, saveTokens: (value: unknown) => { store.tokens = value; },
      redirectToAuthorization: (url: URL) => { store.url = url; },
      saveCodeVerifier: (value: string) => { store.verifier = value; }, codeVerifier: () => store.verifier,
      saveDiscoveryState: (value: unknown) => { store.discovery = value; }, discoveryState: () => store.discovery
    };
    const open = async () => {
      const transport = new StreamableHTTPClientTransport(new URL(`${base}/mcp`), { authProvider });
      const client = new Client({ name: "test", version: "1" }, { versionNegotiation: { mode } });
      await client.connect(transport).catch(error => { error.transport = transport; throw error; });
      return client;
    };
    const first = await open().then(() => assert.fail("expected sign-in"), error => error);
    assert.ok(first instanceof UnauthorizedError, String(first));
    const page = await fetch(store.url);
    assert.equal(page.status, 200);
    assert.equal(page.headers.get("x-frame-options"), "DENY");
    const approved = await post("/oauth/approve", { query: store.url.search.slice(1), grants: { mov: "write", fit: "read" } }, session);
    await first.transport.finishAuth(new URL(approved.body.redirect).searchParams);

    const client = await open();
    assert.equal(client.getProtocolEra(), mode === "auto" ? "modern" : "legacy");
    const { tools } = await client.listTools();
    const names = tools.map(tool => tool.name);
    assert.ok(names.includes("create_movie_list") && names.includes("list_timers"));
    assert.ok(!names.includes("create_timer") && !names.includes("list_podcasts"));
    assert.ok(tools.every(tool => !("anyOf" in tool.inputSchema)));

    const call = async (name: string, args: object = {}) => {
      const result: any = await client.callTool({ name, arguments: args });
      return { failed: Boolean(result.isError), ...JSON.parse(result.content[0].text) };
    };
    const made = await call("create_movie_list", { title: "Over MCP", entries: [{ title: "Heat", year: 1995 }] });
    assert.equal(made.list.createdBy, "agent");
    assert.equal((await call("undo", { undoId: made.undoId })).ok, true);
    const refused = await call("create_timer", { title: "No" });
    assert.deepEqual([refused.failed, refused.error], [true, "forbidden"]);
    assert.match(refused.hint, /connector/);

    // An expired token is refreshed without asking the person again.
    const old = store.tokens.access_token;
    await query("UPDATE agent_connections SET expires_at = NOW() - INTERVAL '1 second' WHERE name = $1", [`SDK ${mode}`]);
    assert.equal((await call("list_movie_lists")).ok, true);
    assert.notEqual(store.tokens.access_token, old);
    await client.close();
  });
}

dbTest("discovery points assistants at sign-in", async () => {
  const denied = await fetch(`${base}/mcp`, { method: "POST" });
  assert.equal(denied.status, 401);
  const pointer = /resource_metadata="([^"]+)"/.exec(denied.headers.get("www-authenticate")!)![1];
  for (const url of [pointer, `${base}/.well-known/oauth-protected-resource`]) {
    const resource: any = await (await fetch(url)).json();
    assert.deepEqual([resource.resource, resource.authorization_servers], [`${base}/mcp`, [base]]);
  }
  const server: any = await (await fetch(`${base}/.well-known/oauth-authorization-server`)).json();
  assert.deepEqual([server.issuer, server.code_challenge_methods_supported], [base, ["S256"]]);
  assert.equal(await mcpStatus(session), 401, "an account session is not an assistant's token");
  assert.equal(await mcpStatus("nonsense"), 401);
});

dbTest("only safe return addresses and well-formed requests are accepted", async () => {
  for (const uri of ["http://example.com/cb", "javascript:alert(1)", "data:text/html,x", "file:///etc/passwd", "https://a.example/#x", "myapp://cb"]) {
    assert.equal((await post("/oauth/register", { redirect_uris: [uri] })).body.error, "invalid_redirect_uri", uri);
  }
  const mixed = await register({ redirect_uris: ["cursor://anysphere.cursor-mcp/oauth/callback", "myapp://cb", "http://localhost/callback"] });
  assert.deepEqual(mixed.redirect_uris, ["cursor://anysphere.cursor-mcp/oauth/callback", "http://localhost/callback"]);
  const check = async (extra: Record<string, string>) => (await post("/oauth/request", { query: authRequest(mixed.client_id, extra).query })).body;
  assert.equal((await check({ redirect_uri: "http://localhost:5123/callback" })).local, true);
  assert.equal((await check({ redirect_uri: "cursor://anysphere.cursor-mcp/oauth/callback" })).destination, "the cursor app");
  assert.equal((await check({ redirect_uri: "https://evil.example/callback" })).error, "invalid_request");
  const good = { redirect_uri: "http://localhost:1/callback" };
  assert.equal((await check({ ...good, code_challenge_method: "plain" })).error, "invalid_request");
  assert.equal((await check({ ...good, response_type: "token" })).error, "unsupported_response_type");
  assert.equal((await check({ ...good, resource: "https://other.example/mcp" })).error, "invalid_target");

  const { client_id } = await register();
  const { query } = authRequest(client_id);
  assert.equal((await post("/oauth/approve", { query, grants: { mov: "read" } })).status, 401);
  assert.equal((await post("/oauth/approve", { query, grants: { fit: "write" } }, session)).status, 403);
  assert.equal((await post("/oauth/approve", { query, grants: { mov: "none" } }, session)).status, 400);
  const narrow = authRequest(client_id, { scope: "mov.read" }).query;
  assert.deepEqual((await post("/oauth/request", { query: narrow })).body.apps.map((app: any) => [app.id, app.most]), [["mov", "read"]]);
  assert.equal((await post("/oauth/approve", { query: narrow, grants: { mov: "write" } }, session)).status, 403);
  const denied = new URL((await post("/oauth/deny", { query })).body.redirect);
  assert.deepEqual([denied.searchParams.get("error"), denied.searchParams.get("iss")], ["access_denied", base]);
});

dbTest("a code works once, for the client and verifier it was made for", async () => {
  const { client_id } = await register();
  const other = await register();
  const grant = await approve(client_id);
  for (const wrong of [{ code_verifier: "x".repeat(43) }, { client_id: other.client_id }, { redirect_uri: "https://assistant.example/other" }]) {
    assert.equal((await form("/oauth/token", { ...grant, ...wrong })).body.error, "invalid_grant");
  }
  const tokens = (await form("/oauth/token", grant)).body;
  assert.equal(await mcpStatus(tokens.access_token), 200);
  const stored = JSON.stringify((await query("SELECT * FROM agent_connections")).rows);
  assert.ok(!stored.includes(tokens.access_token));
  assert.equal((await form("/oauth/token", grant)).body.error, "invalid_grant");
  assert.equal(await mcpStatus(tokens.access_token), 401, "replaying a code ends what it made");

  const late = await approve(client_id);
  await query("UPDATE agent_oauth_codes SET expires_at = NOW() - INTERVAL '1 second' WHERE connection_id IS NULL");
  assert.equal((await form("/oauth/token", late)).body.error, "invalid_grant");
});

dbTest("refresh tokens rotate, and revoking ends the connection", async () => {
  const first = await connect();
  const second = { ...first, ...(await refresh(first)).body };
  assert.notEqual(second.refresh_token, first.refresh_token);
  assert.equal(await mcpStatus(first.access_token), 401);
  assert.equal(await mcpStatus(second.access_token), 200);
  assert.equal((await refresh({ ...second, client_id: (await register()).client_id })).body.error, "invalid_grant");

  await query("UPDATE agent_oauth_refresh SET used_at = NOW() - INTERVAL '5 minutes' WHERE used_at IS NOT NULL");
  assert.equal((await refresh(first)).body.error, "invalid_grant");
  assert.equal(await mcpStatus(second.access_token), 401, "reusing an old refresh token ends the connection");

  const third = await connect();
  const listed: any = await (await fetch(`${base}/v1/agent/connections`, { headers: { Authorization: `Bearer ${session}` } })).json();
  const { rows } = await query("SELECT id FROM agent_connections WHERE oauth_client_id = $1", [third.client_id]);
  assert.deepEqual(listed.connections.find((item: any) => item.id === rows[0].id).access, { mov: "write" });
  await fetch(`${base}/v1/agent/connections/${rows[0].id}`, { method: "DELETE", headers: { Authorization: `Bearer ${session}` } });
  assert.equal(await mcpStatus(third.access_token), 401);
  assert.equal((await refresh(third)).body.error, "invalid_grant");

  const fourth = await connect();
  assert.equal((await form("/oauth/revoke", { token: fourth.refresh_token })).status, 200);
  assert.equal(await mcpStatus(fourth.access_token), 401);
});

dbTest("clients with a secret or a metadata document can connect", async () => {
  const confidential = await register({ token_endpoint_auth_method: "client_secret_basic" });
  const grant = await approve(confidential.client_id);
  assert.equal((await form("/oauth/token", grant)).body.error, "invalid_client");
  const basic = Buffer.from(`${confidential.client_id}:${confidential.client_secret}`).toString("base64");
  assert.equal((await form("/oauth/token", grant, { Authorization: `Basic ${basic}` })).status, 200);

  const id = "https://assistant.example/oauth/client.json";
  documents.set(id, { client_id: id, client_name: "Documented", redirect_uris: [callback],
    token_endpoint_auth_method: "private_key_jwt", token_endpoint_auth_methods_supported: ["none", "private_key_jwt"] });
  assert.equal((await post("/oauth/request", { query: authRequest(id).query })).body.name, "Documented");
  assert.equal((await form("/oauth/token", await approve(id))).status, 200);

  const liar = "https://assistant.example/liar.json";
  documents.set(liar, { client_id: id, redirect_uris: [callback] });
  for (const bad of [liar, "https://assistant.example/missing", "https://127.0.0.1/c", "https://assistant.example:8443/c", "https://intranet/c"]) {
    assert.equal((await post("/oauth/request", { query: authRequest(bad).query })).body.error, "invalid_client", bad);
  }
  for (const address of ["127.0.0.1", "10.1.2.3", "169.254.169.254", "192.168.0.1", "::1", "fd12::1", "::ffff:127.0.0.1"]) {
    assert.equal(clients.isPublicAddress(address), false, address);
  }
  assert.ok(clients.isPublicAddress("1.1.1.1") && clients.isPublicAddress("2606:4700::1111"));
});
