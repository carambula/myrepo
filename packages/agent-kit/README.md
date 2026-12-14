# Min Apps Agent Kit

## Give an agent CLI access

1. Sign in to [Min Cloud Account](https://min-cloud-production.up.railway.app/#account) as the human. Under **Agent access**, name the agent, check its apps, and choose read only (default) or read and write. Use a separate connection for each agent. Revoke it here.
2. Store the one-time `minagt_…` value as `MIN_AGENT_TOKEN` in the agent runtime. Never give an agent the account session, put a token on the command line, or paste it into chat.
3. Download **Node CLI** from Account (`/min-agent.mjs`). This single file needs Node 18+ and no packages or checkout. It defaults to production Min Cloud. For another deployment, set `MIN_AGENT_URL` to its HTTPS origin, or HTTP on loopback for development.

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

`source` identifies the server or `local`. On Min Cloud, `storage: "cloud"` uses the account's movie and podcast tables. Podcast listening history is the account’s agent history, not a live read of the player. `storage: "snapshot"` uses a separate per-user library for each of the other four apps. To seed it, choose **Connected agents → Copy library JSON** on the device, then **Import an app snapshot** in Min Cloud Account. Import replaces only supplied collections and expires prior undo records for that app. Snapshots start empty. They do **not** sync to devices, trigger playback or start physical timers.

| App | Tools |
|-----|--------|
| **mov min** (WatchedIt) | List / search / get, upsert, save, watched and rewatched flags, listened, owned, rating and notes |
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

Use the downloaded CLI with `MIN_AGENT_URL=http://127.0.0.1:4732` and the local token for the loopback gateway. A Min Cloud token, an on-device connection and a workspace token are not interchangeable.

Read-only connection:

```bash
node packages/agent-kit/src/cli.js init --name "Reader" --read-only
```

Limit apps:

```bash
node packages/agent-kit/src/cli.js init --name "Movies" --apps mov,pod
```

## Library import

On-device apps can copy a library snapshot from **Account → Agents**. Import it into the Mac gateway:

```bash
node packages/agent-kit/src/cli.js import-library ~/Downloads/mov-min-library.json
```

## Security

- Tokens are hashed at rest. Revoke a local token with `min-agent revoke <id>`, a cloud token on the web, and a device token on the device.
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
