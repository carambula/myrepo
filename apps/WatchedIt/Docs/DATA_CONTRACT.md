# WatchedIt Data Contract Rules (iOS + tvOS)

These rules protect shared state and prevent data forking between iOS and tvOS.

## 1) Single Source of Truth
- All data models, persistence, and sync logic live in `WatchedItCore`.
- UI targets never write directly to SwiftData or CloudKit.
- All writes go through shared core APIs (e.g., `LocalDatabaseManager`, `CloudKitManager`).

## 2) Shared CloudKit Schema Only
- Same container, zones, record types, and field names for both targets.
- No platform-specific record types or parallel schemas.
- User status payloads must remain identical across platforms.
- Owned disc (`isOwnedDisc` / `is_owned_disc`) is a user status, same as Saved. Want-to-buy is derived as Saved and not owned — there is no `isWantedDisc` flag.

## 3) Catalog Is Local First, Cloud Updates Are Additive
- Catalog data is read from the bundled store for instant startup.
- Min Cloud catalog sync may update streaming availability and add titles without wiping user status or local lists.
- CloudKit sync applies to **user status and preferences only**, and only when iCloud backup is enabled.
- Local scrape/bundle refresh remains the backup if Min Cloud is unreachable.

## 4) Deterministic IDs
- Movie IDs must remain deterministic (`tmdb-`, `imdb-`, or `episode-`).
- No platform-specific ID logic or remapping.

## 5) Additive, Compatible Schema Changes
- Schema changes are additive unless both apps ship together.
- New fields must be optional or have defaults.
- Migration logic is shared and shipped to both targets.
- Startup replaces a store it cannot read. A store from an earlier version cannot be opened read-only with a newer schema, so `AppDataBootstrapper.storeContents` opens it for writing. Keep it that way, and keep the test that opens the bundled store as an old one.
- Catalog physical media (`PhysicalMedia` / `physicalMediaData`) is optional. Shipping data lives in bundled `physical_media.json` (keyed by TMDB id) and is merged at read time. Bootstrap JSON may also carry `physicalMedia` for admin edits. Manual overrides win over inferred Wikidata/list seeds.
- Theatrical availability (`TheatricalRun`) is live overlay only — not stored on `MovieData`. Min Cloud persists a theater-stay snapshot for `GET /v1/mov/now-playing` (TMDB now-playing + IMAX release notes for catalog titles, plus admin pins). `ticketLinks` (AMC, Fandango, Atom movie pages) are resolved from those sites’ public sitemaps on refresh, kept for titles that stay in theaters, and overridable in admin. The client uses those URLs in Get tickets when present and falls back to search URLs. A local TMDB fallback refreshes `TheatricalCatalog` at launch if Min Cloud is unreachable. Buy-disc destinations remain client-built search URLs. The Buy disc sheet is also where users mark I own; that writes `isOwnedDisc` through `LocalDatabaseManager` and syncs like Saved.

## 6) Idempotent Writes, Deterministic Conflict Rules
- Writes must be safe to apply multiple times.
- Conflict resolution must be deterministic (e.g., latest `lastUpdated` wins).
- Avoid destructive overwrites of user status.

## 7) No Duplicate Utilities
- Any code that touches:
  - user status
  - list membership
  - preference encoding
  - movie identifiers
  must live in shared core and be reused.

## 8) Release Guardrails
- Any PR that changes shared models or sync must:
  - document schema changes
  - confirm compatibility with both targets
  - update migration notes (if needed)

## 9) Testing Expectations
- Core tests must validate:
  - payload serialization/deserialization
  - merge behavior
  - ID stability

## 10) TV App Specialization Is UI-Only
- tvOS can customize layouts, focus, and navigation.
- tvOS must not change data formats or persistence rules.

## 11) Editing One App Must Not Break the Other
- Shared code lives in WatchedItCore (sources under `WatchedIt/`). Changes there affect both iOS and tvOS.
- Persistence, store URL, schema, and bootstrap logic must not assume a single platform; version checks must only replace the store on confirmed mismatch or known corruption, not when the version key is unreadable.
- See `.cursorrules` section **iOS + tvOS: Cross-Target Safety** for full guardrails.

## Min Cloud mov library
- `GET /v1/me/library/mov` returns `items` keyed by the exact catalog `movieId`. The new client writes sparse `PATCH` requests to that path. Legacy `PUT` requests use the same merge rules. Deploy the server first: an older server will reject `PATCH`, leaving edits queued, rather than interpreting a sparse `PUT` as a full replacement.
- On insert, omitted fields default to false or null. On update, **omission means preserve**. `isWatched`, `isSaved`, `isRewatched`, `isListened` and `isOwnedDisc` are independent booleans; false removes a flag. `rating` is an integer from 1 through 10 (half-star units); `notes` is text, including the empty string. Explicit JSON null clears either nullable field. Replaying identical values does not advance server `updatedAt`.
- A successful pull applies the supplied fields, then overlays unacknowledged local edits to those same fields. The last local edit to each field wins until acknowledged; otherwise the server value wins. `updatedAt` is server metadata, not a device-clock conflict key. Missing rows do not delete local data. Only local-only rows with meaningful state (including just a rating or notes) are seeded, without inferring clears from legacy defaults.
- The shared client persists pending patches and unmatched remote rows separately in `UserDefaults` (`mincloud.mov.v1`, scoped by server and account). Signed-out edits join the next signed-in library. Failed writes survive restart and retry at the next sign-in/startup sync or edit. An acknowledgement retires only matching fields, so edits made in flight survive. A pull or catalog replay never enqueues a write.
- Missing catalog IDs wait for a matching `MovieData` on a later load, refresh or pull, including offline. Do not synthesize movies or change IDs. `UserMovieData` takes precedence over legacy `MovieState` for both Min Cloud and iCloud backup. No SwiftData, CloudKit or SQL schema migration is needed.
- `LocalDatabaseManager.letterboxdExportState()` reads only watched or rated user records. `applyLetterboxdState(movieID:watched:rating:)` is for an explicit user-confirmed copy to an existing movie; it changes only general watched and rating (nil clears), preserving rewatched, saved, listened, disc ownership, notes, dates and tags. Imported records do not implicitly change the mov library or trigger partner writes.

## User lists
- A user list is a `DataSource` with `type == "local"`, whether it lives on this device or in a Min Cloud account. Keep that type: the bundled catalog merge protects lists through `isLocalList`. `accountKey` is nil for a list on this device only, otherwise the server and account it syncs with. `identifier` is an uppercase UUID and is also the server's list id; Min Cloud answers in lowercase, so compare through `MinCloudMovList.identifier`.
- Entries are `SourceContent` rows with an `entryId`, `position`, and optional `picker`, `category`, `rank` and `note`. **Order by `position`.** `rank` belongs to a picker and category, so two entries can both be number 1. A film can appear once per picker and category; use `associationKey` wherever links are matched. `MovieDataSource` rows of user lists move to `SourceContent` before the catalog loads. Catalog rows are untouched.
- An entry whose film is not identified has no `movie`, only `itemTitle` and `itemYear`. Never create a film for it: catalog sync removes films without a TMDB id or poster, and the entry would go too. A film that is identified but not in the catalog is added with `isListOnly`, which catalog sync clears when it delivers that film. List-only films are left out of the count that decides whether titles are missing.
- All edits go through `LocalDatabaseManager+Lists.swift`, which saves and queues the edit together. Only explicit edits are queued, so resetting the database never deletes a list from the account; the next pull restores it.
- `MinCloudListSync` sends queued edits in order, then reads `GET /v1/me/lists` and fetches each list whose revision or entry count differs. The last edit Min Cloud receives wins. A list with unsent edits is not replaced. An edit that is refused (400, 404, 409, 413, 422) is dropped and the list is read again; any other failure keeps the queue. The queue is `mincloud.mov.lists.v1` in `UserDefaults`, per server and account, and survives signing out.
- Signing out removes that account's lists from the device. Lists made while signed out are offered for upload by name at sign-in and never uploaded silently.
- Preferred-list identifiers are not namespaced. They sync through iCloud, and older versions drop identifiers they do not know. A UUID that is not on this device keeps its place.
- Schema changes are additive with defaults: `MovieData.isListOnly`; `DataSource.accountKey`, `listDescription`, `seriesId`, `editionLabel`, `createdBy`, `revision`; `SourceContent.entryId`, `picker`, `category`, `position`, `note`, `itemTitle`, `itemYear`. No CloudKit change. Deploy Min Cloud first: a server without lists stops the sync and keeps the queue.

## Personal Letterboxd imports
- `LetterboxdKit` supplies one versioned, Codable snapshot used by `LetterboxdLibrary` on both platforms. No catalog or bootstrap model migration. Version 1 is a separate atomic file in Application Support (purgeable cache on Apple TV). The file is excluded from automatic backup. Unknown versions and read failures block imports rather than replacing data. Each import replaces only matching source records, not all rows for that movie. The journal covers the last nonempty batch only. Corrections and explicit relationship changes made later survive undo.
- ZIP and CSV data stay on device. Nothing is preselected. Viewing dates are calendar days, **not** export activity timestamps. Ratings are integer half-stars, not averages. Rewatches have independent occurrences. Letterboxd lists are private snapshots, not catalog sources; missing records in files, paginated responses or RSS never imply deletion. Only explicit copies enter the ordinary Min Cloud library.
- iCloud backup is manual and independent of connecting Letterboxd. Deploy record type `MovLetterboxdLibrary` with asset field `library` in the WatchedIt CloudKit container before distributing the feature. Only the private database is used, with record ID `mov-letterboxd-library-v1`. Backup includes the undo journal. A changed server revision requires reviewing/restoring the newer copy before another upload. Local removal doesn't delete the iCloud copy. Imported records remain local on Min Cloud sign-out; remove them explicitly on shared devices.
- See [Letterboxd release checks](LETTERBOXD.md) and the [Min Cloud partner contract](../../../services/min-cloud/LETTERBOXD_PARTNER.md) for the separate, disabled-by-default connected account features.
