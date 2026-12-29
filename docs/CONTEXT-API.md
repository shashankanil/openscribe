# OpenScribe context API (MCP + sync contract)

OpenScribe exposes the user's notes and meetings to LLM clients through MCP, through local and remote servers:

- **Local MCP** – `openscribe-mcp`, a dependency-free Swift stdio server bundled at `OpenScribe.app/Contents/MacOS/openscribe-mcp`. It reads the local profile directly (read-only) and never touches the network. Works with Claude Desktop, Claude Code, Cursor, and any stdio MCP client.
- **Remote MCP** – a Cloudflare Worker (`cloud/`) with Google sign-in. The desktop app syncs documents to it (opt-in); claude.ai, ChatGPT and other remote-MCP clients connect at `https://<host>/mcp` and authenticate via OAuth 2.1 (dynamic client registration), with Google as the upstream identity provider.

## Local data (read-only for the MCP server)

Profile root: `~/Library/Application Support/WhisperFlow/` (override with env `OPENSCRIBE_DATA_DIR` for tests).

- `notes.json` – notes / dictation history (see `Sources/OpenScribe/Models.swift` and `AppStore.swift` for the exact Codable shapes).
- `Meetings/<uuid>/meeting.json` – `MeetingRecord` (see `Sources/OpenScribe/MeetingModels.swift`): `title`, `createdAt`, `duration`, `status`, `segments[] {id, track, start, duration, text}`, `summary {overview[], decisions[], actions[]}` of `{text, sources[]}`, `userNotes`.

Decoders must be lenient: unknown keys ignored, missing optional keys tolerated, Foundation `JSONEncoder` default date encoding (seconds since 2001-01-01, i.e. `timeIntervalSinceReferenceDate`) unless the file says otherwise.

## Normalized document

Both servers, and the sync API, use one shape:

```json
{
  "id": "uuid string (stable, from the app)",
  "kind": "note" | "meeting",
  "title": "string",
  "createdAt": "ISO-8601",
  "updatedAt": "ISO-8601",
  "deleted": false,
  "body": "markdown: note text, or meeting user notes",
  "summary": "markdown or null (meetings: overview, decisions, action items)",
  "transcript": "plain text or null (meetings: grouped transcript with [mm:ss] stamps)",
  "actionItems": ["string"],
  "durationSeconds": 0,
  "tags": ["string"]
}
```

## MCP tools

| Tool | Input | Output |
|---|---|---|
| `search` | `query` (string, required), `kind` ("note"\|"meeting", optional), `limit` (1–50, default 10) | `results[]` of `{id, kind, title, createdAt, snippet}` ranked by relevance. Remote results also carry a stable `url` for citations. |
| `fetch` | `id` (string) | Local returns Markdown and a normalized document. Remote returns `{id, title, text, url, metadata, attachments}` as JSON text and matching structured content. |
| `list_recent` | `kind` (optional), `days` (default 7), `limit` (default 20) | Recent documents, newest first, without transcripts. Remote previews contain up to 300 characters. |
| `get_meeting` | `id`, `includeTranscript` (default false) | Meeting title, date, duration, summary, action items, notes, optionally transcript. |
| `list_action_items` | `days` (default 14) | Action items from meeting summaries with meeting id/title/date. |
| `list_meetings` | optional `query`, `days`, `limit` | Local meeting dates, duration, status and available sections. |
| `get_transcript` | `id`, optional `from`, `to`, `query`, `context`, `cursor` | Local timestamped passages and a continuation cursor. |
| `list_decisions` | optional `query`, `days`, `limit` | Local accepts an optional `meetingId`. Remote returns decision bullets in the first 32,000 characters of up to 100 matching meeting summaries. Up to ten decisions per meeting. |
| `recall_meetings` | `query`, `days` (90), `limit` (5) | Remote only. Dated summary excerpts and up to five action items per meeting. No local memory index or vault is uploaded. |
| `get_attachment` | `documentId`, `id` | One screenshot or recording (remote server only, see Attachments). |

Every tool is read-only (`annotations.readOnlyHint: true`). Server name `openscribe` (remote server version `0.3.0`). The remote `get_meeting` tool returns up to 60,000 UTF-16 code units of transcript per request. With `includeTranscript: true`, pass the returned `nextTranscriptOffset` as `transcriptOffset` on the next request until it is null. Treat offsets as opaque. On the local server use `get_transcript` with its returned cursor.

## Attachments (remote server)

Screenshots and meeting recordings uploaded by the app are stored in R2 and belong to a document. File permission is off for pre-0.3 grants and unchecked in new consent forms. Without permission, attachment lists are empty and `get_attachment` refuses access. Only `get_attachment` generates a file link.

```json
{
  "id": "attachment id (stable, from the app; no '/')",
  "kind": "screenshot",
  "contentType": "image/png",
  "bytes": 123456,
  "createdAt": "ISO-8601",
  "durationSeconds": 0,
  "caption": "string (≤ 500 chars)",
  "url": "https://<host>/media/<token>"
}
```

- `fetch` and `get_meeting` structured content include `attachments: [Attachment]`, and their markdown gets an `## Attachments` section with one line per attachment.
- Only the single-file result includes `url`, a signed link that expires after **one hour** and needs no auth header. `GET /media/<token>` streams the bytes with `Content-Type`, `Accept-Ranges: bytes`, `Range` → `206` (single range; `416` if unsatisfiable), `Content-Disposition: inline`, `Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff`. Bad or expired tokens get `403`; a token for an attachment that has since been deleted gets `404`.
- `get_attachment {documentId, id}`: PNG or JPEG screenshots up to 5 MB come back as `[{type:"image", data:<base64>, mimeType}, {type:"text", text:<metadata>}]`. Larger images, HEIC images and all recordings come back as `[{type:"text", text:<metadata + signed URL>}, {type:"resource_link", uri:<signed URL>, name:<filename>, title, description?:<caption>, mimeType, size}]`. Structured content is `{documentId, documentTitle, attachment}`.

## Sync API (apps ↔ Worker)

How apps sign in and keep one library in step on every device is in [SYNC.md](SYNC.md).

All endpoints under `/api/v1`, JSON, `Authorization: Bearer <app token>` except login.

- `GET /app/login?redirect_uri=openscribe://auth&state=<random>` – browser flow for older Macs. New clients add a PKCE challenge and trade a one-time code at `POST /app/token` (SYNC.md). Google sign-in, then redirects to `openscribe://auth?token=<app token>&state=<state>`. Only the `openscribe://auth` redirect is allowed. The token is opaque, stored hashed (SHA-256) server-side, revocable.
- `GET /api/v1/me` → `{ id, email, name, documentCount, lastSyncAt, attachmentCount, attachmentBytes }`
- `POST /api/v1/documents/batch` body `{ documents: [Document] }` (≤ 200 per call, ≤ 5 MB) → `{ accepted, skipped }`. Upsert by `(user, id)`; a document is replaced only when its `updatedAt` is newer. `deleted: true` tombstones it (removed from search and MCP results).
- `GET /api/v1/documents?since=<rev>&limit=<1–200>` – everything that changed after a revision, deletions included (SYNC.md). Uploads may carry `baseRev`, and the batch reply lists a status per document in `results`.
- `DELETE /api/v1/documents/:id` – tombstones the document. Tombstoning (here or with `deleted: true` in a batch) also deletes the document's attachments.
- `PUT /api/v1/attachments/:documentId/:attachmentId` – upload or replace one attachment. Body: the raw bytes (≤ 95 MB). Headers:
  - `Content-Type` (required): `image/jpeg`, `image/png`, `image/heic` for screenshots; `audio/mp4`, `audio/m4a`, `audio/aac`, `audio/mpeg` for recordings. Other types → `415`.
  - `Content-Length` (required, exact) → `411 {error:"length_required"}` if missing.
  - `X-OpenScribe-Media-Opt-In: 1` is required after explicit user selection. Older uploads receive `403 media_opt_in_required`.
  - `X-OpenScribe-Kind: screenshot|recording` (required). Must match the type family (`image/*` vs `audio/*`) → else `400 {error:"invalid_kind"}`.
  - `X-OpenScribe-Sha256` (required): hex SHA-256 of the body → else `400 {error:"invalid_sha256"}`. R2 verifies it; a mismatch → `400 {error:"checksum_mismatch"}` and nothing is stored.
  - Optional: `X-OpenScribe-Created-At` (ISO-8601, default now), `X-OpenScribe-Duration` (seconds, default 0), `X-OpenScribe-Caption` (percent-encoded UTF-8, truncated to 500 characters). Invalid values → `400 {error:"invalid_request"}`.

  The document must exist for this user and not be deleted → else `404 {error:"document_not_found"}`. Body over 95 MB → `413 {error:"too_large"}`; over the 5 GB per-account quota (excluding the attachment being replaced) → `413 {error:"quota_exceeded"}`. Created → `201 {id, documentId, kind, bytes, sha256}`. If the stored attachment already has the same SHA-256 the body is not read, only the metadata headers that were sent are updated, and the response is `200` with the same shape.
- `GET /api/v1/attachments` → `{ attachments: [{id, documentId, kind, contentType, bytes, sha256, createdAt}] }` – lets the app diff what's uploaded.
- `DELETE /api/v1/attachments/:documentId/:attachmentId` → `204`, idempotent.
- `POST /api/v1/logout` – revokes the app token.
- `DELETE /api/v1/account` – deletes the user's documents, attachments (R2 objects and rows), tokens and OAuth grants.

## Privacy

Sync is off by default and per-user opt-in from the app. The remote MCP only returns the signed-in user's documents. The local MCP is read-only and offline. Citations point to `/documents/<base64url-id>` and require a fresh Google sign-in. They contain no access token. The callback reads only a non-deleted document from the authenticated account. A separate sample route serves the synthetic review account.

## Remote server implementation

See [`cloud/README.md`](../cloud/README.md) for the Worker (deploy steps, the Google redirect URI `https://<host>/callback`, secrets, and connector setup). `POST /api/v1/documents/batch` also returns `errors[]` (`{index, id?, error}`) for entries that failed validation. They are counted in `skipped`, and the rest of the batch is still applied.
