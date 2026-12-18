/**
 * MCP tool logic as pure functions over (db, userId, args). The MCP server in mcp.ts only
 * adapts these to the protocol, so they can be tested against a seeded D1 without OAuth.
 * Every query is scoped by user_id and excludes tombstones. Tools that expose attachments also
 * take a per-user `MediaAccess` (R2 bucket + signed URL builder).
 */
import { attachmentFilename, getAttachmentRow, listAttachmentRows, type AttachmentKind, type AttachmentRow } from "./attachments";
import { base64 } from "./crypto";
import { DOCUMENT_COLUMNS, rowToDocument, type DocumentRow, type OpenScribeDocument } from "./documents";
import type { MediaAccess } from "./media";

export const TRANSCRIPT_CHAR_LIMIT = 60_000;
const DAY_MS = 86_400_000;

export type Kind = "note" | "meeting";

export class ToolError extends Error {}

/** The MCP content blocks these tools produce (a subset of the SDK's ContentBlock). */
export type ContentItem =
  | { type: "text"; text: string }
  | { type: "image"; data: string; mimeType: string }
  | { type: "resource_link"; uri: string; name: string; title?: string; description?: string; mimeType: string; size: number };

export interface ToolResult<T> {
  /** Text content for the model. */
  text: string;
  /** Structured content (MCP `structuredContent`). */
  structured: T;
  /** Full content, when it is more than `text` alone. */
  content?: ContentItem[];
}

const clamp = (value: number | undefined, fallback: number, min: number, max: number) =>
  Math.min(max, Math.max(min, Math.trunc(value ?? fallback)));

// ---------------------------------------------------------------------------------------------
// search

export interface SearchArgs {
  query: string;
  kind?: Kind;
  limit?: number;
}

export interface SearchHit {
  id: string;
  kind: Kind;
  title: string;
  createdAt: string;
  snippet: string;
}

/** Turn free text into a safe FTS5 query: quoted prefix terms, joined by AND or OR. */
export function buildFtsQuery(query: string, mode: "and" | "or"): string | null {
  const terms = query.normalize("NFKC").match(/[\p{L}\p{N}]+/gu)?.slice(0, 16) ?? [];
  if (terms.length === 0) return null;
  return terms.map((t) => `"${t}"*`).join(mode === "and" ? " " : " OR ");
}

const SEARCH_SQL = (withKind: boolean) => `
SELECT d.id, d.kind, d.title, d.created_at,
       snippet(documents_fts, -1, '**', '**', ' … ', 24) AS snippet,
       bm25(documents_fts, 10.0, 4.0, 3.0, 1.0, 5.0, 3.0) AS score
FROM documents_fts
JOIN documents d ON d.pk = documents_fts.rowid
WHERE documents_fts MATCH ?1 AND d.user_id = ?2 AND d.deleted = 0 ${withKind ? "AND d.kind = ?4" : ""}
ORDER BY score
LIMIT ?3`;

export async function search(db: D1Database, userId: string, args: SearchArgs): Promise<ToolResult<{ results: SearchHit[] }>> {
  const limit = clamp(args.limit, 10, 1, 50);
  let rows: { id: string; kind: Kind; title: string; created_at: number; snippet: string }[] = [];
  // Precise first (all terms), then broaden (any term) if nothing matched.
  for (const mode of ["and", "or"] as const) {
    const fts = buildFtsQuery(args.query, mode);
    if (!fts) break;
    const params: unknown[] = [fts, userId, limit];
    if (args.kind) params.push(args.kind);
    const res = await db.prepare(SEARCH_SQL(Boolean(args.kind))).bind(...params).all<(typeof rows)[number]>();
    rows = res.results;
    if (rows.length > 0) break;
  }
  const results = rows.map((r) => ({
    id: r.id,
    kind: r.kind,
    title: r.title,
    createdAt: new Date(r.created_at).toISOString(),
    snippet: r.snippet ?? "",
  }));
  return { text: JSON.stringify({ results }), structured: { results } };
}

// ---------------------------------------------------------------------------------------------
// shared helpers

export async function getDocument(db: D1Database, userId: string, id: string): Promise<OpenScribeDocument | null> {
  const row = await db
    .prepare(`SELECT ${DOCUMENT_COLUMNS} FROM documents WHERE user_id = ?1 AND id = ?2 AND deleted = 0`)
    .bind(userId, id)
    .first<DocumentRow>();
  return row ? rowToDocument(row) : null;
}

export function truncateTranscript(transcript: string | null): string | null {
  if (transcript === null || transcript.length <= TRANSCRIPT_CHAR_LIMIT) return transcript;
  return (
    transcript.slice(0, TRANSCRIPT_CHAR_LIMIT) +
    `\n\n[Transcript truncated at ${TRANSCRIPT_CHAR_LIMIT.toLocaleString("en-US")} of ${transcript.length.toLocaleString("en-US")} characters. ` +
    `Call get_meeting with includeTranscript: true to read the transcript in pages.]`
  );
}

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

function formatDuration(seconds: number): string {
  const total = Math.round(seconds);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  if (h > 0) return `${h}h ${m}m`;
  if (m > 0) return `${m}m ${s}s`;
  return `${s}s`;
}

// ---------------------------------------------------------------------------------------------
// attachments

export interface AttachmentInfo {
  id: string;
  kind: AttachmentKind;
  contentType: string;
  bytes: number;
  createdAt: string;
  durationSeconds: number;
  caption: string;
}

function toAttachmentInfo(row: AttachmentRow): AttachmentInfo {
  return {
    id: row.id,
    kind: row.kind,
    contentType: row.content_type,
    bytes: row.bytes,
    createdAt: new Date(row.created_at).toISOString(),
    durationSeconds: row.duration_seconds,
    caption: row.caption,
  };
}

async function documentAttachments(db: D1Database, userId: string, documentId: string, media?: MediaAccess): Promise<AttachmentInfo[]> {
  return media ? (await listAttachmentRows(db, userId, documentId)).map(toAttachmentInfo) : [];
}

function describeAttachment(a: AttachmentInfo): string {
  const parts = [a.contentType, formatBytes(a.bytes)];
  if (a.kind === "recording" && a.durationSeconds > 0) parts.push(formatDuration(a.durationSeconds));
  parts.push(a.createdAt);
  return `${a.kind} \`${a.id}\` (${parts.join(", ")})${a.caption ? ` "${a.caption}"` : ""}`;
}

function attachmentsMarkdown(documentId: string, attachments: AttachmentInfo[]): string[] {
  if (attachments.length === 0) return [];
  return [
    "## Attachments",
    "",
    ...attachments.map((a) => `- ${describeAttachment(a)}`),
    "",
    `Call get_attachment with documentId "${documentId}" and an attachment id to view it when requested.`,
    "",
  ];
}

/** Render a document as markdown for the model. */
export function documentToMarkdown(
  doc: OpenScribeDocument,
  opts: { includeTranscript?: boolean; attachments?: AttachmentInfo[] } = {},
): string {
  const lines: string[] = [`# ${doc.title || "Untitled"}`, ""];
  const meta = [`Kind: ${doc.kind}`, `Created: ${doc.createdAt}`, `Updated: ${doc.updatedAt}`, `ID: ${doc.id}`];
  if (doc.kind === "meeting" && doc.durationSeconds > 0) meta.push(`Duration: ${formatDuration(doc.durationSeconds)}`);
  if (doc.tags.length) meta.push(`Tags: ${doc.tags.join(", ")}`);
  lines.push(meta.join(" · "), "");
  if (doc.summary) lines.push("## Summary", "", doc.summary, "");
  if (doc.actionItems.length) lines.push("## Action items", "", ...doc.actionItems.map((a) => `- [ ] ${a}`), "");
  if (doc.body) lines.push(doc.kind === "meeting" ? "## Notes" : "## Note", "", doc.body, "");
  lines.push(...attachmentsMarkdown(doc.id, opts.attachments ?? []));
  if (opts.includeTranscript !== false && doc.transcript) lines.push("## Transcript", "", truncateTranscript(doc.transcript)!, "");
  return lines.join("\n").trimEnd() + "\n";
}

// ---------------------------------------------------------------------------------------------
// fetch

export type FetchedDocument = OpenScribeDocument & { attachments: AttachmentInfo[] };

export async function fetchDocument(
  db: D1Database,
  userId: string,
  args: { id: string },
  media?: MediaAccess,
): Promise<ToolResult<FetchedDocument>> {
  const doc = await getDocument(db, userId, args.id);
  if (!doc) throw new ToolError(`No document with id "${args.id}".`);
  const attachments = await documentAttachments(db, userId, doc.id, media);
  const structured = { ...doc, transcript: truncateTranscript(doc.transcript), attachments,
    actionItems: doc.kind === "meeting" ? meetingActions(doc.actionItems, doc.summary) : doc.actionItems };
  return { text: documentToMarkdown(doc, { attachments }), structured };
}

// ---------------------------------------------------------------------------------------------
// list_recent

export interface ListRecentArgs {
  kind?: Kind;
  days?: number;
  limit?: number;
}

type DocumentPreview = Pick<OpenScribeDocument, "id" | "kind" | "title" | "updatedAt" | "createdAt"> & { preview: string };

export async function listRecent(
  db: D1Database,
  userId: string,
  args: ListRecentArgs,
  now = Date.now(),
): Promise<ToolResult<{ documents: DocumentPreview[] }>> {
  const days = clamp(args.days, 7, 1, 3650);
  const limit = clamp(args.limit, 20, 1, 100);
  const params: unknown[] = [userId, now - days * DAY_MS, limit];
  if (args.kind) params.push(args.kind);
  const res = await db
    .prepare(
      `SELECT id, kind, title, created_at, updated_at, substr(coalesce(nullif(summary, ''), body), 1, 300) AS preview
       FROM documents WHERE user_id = ?1 AND deleted = 0 AND updated_at >= ?2 ${args.kind ? "AND kind = ?4" : ""}
       ORDER BY updated_at DESC LIMIT ?3`,
    )
    .bind(...params)
    .all<Pick<DocumentRow, "id" | "kind" | "title" | "created_at" | "updated_at"> & { preview: string }>();
  const documents = res.results.map(row => ({
    id: row.id, kind: row.kind, title: row.title, preview: row.preview,
    createdAt: new Date(row.created_at).toISOString(), updatedAt: new Date(row.updated_at).toISOString(),
  }));
  const text = documents.length
    ? documents.map(d => `${d.updatedAt.slice(0, 10)} · ${d.title || "Untitled"} (${d.id})\n${d.preview}`).join("\n\n")
    : `No ${args.kind ? `${args.kind}s` : "documents"} updated in the last ${days} days.`;
  return { text, structured: { documents } };
}

// ---------------------------------------------------------------------------------------------
// get_meeting

export interface MeetingResult {
  id: string;
  title: string;
  createdAt: string;
  updatedAt: string;
  durationSeconds: number;
  summary: string | null;
  actionItems: string[];
  notes: string;
  tags: string[];
  attachments: AttachmentInfo[];
  transcript?: string | null;
  nextTranscriptOffset?: number | null;
}

export async function getMeeting(
  db: D1Database,
  userId: string,
  args: { id: string; includeTranscript?: boolean; transcriptOffset?: number },
  media?: MediaAccess,
): Promise<ToolResult<MeetingResult>> {
  const doc = await getDocument(db, userId, args.id);
  if (!doc || doc.kind !== "meeting") throw new ToolError(`No meeting with id "${args.id}".`);
  const include = args.includeTranscript === true;
  const offset = args.transcriptOffset ?? 0;
  const full = doc.transcript ?? "";
  if (!Number.isSafeInteger(offset) || offset < 0 || offset > full.length || (!include && offset) ||
      (offset && /[\uDC00-\uDFFF]/.test(full.charAt(offset)))) throw new ToolError("Invalid transcriptOffset. Use the returned nextTranscriptOffset with includeTranscript: true.");
  // Offsets are opaque to callers. Do not split a UTF-16 surrogate pair between pages.
  let end = Math.min(full.length, offset + TRANSCRIPT_CHAR_LIMIT);
  if (/[\uDC00-\uDFFF]/.test(full.charAt(end))) end--;
  const transcript = doc.transcript === null ? null : full.slice(offset, end);
  const nextTranscriptOffset = end < full.length ? end : null;
  const attachments = await documentAttachments(db, userId, doc.id, media);
  const structured: MeetingResult = {
    id: doc.id,
    title: doc.title,
    createdAt: doc.createdAt,
    updatedAt: doc.updatedAt,
    durationSeconds: doc.durationSeconds,
    summary: doc.summary,
    actionItems: meetingActions(doc.actionItems, doc.summary),
    notes: doc.body,
    tags: doc.tags,
    attachments,
    ...(include ? { transcript, nextTranscriptOffset } : {}),
  };
  let text = documentToMarkdown({ ...doc, transcript }, { includeTranscript: include, attachments });
  if (include && nextTranscriptOffset !== null) {
    text += "\n[Continue with get_meeting, includeTranscript: true, transcriptOffset: " + nextTranscriptOffset + "]\n";
  }
  return { text, structured };
}

// ---------------------------------------------------------------------------------------------
// list_action_items

// The Mac syncs Claude Code's editable document as Markdown. Its action_items
// column can be empty even when that document contains a full task list.
function meetingActions(stored: string[], summary: string | null): string[] {
  if (stored.length || !summary) return stored;
  const tasks: string[] = [];
  let inSection = false;
  for (const line of summary.split(/\r?\n/)) {
    if (/^#{1,6}\s/.test(line)) {
      inSection = /^#{1,6}\s+action items\s*:?\s*$/i.test(line);
    } else if (inSection) {
      const bullet = line.match(/^\s*[-*+]\s+(.+)$/)?.[1]?.trim();
      if (!bullet || /^\[x\](?:\s|$)/i.test(bullet)) continue;
      const task = bullet.replace(/^\[ \]\s*/, "").trim();
      if (task) tasks.push(task);
    }
    if (tasks.length === 1000) break;
  }
  return tasks;
}

// Start at the heading rather than transferring the entire narrative for each
// meeting. Keep the beginning of the line so an inline mention isn't a heading.
const actionSection = `CASE WHEN d.action_items = '[]' AND instr(lower(d.summary), '# action items') > 0
  THEN substr(d.summary, max(1, instr(lower(d.summary), '# action items') - 6), 32000) END`;

export interface ActionItem {
  text: string;
  meetingId: string;
  meetingTitle: string;
  meetingDate: string;
}

export async function listActionItems(
  db: D1Database,
  userId: string,
  args: { days?: number },
  now = Date.now(),
): Promise<ToolResult<{ actionItems: ActionItem[] }>> {
  const days = clamp(args.days, 14, 1, 3650);
  const res = await db
    .prepare(
      `SELECT d.id, d.title, d.created_at, d.action_items, ${actionSection} AS section FROM documents d
       WHERE d.user_id = ?1 AND d.kind = 'meeting' AND d.deleted = 0 AND d.created_at >= ?2
         AND (d.action_items != '[]' OR instr(lower(d.summary), '# action items') > 0)
       ORDER BY d.created_at DESC LIMIT 500`,
    )
    .bind(userId, now - days * DAY_MS)
    .all<{ id: string; title: string; created_at: number; action_items: string; section: string | null }>();
  const actionItems: ActionItem[] = [];
  for (const row of res.results) {
    for (const text of meetingActions(JSON.parse(row.action_items), row.section)) {
      actionItems.push({ text, meetingId: row.id, meetingTitle: row.title, meetingDate: new Date(row.created_at).toISOString() });
    }
  }
  const text = actionItems.length
    ? actionItems.map((a) => `- [ ] ${a.text} — ${a.meetingTitle || "Untitled meeting"} (${a.meetingDate.slice(0, 10)}, id ${a.meetingId})`).join("\n")
    : `No action items from meetings in the last ${days} days.`;
  return { text, structured: { actionItems } };
}

// ---------------------------------------------------------------------------------------------
// get_attachment

/** Screenshots up to this size are returned inline as MCP image content. */
export const INLINE_IMAGE_LIMIT = 5 * 1024 * 1024;
/** Image types MCP clients (and model APIs) reliably accept inline. HEIC goes out as a link. */
const INLINE_IMAGE_TYPES = new Set(["image/png", "image/jpeg"]);

export async function getAttachment(
  db: D1Database,
  userId: string,
  args: { documentId: string; id: string },
  media: MediaAccess,
): Promise<ToolResult<{ documentId: string; documentTitle: string; attachment: AttachmentInfo & { url: string } }>> {
  const doc = await getDocument(db, userId, args.documentId);
  const row = doc ? await getAttachmentRow(db, userId, args.documentId, args.id) : null;
  if (!doc || !row) throw new ToolError(`No attachment "${args.id}" on document "${args.documentId}".`);
  const attachment = { ...toAttachmentInfo(row), url: await media.url(doc.id, row.id) };
  const structured = { documentId: doc.id, documentTitle: doc.title, attachment };
  const label = `${describeAttachment(attachment)} from ${doc.kind} "${doc.title || "Untitled"}" (${doc.id})`;

  if (row.kind === "screenshot" && INLINE_IMAGE_TYPES.has(row.content_type) && row.bytes <= INLINE_IMAGE_LIMIT) {
    const object = await media.bucket.get(row.r2_key);
    if (!object) throw new ToolError(`Attachment "${args.id}" is missing from storage.`);
    const data = base64(new Uint8Array(await object.arrayBuffer()));
    const text = `${label}\nSigned URL (expires in one hour): ${attachment.url}`;
    return { text, structured, content: [{ type: "image", data, mimeType: row.content_type }, { type: "text", text }] };
  }

  const hint =
    row.kind === "recording"
      ? doc.kind === "meeting"
        ? `The transcript is available from get_meeting with includeTranscript: true.`
        : ""
      : `This image is too large or in a format that isn't returned inline.`;
  const text = [label, `Signed URL (expires in one hour): ${attachment.url}`, hint].filter(Boolean).join("\n");
  return {
    text,
    structured,
    content: [
      { type: "text", text },
      {
        type: "resource_link",
        uri: attachment.url,
        name: attachmentFilename(doc.title, row),
        title: `${doc.title || "Untitled"} ${row.kind}`,
        ...(row.caption ? { description: row.caption } : {}),
        mimeType: row.content_type,
        size: row.bytes,
      },
    ],
  };
}

// Use only material the user already synced. Never upload the private Mac memory
// index or Obsidian vault. Keep the source and date attached to every result.
export async function meetingHistory(
  db: D1Database, userId: string, args: { query?: string; days: number; limit: number },
  decisionsOnly: boolean, now = Date.now(),
) {
  const query = args.query ? buildFtsQuery(args.query, "and") : null;
  if (args.query && !query) throw new ToolError("Enter a topic containing words or numbers.");
  const params: (string | number)[] = [userId, now - args.days * DAY_MS];
  if (query) params.push(query);
  const rows = await db.prepare(`
    SELECT d.id, d.title, d.created_at, substr(d.summary, 1, 32000) AS summary, d.action_items,
           ${decisionsOnly ? "NULL" : actionSection} AS section
    FROM documents d ${query ? "JOIN documents_fts ON documents_fts.rowid = d.pk" : ""}
    WHERE d.user_id = ?1 AND d.kind = 'meeting' AND d.deleted = 0 AND d.created_at >= ?2
    ${query ? "AND documents_fts MATCH ?3" : ""}
    ${decisionsOnly ? "AND lower(d.summary) LIKE '%decision%'" : ""}
    ORDER BY d.created_at DESC, d.id LIMIT 100`).bind(...params)
    .all<Pick<DocumentRow, "id" | "title" | "created_at" | "summary" | "action_items"> & { section: string | null }>();
  const meetings = [];
  for (const row of rows.results) {
    const source = { id: row.id, title: row.title, date: new Date(row.created_at).toISOString() };
    const summary = row.summary ?? "";
    if (decisionsOnly) {
      const decisions: string[] = [];
      let inSection = false;
      for (const line of summary.split(/\r?\n/)) {
        if (/^#{1,6}\s/.test(line)) {
          inSection = /^#{1,6}\s+(?:key\s+)?decisions?(?: made)?\s*:?\s*$/i.test(line);
        } else if (inSection && /^\s*[-*+]\s+\S/.test(line)) {
          decisions.push(line.replace(/^\s*[-*+]\s+/, "").slice(0, 500));
          if (decisions.length === 10) break;
        }
      }
      if (decisions.length) meetings.push({ ...source, decisions });
    } else {
      meetings.push({ ...source, summary: summary.slice(0, 1000),
        actionItems: meetingActions(JSON.parse(row.action_items), row.section).slice(0, 5).map(item => item.slice(0, 300)) });
    }
    if (meetings.length === args.limit) break;
  }
  return { text: JSON.stringify({ meetings }), structured: { meetings } };
}
