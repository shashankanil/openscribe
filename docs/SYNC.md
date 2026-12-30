# Two-way sync

One Google account, one library, on every device. This page is the contract between OpenScribe Cloud (`cloud/`) and each app (macOS, Windows, Android). The document shape and the rest of the API are in [CONTEXT-API.md](CONTEXT-API.md). Clipboard and dictation between a phone and a Mac stay on [Phone Link](PHONE-LINK.md), which is end-to-end encrypted and never goes through this sync.

## Sign-in with a one-time code

Custom URL schemes can be claimed by any app on a device, so a token must not travel in one. Clients use PKCE:

1. Make a random `verifier` (43–128 characters of `[A-Za-z0-9._~-]`) and a random `state`. Open `GET /app/login?redirect_uri=openscribe://auth&state=<state>&code_challenge=<base64url(SHA-256(verifier)), no padding>&code_challenge_method=S256` in the system browser.
2. After Google sign-in the browser opens `openscribe://auth?code=<code>&state=<state>`, or `?error=access_denied&state=<state>`. Reject a `state` that wasn't sent from this device.
3. `POST /app/token` with JSON `{"code","verifier"}` returns `{"token":"osk_…"}`. A code works once and expires after 2 minutes. Any failure is `400 {"error":"invalid_grant"}`; start again.

Without `code_challenge` the old reply (`?token=…`) still works, for Mac versions already installed. Such a token can upload but not download: `GET /api/v1/documents` answers `403 {"error":"sign_in_again"}`, and the app should offer to sign in again while uploads go on. New clients must reject a reply without `code`. The one exception is a self-hosted server from before one-time codes: a client may accept its `?token=…` if the `state` matches and the server isn't the default one, and must then use that token only for uploading. `/app/token` can also answer `429` (plain text) when tried too often.

Store the token in the Keychain, Android Keystore or Windows Credential Manager. On `401` from any `/api/v1` call, drop the token, keep the local library, and ask the person to sign in again. `POST /api/v1/logout` revokes this device only.

## Revisions

The server gives every accepted write (create, edit or deletion) a `rev`: an integer that only goes up within an account. Device clocks don't decide anything.

### Download changes

`GET /api/v1/documents?since=<rev>&limit=<1–200, default 100>`

```json
{ "library": "1767000000000", "documents": [ { "...document fields": "", "deleted": false, "rev": 42 } ], "cursor": 42, "hasMore": false }
```

- Ordered by `rev`, only documents with `rev > since`. Start from `0`. Send `cursor` back as the next `since`, and repeat while `hasMore` is true.
- `library` is an opaque id. If it differs from the one stored with the cursor, the cloud library was deleted and started over, so revisions did too: forget the cursor and every stored `rev`, start again from `0`, and delete nothing locally. The new library may hold old copies from other devices, so forget the content hashes too: nothing local counts as unchanged. The same content settles as synced, and different content keeps both.
- A `rev` stored before the client knew its `library`, from a session that could only upload, may belong to a library that has been deleted since. Don't compare it: treat those documents the same way when the first `library` arrives.
- Deletions arrive as documents with `deleted: true` and empty content.
- A page may hold fewer than `limit` documents, because pages are also capped at about 4 MB.
- Save the cursor only after every document in the page has been saved locally.
- `400 {"error":"invalid_request"}` for a bad `since` or `limit`.

### Upload changes

`POST /api/v1/documents/batch`, as before, with an optional `baseRev` on each document: the `rev` this device last saw for it, or `0` for a document it created.

- With `baseRev`, the write is accepted only if the server's `rev` still equals it (or, for `0`, the document doesn't exist). `updatedAt` is not compared.
- Without `baseRev`, the older rule applies: accepted only when `updatedAt` is newer, and never over a document that a device using `baseRev` has written. That one is a `conflict`, also listed in `errors`.
- `updatedAt` is capped at the server's time.

The reply gains `results`, one entry per submitted document, in order:

```json
{ "accepted": 1, "skipped": 1, "errors": [], "results": [
  { "index": 0, "id": "…", "status": "accepted", "rev": 43 },
  { "index": 1, "id": "…", "status": "conflict", "rev": 40 } ] }
```

`status` is `accepted`, `conflict` (`rev` is the server's current one), `stale` (no `baseRev`, not newer) or `invalid` (see `errors`).

## What every client does

A sync is: download until `hasMore` is false, apply, then upload local changes. Run it on launch, on returning to the foreground, shortly after a local edit, and periodically.

For each document, keep the last synced `rev` and a hash of the content as synced. "Changed locally" means the current hash differs from that one.

| Server | Local | Do |
|---|---|---|
| changed | unchanged or absent | take the server's copy |
| unchanged | changed | upload with `baseRev` |
| changed | changed, same content | record the new `rev` |
| changed | changed, different content | keep both: the server's copy keeps the id, the local one becomes a new note titled `<title> (copy from <device>)` with a new id |
| deleted | unchanged | delete locally |
| deleted | changed | keep the local text as a new note with a new id |
| unchanged | deleted | upload `deleted: true` with `baseRev` |
| changed | deleted | the server's copy comes back |
| changed, but the same as this device last synced or sent | changed or deleted | keep the local change and upload it on the new `rev` |

- A `conflict` reply means: download again, then apply the table.
- A lost reply also shows up as a `conflict`. The "same content" row resolves it, so uploads are safe to retry. Remember the hash of what was sent until the reply is recorded, and forget it when the reply is `invalid`.
- After a lost reply, going back to the text synced before is a change too: when the server turns out to have the upload, send the older text on the new `rev`. If another device has changed or deleted it since, keep both. A document deleted here and then restored is uploaded again on the `rev` of its own deletion.
- Right before each request, leave out documents that were deleted since the uploads were planned.
- If another device deletes a note while someone here is typing in it, save what they type as a new note.
- **Never infer a deletion from absence** unless this device held that document and the person removed it. A missing or unreadable local file, a fresh install, a profile switch or a downloaded document the app can't show are not deletions.
- Skip content a device can't represent, but keep it stored and don't upload a reduced version. A Mac meeting has more in it than a document, so other devices treat meetings they didn't record as read-only.
- Unknown fields are ignored.
- Recognize an account by the `id` from `GET /api/v1/me`. It stays the same when the email address changes. Fall back to the email if a server doesn't send one.
- When the signed-in account changes, never upload the previous account's library to the new one without asking.

## Privacy

On a phone, the sign-in screen has the upload switch and says where notes go. It starts on, and nothing uploads before the person continues. On a computer, uploading is off until the person turns it on. Screenshots and recordings remain a separate choice. Signing out keeps the local library; "Delete cloud data" removes the server copy for all devices and signs them out. A device that signs in again with uploading on sends its local library again.

## On the Mac

- `CloudMerge` holds the table, `CloudPlan` decides uploads, `CloudSyncState` is saved in `cloud-library.json` in the profile. The older `cloud-sync.json` is read once and left as it is.
- Only a deletion someone makes on the Mac is sent. A synced document that's missing for another reason is downloaded again.
- Written notes are edited both ways. A remote edit changes the text, title and tags; pinning and the original transcript stay.
- A day note's text is generated from its dictations, screenshots and meetings, so other devices can change only its title and tags. An edited text becomes a note of its own, `<title> (copy from another device)`, and the day stays as it is. Later edits go into the same copy until the Mac uploads the day again or the copy is changed; the next one then gets a new copy. A title or tags changed elsewhere are taken even when the day has new entries here. A day note deleted elsewhere stays on the Mac and syncs again, under its own id, once something is added to it.
- A meeting recorded on the Mac is never changed or deleted by a download. If it's deleted elsewhere, the recording stays on the Mac and isn't uploaded again.
- Meetings from other devices, and kinds this version doesn't know, are kept as JSON in `CloudLibrary/`, in a folder for each account. The local MCP server reads the meetings there. The Meetings page lists them with the recordings, marked "Other device", to read, search and copy. They never become recordings. A recording deleted elsewhere is marked "Only on this Mac".
- Only the current account's downloads are listed, searched and served by the local MCP server. The current account is the last one the server confirmed, also after signing out or deleting the cloud data. The folder is named after a hash of the server and the account's `id`, or of its email address if the server doesn't send an `id`; it moves once there is one. Switching deletes nothing, and an account that comes back finds its downloads again.
- `downloads` in `cloud-library.json` names the current account's folders. The app replaces that file in one step, before it writes anything for a new account, and the MCP server reads it on every request (`CloudDownloads`), so the two never disagree about whose documents to show. If the new account can't be saved there, the switch doesn't happen and nothing syncs.
- Files directly in `CloudLibrary/`, from before accounts had folders, move to the account in the state file. Until all of them have moved, `downloads` names both places, so a crash halfway hides and loses nothing. If the state is missing or unreadable and doesn't say whose they are, no account gets them: they're kept in `CloudLibrary/unknown/`, unread, and whoever they belong to downloads them again.
- Downloads bring no screenshots or recordings with them. Uploaded files are tracked with the account's documents, so they're forgotten when the account changes and never sent to another one.
- After the account or server changes, what was already on the Mac is held back until the person chooses to upload it. Settings offers that as "Add to this account", only once the server has said whose session it is, and names the account. If the account can't be checked right after signing in, sync keeps its setting, and nothing moves until the check succeeds.
- Settings says "Uploading only" for a session or server that can't download, and asks to sign in again when that helps. Documents the server refused as too long are named there, with a way to open them.
- The delete messages mention other synced devices only for notes the deletion reaches. While sync is paused, that includes the notes it reaches once sync is turned on.
