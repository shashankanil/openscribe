import { randomToken } from "./crypto";
import { viewer } from "./share-viewer";

const lifetime = 7 * 86400_000;
export const maxShareBytes = 1_500_000;
/** Encrypted audio is a CryptoKit combined box: a 12-byte nonce, the ciphertext and a 16-byte tag. */
export const minShareAudioBytes = 29;
export const maxShareAudioBytes = 95 * 1024 * 1024;
export const meetingId = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const slugPattern = /^[A-Za-z0-9_-]{43}$/;
const audioPrefix = "shares/";
export const shareAudioKey = (slug: string) => audioPrefix + slug;

type ShareEnv = Pick<Env, "DB" | "MEDIA">;

const privacyHeaders = {
  "Cache-Control": "private, no-store", "Referrer-Policy": "no-referrer",
  "X-Robots-Tag": "noindex, nofollow, noarchive", "X-Content-Type-Options": "nosniff",
  "Cross-Origin-Resource-Policy": "same-origin", "X-Frame-Options": "DENY",
};

export async function createShare(env: ShareEnv, user: string, id: string, ciphertext: string) {
  // AES-GCM combined box with a 12-byte nonce, encrypted JSON and a 16-byte tag.
  if (ciphertext.length < 40 || ciphertext.length > maxShareBytes || ciphertext.length % 4 !== 0 ||
      !/^[A-Za-z0-9+/]+={0,2}$/.test(ciphertext)) return null;
  const meeting = id.toLowerCase();
  const previous = await env.DB.prepare("SELECT slug FROM meeting_shares WHERE user_id=?1 AND meeting_id=?2")
    .bind(user, meeting).first<{ slug: string }>();
  const slug = randomToken();
  const expires = Date.now() + lifetime;
  // Rotate the URL atomically and cap active shares per account.
  const result = await env.DB.prepare(`
    INSERT INTO meeting_shares (user_id, meeting_id, slug, ciphertext, expires_at)
    SELECT ?1, ?2, ?3, ?4, ?5 WHERE
      (SELECT COUNT(*) FROM meeting_shares WHERE user_id=?1 AND meeting_id<>?2 AND expires_at>?6) < 50
    ON CONFLICT(user_id, meeting_id) DO UPDATE SET
      slug=excluded.slug, ciphertext=excluded.ciphertext, expires_at=excluded.expires_at
  `).bind(user, meeting, slug, ciphertext, expires, Date.now()).run();
  if (!result.meta.changes) return null;
  // The replaced link's audio belongs to the old key; the app uploads audio for the new link. The new
  // link is live either way: if this delete fails, the hourly cleanup removes the orphaned audio.
  if (previous) await env.MEDIA.delete(shareAudioKey(previous.slug)).catch(() => {});
  return { slug, expires };
}

export async function revokeShare(env: ShareEnv, user: string, id: string): Promise<void> {
  const { results } = await env.DB.prepare("DELETE FROM meeting_shares WHERE user_id=?1 AND meeting_id=?2 RETURNING slug")
    .bind(user, id.toLowerCase()).all<{ slug: string }>();
  // The link is already gone; audio left by a failed delete is removed by the hourly cleanup.
  await deleteShareAudio(env.MEDIA, results.map((r) => r.slug)).catch(() => {});
}

/** The slug of the account's unexpired link for a meeting, if any. */
export async function activeShareSlug(db: D1Database, user: string, id: string): Promise<string | null> {
  const row = await db.prepare("SELECT slug FROM meeting_shares WHERE user_id=?1 AND meeting_id=?2 AND expires_at>?3")
    .bind(user, id.toLowerCase(), Date.now()).first<{ slug: string }>();
  return row?.slug ?? null;
}

/**
 * Store an encrypted audio box for a link. With a declared length the body streams straight to R2
 * (FixedLengthStream fails the put if it is short or long). Without one, it is read up to the limit.
 * Returns the stored size, or "too_large" / "too_small".
 */
export async function putShareAudio(bucket: R2Bucket, slug: string, body: ReadableStream<Uint8Array>,
                                    declared: number | null): Promise<number | "too_large" | "too_small"> {
  const options = { httpMetadata: { contentType: "application/octet-stream" } };
  if (declared !== null) {
    await bucket.put(shareAudioKey(slug), body.pipeThrough(new FixedLengthStream(declared)), options);
    return declared;
  }
  const chunks = await readChunksLimited(body, maxShareAudioBytes);
  if (!chunks) return "too_large";
  const size = chunks.reduce((n, c) => n + c.byteLength, 0);
  if (size < minShareAudioBytes) return "too_small";
  // Feed the buffered chunks through a known-length stream so R2 accepts it without a second copy.
  const { readable, writable } = new FixedLengthStream(size);
  const writer = writable.getWriter();
  const write = (async () => {
    while (chunks.length) await writer.write(chunks.shift()!);
    await writer.close();
  })();
  await Promise.all([bucket.put(shareAudioKey(slug), readable, options), write]);
  return size;
}

/** Read a stream into chunks, or null (and cancel it) once it passes `limit` bytes. */
export async function readChunksLimited(body: ReadableStream<Uint8Array>, limit: number): Promise<Uint8Array[] | null> {
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return chunks;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
}

async function deleteShareAudio(bucket: R2Bucket, slugs: string[]): Promise<void> {
  for (let i = 0; i < slugs.length; i += 1000) await bucket.delete(slugs.slice(i, i + 1000).map(shareAudioKey));
}

/** Account deletion: remove the audio of every link the account has. Rows are deleted by the caller. */
export async function purgeUserShareAudio(env: ShareEnv, user: string): Promise<void> {
  const { results } = await env.DB.prepare("SELECT slug FROM meeting_shares WHERE user_id=?1").bind(user).all<{ slug: string }>();
  await deleteShareAudio(env.MEDIA, results.map((r) => r.slug));
}

/**
 * Hourly cron: delete the audio of expired links, then their rows, then any audio whose link is
 * gone (an upload that raced a rotation or a delete that failed).
 */
export async function cleanUpShares(env: ShareEnv, now = Date.now()): Promise<void> {
  const expired = await env.DB.prepare("SELECT slug FROM meeting_shares WHERE expires_at <= ?1").bind(now).all<{ slug: string }>();
  await deleteShareAudio(env.MEDIA, expired.results.map((r) => r.slug));
  await env.DB.prepare("DELETE FROM meeting_shares WHERE expires_at <= ?1").bind(now).run();
  let cursor: string | undefined;
  do {
    const page = await env.MEDIA.list({ prefix: audioPrefix, limit: 1000, ...(cursor ? { cursor } : {}) });
    const slugs = page.objects.map((o) => o.key.slice(audioPrefix.length));
    if (slugs.length) {
      const orphans = await env.DB.prepare(
        "SELECT value AS slug FROM json_each(?1) WHERE value NOT IN (SELECT slug FROM meeting_shares)",
      ).bind(JSON.stringify(slugs)).all<{ slug: string }>();
      await deleteShareAudio(env.MEDIA, orphans.results.map((r) => r.slug));
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
}

async function liveShare(db: D1Database, slug: string) {
  return slugPattern.test(slug)
    ? db.prepare("SELECT ciphertext, expires_at FROM meeting_shares WHERE slug=?1 AND expires_at>?2")
        .bind(slug, Date.now()).first<{ ciphertext: string; expires_at: number }>()
    : null;
}

export async function serveShare(db: D1Database, slug: string): Promise<Response> {
  const row = await liveShare(db, slug);
  if (!row) return new Response("This meeting link has expired or been revoked.", { status: 404, headers: privacyHeaders });
  const nonce = randomToken();
  return new Response(viewer(row.ciphertext, row.expires_at, nonce), { headers: {
    ...privacyHeaders, "Content-Type": "text/html; charset=utf-8",
    "Content-Security-Policy": `default-src 'none'; style-src 'nonce-${nonce}'; script-src 'nonce-${nonce}'; connect-src 'self'; media-src blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`,
  }});
}

/** The encrypted audio box, still sealed with the key in the link fragment. */
export async function serveShareAudio(env: ShareEnv, slug: string): Promise<Response> {
  const object = await liveShare(env.DB, slug) && await env.MEDIA.get(shareAudioKey(slug));
  if (!object) return new Response("This meeting audio has expired or been removed.", { status: 404, headers: privacyHeaders });
  return new Response(object.body, { headers: {
    ...privacyHeaders, "Content-Type": "application/octet-stream", "Content-Length": String(object.size),
  }});
}
