# Min Cloud

Shared Railway web service for **mov min** (WatchedIt) and **pod min** (PodLink).

The apps still work offline. Local scraping, bundled catalogs, and RSS fetches remain the backup. When Min Cloud is reachable, catalog updates, streaming availability, feed refresh, admin edits, accounts, social, and notifications run on the server so every user gets clean data without an app update.

iCloud stays available as an optional backup. People who do not want a web account keep using the apps locally (and iCloud if they want device-to-device sync).

## What it does

| Goal | How |
| --- | --- |
| Faster, more reliable updates | Incremental catalog APIs (`/v1/mov/catalog`, `/v1/pod/catalog`) plus scheduled jobs |
| Notifications | Anonymous device watch, preference sync, server-side new-episode inbox. Local alerts work without an account. |
| Server-side fetching | TMDB watch-provider refresh and RSS ingest; clients fall back locally |
| Cloud admin | `/admin` — edit movies/podcasts and run jobs without shipping a binary |
| User web + social | `/` — accounts, browse, follow, activity |
| Optional iCloud | Apps treat Min Cloud as primary when signed in; iCloud is a backup toggle |
| Ideas & bugs (all min apps) | `POST /v1/feedback` → redacted GitHub issue → Cursor triage/build. See repo `docs/FEEDBACK.md`. |

## Local development

```bash
cd services/min-cloud
cp .env.example .env
docker compose up postgres -d
npm install
npm run migrate
npm run seed
npm test
npm run dev
```

- API and user site: http://localhost:4000
- Admin: http://localhost:4000/admin — the WatchedIt bootstrap editor, pointed at Postgres
- Legacy job console: http://localhost:4000/admin/jobs
- Health: http://localhost:4000/health

Set `ADMIN_TOKEN` and paste it into the admin page. Set `TMDB_API_KEY` to refresh streaming catalogues.

## Railway

GitHub auto-deploy builds from the **repository root**. A root `Dockerfile` / `railway.toml` copy `services/min-cloud` into the image. Do not point Railpack at the monorepo `package.json` (it has no `start` script).

CLI deploys from this directory still work: `railway up -c -s min-cloud`.

Optional: set the service **Root Directory** to `/services/min-cloud` so Railway uses this folder’s Dockerfile instead.

1. Create a Railway project from this repo (or from `services/min-cloud`).
2. Add a Postgres plugin. Railway injects `DATABASE_URL`.
3. Set `ADMIN_TOKEN`, `SESSION_SECRET`, `CRON_SECRET`, and `PUBLIC_URL`.
4. Optionally set `TMDB_API_KEY`, `ADMIN_EMAILS`, and APNs/VAPID keys later.
5. Deploy. Migrations run on boot.
6. Seed or import the catalog:
   - `npm run seed` for the sample set
   - `POST /v1/admin/mov/import` with WatchedIt `bootstrap_data.json`
   - or `ADMIN_TOKEN=... node scripts/import-bootstrap.mjs` (also applies `physical_media.json`)
   - Inverse: `node scripts/export-bootstrap.mjs` writes `apps/WatchedIt/WatchedIt/bootstrap_data.cloud.json` from `/v1/mov/catalog` (Xcode does this on iOS builds)
   - Admin “Add podcast” / iTunes enrich for PodLink defaults
7. Optional Railway cron hitting `POST /internal/jobs/all` with `x-cron-secret`.

In-process jobs also run when `ENABLE_JOBS=true` (default): podcast feeds every 30 minutes, streaming every 6 hours.

## Live deployment

- Project: [min-cloud](https://railway.com/project/eb333f4f-f09f-4ed8-9cfc-eaf4a66f09cf)
- API / user site: https://min-cloud-production.up.railway.app
- Admin: https://min-cloud-production.up.railway.app/admin
- Health: https://min-cloud-production.up.railway.app/health
- Agent HTTP (VM-reachable): `GET /tools` and `POST /invoke` at the same origin, Bearer `minagt_…`

Copy `ADMIN_TOKEN` from the Railway service variables to sign into admin. Do not commit it.

## Client configuration

Both apps read `mincloud.baseURL` from `UserDefaults` / Info settings, defaulting to `https://min-cloud-production.up.railway.app`. Override on device for local testing:

```
mincloud.baseURL = http://localhost:4000
```

## Podcast updates (pod min)

`pod.feeds.refresh` runs every 30 minutes against every show in `pod_podcasts`. That set starts as the curated catalog and grows when someone follows a feed:

- **No account:** the app still uses `GET /v1/pod/feeds?url=` (no login). Following a show also `POST /v1/pod/watch` with a local `deviceId`, which upserts the feed into the shared refresh set. Curated catalog refresh happens either way.
- **Signed in:** followed shows are also written to `user_library_pod`, so the same refresh job can enqueue per-user inbox items.
- **New episode notifications:** yes. Priority / per-show flags enqueue into `notification_queue` for accounts and anonymous devices. The app also fires local notifications when a fresh fetch sees a newer episode than the last baseline. First ingest does not notify. When `APNS_KEY_ID`, `APNS_TEAM_ID`, and `APNS_KEY` are set, `notifications.dispatch` sends APNs alerts to stored device tokens (`apns-topic` is `Carambula-Projects.PodLink` or `Carambula-Projects.WatchedIt`). The inbox API remains the fallback.

## API surface

- `POST /v1/auth/register` `POST /v1/auth/login`
- `GET /v1/me` library, devices, notifications
- `GET /v1/mov/meta` `GET /v1/mov/catalog?updatedSince=` (credits, trailer, oscars, physical media)
- `GET /v1/mov/now-playing` — persisted theater stays (TMDB now-playing + IMAX notes, admin pins, and AMC/Fandango/Atom movie URLs resolved from public sitemaps)
- Admin Data Operations: Discs (Wikidata physical media) and Theater Stays (refresh/clear/pin/optional ticket-link overrides)
- `POST /v1/admin/jobs/mov.theaters.refresh` — refresh the shared theater-stay snapshot
- `POST /v1/admin/jobs/mov.closet.rematch` — start Closet Picks rematch (returns immediately). Progress is written to `job_runs.stats` and shown on `/v1/admin/health` as `progressLabel`. A second start while one is running returns `already_running`.
- `POST /v1/admin/jobs/mov.closet.youtube` — attach Closet Picks YouTube episode URLs to existing catalog rows (no Criterion re-scrape). Movie detail then deep links to `vidmin://watch?v=` / YouTube.
- `GET /v1/me/library/mov` `GET /v1/me/library/pod` — pull on sign-in. Mov library items include `isSaved`, `isRewatched`, `isListened`, `isOwnedDisc`. Want is Saved and not owned.
- `GET /v1/me/lists` — the signed-in person's custom movie lists with `revision`, counts and, for deleted lists, `deletedAt`. A device compares revisions and fetches the lists that changed with `GET /v1/me/lists/:id`.
- `POST /v1/me/lists` creates a list, with `entries` in the same transaction. Client-supplied list and entry `id`s and an `Idempotency-Key` header make a retry safe. `PATCH` and `DELETE /v1/me/lists/:id` edit and delete it.
- `POST /v1/me/lists/:id/entries` (one entry or `{ "entries": [] }`), `PATCH` and `DELETE /v1/me/lists/:id/entries/:entryId`, `PUT /v1/me/lists/:id/entries/order` with `{ "entryIds": [] }`. Omitted fields keep their value, `null` clears, and a request that changes nothing keeps the revision. Someone else's list is a 404. Lists are private and never enter the catalog.
- `POST /v1/admin/pod/import` with PodLink `DefaultPodcasts.json`
- `POST /v1/admin/mov/physical-media` with WatchedIt `physical_media.json`
- `GET /v1/pod/catalog` `GET /v1/pod/feeds?url=`
- `POST /v1/devices/register` `POST /v1/pod/watch` `GET /v1/devices/:deviceId/inbox` — no account required
- `GET /v1/social/feed` `POST /v1/social/follow`
- `GET /v1/admin/health` `POST /v1/admin/jobs/:name`
- Ingest enrich uses the same podcast title cleaning and TMDB best-match rules as the local WatchedIt editor (`‘Toy Story 5’ With Bill Simmons…` → Toy Story 5)
- `GET /api/history` `POST /api/history/snapshots` `POST /api/history/snapshots/:id/restore` `POST /api/history/audit/:id/revert`
- `POST /mcp` — the agent actions over MCP (Streamable HTTP). Assistants sign in with OAuth: discovery at `/.well-known/oauth-protected-resource/mcp` and `/.well-known/oauth-authorization-server`, then `/oauth/register`, `/oauth/authorize`, `/oauth/token` and `/oauth/revoke`. Each approval is an ordinary agent connection. The issuer is the address the request came in on.
- `GET /agent` — a public markdown guide written to an agent, laid out like Cadence's.
- Cadence-style calls, `Authorization: Bearer minagt_…`: `POST /agent/whoami`, `POST /agent/catalog`, and `POST /agent/actions/{name}` with a JSON object body. Replies are `{ ok, action, data }` or `{ ok, action, error }`. `/agent.json` also lists the actions in Cadence's catalog shape.
- `GET /connect/api-key` — a page where the signed-in person chooses access per app and gets a token to give an agent that can only send web requests. With `Accept: application/json` it answers the connector discovery document Cadence answers, reading `service`, `spec` and `redirect_uri`. It calls `POST /v1/agent/keys` (`{ "name": "Tobo", "grants": { "mov": "write", "fit": "read" } }`), human session only, which returns the token once and replaces an active connection of the same name.
- `GET /agent.json` — public action descriptions and links. `GET /min-agent.mjs` — [standalone CLI and setup guide](../../packages/agent-kit/README.md).
- `GET /tools` and `POST /invoke` — permitted catalog and invocation, `Authorization: Bearer minagt_…`. Scope checks apply to direct calls, discovery and undo. The bootstrap connection stays limited to mov and pod.
- Signed-in human only: `GET /v1/agent/connections` (active ones) and `DELETE /v1/agent/connections/:id`. A connection is made by pairing: `POST /v1/agent/pairings` gives a one-time code, the agent claims it with `POST /v1/agent/pair/claim` and the hash of a token it generated, and the person answers with `POST /v1/agent/pairings/:id/approve` (`{ "grants": { "mov": "write", "fit": "read" } }`) or `/deny`. Pairing never returns a token to a person; only `POST /v1/agent/keys` does.
- `PUT /v1/agent/snapshots/:app` — human session only. vid, cyc, spin and fit min call it themselves with their library while a connected agent has access. A changed library replaces the copy and expires its undo records; the same library again only moves `refreshedAt`. No device sync. Mov and pod use their existing user-library tables, with separate agent listening history.

## Catalog version control

Admin edits are versioned in Postgres:

- Every movie or source change writes `admin_audit` with before/after JSON. History → Revert puts that row back.
- Bulk or destructive work (ingest, refresh-all, dedupe, Oscar/physical clear, import, publish) takes a full catalog snapshot first.
- Operations → History can save a labeled snapshot on demand and restore any snapshot. Restore writes a safety snapshot first, so restore is itself reversible.
- The last 40 unlabeled automatic snapshots are kept. Labeled and manual snapshots stay.

`catalog_revisions` is still the monotonic number clients poll. Snapshots are the restorable copies.
