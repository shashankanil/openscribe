/**
 * Everything that isn't the OAuth-protected `/mcp` route: the landing page, the OAuth
 * consent + Google sign-in for MCP clients, the desktop app's `/app/login`, and `/api/v1`.
 */
import { AuthorizationError, authorizationErrorRedirect, CimdFetchError, type AuthRequest, type OAuthHelpers } from "@cloudflare/workers-oauth-provider";
import { Hono, type Context } from "hono";
import {
  APP_STATE_PREFIX,
  appRedirect,
  authenticateAppToken,
  beginAppLogin,
  clearAppLoginCookie,
  finishAppLogin,
  issueAppCode,
  issueAppToken,
  redeemAppCode,
  revokeAppToken,
  validateAppLoginParams,
  type AppPrincipal,
} from "./app-auth";
import {
  deleteAttachment,
  getAttachmentRow,
  isValidId,
  listAttachmentRows,
  MAX_ATTACHMENT_BYTES,
  MAX_CAPTION_CHARS,
  MEDIA_TYPES,
  purgePrefix,
  purgeTombstonedAttachments,
  purgeUserMedia,
  r2Key,
  updateAttachmentMetadata,
  upsertAttachmentRow,
  usedBytes,
} from "./attachments";
import { CITATION_PREFIX, citationId, finishCitation, showCitation, startCitation } from "./citations";
import { randomToken, sha256Hex } from "./crypto";
import { changesSince, DEFAULT_CHANGES, deleteDocument, MAX_BATCH_BYTES, MAX_CHANGES, MAX_DOCUMENTS_PER_BATCH, upsertDocuments } from "./documents";
import { exchangeGoogleCode, googleAuthorizeUrl, GoogleAuthError, upsertUser } from "./google";
import { consentPage, errorPage, HTML_HEADERS, landingPage, samplePage, privacyPage, termsPage } from "./html";
import {
  authenticateLinkPrincipal,
  DEVICE_ID_PATTERN,
  getLinkBlob,
  isValidBlobId,
  issueLinkToken,
  LINK_BLOB_TTL_MS,
  linkBlobKey,
  linkPrefix,
  MAX_DEVICE_NAME_CHARS,
  MAX_LINK_BLOB_BYTES,
  revokeLinkDevice,
  ROOM_PATTERN,
  type LinkPrincipal,
} from "./link";
import { LINK_ROLE_HEADER } from "./link-relay";
import { checkReviewer, prepareSample, REVIEW_KEY, REVIEW_LOGIN, REVIEW_USER } from "./review";
import {
  activeShareSlug,
  createShare,
  maxShareAudioBytes,
  maxShareBytes,
  meetingId,
  minShareAudioBytes,
  purgeUserShareAudio,
  putShareAudio,
  revokeShare,
  serveShare,
  serveShareAudio,
  shareAudioKey,
} from "./shares";
import { serveMedia } from "./media";

export type Bindings = Env & { OAUTH_PROVIDER: OAuthHelpers };
type Variables = { principal: AppPrincipal; linkPrincipal: LinkPrincipal };
type AppContext = Context<{ Bindings: Bindings; Variables: Variables }>;

/** Scopes this server grants. `openscribe:read` is the only resource scope. */
export const READ_SCOPE = "openscribe:read";
/** Refresh tokens are issued regardless of `offline_access`; it is listed so clients that ask for it aren't refused. */
export const SCOPES_SUPPORTED = [READ_SCOPE, "offline_access"];

const publicUrl = (env: Env) => env.PUBLIC_URL.replace(/\/+$/, "");

function htmlError(message: string, status: 400 | 403 | 500 = 400): Response {
  return new Response(errorPage(message), { status, headers: { ...HTML_HEADERS, "Cache-Control": "no-store" } });
}

function jsonError(status: number, error: string, description?: string): Response {
  const headers: Record<string, string> = { "Cache-Control": "no-store" };
  if (status === 401) headers["WWW-Authenticate"] = 'Bearer realm="openscribe"';
  return Response.json({ error, ...(description ? { error_description: description } : {}) }, { status, headers });
}

function requireSecrets(env: Env): Response | null {
  if (!env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET || !env.COOKIE_ENCRYPTION_KEY || env.COOKIE_ENCRYPTION_KEY.length < 32) {
    console.error("Missing GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET / COOKIE_ENCRYPTION_KEY (>= 32 chars)");
    return htmlError("This server isn't configured for sign-in yet.", 500);
  }
  return null;
}

/** Render or redirect an OAuth error per the library's guidance (consent-page.md). */
function oauthErrorResponse(error: unknown): Response {
  if (error instanceof AuthorizationError && error.redirectTo) return Response.redirect(error.redirectTo, 302);
  if (error instanceof AuthorizationError) return htmlError(error.description);
  if (error instanceof CimdFetchError) return htmlError("This app could not be verified.");
  if (error instanceof GoogleAuthError) return htmlError(error.message, 403);
  throw error;
}

async function redirectToGoogle(env: Env, request: AuthRequest, headers: Headers, oauth: OAuthHelpers, allowMedia: boolean): Promise<Response> {
  const verifier = randomToken(48);
  const upstream = await oauth.beginUpstream(request, { data: { verifier, allowMedia }, headers });
  upstream.headers.set("Location", await googleAuthorizeUrl(env, upstream.state, verifier));
  upstream.headers.set("Cache-Control", "no-store");
  return new Response(null, { status: 302, headers: upstream.headers });
}

/** Read a request body up to `limit` bytes; null if larger. */
async function readBodyLimited(request: Request, limit: number): Promise<string | null> {
  const declared = Number(request.headers.get("Content-Length") ?? "0");
  if (declared > limit) return null;
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const all = new Uint8Array(size);
  let offset = 0;
  for (const c of chunks) {
    all.set(c, offset);
    offset += c.byteLength;
  }
  return new TextDecoder().decode(all);
}

export const app = new Hono<{ Bindings: Bindings; Variables: Variables }>();

// ---------------------------------------------------------------------------------------------
// Landing page

app.get("/", (c) =>
  c.html(landingPage(publicUrl(c.env), c.env.APP_DOWNLOAD_URL), 200, { ...HTML_HEADERS, "Cache-Control": "public, max-age=300" }),
);

app.get("/privacy", (c) => c.html(privacyPage(), 200, { ...HTML_HEADERS, "Cache-Control": "public, max-age=3600" }));
app.get("/terms", (c) => c.html(termsPage(), 200, { ...HTML_HEADERS, "Cache-Control": "public, max-age=3600" }));

app.get("/.well-known/openai-apps-challenge", async (c) => {
  const token = await c.env.OAUTH_KV.get("publishing:openai-challenge");
  return token ? c.text(token, 200, { "Cache-Control": "no-store" }) : c.notFound();
});

app.get("/documents/:key", async (c) => {
  const id = citationId(c.req.param("key"));
  if (!id) return c.notFound();
  return requireSecrets(c.env) ?? startCitation(c.env, id);
});

app.get("/sample/documents/:key", (c) => c.html(samplePage(), 200, { ...HTML_HEADERS, "Cache-Control": "no-store" }));
app.post("/sample/documents/:key", async (c) => {
  const id = citationId(c.req.param("key"));
  if (!id || !await checkReviewer(c.env, await c.req.raw.formData())) return htmlError("Invalid sample sign-in.", 403);
  return showCitation(c.env, REVIEW_USER, id);
});

app.get("/share/:slug", (c) => serveShare(c.env.DB, c.req.param("slug")));
app.get("/share/:slug/audio", (c) => serveShareAudio(c.env, c.req.param("slug")));

app.get("/healthz", (c) => c.json({ ok: true }));

/** Signed attachment URLs (see media.ts). Authorized by the token itself, not a header. */
app.get("/media/:token", (c) => serveMedia(c.env, c.req.raw, c.req.param("token")));

// ---------------------------------------------------------------------------------------------
// OAuth for MCP clients: consent (per client), then Google, then completeAuthorization.

app.get("/authorize", async (c) => {
  const misconfigured = requireSecrets(c.env);
  if (misconfigured) return misconfigured;
  const oauth = c.env.OAUTH_PROVIDER;
  try {
    const request = await oauth.parseAuthRequest(c.req.raw);
    const details = await oauth.describeConsent(request);
    const consent = await oauth.beginConsent(request);
    for (const [k, v] of Object.entries(HTML_HEADERS)) if (!consent.headers.has(k)) consent.headers.set(k, v);
    consent.headers.set("Content-Type", HTML_HEADERS["Content-Type"]);
    return new Response(consentPage(details, consent.handle, !!await c.env.OAUTH_KV.get(REVIEW_KEY)), { headers: consent.headers });
  } catch (error) {
    return oauthErrorResponse(error);
  }
});

app.post("/authorize", async (c) => {
  const misconfigured = requireSecrets(c.env);
  if (misconfigured) return misconfigured;
  const oauth = c.env.OAUTH_PROVIDER;
  try {
    const form = await c.req.raw.formData();
    const handle = String(form.get("handle") ?? "");
    if (form.get("decision") === "sample") {
      if (!await checkReviewer(c.env, form)) return htmlError("Invalid sample sign-in. Restart the connection.", 403);
      const approved = await oauth.approveConsent(c.req.raw, handle, { scope: [READ_SCOPE] });
      await prepareSample(c.env);
      const { redirectTo } = await oauth.completeAuthorization({
        request: approved.request, userId: REVIEW_USER, metadata: { label: REVIEW_LOGIN },
        scope: [READ_SCOPE], props: { userId: REVIEW_USER, allowMedia: form.get("media") === "yes" },
      });
      approved.headers.set("Location", redirectTo);
      approved.headers.set("Cache-Control", "no-store");
      return new Response(null, { status: 302, headers: approved.headers });
    }
    if (form.get("decision") !== "approve") {
      const denied = await oauth.denyConsent(c.req.raw, handle);
      return new Response(null, { status: 302, headers: denied.headers });
    }
    const approved = await oauth.approveConsent(c.req.raw, handle, { scope: [READ_SCOPE] });
    return redirectToGoogle(c.env, approved.request, approved.headers, oauth, form.get("media") === "yes");
  } catch (error) {
    return oauthErrorResponse(error);
  }
});

/** Google redirects here for both flows. App logins carry a state prefixed with `app.`. */
app.get("/callback", async (c) => {
  const misconfigured = requireSecrets(c.env);
  if (misconfigured) return misconfigured;
  const state = c.req.query("state") ?? "";
  if (state.startsWith(APP_STATE_PREFIX)) return appCallback(c, state);

  const oauth = c.env.OAUTH_PROVIDER;
  try {
    if (state.startsWith(CITATION_PREFIX)) return await finishCitation(c.env, c.req.raw, state);
    const { request, data, headers } = await oauth.finishUpstream<{ verifier: string; allowMedia: boolean }>(c.req.raw);
    headers.set("Cache-Control", "no-store");
    const code = c.req.query("code");
    if (c.req.query("error") || !code) {
      headers.set("Location", authorizationErrorRedirect(request, "access_denied"));
      return new Response(null, { status: 302, headers });
    }
    const user = await exchangeGoogleCode(c.env, code, data.verifier);
    await upsertUser(c.env.DB, user);
    const { redirectTo } = await oauth.completeAuthorization({
      request,
      userId: user.sub,
      metadata: { label: user.email },
      scope: [READ_SCOPE],
      props: { userId: user.sub, allowMedia: data.allowMedia === true },
    });
    headers.set("Location", redirectTo);
    return new Response(null, { status: 302, headers });
  } catch (error) {
    return oauthErrorResponse(error);
  }
});

// ---------------------------------------------------------------------------------------------
// Desktop app login

app.get("/app/login", async (c) => {
  const params = validateAppLoginParams(new URL(c.req.url));
  if ("error" in params) return htmlError(params.error);
  const misconfigured = requireSecrets(c.env);
  if (misconfigured) return misconfigured;
  const { googleState, verifier, setCookie } = await beginAppLogin(c.env.OAUTH_KV, params);
  return new Response(null, {
    status: 302,
    headers: { Location: await googleAuthorizeUrl(c.env, googleState, verifier), "Set-Cookie": setCookie, "Cache-Control": "no-store" },
  });
});

async function appCallback(c: AppContext, googleState: string): Promise<Response> {
  const pending = await finishAppLogin(c.env.OAUTH_KV, c.req.raw, googleState);
  if (!pending) {
    return htmlError("This sign-in link expired or was opened in a different browser. Start again from the OpenScribe app.");
  }
  const headers = new Headers({ "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "Set-Cookie": clearAppLoginCookie });
  const code = c.req.query("code");
  if (c.req.query("error") || !code) {
    headers.set("Location", appRedirect({ error: "access_denied", state: pending.appState }));
    return new Response(null, { status: 302, headers });
  }
  try {
    const user = await exchangeGoogleCode(c.env, code, pending.verifier);
    await upsertUser(c.env.DB, user);
    const grant: Record<string, string> = pending.challenge
      ? { code: await issueAppCode(c.env.DB, user.sub, pending.challenge) }
      : { token: await issueAppToken(c.env.DB, user.sub) };
    headers.set("Location", appRedirect({ ...grant, state: pending.appState }));
    return new Response(null, { status: 302, headers });
  } catch (error) {
    if (error instanceof GoogleAuthError) return htmlError(error.message, 403);
    throw error;
  }
}

app.post("/app/token", async (c) => {
  const text = await readBodyLimited(c.req.raw, 4_096);
  let body: { code?: unknown; verifier?: unknown } | null = null;
  try {
    body = text === null ? null : JSON.parse(text);
  } catch {
    // Answered like any other bad grant.
  }
  const token = await redeemAppCode(c.env.DB, body?.code, body?.verifier);
  c.header("Cache-Control", "no-store");
  return token ? c.json({ token }) : jsonError(400, "invalid_grant");
});

// ---------------------------------------------------------------------------------------------
// Sync API (app token auth)

const api = new Hono<{ Bindings: Bindings; Variables: Variables }>();

api.use("*", async (c, next) => {
  const principal = await authenticateAppToken(c.env.DB, c.req.raw);
  if (!principal) return jsonError(401, "unauthorized", "Missing, invalid or revoked app token");
  c.set("principal", principal);
  await next();
  c.header("Cache-Control", "no-store");
});

api.put("/shares/:id", async (c) => {
  const id = c.req.param("id");
  if (!meetingId.test(id)) return jsonError(400, "invalid_meeting");
  const user = c.get("principal").userId;
  if (!(await c.env.AUTH_LIMIT.limit({ key: "share:" + user })).success) return jsonError(429, "too_many_shares");
  const body = await readBodyLimited(c.req.raw, maxShareBytes);
  if (body === null) return jsonError(413, "meeting_too_large");
  const result = await createShare(c.env, user, id, body);
  return result ? c.json(result) : jsonError(400, "invalid_share_or_limit_reached");
});

/** Optional audio for the meeting's current link, sealed with the same key as the snapshot. */
api.put("/shares/:id/audio", async (c) => {
  const id = c.req.param("id");
  if (!meetingId.test(id)) return jsonError(400, "invalid_meeting");
  const user = c.get("principal").userId;
  if (!(await c.env.AUTH_LIMIT.limit({ key: "share-audio:" + user })).success) return jsonError(429, "too_many_requests");
  const contentType = (c.req.header("Content-Type") ?? "").split(";")[0]!.trim().toLowerCase();
  if (contentType !== "application/octet-stream") return jsonError(415, "unsupported_media_type", "Expected application/octet-stream");
  const lengthHeader = c.req.header("Content-Length");
  if (lengthHeader !== undefined && !/^\d+$/.test(lengthHeader)) return jsonError(400, "invalid_audio");
  const declared = lengthHeader === undefined ? null : Number(lengthHeader);
  const tooLarge = () => jsonError(413, "audio_too_large", `At most ${maxShareAudioBytes} bytes`);
  const tooSmall = () => jsonError(400, "invalid_audio", "Expected an AES-GCM combined box");
  if (declared !== null && declared > maxShareAudioBytes) return tooLarge();
  if ((declared !== null && declared < minShareAudioBytes) || !c.req.raw.body) return tooSmall();
  const slug = await activeShareSlug(c.env.DB, user, id);
  if (!slug) return jsonError(404, "no_active_share");
  const bytes = await putShareAudio(c.env.MEDIA, slug, c.req.raw.body, declared);
  if (bytes === "too_large") return tooLarge();
  if (bytes === "too_small") return tooSmall();
  // A link replaced or revoked during the upload must not keep this copy.
  if (await activeShareSlug(c.env.DB, user, id) !== slug) {
    await c.env.MEDIA.delete(shareAudioKey(slug));
    return jsonError(404, "no_active_share");
  }
  return c.json({ bytes });
});

api.delete("/shares/:id", async (c) => {
  const id = c.req.param("id");
  if (!meetingId.test(id)) return jsonError(400, "invalid_meeting");
  await revokeShare(c.env, c.get("principal").userId, id);
  return c.json({ revoked: true });
});

api.get("/me", async (c) => {
  const { userId } = c.get("principal");
  const row = await c.env.DB.prepare(
    `SELECT u.email, u.name, u.last_sync_at,
            (SELECT COUNT(*) FROM documents d WHERE d.user_id = u.id AND d.deleted = 0) AS document_count,
            (SELECT COUNT(*) FROM attachments a WHERE a.user_id = u.id) AS attachment_count,
            (SELECT COALESCE(SUM(bytes), 0) FROM attachments a WHERE a.user_id = u.id) AS attachment_bytes
     FROM users u WHERE u.id = ?1`,
  )
    .bind(userId)
    .first<{ email: string; name: string; last_sync_at: number | null; document_count: number; attachment_count: number; attachment_bytes: number }>();
  if (!row) return jsonError(401, "unauthorized");
  return c.json({
    // Stable when the email address changes, and says nothing about the Google account.
    id: (await sha256Hex(`openscribe-account:${userId}`)).slice(0, 32),
    email: row.email,
    name: row.name,
    documentCount: row.document_count,
    lastSyncAt: row.last_sync_at === null ? null : new Date(row.last_sync_at).toISOString(),
    attachmentCount: row.attachment_count,
    attachmentBytes: row.attachment_bytes,
  });
});

api.get("/documents", async (c) => {
  if (!c.get("principal").canRead) return jsonError(403, "sign_in_again", "This session can only upload. Sign in again to download.");
  const since = c.req.query("since") ?? "0";
  const limit = c.req.query("limit") ?? String(DEFAULT_CHANGES);
  if (!/^\d{1,15}$/.test(since) || !/^\d{1,3}$/.test(limit) || Number(limit) < 1 || Number(limit) > MAX_CHANGES) {
    return jsonError(400, "invalid_request", `since is a revision, limit is 1-${MAX_CHANGES}`);
  }
  return c.json(await changesSince(c.env.DB, c.get("principal").userId, Number(since), Number(limit)));
});

api.post("/documents/batch", async (c) => {
  const text = await readBodyLimited(c.req.raw, MAX_BATCH_BYTES);
  if (text === null) return jsonError(413, "payload_too_large", `Body must be at most ${MAX_BATCH_BYTES} bytes`);
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    return jsonError(400, "invalid_json");
  }
  const documents = (body as { documents?: unknown })?.documents;
  if (!Array.isArray(documents)) return jsonError(400, "invalid_request", "Expected { documents: [...] }");
  if (documents.length > MAX_DOCUMENTS_PER_BATCH) {
    return jsonError(413, "too_many_documents", `At most ${MAX_DOCUMENTS_PER_BATCH} documents per request`);
  }
  const { userId } = c.get("principal");
  const result = await upsertDocuments(c.env.DB, userId, documents);
  const tombstoned = documents.flatMap((d) => (d?.deleted === true && typeof d.id === "string" ? [d.id as string] : []));
  if (tombstoned.length > 0) await purgeTombstonedAttachments(c.env, userId, tombstoned);
  return c.json(result);
});

api.delete("/documents/:id", async (c) => {
  const id = c.req.param("id");
  if (!id || id.length > 200) return jsonError(400, "invalid_request");
  const { userId } = c.get("principal");
  await deleteDocument(c.env.DB, userId, id);
  await purgeTombstonedAttachments(c.env, userId, [id]);
  return c.json({ deleted: true });
});

api.post("/logout", async (c) => {
  await revokeAppToken(c.env.DB, c.get("principal").tokenHash);
  return c.json({ revoked: true });
});

api.delete("/account", async (c) => {
  const { userId } = c.get("principal");
  const oauth = c.env.OAUTH_PROVIDER;
  let cursor: string | undefined;
  do {
    const page = await oauth.listUserGrants(userId, cursor ? { cursor } : undefined);
    for (const grant of page.items) await oauth.revokeGrant(grant.id, userId);
    cursor = page.cursor;
  } while (cursor);
  await purgeUserMedia(c.env.MEDIA, userId);
  await purgePrefix(c.env.MEDIA, linkPrefix(userId));
  await purgeUserShareAudio(c.env, userId);
  await c.env.DB.batch([
    c.env.DB.prepare("DELETE FROM meeting_shares WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM link_devices WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM attachments WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM documents WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM app_codes WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM app_tokens WHERE user_id = ?1").bind(userId),
    c.env.DB.prepare("DELETE FROM users WHERE id = ?1").bind(userId),
  ]);
  return c.json({ deleted: true });
});

// ---------------------------------------------------------------------------------------------
// Attachments (screenshots, recordings) in R2

const SHA256_PATTERN = /^[0-9a-f]{64}$/;
const DEFAULT_MEDIA_QUOTA_BYTES = 5 * 1024 ** 3;

api.put("/attachments/:documentId/:attachmentId", async (c) => {
  if (c.req.header("X-OpenScribe-Media-Opt-In") !== "1") {
    return jsonError(403, "media_opt_in_required", "Update OpenScribe and explicitly enable media sync before uploading files.");
  }
  const { userId } = c.get("principal");
  const documentId = c.req.param("documentId");
  const id = c.req.param("attachmentId");
  if (!isValidId(documentId) || !isValidId(id)) return jsonError(400, "invalid_request", "Invalid document or attachment id");

  const contentType = (c.req.header("Content-Type") ?? "").split(";")[0]!.trim().toLowerCase();
  if (!(contentType in MEDIA_TYPES)) return jsonError(415, "unsupported_media_type", `Allowed: ${Object.keys(MEDIA_TYPES).join(", ")}`);
  const kind = c.req.header("X-OpenScribe-Kind");
  if (kind !== "screenshot" && kind !== "recording") return jsonError(400, "invalid_kind", "X-OpenScribe-Kind must be screenshot or recording");
  if (!contentType.startsWith(kind === "screenshot" ? "image/" : "audio/")) {
    return jsonError(400, "invalid_kind", `A ${kind} can't have Content-Type ${contentType}`);
  }
  const sha256 = (c.req.header("X-OpenScribe-Sha256") ?? "").toLowerCase();
  if (!SHA256_PATTERN.test(sha256)) return jsonError(400, "invalid_sha256", "X-OpenScribe-Sha256 must be 64 hex characters");

  const createdHeader = c.req.header("X-OpenScribe-Created-At");
  const createdAt = createdHeader === undefined ? undefined : Date.parse(createdHeader);
  if (Number.isNaN(createdAt)) return jsonError(400, "invalid_request", "X-OpenScribe-Created-At must be ISO-8601");
  const durationHeader = c.req.header("X-OpenScribe-Duration");
  const durationSeconds = durationHeader === undefined ? undefined : Number(durationHeader);
  if (durationSeconds !== undefined && (!durationHeader!.trim() || !Number.isFinite(durationSeconds) || durationSeconds < 0)) {
    return jsonError(400, "invalid_request", "X-OpenScribe-Duration must be seconds >= 0");
  }
  const captionHeader = c.req.header("X-OpenScribe-Caption");
  let caption: string | undefined;
  try {
    if (captionHeader !== undefined) caption = Array.from(decodeURIComponent(captionHeader)).slice(0, MAX_CAPTION_CHARS).join("");
  } catch {
    return jsonError(400, "invalid_request", "X-OpenScribe-Caption must be percent-encoded UTF-8");
  }

  const lengthHeader = c.req.header("Content-Length");
  if (!lengthHeader || !/^\d+$/.test(lengthHeader)) return jsonError(411, "length_required");
  const bytes = Number(lengthHeader);
  if (bytes > MAX_ATTACHMENT_BYTES) return jsonError(413, "too_large", `At most ${MAX_ATTACHMENT_BYTES} bytes`);
  if (bytes === 0 || !c.req.raw.body) return jsonError(400, "empty_body");

  const doc = await c.env.DB.prepare("SELECT 1 AS ok FROM documents WHERE user_id = ?1 AND id = ?2 AND deleted = 0").bind(userId, documentId).first();
  if (!doc) return jsonError(404, "document_not_found");

  const existing = await getAttachmentRow(c.env.DB, userId, documentId, id);
  if (existing?.sha256 === sha256) {
    await updateAttachmentMetadata(c.env.DB, userId, documentId, id, { kind, createdAt, durationSeconds, caption });
    return c.json({ id, documentId, kind, bytes: existing.bytes, sha256 }, 200);
  }

  const quota = Number(c.env.MEDIA_QUOTA_BYTES) || DEFAULT_MEDIA_QUOTA_BYTES;
  if ((await usedBytes(c.env.DB, userId, { documentId, id })) + bytes > quota) {
    return jsonError(413, "quota_exceeded", `Storage is limited to ${quota} bytes per account`);
  }

  try {
    // FixedLengthStream gives R2 the length up front and fails the put if the body is short or long.
    const body = c.req.raw.body.pipeThrough(new FixedLengthStream(bytes));
    await c.env.MEDIA.put(r2Key(userId, documentId, id), body, { httpMetadata: { contentType }, sha256 });
  } catch (error) {
    if (/sha-?256|checksum|digest/i.test(String(error))) return jsonError(400, "checksum_mismatch");
    throw error;
  }
  await upsertAttachmentRow(c.env.DB, userId, {
    documentId,
    id,
    kind,
    contentType,
    bytes,
    sha256,
    createdAt: createdAt ?? Date.now(),
    durationSeconds: durationSeconds ?? 0,
    caption: caption ?? "",
  });
  return c.json({ id, documentId, kind, bytes, sha256 }, 201);
});

api.get("/attachments", async (c) => {
  const rows = await listAttachmentRows(c.env.DB, c.get("principal").userId);
  return c.json({
    attachments: rows.map((r) => ({
      id: r.id,
      documentId: r.document_id,
      kind: r.kind,
      contentType: r.content_type,
      bytes: r.bytes,
      sha256: r.sha256,
      createdAt: new Date(r.created_at).toISOString(),
    })),
  });
});

api.delete("/attachments/:documentId/:attachmentId", async (c) => {
  const documentId = c.req.param("documentId");
  const id = c.req.param("attachmentId");
  if (!isValidId(documentId) || !isValidId(id)) return jsonError(400, "invalid_request");
  await deleteAttachment(c.env, c.get("principal").userId, documentId, id);
  return c.body(null, 204);
});

// ---------------------------------------------------------------------------------------------
// Phone Link (docs/PHONE-LINK.md): phone tokens, relay, images. Mounted before `/api/v1` so its
// own auth (Mac app token or phone token) answers first; the app-token middleware never sees it.

const link = new Hono<{ Bindings: Bindings; Variables: Variables }>();

link.use("*", async (c, next) => {
  const principal = await authenticateLinkPrincipal(c.env.DB, c.req.raw);
  if (!principal) return jsonError(401, "unauthorized", "Missing, invalid or revoked token");
  c.set("linkPrincipal", principal);
  await next();
  // A 101 response carries the WebSocket and its headers can't change.
  if (c.res.status !== 101) c.header("Cache-Control", "no-store");
});

const requireMac = (c: AppContext): Response | null =>
  c.get("linkPrincipal").role === "mac" ? null : jsonError(403, "forbidden", "Only the Mac's app token can manage phones");

link.post("/devices", async (c) => {
  const forbidden = requireMac(c);
  if (forbidden) return forbidden;
  const text = await readBodyLimited(c.req.raw, 4096);
  if (text === null) return jsonError(413, "payload_too_large");
  let body: { deviceId?: unknown; name?: unknown };
  try {
    body = JSON.parse(text) ?? {};
  } catch {
    return jsonError(400, "invalid_json");
  }
  const { deviceId, name = "" } = body;
  if (typeof deviceId !== "string" || !DEVICE_ID_PATTERN.test(deviceId)) {
    return jsonError(400, "invalid_device_id", "deviceId must be 1-100 characters of [A-Za-z0-9-]");
  }
  if (typeof name !== "string") return jsonError(400, "invalid_request", "name must be a string");
  const cleanName = Array.from(name.replace(/[\x00-\x1f\x7f]/g, "").trim()).slice(0, MAX_DEVICE_NAME_CHARS).join("");
  const token = await issueLinkToken(c.env.DB, c.get("linkPrincipal").userId, deviceId, cleanName);
  return c.json({ token });
});

link.delete("/devices/:deviceId", async (c) => {
  const forbidden = requireMac(c);
  if (forbidden) return forbidden;
  const deviceId = c.req.param("deviceId");
  if (!DEVICE_ID_PATTERN.test(deviceId)) return jsonError(400, "invalid_device_id");
  await revokeLinkDevice(c.env.DB, c.get("linkPrincipal").userId, deviceId);
  return c.json({ revoked: true });
});

link.get("/relay/:room", async (c) => {
  if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") return jsonError(426, "upgrade_required", "Expected a WebSocket upgrade");
  const room = c.req.param("room");
  if (!ROOM_PATTERN.test(room)) return jsonError(400, "invalid_room", "room must be 32 lowercase hex characters");
  const { userId, role } = c.get("linkPrincipal");
  const stub = c.env.LINK_RELAY.get(c.env.LINK_RELAY.idFromName(`${userId}:${room}`));
  const headers = new Headers(c.req.raw.headers);
  headers.delete("Authorization");
  headers.set(LINK_ROLE_HEADER, role);
  return stub.fetch(new Request(c.req.url, { method: "GET", headers }));
});

link.put("/blobs", async (c) => {
  const contentType = (c.req.header("Content-Type") ?? "").split(";")[0]!.trim().toLowerCase();
  if (contentType !== "application/octet-stream") return jsonError(415, "unsupported_media_type", "Expected application/octet-stream");
  const lengthHeader = c.req.header("Content-Length");
  if (!lengthHeader || !/^\d+$/.test(lengthHeader)) return jsonError(411, "length_required");
  const bytes = Number(lengthHeader);
  if (bytes > MAX_LINK_BLOB_BYTES) return jsonError(413, "too_large", `At most ${MAX_LINK_BLOB_BYTES} bytes`);
  if (bytes === 0 || !c.req.raw.body) return jsonError(400, "empty_body");

  const { userId } = c.get("linkPrincipal");
  const id = crypto.randomUUID();
  const uploadedAt = Date.now();
  // FixedLengthStream gives R2 the length up front and fails the put if the body is short or long.
  const body = c.req.raw.body.pipeThrough(new FixedLengthStream(bytes));
  await c.env.MEDIA.put(linkBlobKey(userId, id), body, {
    httpMetadata: { contentType: "application/octet-stream" },
    customMetadata: { uploadedAt: String(uploadedAt) },
  });
  return c.json({ id, expiresAt: uploadedAt + LINK_BLOB_TTL_MS });
});

link.get("/blobs/:id", async (c) => {
  const id = c.req.param("id");
  if (!isValidBlobId(id)) return jsonError(404, "not_found");
  const object = await getLinkBlob(c.env.MEDIA, c.get("linkPrincipal").userId, id);
  if (!object) return jsonError(404, "not_found");
  return new Response(object.body, {
    headers: { "Content-Type": "application/octet-stream", "Content-Length": String(object.size), "Cache-Control": "no-store" },
  });
});

app.route("/api/v1/link", link);
app.route("/api/v1", api);

app.notFound(() => jsonError(404, "not_found"));
app.onError((error) => {
  console.error("Unhandled error", error);
  return jsonError(500, "server_error");
});
