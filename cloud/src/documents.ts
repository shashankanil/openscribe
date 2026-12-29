import { z } from "zod";

/** Normalized document, exactly as in docs/CONTEXT-API.md. */
export interface OpenScribeDocument {
  id: string;
  kind: "note" | "meeting";
  title: string;
  createdAt: string;
  updatedAt: string;
  deleted: boolean;
  body: string;
  summary: string | null;
  transcript: string | null;
  actionItems: string[];
  durationSeconds: number;
  tags: string[];
}

export const MAX_DOCUMENTS_PER_BATCH = 200;
export const MAX_BATCH_BYTES = 5 * 1024 * 1024;
/** D1 rows are capped at 2 MB; keep a margin for the other columns. */
export const MAX_DOCUMENT_BYTES = 1_900_000;

const isoDate = z
  .string()
  .max(64)
  .refine((v) => !Number.isNaN(Date.parse(v)), "must be an ISO-8601 date");

export const documentSchema = z.object({
  id: z.string().min(1).max(200),
  kind: z.enum(["note", "meeting"]),
  title: z.string().max(2_000).default(""),
  createdAt: isoDate,
  updatedAt: isoDate,
  deleted: z.boolean().default(false),
  body: z.string().nullish().transform((v) => v ?? ""),
  summary: z.string().nullish().transform((v) => v ?? null),
  transcript: z.string().nullish().transform((v) => v ?? null),
  actionItems: z.array(z.string().max(10_000)).max(1_000).nullish().transform((v) => v ?? []),
  durationSeconds: z.number().finite().min(0).nullish().transform((v) => v ?? 0),
  tags: z.array(z.string().max(200)).max(200).nullish().transform((v) => v ?? []),
  /** The `rev` this device last saw, or 0 for a new document. See docs/SYNC.md. */
  baseRev: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER).nullish().transform((v) => v ?? null),
});

export interface DocumentRow {
  id: string;
  kind: "note" | "meeting";
  title: string;
  created_at: number;
  updated_at: number;
  deleted: number;
  body: string;
  summary: string | null;
  transcript: string | null;
  action_items: string;
  duration_seconds: number;
  tags: string;
}

export const DOCUMENT_COLUMNS =
  "id, kind, title, created_at, updated_at, deleted, body, summary, transcript, action_items, duration_seconds, tags";

function parseStringArray(json: string): string[] {
  try {
    const value: unknown = JSON.parse(json);
    return Array.isArray(value) ? value.filter((v): v is string => typeof v === "string") : [];
  } catch {
    return [];
  }
}

export function rowToDocument(row: DocumentRow): OpenScribeDocument {
  return {
    id: row.id,
    kind: row.kind,
    title: row.title,
    createdAt: new Date(row.created_at).toISOString(),
    updatedAt: new Date(row.updated_at).toISOString(),
    deleted: row.deleted !== 0,
    body: row.body,
    summary: row.summary,
    transcript: row.transcript,
    actionItems: parseStringArray(row.action_items),
    durationSeconds: row.duration_seconds,
    tags: parseStringArray(row.tags),
  };
}

export type WriteStatus = "accepted" | "conflict" | "stale" | "invalid";

export interface BatchResult {
  accepted: number;
  skipped: number;
  errors: { index: number; id?: string; error: string }[];
  /** One entry per submitted document, in order. `rev` is the server's current revision, when it has one. */
  results: { index: number; id?: string; status: WriteStatus; rev?: number }[];
}

/** The account's next revision. D1 runs writes one at a time, so this can't hand out the same number twice. */
const NEXT_REV = "(SELECT COALESCE(MAX(rev), 0) + 1 FROM documents WHERE user_id = ?1)";

/**
 * ?15 is the client's `baseRev`, or NULL from clients that only upload. With one, the write needs the row to be
 * exactly at that revision (0 = no row yet) and clocks don't matter; `updated_at` still moves forward, so clients
 * without `baseRev` compare against something sensible. Those clients can't know what another device changed, so
 * they may not replace a document that a two-way device has written.
 */
const UPSERT_SQL = `
INSERT INTO documents (user_id, id, kind, title, created_at, updated_at, deleted, body, summary,
                       transcript, action_items, duration_seconds, tags, synced_at, rev, two_way)
SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ${NEXT_REV}, ?15 IS NOT NULL
WHERE ?15 IS NULL OR ?15 = 0 OR EXISTS (SELECT 1 FROM documents WHERE user_id = ?1 AND id = ?2)
ON CONFLICT (user_id, id) DO UPDATE SET
  kind = excluded.kind,
  title = excluded.title,
  created_at = excluded.created_at,
  updated_at = CASE WHEN ?15 IS NULL THEN excluded.updated_at ELSE MAX(excluded.updated_at, documents.updated_at + 1) END,
  deleted = excluded.deleted,
  body = excluded.body,
  summary = excluded.summary,
  transcript = excluded.transcript,
  action_items = excluded.action_items,
  duration_seconds = excluded.duration_seconds,
  tags = excluded.tags,
  synced_at = excluded.synced_at,
  rev = excluded.rev,
  two_way = excluded.two_way
WHERE (?15 IS NULL AND documents.two_way = 0 AND excluded.updated_at > documents.updated_at)
   OR (?15 = documents.rev AND documents.rev > 0)
RETURNING rev`;

/**
 * Upsert documents for one user. With `baseRev`, a stored document is replaced only if it is still at that
 * revision; without, only when the incoming `updatedAt` is strictly newer. `deleted: true` stores a content-free tombstone.
 * Invalid entries are skipped and reported in `errors`; they never fail the batch.
 */
export async function upsertDocuments(
  db: D1Database,
  userId: string,
  input: unknown[],
  now = Date.now(),
): Promise<BatchResult> {
  const result: BatchResult = { accepted: 0, skipped: 0, errors: [], results: [] };
  const writes: { index: number; id: string; hasBase: boolean }[] = [];
  const statements: D1PreparedStatement[] = [];
  const stmt = db.prepare(UPSERT_SQL);
  const current = db.prepare("SELECT rev, two_way FROM documents WHERE user_id = ?1 AND id = ?2");

  input.forEach((raw, index) => {
    const parsed = documentSchema.safeParse(raw);
    const rawId = typeof (raw as { id?: unknown })?.id === "string" ? (raw as { id: string }).id : undefined;
    if (!parsed.success) {
      result.skipped++;
      result.errors.push({ index, id: rawId, error: parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") });
      result.results[index] = { index, id: rawId, status: "invalid" };
      return;
    }
    const d = parsed.data;
    const tomb = d.deleted;
    const values = [
      userId,
      d.id,
      d.kind,
      tomb ? "" : d.title,
      Date.parse(d.createdAt),
      Math.min(Date.parse(d.updatedAt), now), // A fast clock must not outrank later edits.
      tomb ? 1 : 0,
      tomb ? "" : d.body,
      tomb ? null : d.summary,
      tomb ? null : d.transcript,
      JSON.stringify(tomb ? [] : d.actionItems),
      tomb ? 0 : d.durationSeconds,
      JSON.stringify(tomb ? [] : d.tags),
      now,
      d.baseRev,
    ] as const;
    const size = values.reduce<number>((n, v) => n + (typeof v === "string" ? v.length * 3 : 8), 0);
    if (size > MAX_DOCUMENT_BYTES) {
      result.skipped++;
      result.errors.push({ index, id: d.id, error: "document too large" });
      result.results[index] = { index, id: d.id, status: "invalid" };
      return;
    }
    // Reading the revision in the same transaction pairs it with this write, even if the batch repeats an id.
    statements.push(stmt.bind(...values), current.bind(userId, d.id));
    writes.push({ index, id: d.id, hasBase: d.baseRev !== null });
  });

  if (statements.length > 0) {
    const replies = await db.batch<{ rev: number; two_way: number }>(statements);
    writes.forEach(({ index, id, hasBase }, i) => {
      // RETURNING gives a row only for a real write. `meta.changes` can repeat an earlier statement's count.
      const accepted = replies[i * 2]!.results.length > 0;
      if (accepted) result.accepted++;
      else result.skipped++;
      const row = replies[i * 2 + 1]!.results[0];
      const conflict = hasBase || row?.two_way === 1;
      result.results[index] = { index, id, status: accepted ? "accepted" : conflict ? "conflict" : "stale", rev: row?.rev ?? 0 };
      // Older Macs only look at `errors`; without an entry they'd believe this upload was saved.
      if (!accepted && !hasBase && conflict) result.errors.push({ index, id, error: "changed on another device; update OpenScribe to sync it" });
    });
  }
  await db.prepare("UPDATE users SET last_sync_at = ?1 WHERE id = ?2").bind(now, userId).run();
  return result;
}

/** Tombstone a single document. Creates the tombstone if the id is unknown, so stale uploads can't resurrect it. */
export async function deleteDocument(db: D1Database, userId: string, id: string, now = Date.now()): Promise<void> {
  await db
    .prepare(
      `INSERT INTO documents (user_id, id, kind, title, created_at, updated_at, deleted, body, summary,
                              transcript, action_items, duration_seconds, tags, synced_at, rev)
       VALUES (?1, ?2, 'note', '', ?3, ?3, 1, '', NULL, NULL, '[]', 0, '[]', ?3, ${NEXT_REV})
       ON CONFLICT (user_id, id) DO UPDATE SET
         title = '', deleted = 1, body = '', summary = NULL, transcript = NULL,
         action_items = '[]', duration_seconds = 0, tags = '[]',
         updated_at = MAX(documents.updated_at, excluded.updated_at), synced_at = excluded.synced_at, rev = excluded.rev`,
    )
    .bind(userId, id, now)
    .run();
}

export const DEFAULT_CHANGES = 100;
export const MAX_CHANGES = 200;
/** Stored text per page, in characters. One document always fits, however large. */
const MAX_CHANGES_CHARS = 4_000_000;

export interface ChangesPage {
  /** Changes when the cloud library was deleted and started over, because revisions start over too. */
  library: string;
  documents: (OpenScribeDocument & { rev: number })[];
  cursor: number;
  hasMore: boolean;
}

/** Everything written after revision `since`, oldest first, deletions included. */
export async function changesSince(db: D1Database, userId: string, since: number, limit: number): Promise<ChangesPage> {
  const user = await db.prepare("SELECT created_at FROM users WHERE id = ?1").bind(userId).first<{ created_at: number }>();
  const library = String(user?.created_at ?? 0);
  // Sizes first, so one page never pulls hundreds of long transcripts into memory.
  const { results: sizes } = await db
    .prepare(
      `SELECT rev, length(title) + length(body) + COALESCE(length(summary), 0) + COALESCE(length(transcript), 0)
              + length(action_items) + length(tags) AS size
       FROM documents WHERE user_id = ?1 AND rev > ?2 ORDER BY rev LIMIT ?3`,
    )
    .bind(userId, since, limit + 1)
    .all<{ rev: number; size: number }>();
  let count = 0;
  let total = 0;
  for (const { size } of sizes.slice(0, limit)) {
    if (count > 0 && total + size > MAX_CHANGES_CHARS) break;
    total += size;
    count++;
  }
  if (count === 0) return { library, documents: [], cursor: since, hasMore: false };
  const last = sizes[count - 1]!.rev;
  // A document rewritten between the two reads moves past `last` and comes on a later page.
  const { results: rows } = await db
    .prepare(`SELECT ${DOCUMENT_COLUMNS}, rev FROM documents WHERE user_id = ?1 AND rev > ?2 AND rev <= ?3 ORDER BY rev`)
    .bind(userId, since, last)
    .all<DocumentRow & { rev: number }>();
  return { library, documents: rows.map((row) => ({ ...rowToDocument(row), rev: row.rev })), cursor: last, hasMore: sizes.length > count };
}
