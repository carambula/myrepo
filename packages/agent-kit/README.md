# Min Apps Agent Kit

## Connect an assistant without a script

Add `https://min-cloud-production.up.railway.app/mcp` to an assistant as a custom connector or remote MCP server. The assistant opens a Min Cloud page where the person signs in, chooses access per app and approves. The assistant then has the same actions, undo and audit log as the CLI, and the connection is listed and revoked under Agent Access.

- **Sign-in** is OAuth 2.1 with PKCE. Assistants identify themselves with a client ID metadata document or dynamic client registration. Access tokens last an hour and refresh tokens rotate; a connection unused for 90 days ends.
- **Access** follows the app's pairing screen: read and write for mov and pod, read only for the other four.
- **Protocol:** `/mcp` serves both the 2026-07-28 MCP revision and the earlier `initialize` handshake. An existing `minagt_` token also works there as a bearer token.
- Code: `services/min-cloud/src/routes/mcp.ts`, `src/lib/agent-mcp.ts`, `agent-oauth.ts`, `oauth-clients.ts`, and the page in `public/authorize.html`.

## Give an agent a token

For an agent that can only send web requests: no connector, no Node, or no disk that lasts between sessions. The person opens `https://min-cloud-production.up.railway.app/connect/api-key`, signs in, chooses access per app and gets a `minagt_` token to give the agent. The agent sends it as `Authorization: Bearer` to `/v1/whoami`, `/tools` and `/invoke`.

- **Send the agent to `/agent` first.** It is a public markdown guide, laid out like Cadence's, that says how to ask for a token and how to call Min Cloud.
- **Same calls as Cadence.** `POST /agent/whoami`, `POST /agent/catalog` and `POST /agent/actions/{name}` with the token as `Authorization: Bearer`. A reply is `{ "ok": true, "action": "…", "data": { } }` or `{ "ok": false, "action": "…", "error": { "code": "…", "message": "…" } }`. `/agent.json` lists every action in Cadence's catalog shape too.
- **Connector links work as they do for Cadence.** A connector can open `/connect/api-key?service=…&spec=…&state=…&redirect_uri=…`. The page hands the token back by `postMessage` (`connect_complete`) or in the redirect, and only to this host or a host the spec lists. With `Accept: application/json` the address answers the same discovery document Cadence does.
- **The token is shown once.** Min Cloud keeps only its hash. Making a token with the same name replaces the earlier one, and it is listed and revoked under Agent Access like any other connection.
- **The person sees this token.** That is the price of needing nothing on the agent's side. Prefer the connector or the code where the agent can use them.
- Code: `services/min-cloud/src/lib/agent-keys.ts`, `POST /v1/agent/keys` in `src/routes/agent.ts`, and the page in `public/connect-key.html`.

## Give an agent CLI access

Nobody copies a token. The person gets a short code, the agent claims it, and the person approves.

1. **Person:** in any min app open Settings, **Agent Access**, **Connect an agent** (or [Min Cloud Account](https://min-cloud-production.up.railway.app/#account) on the web). It shows a code such as `K7QM-2XRP` that works once and lasts 10 minutes.
2. **Agent:** download the single-file CLI (`/min-agent.mjs`, Node 18+, no packages) and run `node min-agent.mjs connect K7QM-2XRP --name Tobo`. It prints a four-digit check number and waits. A link from the app (`…/connect#K7QM-2XRP`) works in place of the code and carries its own server.
3. **Person:** the app shows "Tobo wants access" with the same check number and a per-app list. Trim it, then Approve or Deny.

The CLI creates the token itself, sends only its hash, and keeps the token in `~/.config/min-agent/credentials.json` (mode 0600; `MIN_AGENT_CREDENTIALS` moves it). One connection covers every app the person approved. Connecting again under the same name replaces the old connection. `connect` can be interrupted and run again with the same code; `--no-wait` returns at once and the next command finishes the job. `--apps mov,pod` and `--read-only` ask for less.

`node min-agent.mjs status` says whether the agent is connected, as whom, and to which apps. Every failure is one sentence in `message`, a stable `error` code, the specific `reason` and usually a `hint`:

| `reason` | What it means |
|----|----|
| `not_connected` | Nothing saved for this server. Connect with a code. |
| `pending_approval` | Claimed, waiting for the person. The message repeats the check number. |
| `declined`, `approval_expired`, `code_expired`, `code_invalid`, `code_used` | The code or request ended. Ask for a new code. |
| `token_unknown` | This server has never seen the token. It may belong to another server. |
| `revoked`, `replaced` | The person revoked the connection, or the agent reconnected under the same name. |
| `wrong_app` | The connection is not allowed to read or change that app. `granted` lists what it can use. |
| `unreachable` | The server did not answer. Nothing was sent, unless the message says it timed out. |

`MIN_AGENT_URL` selects another deployment (HTTPS, or HTTP on loopback). A runtime that already injects `MIN_AGENT_TOKEN` keeps working: that variable overrides the saved connection. Never give an agent the account session, put a token on the command line, or paste one into chat.

```bash
node min-agent.mjs whoami
node min-agent.mjs catalog mov
node min-agent.mjs describe set_movie_saved
node min-agent.mjs mov list-movies --query Heat
# After the user asks for the change, use the exact id returned above.
node min-agent.mjs mov set-movie-saved --id "$MOVIE_ID" --saved true
node min-agent.mjs mov get-movie --id "$MOVIE_ID"
node min-agent.mjs history
node min-agent.mjs undo --undo-id "$UNDO_ID"
```

`catalog` returns the permitted names, read/write kinds, descriptions and input schemas. `read <action>` and `write <action>` enforce the kind; `call <action>` accepts either. Actions accept kebab-case or the protocol's snake_case. Flags accept kebab-case or exact schema keys; booleans require `true` or `false`. Use `--json` for nullable fields or `--json -` to read one JSON object from stdin. Don't combine JSON with field flags. Success is one JSON object on stdout. Failure is JSON on stderr and a nonzero exit code; `ambiguous` includes candidates. After a transport error, check the library and `audit` before retrying a write.

## What changes

`source` identifies the server or `local`. On Min Cloud, `storage: "cloud"` uses the account's movie and podcast tables. Podcast listening history is the account’s agent history, not a live read of the player. `storage: "snapshot"` is a copy of the device's library for each of the other four apps. The app sends the copy itself when it is opened or closed, while the person is signed in to Min Cloud and a connected agent has access to that app. Nothing is sent otherwise.

Every read of a copy carries `snapshot.refreshedAt`, and `whoami` and `status` list it per app under `snapshots`. `refreshedAt: null` comes with a `note` and means no device has sent a copy yet, so an empty result says nothing about the device. A new copy from the device replaces the old one, including what agents changed in it, and expires undo records for that app. Sending the same library again only moves `refreshedAt`. Changes to a copy do **not** sync to devices, trigger playback or start physical timers.

| App | Tools |
|-----|--------|
| **mov min** (WatchedIt) | List / search / get, upsert, save, watched and rewatched flags, listened, owned, rating and notes. Custom lists: list / get / create / add to / update / delete (Min Cloud only) |
| **pod min** (PodLink) | List / search follows, follow / unfollow, edit notifications and playback, read and record listening history |
| **vid min** (YourTube) | List subscriptions, subscribe / unsubscribe, read and set playback progress and completion |
| **cyc min** (Cyclismo) | List races, set saved / watched / listened |
| **spin min** (SpinMin) | List, create, edit and delete bikes and rides; calculate a pressure estimate |
| **fit min** | List / create / update / start / stop / delete timers |

```bash
node min-agent.mjs pod list-listening-history --limit 10
node min-agent.mjs vid list-video-watch-state --video-id "$VIDEO_ID"
node min-agent.mjs cyc set-race-status --race-id "$RACE_ID" --saved false
node min-agent.mjs spin list-bikes
node min-agent.mjs fit create-timer --title Tabata --reps 8 --work-seconds 20 --rest-seconds 10
node min-agent.mjs read export_fit_library
```

### Custom movie lists

`create_movie_list` makes a private list with its entries in one step. Put a long one in a file:

```bash
node min-agent.mjs mov create-movie-list --json @list.json
```

```json
{
  "title": "Underseen 2026",
  "isRanked": true,
  "seriesId": "big-picture-underseen",
  "editionLabel": "2026",
  "idempotencyKey": "underseen-2026-v1",
  "entries": [
    { "title": "NAZA", "year": 2026, "picker": "Amanda Dobbins", "category": "underseen", "rank": 1 }
  ]
}
```

An entry needs `movieId`, `tmdbId`, or `title` with `year`. A title is matched only when exactly one film has that title and year. Anything else is kept as written and returned in `unmatched` with a reason and candidates; settle it with `update_movie_list` and `entries: [{ "id": "…", "tmdbId": 123 }]`. A film already in the list under the same picker and category comes back in `duplicates`. Lists stay in the account: nothing is added to the shared catalog. `mov.read` covers reading lists and `mov.write` covers changing them. Undo is refused once someone else has changed the list. The local gateway does not have these actions.

For bounded library lists, pass `nextOffset` back as `--offset` until null. Default lists can exclude inactive records. `export_<app>_library` returns **all** stored collections for one granted app in `library`. Never invent ids, measurements or user preferences.

Writes return a summary and `undoId`. `undo` is connection-owned, requires the original app's write grant and lasts up to seven days. Undo newer conflicting edits first. Deletion requires the user's explicit approval and `--confirm true`.

## Local owner setup and MCP

The private workspace CLI uses `~/.min-apps/agent` (override with `MIN_AGENT_HOME`) unless `MIN_AGENT_URL` selects a remote server. Run owner commands with `MIN_AGENT_TOKEN` and `MIN_AGENT_URL` unset. A local owner can read the whole state file; use a separate HTTP client for agents that must be isolated from that file. Use one local writer at a time.

```bash
node packages/agent-kit/src/cli.js init --name "My agent"
```

Copy the `minagt_…` token (it is shown once) into your MCP config:

```json
{
  "mcpServers": {
    "min-apps": {
      "command": "node",
      "args": ["packages/agent-kit/src/cli.js", "mcp"],
      "env": {
        "MIN_AGENT_TOKEN": "minagt_…"
      }
    }
  }
}
```

Or run the HTTP gateway (JSON in, JSON out). Loopback by default:

```bash
node packages/agent-kit/src/cli.js serve --port 4732
```

```http
GET  /tools
Authorization: Bearer minagt_…

POST /invoke
Authorization: Bearer minagt_…
Content-Type: application/json

{ "name": "list_movies", "arguments": { "query": "Heat" } }
```

`GET /tools` returns the tools this token may call (`name`, `description`, `kind`, `app`, `inputSchema`).  
`POST /invoke` takes `{ "name": "<tool>", "arguments": { … } }` (`tool` / `args` / `input` are accepted aliases).

```bash
curl -s -H "Authorization: Bearer $MIN_AGENT_TOKEN" http://127.0.0.1:4732/tools
curl -s -H "Authorization: Bearer $MIN_AGENT_TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"whoami","arguments":{}}' http://127.0.0.1:4732/invoke
```

Open `http://127.0.0.1:4732` for the console. Bind `--host 0.0.0.0` only if another machine on your network needs it.

Use the downloaded CLI with `MIN_AGENT_URL=http://127.0.0.1:4732` and the local token for the loopback gateway. A Min Cloud connection and a local gateway token are not interchangeable.

Read-only connection:

```bash
node packages/agent-kit/src/cli.js init --name "Reader" --read-only
```

Limit apps:

```bash
node packages/agent-kit/src/cli.js init --name "Movies" --apps mov,pod
```

## Library import

The Mac gateway reads a library file. Export one from Min Cloud with `node min-agent.mjs read export_fit_library`, then import it:

```bash
node packages/agent-kit/src/cli.js import-library ~/Downloads/fit-min-library.json
```

## Security

- Tokens are hashed at rest. A token from a code never leaves the agent that generated it. A token made on `/connect/api-key` is shown to the signed-in person once, on a page that cannot be framed or cached. Revoke a Min Cloud connection in any min app or on the web, and a local token with `min-agent revoke <id>`.
- Pairing codes are stored hashed, work once and expire after 10 minutes. Starting, approving and revoking need the person's sign-in; an agent token can do none of them.
- The HTTP server binds to `127.0.0.1` by default.
- Audit logs never store tokens.
- Every write emits an undo record owned by that connection.

## Extension pattern

Like Cadence, pair human edits with discoverable actions and reads that supply stable ids. Keep the contract (`services/min-cloud/src/lib/agent-protocol.js`) and engine (`agent-tools.js`) in the service's standalone Docker build context. The workspace package re-exports them. The CLI gets names and types from the registry, so no per-command parser or generated listing is needed.

Add the app's collections to `APP_FIELDS`, an action with `<app>.read` or `<app>.write`, validation and a handler. A read returns data. A write returns `{ result, before, after, summary }` with affected records keyed by collection for undo. Use `agent-library.ts` to adapt real first-party storage; only use snapshots where explicitly labeled. Keep account management human-only. Test discovery, read-back, denied grants, ownership, invalid inputs, undo and exports. See [the parity rule](../../.cursor/rules/agent-parity.mdc).

## Tests

```bash
npm test --workspace=@min-apps/agent-kit
npm ci --prefix services/min-cloud
npm run build --prefix services/min-cloud
# Set MIN_AGENT_TEST_DATABASE_URL to a disposable Postgres DB with schema creation rights.
npm test --prefix services/min-cloud
```
