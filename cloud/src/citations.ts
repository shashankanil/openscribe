import { base64url, base64urlDecode, randomToken, sha256Hex, timingSafeEqual } from "./crypto";
import { exchangeGoogleCode, googleAuthorizeUrl } from "./google";
import { documentPage, errorPage, HTML_HEADERS } from "./html";
import { documentToMarkdown, getDocument } from "./tools";

// A stable reference contains no credential. Always look up the document under the
// identity that actually signed in, even when someone forwards a citation.
export function citationUrl(origin: string, id: string): string {
  return `${origin.replace(/\/+$/, "")}/documents/${base64url(new TextEncoder().encode(id))}`;
}

export function citationId(key: string): string | null {
  const bytes = key.length <= 1100 && base64urlDecode(key);
  if (!bytes || base64url(bytes) !== key) return null;
  const id = new TextDecoder().decode(bytes);
  return id.length && id.length <= 200 ? id : null;
}

const headers = { ...HTML_HEADERS, "Cache-Control": "private, no-store", "X-Robots-Tag": "noindex, nofollow" };
const cookie = "__Host-openscribe-citation";
export const CITATION_PREFIX = "cite.";

export async function startCitation(env: Env, id: string): Promise<Response> {
  const nonce = randomToken();
  const verifier = randomToken(48);
  await env.OAUTH_KV.put(`citation:${await sha256Hex(nonce)}`, JSON.stringify({ id, verifier }), { expirationTtl: 600 });
  return new Response(null, { status: 302, headers: {
    "Cache-Control": "no-store", "Referrer-Policy": "no-referrer",
    "Set-Cookie": `${cookie}=${nonce}; Max-Age=600; Path=/; Secure; HttpOnly; SameSite=Lax`,
    Location: await googleAuthorizeUrl(env, CITATION_PREFIX + nonce, verifier),
  } });
}

export async function showCitation(env: Env, sub: string, id: string): Promise<Response> {
  const doc = await getDocument(env.DB, sub, id);
  if (!doc) return new Response(errorPage("Document unavailable. Check your Google account or sync the document again."), { status: 404, headers });
  return new Response(documentPage(doc.title, documentToMarkdown(doc)), { headers });
}

export async function finishCitation(env: Env, request: Request, state: string): Promise<Response> {
  const nonce = state.slice(CITATION_PREFIX.length);
  const session = request.headers.get("Cookie")?.split(";").map(v => v.trim()).find(v => v.startsWith(cookie + "="))?.slice(cookie.length + 1);
  const invalid = () => new Response(errorPage("Sign-in expired or cancelled. Open the citation again."), { status: 403, headers });
  const code = new URL(request.url).searchParams.get("code");
  if (!session || !code || !timingSafeEqual(session, nonce)) return invalid();
  const key = `citation:${await sha256Hex(nonce)}`;
  const pending = await env.OAUTH_KV.get<{ id: string; verifier: string }>(key, "json");
  if (!pending) return invalid();
  await env.OAUTH_KV.delete(key);
  const user = await exchangeGoogleCode(env, code, pending.verifier);
  const response = await showCitation(env, user.sub, pending.id);
  response.headers.set("Set-Cookie", `${cookie}=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax`);
  return response;
}
