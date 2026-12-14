# Letterboxd release checks

The entry point is Account → Letterboxd → Films, imports & links. This works signed out. The separate partner path requires both Min Cloud sign-in and [operator configuration and written approval](../../../services/min-cloud/LETTERBOXD_PARTNER.md). No partner application is sent by the app.

## Automated

- `cd apps/WatchedIt && bash scripts/check-letterboxd.sh` on a Mac with Xcode 26.1+, an iPhone simulator and the tvOS SDK. Run in a clean checkout because the existing Xcode bootstrap phase builds the local catalog. The script runs the package fixtures, callback, partner and in-memory SwiftData suites and builds the TV app. `swift test --package-path LetterboxdKit` runs the portable subset on Linux.
- In `services/min-cloud` run `npm run build` and `npm test`. Set `MOV_LIBRARY_TEST_DATABASE_URL` and `LETTERBOXD_TEST_DATABASE_URL` to a **disposable local PostgreSQL** database to include the integration cases. Partner HTTP calls are mocked. Deploy the sparse PATCH handler before shipping the client.

## Device and partner acceptance

1. On iPhone, open a movie, long-press a movie row, share the film URL, and use the watchlist and log actions. Try without Letterboxd installed, then with it installed. Check the title-confirmation step, date, half-stars, tags, spoiler warning, success, cancellation, error and a cold return. Opening a service must not change watch history. Use only test accounts for public actions.
2. In Shortcuts enable **Show in Share Sheet**, accept URLs and pass Shortcut Input to **Receive Letterboxd Link**. Share a film, an unknown short link, a review and a list. Verify local matching, bookmarks and manual correction. Verify the same links via Paste. Check the Apple TV QR code on a phone.
3. Choose a desktop export ZIP, then individual CSVs. Inspect excluded files, choose only intended categories, correct an ambiguous remake, cancel, repeat and import. Repeat again and check for no changes. Check list order, tags, private text disclosure, same-day rewatches, podcast filtering and original links. Saved, Want and podcast progress must be unchanged. Confirm a later correction survives Undo.
4. Export each destination separately. Verify part headers, IDs, calendar dates, opt-in text and the 1 MB limit using Letterboxd’s **preview**, without confirming. Check the optional personal RSS preview twice; missing items must not disappear locally.
5. With [CloudKit schema deployed](DATA_CONTRACT.md), explicitly back up on iPhone, then restore on Apple TV with the same iCloud account. Verify shelves and film history. Change the cloud copy from another device and confirm stale uploads fail. Remove the local copy on the TV. Test upgrading an existing catalog without an import file.
6. With partner features disabled, links, files and RSS remain usable. Only after approval, verify each granted read and write separately in a test account. Compare a film with its connected account, opt into a single field, queue an edit, change that field on Letterboxd and check for a conflict. Simulate a lost response and verify no duplicate posts. Check pause, disconnect, account switching and revocation. Social interactions and unlicensed content remain on Letterboxd; no automatic posting or content mirroring.

The Delta in-flight catalog contains an existing special-case HTML source. No personal feature uses it. Confirm permission for that source separately or use the official Delta feed before relying on its results.
