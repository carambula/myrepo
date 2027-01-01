---
name: min-apps-agent
description: Use the scoped Min Cloud CLI for a user's movies, podcasts, video subscriptions and progress, race statuses, bikes, rides and interval timers.
---

# Min apps agent CLI

If this agent already has Min Cloud tools through an MCP connector, use those instead of the CLI. The connector address is `https://min-cloud-production.up.railway.app/mcp`.

Run `status` first. It says whether this agent is connected, as whom, and to which apps. If it is not connected, ask the human for a code from any min app (Settings, Agent Access, Connect an agent), run `connect CODE --name <your name>`, and tell them the four-digit check number it prints so they can approve. If this agent cannot run the CLI or keep its file between sessions, ask the human to open `https://min-cloud-production.up.railway.app/connect/api-key` instead and give you the `minagt_` token it shows; use it with the HTTP calls below. Never ask for account credentials, and never print a token back. A runtime that injects `MIN_AGENT_TOKEN` still works and overrides the saved connection.

Run the standalone Node client from this repo or the user's downloaded `min-agent.mjs`. It defaults to Min Cloud. Only use `MIN_AGENT_URL` for a gateway the human selected. When a command fails, relay its `message` and `hint` as written; they say what failed and what to do next.

```bash
node services/min-cloud/public/min-agent.mjs status
node services/min-cloud/public/min-agent.mjs connect K7QM-2XRP --name Tobo
node services/min-cloud/public/min-agent.mjs whoami
node services/min-cloud/public/min-agent.mjs catalog
node services/min-cloud/public/min-agent.mjs describe set_movie_saved
node services/min-cloud/public/min-agent.mjs mov list-movies --query Heat
```

- Use `read <action>` or `<app> <action>` with typed flags or `--json -` for stdin. Page `nextOffset` into `--offset` until null. `read export_<app>_library` returns a complete stored snapshot of one granted app.
- Read first, choose a stable id, and use `write <action>` only for changes the user requested. Ask when ambiguous. `--confirm true` needs explicit approval for destructive deletes.
- Read back the result and keep the `undoId` for `undo --undo-id ID`. On a timeout check `audit`, `history` and current state before retrying a write.
- `mov` and `pod` use Min Cloud library records. Listening history tracks agent-recorded listens. `vid`, `cyc`, `spin` and `fit` are copies the app sends from the device when it is opened. Each read carries `snapshot.refreshedAt`, and `status` lists it per app; say how old the copy is when that matters. `refreshedAt: null` means no copy has arrived: relay the `note`, ask the human to open that app while signed in to Min Cloud, and never report the library as empty. Clearly say when a change affects only the copy. A timer started in the copy is not running on the phone.

- Custom movie lists live in the account and are private. Make one with `mov create-movie-list --json @list.json`, entries included, and an `idempotencyKey` so a retry cannot make a second list. Give `tmdbId` or `title` with `year`. Report anything returned in `unmatched` or `duplicates`; never pick a candidate for the user without a reason to.

## HTTP fallback

Base URL (reachable from a VM):

`https://min-cloud-production.up.railway.app`

`GET /agent` on that address is the full guide for an agent that only has HTTP. If this agent already calls Cadence, Min Cloud takes the same shape: `POST /agent/whoami`, `POST /agent/catalog`, `POST /agent/actions/{name}`, with replies `{ ok, action, data }`. Use the connection made for the target gateway. A Min Cloud connection and a local gateway token are not interchangeable.

## List tools

```
GET /tools
Authorization: Bearer <token>
```

## Invoke a tool

```
POST /invoke
Authorization: Bearer <token>
Content-Type: application/json

{ "name": "list_movies", "arguments": { "query": "Heat" } }
```

`tool` aliases `name`. `args` / `input` alias `arguments`. Writes return `undoId`.

Local loopback (`http://127.0.0.1:4732`) still works if you run `packages/agent-kit` `serve` on the same machine.
