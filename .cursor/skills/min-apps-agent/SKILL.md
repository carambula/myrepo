---
name: min-apps-agent
description: Use the scoped Min Cloud CLI for a user's movies, podcasts, video subscriptions and progress, race statuses, bikes, rides and interval timers.
---

# Min apps agent CLI

Use the user's `MIN_AGENT_TOKEN` from the runtime. Never print it or ask for account credentials. If missing, direct the human to Min Cloud Account → Agent access to issue a scoped connection and configure their secret store.

Run the standalone Node client from this repo or the user's downloaded `min-agent.mjs`. It defaults to Min Cloud. Only use `MIN_AGENT_URL` for a gateway the human selected.

```bash
node services/min-cloud/public/min-agent.mjs whoami
node services/min-cloud/public/min-agent.mjs catalog
node services/min-cloud/public/min-agent.mjs describe set_movie_saved
node services/min-cloud/public/min-agent.mjs mov list-movies --query Heat
```

- Use `read <action>` or `<app> <action>` with typed flags or `--json -` for stdin. Page `nextOffset` into `--offset` until null. `read export_<app>_library` returns a complete stored snapshot of one granted app.
- Read first, choose a stable id, and use `write <action>` only for changes the user requested. Ask when ambiguous. `--confirm true` needs explicit approval for destructive deletes.
- Read back the result and keep the `undoId` for `undo --undo-id ID`. On a timeout check `audit`, `history` and current state before retrying a write.
- `mov` and `pod` use Min Cloud library records. Listening history tracks agent-recorded listens. `vid`, `cyc`, `spin` and `fit` use per-user snapshots; clearly say when a change affects only the snapshot. A snapshot timer is not running on the phone. Do not treat empty snapshots as proof the device library is empty.

## HTTP fallback

Base URL (reachable from a VM):

`https://min-cloud-production.up.railway.app`

Use a token issued by the target gateway. Local, on-device and cloud tokens are distinct.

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
