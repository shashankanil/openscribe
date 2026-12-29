import { env, exports } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { citationUrl } from "../src/citations";
import { REVIEW_LOGIN, REVIEW_KEY } from "../src/review";
import { pkceChallenge, randomToken, sha256Hex } from "../src/crypto";
import { GOOGLE_TOKEN_URL } from "../src/google";
import { BASE, makeDoc, resetDb, seedUserWithToken } from "./helpers";
import { createScheduledController } from "cloudflare:test";
import handler from "../src/index";
import { viewer } from "../src/share-viewer";
import { maxShareAudioBytes, readChunksLimited, shareAudioKey } from "../src/shares";

const worker = exports.default;
const call = (path: string, init?: RequestInit) => worker.fetch(new Request(`${BASE}${path}`, { redirect: "manual", ...init }));
const bearer = (token: string, init: RequestInit = {}): RequestInit => ({
  ...init,
  headers: { ...(init.headers as Record<string, string>), Authorization: `Bearer ${token}` },
});

/** Cookie header built from a response's Set-Cookie headers. */
const cookiesFrom = (res: Response) =>
  res.headers
    .getSetCookie()
    .map((c) => c.split(";")[0]!)
    .join("; ");

const b64url = (obj: unknown) => btoa(JSON.stringify(obj)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

/** Mock Google's token endpoint to sign in as `sub`; other fetches pass through. */
function mockGoogle(sub: string, email = `${sub}@example.com`) {
  const original = globalThis.fetch;
  const calls: URLSearchParams[] = [];
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = input instanceof Request ? input.url : String(input);
    if (url !== GOOGLE_TOKEN_URL) return original(input, init);
    calls.push(new URLSearchParams(String(init?.body)));
    const idToken = [
      b64url({ alg: "RS256" }),
      b64url({ iss: "https://accounts.google.com", aud: env.GOOGLE_CLIENT_ID, sub, email, name: "Test User", exp: Math.floor(Date.now() / 1000) + 3600 }),
      "sig",
    ].join(".");
    return Response.json({ access_token: "google-access", id_token: idToken, token_type: "Bearer" });
  });
  return calls;
}

beforeEach(() => resetDb(env.DB));
afterEach(() => vi.restoreAllMocks());

describe("landing page", () => {
  it("explains how to connect", async () => {
    const res = await call("/");
    expect(res.status).toBe(200);
    const html = await res.text();
    expect(html).toContain("https://cloud.test/mcp");
    expect(html).not.toMatch(/<script|<link|https?:\/\/fonts/);
  });
});

describe("directory setup", () => {
  it("serves an exact OpenAI challenge only when configured", async () => {
    const path = "/.well-known/openai-apps-challenge";
    expect((await call(path)).status).toBe(404);
    await env.OAUTH_KV.put("publishing:openai-challenge", "challenge-token");
    const res = await call(path);
    expect(await res.text()).toBe("challenge-token");
    expect(res.headers.get("Content-Type")).toContain("text/plain");
    await env.OAUTH_KV.delete("publishing:openai-challenge");
  });

  it("describes file links, storage and removal publicly", async () => {
    const html = await (await call("/privacy")).text();
    expect(html).toContain("private R2");
    expect(html).toContain("signed media link");
    expect(html).toContain("Delete cloud data");
    expect(html).not.toContain("never leave your Mac");
  });
});

describe("/app/login", () => {
  const bad = [
    "",
    "?state=abcdefgh12345678",
    "?redirect_uri=https%3A%2F%2Fevil.example&state=abcdefgh12345678",
    "?redirect_uri=openscribe%3A%2F%2Fauth.evil.example&state=abcdefgh12345678",
    "?redirect_uri=openscribe%3A%2F%2Fauth%2Fx&state=abcdefgh12345678",
    "?redirect_uri=OPENSCRIBE%3A%2F%2Fauth&state=abcdefgh12345678",
    "?redirect_uri=openscribe%3A%2F%2Fauth&redirect_uri=https%3A%2F%2Fevil.example&state=abcdefgh12345678",
    "?redirect_uri=openscribe%3A%2F%2Fauth",
    "?redirect_uri=openscribe%3A%2F%2Fauth&state=short",
    "?redirect_uri=openscribe%3A%2F%2Fauth&state=has%20spaces%20in%20it",
  ];
  it.each(bad)("rejects %s without redirecting", async (query) => {
    const res = await call(`/app/login${query}`);
    expect(res.status).toBe(400);
    expect(res.headers.get("Location")).toBeNull();
    expect(res.headers.get("Set-Cookie")).toBeNull();
  });

  it("signs in with Google and redirects to openscribe://auth with a working token", async () => {
    const appState = randomToken(16);
    const start = await call(`/app/login?redirect_uri=openscribe%3A%2F%2Fauth&state=${appState}`);
    expect(start.status).toBe(302);
    const google = new URL(start.headers.get("Location")!);
    expect(google.origin).toBe("https://accounts.google.com");
    expect(google.searchParams.get("redirect_uri")).toBe("https://cloud.test/callback");
    expect(google.searchParams.get("code_challenge_method")).toBe("S256");
    const googleState = google.searchParams.get("state")!;
    expect(googleState).not.toContain(appState); // the app's state never leaves our server
    const cookie = cookiesFrom(start);
    expect(start.headers.get("Set-Cookie")).toMatch(/^__Host-[^;]+;.*Secure;.*HttpOnly;.*SameSite=Lax/);

    const tokenCalls = mockGoogle("google-sub-1");

    // Without the browser-binding cookie (CSRF / login injection): refused.
    const forged = await call(`/callback?code=c&state=${encodeURIComponent(googleState)}`);
    expect(forged.status).toBe(400);
    expect(forged.headers.get("Location")).toBeNull();

    const done = await call(`/callback?code=c&state=${encodeURIComponent(googleState)}`, { headers: { Cookie: cookie } });
    expect(done.status).toBe(302);
    const redirect = new URL(done.headers.get("Location")!);
    expect(`${redirect.protocol}//${redirect.host}`).toBe("openscribe://auth");
    expect(redirect.searchParams.get("state")).toBe(appState);
    const token = redirect.searchParams.get("token")!;
    expect(token).toMatch(/^osk_/);
    expect(tokenCalls[0]!.get("code_verifier")).toBeTruthy();

    // Single use.
    const replay = await call(`/callback?code=c&state=${encodeURIComponent(googleState)}`, { headers: { Cookie: cookie } });
    expect(replay.status).toBe(400);

    // Stored hashed, never in plaintext.
    const stored = await env.DB.prepare("SELECT token_hash FROM app_tokens").all<{ token_hash: string }>();
    expect(stored.results).toHaveLength(1);
    expect(stored.results[0]!.token_hash).not.toContain(token);

    const me = await call("/api/v1/me", bearer(token));
    expect(me.status).toBe(200);
    expect(await me.json()).toEqual({ id: expect.stringMatching(/^[0-9a-f]{32}$/), email: "google-sub-1@example.com", name: "Test User", documentCount: 0, lastSyncAt: null, attachmentCount: 0, attachmentBytes: 0 });
  });

  it("passes a Google error back to the app with its state", async () => {
    const appState = randomToken(16);
    const start = await call(`/app/login?redirect_uri=openscribe%3A%2F%2Fauth&state=${appState}`);
    const googleState = new URL(start.headers.get("Location")!).searchParams.get("state")!;
    const res = await call(`/callback?error=access_denied&state=${encodeURIComponent(googleState)}`, { headers: { Cookie: cookiesFrom(start) } });
    expect(res.headers.get("Location")).toBe(`openscribe://auth?error=access_denied&state=${appState}`);
  });
});

describe("sync API auth", () => {
  it("rejects missing, malformed, unknown and revoked tokens", async () => {
    expect((await call("/api/v1/me")).status).toBe(401);
    expect((await call("/api/v1/me", bearer("not-a-token"))).status).toBe(401);
    expect((await call("/api/v1/me", bearer(`osk_${randomToken(32)}`))).status).toBe(401);

    const token = await seedUserWithToken(env.DB, "u1");
    expect((await call("/api/v1/me", bearer(token))).status).toBe(200);
    const logout = await call("/api/v1/logout", bearer(token, { method: "POST" }));
    expect(logout.status).toBe(200);
    const after = await call("/api/v1/me", bearer(token));
    expect(after.status).toBe(401);
    expect(after.headers.get("WWW-Authenticate")).toContain("Bearer");
  });
});

describe("sync API documents", () => {
  const post = (token: string, body: string) =>
    call("/api/v1/documents/batch", bearer(token, { method: "POST", body, headers: { "Content-Type": "application/json" } }));

  it("upserts a batch, reports counts, and updates /me", async () => {
    const token = await seedUserWithToken(env.DB, "u1");
    const docs = [makeDoc({ id: "1" }), makeDoc({ id: "2", kind: "meeting" })];
    const res = await post(token, JSON.stringify({ documents: docs }));
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ accepted: 2, skipped: 0, errors: [] });
    expect(await (await post(token, JSON.stringify({ documents: docs }))).json()).toMatchObject({ accepted: 0, skipped: 2 });

    const del = await call("/api/v1/documents/2", bearer(token, { method: "DELETE" }));
    expect(del.status).toBe(200);
    const me = (await (await call("/api/v1/me", bearer(token))).json()) as { documentCount: number; lastSyncAt: string };
    expect(me.documentCount).toBe(1);
    expect(Date.parse(me.lastSyncAt)).toBeGreaterThan(0);
  });

  it("enforces the 200-document and 5 MB limits", async () => {
    const token = await seedUserWithToken(env.DB, "u1");
    const tooMany = Array.from({ length: 201 }, (_, i) => makeDoc({ id: String(i) }));
    expect((await post(token, JSON.stringify({ documents: tooMany }))).status).toBe(413);
    const huge = JSON.stringify({ documents: [makeDoc({ body: "x".repeat(5 * 1024 * 1024) })] });
    expect((await post(token, huge)).status).toBe(413);
    expect((await post(token, "{not json")).status).toBe(400);
    expect((await post(token, JSON.stringify({ docs: [] }))).status).toBe(400);
  });
});

describe("remote MCP over OAuth", () => {
  /** Register a client and walk the real browser flow (consent → Google → callback → token). */
  async function connect(sub: string, media = false, samplePassword?: string) {
    const redirectUri = "https://client.example/callback";
    const reg = await call("/register", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ client_name: "Test Client", redirect_uris: [redirectUri], token_endpoint_auth_method: "none" }),
    });
    expect(reg.status).toBe(201);
    const { client_id } = (await reg.json()) as { client_id: string };

    const verifier = randomToken(48);
    const authorize = new URL(`${BASE}/authorize`);
    for (const [k, v] of Object.entries({
      response_type: "code",
      client_id,
      redirect_uri: redirectUri,
      state: "client-state",
      code_challenge: await pkceChallenge(verifier),
      code_challenge_method: "S256",
      scope: "openscribe:read",
      resource: `${BASE}/mcp`,
    }))
      authorize.searchParams.set(k, v);

    const consent = await call(authorize.pathname + authorize.search);
    expect(consent.status).toBe(200);
    expect(consent.headers.get("X-Frame-Options") ?? consent.headers.get("Content-Security-Policy")).toBeTruthy();
    const html = await consent.text();
    expect(html).toContain("Test Client");
    expect(html).toContain("screenshots and meeting recordings");
    expect(html).toContain('href="/privacy"');
    expect(html).not.toContain("checked");
    if (samplePassword) expect(html).toContain("Connect sample library");
    const handle = /name="handle" value="([^"]+)"/.exec(html)![1]!;

    const approve = await call("/authorize", {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded", Cookie: cookiesFrom(consent) },
      body: new URLSearchParams({ handle, media: media ? "yes" : "no", decision: samplePassword ? "sample" : "approve", login: REVIEW_LOGIN, password: samplePassword ?? "" }),
    });
    expect(approve.status).toBe(302);
    let cb = approve;
    if (!samplePassword) {
      const google = new URL(approve.headers.get("Location")!);
      expect(google.origin).toBe("https://accounts.google.com");

      mockGoogle(sub);
      cb = await call(`/callback?code=g&state=${encodeURIComponent(google.searchParams.get("state")!)}`, {
        headers: { Cookie: cookiesFrom(approve) },
      });
      expect(cb.status).toBe(302);
    }
    const back = new URL(cb.headers.get("Location")!);
    expect(back.origin + back.pathname).toBe(redirectUri);
    expect(back.searchParams.get("state")).toBe("client-state");

    const tokenRes = await call("/token", {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "authorization_code",
        code: back.searchParams.get("code")!,
        redirect_uri: redirectUri,
        client_id,
        code_verifier: verifier,
        resource: `${BASE}/mcp`,
      }),
    });
    expect(tokenRes.status).toBe(200);
    const { access_token } = (await tokenRes.json()) as { access_token: string };
    return access_token;
  }

  const rpc = (token: string, body: unknown) =>
    call("/mcp", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        Accept: "application/json, text/event-stream",
        "MCP-Protocol-Version": "2025-06-18",
      },
      body: JSON.stringify(body),
    });

  async function rpcJson(token: string, body: unknown): Promise<any> {
    const res = await rpc(token, body);
    expect(res.status).toBe(200);
    const text = await res.text();
    if (res.headers.get("Content-Type")?.includes("text/event-stream")) {
      const data = text.split("\n").filter((l) => l.startsWith("data:")).map((l) => l.slice(5).trim());
      return JSON.parse(data.at(-1)!);
    }
    return JSON.parse(text);
  }

  it("supports a separate sample account and citable search and fetch responses", async () => {
    const password = randomToken();
    await env.OAUTH_KV.put(REVIEW_KEY, await sha256Hex(password));
    const token = await connect("sample", true, password);
    const invoke = async (name: string, args: object) => (await rpcJson(token, {
      jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args },
    })).result;
    const hits = await invoke("search", { query: "activation" });
    expect(JSON.parse(hits.content[0].text)).toEqual(hits.structuredContent);
    const hit = hits.structuredContent.results[0];
    const doc = await invoke("fetch", { id: hit.id });
    expect(JSON.parse(doc.content[0].text)).toEqual(doc.structuredContent);
    expect(doc.structuredContent).toMatchObject({ url: hit.url, id: hit.id, text: expect.stringContaining("80%") });
    const path = new URL(hit.url).pathname;
    const sample = (value: string) => call(path, { method: "POST", body: new URLSearchParams({ login: REVIEW_LOGIN, password: value }) });
    expect((await sample(randomToken())).status).toBe(403);
    expect(await (await sample(password)).text()).toContain("80%");
    expect((await invoke("list_decisions", { query: "Atlas" })).structuredContent.meetings[0].decisions).toContain("Remove the billing step from onboarding.");
    expect((await invoke("recall_meetings", { query: "Mira" })).structuredContent.meetings).toHaveLength(2);
    expect((await invoke("get_attachment", { documentId: "atlas-note", id: "sample" })).content[0].type).toBe("image");
    await env.OAUTH_KV.delete(REVIEW_KEY);
    expect((await sample(password)).status).toBe(403);
  });

  it("requires Google and the original browser for private citations, and escapes document text", async () => {
    const token = await seedUserWithToken(env.DB, "owner");
    const id = "../?é/中文";
    await call("/api/v1/documents/batch", bearer(token, { method: "POST", body: JSON.stringify({
      documents: [makeDoc({ id, body: "<script>private</script>" })],
    }) }));
    const path = new URL(citationUrl(BASE, id)).pathname;
    for (const sub of ["other", "owner"]) {
      const start = await call(path);
      expect(start.status).toBe(302);
      const state = new URL(start.headers.get("Location")!).searchParams.get("state");
      const callback = "/callback?code=ok&state=" + state;
      expect((await call(callback)).status).toBe(403);
      mockGoogle(sub);
      const headers = { Cookie: cookiesFrom(start) };
      const page = await call(callback, { headers });
      expect(page.status).toBe(sub === "owner" ? 200 : 404);
      expect(page.headers.get("Cache-Control")).toContain("no-store");
      const body = await page.text();
      if (sub === "owner") expect(body).toContain("&lt;script&gt;private");
      else expect(body).not.toContain("private");
      expect((await call(callback, { headers })).status).toBe(403);
      vi.restoreAllMocks();
    }
  });

  it("rejects unauthenticated requests with a discoverable challenge", async () => {
    const res = await call("/mcp", { method: "POST", body: "{}" });
    expect(res.status).toBe(401);
    expect(res.headers.get("WWW-Authenticate")).toContain("resource_metadata");
    const meta = await call("/.well-known/oauth-protected-resource/mcp");
    expect(meta.status).toBe(200);
    expect(await meta.json()).toMatchObject({ resource: `${BASE}/mcp`, authorization_servers: [BASE] });
    const as = await call("/.well-known/oauth-authorization-server");
    expect(await as.json()).toMatchObject({ registration_endpoint: `${BASE}/register` });
  });

  it("serves the read-only tools for the signed-in user only, and account deletion revokes access", async () => {
    const appToken = await seedUserWithToken(env.DB, "sub-a");
    await call("/api/v1/documents/batch", bearer(appToken, {
      method: "POST",
      body: JSON.stringify({ documents: [makeDoc({ id: "mine", title: "Pelican migration notes" })] }),
    }));
    await seedUserWithToken(env.DB, "sub-b");
    const tokenA = await connect("sub-a", true);
    const tokenB = await connect("sub-b");

    const init = await rpcJson(tokenA, {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } },
    });
    expect(init.result.serverInfo.name).toBe("openscribe");

    const list = await rpcJson(tokenA, { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} });
    const tools = list.result.tools as { name: string; annotations: { readOnlyHint: boolean } }[];
    expect(tools.map((t) => t.name).sort()).toEqual(["fetch", "get_attachment", "get_meeting", "list_action_items", "list_decisions", "list_recent", "recall_meetings", "search"]);
    expect(tools.every((t) => t.annotations.readOnlyHint)).toBe(true);

    const searchCall = { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "search", arguments: { query: "pelican" } } };
    const a = await rpcJson(tokenA, searchCall);
    expect(a.result.structuredContent.results.map((r: { id: string }) => r.id)).toEqual(["mine"]);
    const b = await rpcJson(tokenB, searchCall);
    expect(b.result.structuredContent.results).toEqual([]);

    // Attachments: image content and resource links pass through the SDK unchanged; other users can't see them.
    const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), (ch) => ch.charCodeAt(0));
    const audio = new Uint8Array(2048).fill(7);
    for (const [id, bytes, type, kind] of [["shot", png, "image/png", "screenshot"], ["rec", audio, "audio/mp4", "recording"]] as const) {
      const digest = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map((x) => x.toString(16).padStart(2, "0")).join("");
      const put = await call(`/api/v1/attachments/mine/${id}`, bearer(appToken, {
        method: "PUT",
        body: bytes,
        headers: { "Content-Type": type, "Content-Length": String(bytes.byteLength), "X-OpenScribe-Kind": kind, "X-OpenScribe-Media-Opt-In": "1", "X-OpenScribe-Sha256": digest },
      }));
      expect(put.status).toBe(201);
    }
    const attCall = (name: string, args: unknown) => ({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name, arguments: args } });
    const fetched = await rpcJson(tokenA, attCall("fetch", { id: "mine" }));
    expect(fetched.result.structuredContent.attachments.map((x: { id: string }) => x.id).sort()).toEqual(["rec", "shot"]);
    expect(JSON.stringify(fetched)).not.toContain("/media/");
    const plain = await connect("sub-a");
    const restricted = await rpcJson(plain, attCall("fetch", { id: "mine" }));
    expect(restricted.result.structuredContent.attachments).toEqual([]);
    expect((await rpcJson(plain, attCall("get_attachment", { documentId: "mine", id: "shot" }))).result.isError).toBe(true);
    const image = await rpcJson(tokenA, attCall("get_attachment", { documentId: "mine", id: "shot" }));
    expect(image.result.content[0]).toMatchObject({ type: "image", mimeType: "image/png", data: btoa(String.fromCharCode(...png)) });
    const link = await rpcJson(tokenA, attCall("get_attachment", { documentId: "mine", id: "rec" }));
    expect(link.result.content[1]).toMatchObject({ type: "resource_link", mimeType: "audio/mp4", size: 2048 });
    const media = await call(new URL(link.result.content[1].uri).pathname);
    expect(media.status).toBe(200);
    expect((await media.arrayBuffer()).byteLength).toBe(2048);
    const denied = await rpcJson(await connect("sub-b", true), attCall("get_attachment", { documentId: "mine", id: "shot" }));
    expect(denied.result.isError).toBe(true);

    // DELETE /account wipes documents and tokens and revokes OAuth grants.
    const del = await call("/api/v1/account", bearer(appToken, { method: "DELETE" }));
    expect(del.status).toBe(200);
    expect((await call("/api/v1/me", bearer(appToken))).status).toBe(401);
    expect((await rpc(tokenA, searchCall)).status).toBe(401);
    expect((await env.MEDIA.list({ prefix: "u/sub-a/" })).objects).toEqual([]);
    const counts = await env.DB.prepare(
      "SELECT (SELECT COUNT(*) FROM attachments WHERE user_id = 'sub-a') AS a, (SELECT COUNT(*) FROM documents WHERE user_id = 'sub-a') AS d, (SELECT COUNT(*) FROM app_tokens WHERE user_id = 'sub-a') AS t, (SELECT COUNT(*) FROM users WHERE id = 'sub-a') AS u",
    ).first();
    expect(counts).toEqual({ a: 0, d: 0, t: 0, u: 0 });
    // User B is unaffected.
    expect((await rpc(tokenB, searchCall)).status).toBe(200);
  });
});

describe("encrypted meeting links", () => {
  const id = crypto.randomUUID();
  const path = "/api/v1/shares/" + id;
  const put = { method: "PUT", body: btoa("stand-in for a sealed meeting snapshot") };
  it("requires an app token, checks the envelope, and isolates link rotation and revocation", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const b = await seedUserWithToken(env.DB, "b");
    expect((await call(path, put)).status).toBe(401);
    expect((await call(path, bearer(a, { ...put, body: "<script>plaintext</script>" }))).status).toBe(400);
    expect((await call(path, bearer(a, { ...put, body: "A".repeat(1500004) }))).status).toBe(413);
    const create = async (token: string) => {
      const res = await call(path, bearer(token, put));
      expect(res.status).toBe(200);
      const { slug, expires } = await res.json<{ slug: string; expires: number }>();
      expect(expires).toBeGreaterThan(Date.now() + 6 * 86400000);
      expect(slug).toMatch(/^[A-Za-z0-9_-]{43}$/);
      return "/share/" + slug;
    };
    const first = await create(a);
    const other = await create(b);
    const next = await create(a);
    expect((await call(first)).status).toBe(404);
    const viewer = await call(next);
    expect(viewer.status).toBe(200);
    expect(viewer.headers.get("Content-Security-Policy")).toContain("default-src 'none'");
    expect(viewer.headers.get("Cache-Control")).toContain("no-store");
    const html = await viewer.text();
    expect(html).toContain(put.body);
    expect(html).not.toContain("stand-in");
    expect(html).not.toContain(id);
    expect((await call(path, bearer(b, { method: "DELETE" }))).status).toBe(200);
    expect((await call(other)).status).toBe(404);
    expect((await call(next)).status).toBe(200);
    await env.DB.prepare("UPDATE meeting_shares SET expires_at=0").run();
    expect((await call(next)).status).toBe(404);
  });

  it("serves a viewer whose CSP allows only same-origin audio fetches and blob playback", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const { slug } = await (await call(path, bearer(a, put))).json<{ slug: string }>();
    const csp = (await call("/share/" + slug)).headers.get("Content-Security-Policy") ?? "";
    expect(csp).toContain("default-src 'none'");
    expect(csp).toContain("connect-src 'self'");
    expect(csp).toContain("media-src blob:");
    expect(csp).not.toMatch(/unsafe-inline|unsafe-eval|https?:|\*/);
  });
});

describe("share viewer page", () => {
  it("embeds only the ciphertext and builds the meeting with DOM APIs", () => {
    const one = viewer("AAAAbbbb+/==", 1_800_000_000_000, "n0nce");
    const two = viewer("ZZZZyyyy", 1_800_000_000_000, "n0nce");
    expect(one).toContain('BOX="AAAAbbbb+/=="');
    // Apart from the box the page is identical for every snapshot: no payload-derived HTML.
    expect(one.replace("AAAAbbbb+/==", "")).toBe(two.replace("ZZZZyyyy", ""));
    const hostile = viewer('"</script><img src=x onerror=alert(1)>', 0, "n");
    expect(hostile).toContain('BOX="/scriptimgsrc=xonerror=alert1"');
    expect(hostile).not.toContain("<img");
    const script = one.slice(one.indexOf('<script nonce="n0nce">'));
    expect(script).not.toMatch(/innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval\(|new Function|srcdoc/);
    expect(script).toContain("location.hash");
    expect(script).toContain('"/audio"');
    // Audio is fetched only by the on-demand loader, after a press of play, a timestamp or a topic.
    expect(script.match(/fetch\(/g)).toHaveLength(1);
    expect(script).toContain('"Play recording"');
    expect(one).not.toMatch(/<link|@import|url\(|https?:\/\/(?!www\.w3\.org\/2000\/svg)/);
  });
});

describe("encrypted meeting audio", () => {
  const audioFor = (meeting: string) => `/api/v1/shares/${meeting}/audio`;
  const sealed = (n: number) => crypto.getRandomValues(new Uint8Array(n));
  const upload = (token: string | null, meeting: string, body: BodyInit, headers: Record<string, string> = {}) =>
    call(audioFor(meeting), {
      method: "PUT",
      headers: {
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        "Content-Type": "application/octet-stream",
        ...(body instanceof Uint8Array ? { "Content-Length": String(body.byteLength) } : {}),
        ...headers,
      },
      body,
    });
  const share = async (token: string, meeting: string) => {
    const res = await call(`/api/v1/shares/${meeting}`, bearer(token, { method: "PUT", body: btoa("stand-in for a sealed meeting snapshot") }));
    expect(res.status).toBe(200);
    return (await res.json<{ slug: string }>()).slug;
  };
  const stream = (...chunks: Uint8Array[]) =>
    new ReadableStream<Uint8Array>({ start(c) { for (const chunk of chunks) c.enqueue(chunk); c.close(); } });

  it("requires a token and an active link, checks size, and serves the exact bytes privately", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const b = await seedUserWithToken(env.DB, "b");
    const meeting = crypto.randomUUID();
    const bytes = sealed(4096);
    expect((await upload(null, meeting, bytes)).status).toBe(401);
    expect((await upload(a, "not-a-meeting", bytes)).status).toBe(400);
    const none = await upload(a, meeting, bytes);
    expect(none.status).toBe(404);
    expect(await none.json()).toMatchObject({ error: "no_active_share" });

    const slug = await share(a, meeting);
    const tooLarge = await upload(a, meeting, sealed(16), { "Content-Length": String(maxShareAudioBytes + 1) });
    expect(tooLarge.status).toBe(413);
    expect(await tooLarge.json()).toMatchObject({ error: "audio_too_large" });
    expect((await upload(a, meeting, sealed(28))).status).toBe(400);
    expect((await upload(a, meeting, stream(sealed(10), sealed(18)))).status).toBe(400);
    expect((await upload(a, meeting, bytes, { "Content-Type": "audio/mp4" })).status).toBe(415);
    expect((await call(`/share/${slug}/audio`)).status).toBe(404);

    const ok = await upload(a, meeting, bytes);
    expect(ok.status).toBe(200);
    expect(await ok.json()).toEqual({ bytes: 4096 });
    expect((await env.MEDIA.head(shareAudioKey(slug)))?.httpMetadata?.contentType).toBe("application/octet-stream");
    const res = await call(`/share/${slug}/audio`);
    expect(res.status).toBe(200);
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(bytes);
    expect(Object.fromEntries(res.headers)).toMatchObject({
      "content-type": "application/octet-stream",
      "content-length": "4096",
      "cache-control": "private, no-store",
      "referrer-policy": "no-referrer",
      "x-content-type-options": "nosniff",
      "cross-origin-resource-policy": "same-origin",
    });
    expect(res.headers.get("X-Robots-Tag")).toContain("noindex");
    expect((await call("/share/not-a-slug/audio")).status).toBe(404);

    // A body without Content-Length is read up to the limit and stored the same way.
    const streamed = await upload(a, meeting, stream(bytes.slice(0, 1000), bytes.slice(1000)));
    expect(streamed.status).toBe(200);
    expect(await streamed.json()).toEqual({ bytes: 4096 });
    expect(new Uint8Array(await (await call(`/share/${slug}/audio`)).arrayBuffer())).toEqual(bytes);

    // Another account can't reach this link: its upload needs its own link, which has its own slug.
    expect((await upload(b, meeting, sealed(64))).status).toBe(404);
    const theirs = await share(b, meeting);
    expect((await upload(b, meeting, sealed(64))).status).toBe(200);
    expect(new Uint8Array(await (await call(`/share/${slug}/audio`)).arrayBuffer())).toEqual(bytes);
    expect((await (await call(`/share/${theirs}/audio`)).arrayBuffer()).byteLength).toBe(64);
    expect((await call(`/api/v1/shares/${meeting}`, bearer(b, { method: "DELETE" }))).status).toBe(200);
    expect((await call(`/share/${theirs}/audio`)).status).toBe(404);
    expect((await call(`/share/${slug}/audio`)).status).toBe(200);
  });

  it("deletes the audio when the link is replaced or revoked", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const meeting = crypto.randomUUID();
    const first = await share(a, meeting);
    expect((await upload(a, meeting, sealed(256))).status).toBe(200);
    const second = await share(a, meeting);
    expect((await call(`/share/${first}/audio`)).status).toBe(404);
    expect(await env.MEDIA.head(shareAudioKey(first))).toBeNull();
    expect((await call(`/share/${second}/audio`)).status).toBe(404);
    expect((await upload(a, meeting, sealed(256))).status).toBe(200);
    expect((await call(`/share/${second}/audio`)).status).toBe(200);
    expect((await call(`/api/v1/shares/${meeting}`, bearer(a, { method: "DELETE" }))).status).toBe(200);
    expect((await call(`/share/${second}/audio`)).status).toBe(404);
    expect(await env.MEDIA.head(shareAudioKey(second))).toBeNull();
    expect((await upload(a, meeting, sealed(256))).status).toBe(404);
  });

  it("hides expired audio and the hourly cleanup removes it and orphans", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const b = await seedUserWithToken(env.DB, "b");
    const meeting = crypto.randomUUID();
    const expired = await share(a, meeting);
    expect((await upload(a, meeting, sealed(128))).status).toBe(200);
    const kept = await share(b, meeting);
    expect((await upload(b, meeting, sealed(128))).status).toBe(200);
    const orphan = shareAudioKey("o".repeat(43));
    await env.MEDIA.put(orphan, sealed(64));

    await env.DB.prepare("UPDATE meeting_shares SET expires_at=1 WHERE slug=?1").bind(expired).run();
    expect((await call(`/share/${expired}/audio`)).status).toBe(404);
    expect((await upload(a, meeting, sealed(128))).status).toBe(404);
    expect(await env.MEDIA.head(shareAudioKey(expired))).not.toBeNull();

    await handler.scheduled(createScheduledController(), env);
    expect(await env.MEDIA.head(shareAudioKey(expired))).toBeNull();
    expect(await env.MEDIA.head(orphan)).toBeNull();
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM meeting_shares WHERE slug=?1").bind(expired).first()).toEqual({ n: 0 });
    expect((await call(`/share/${kept}/audio`)).status).toBe(200);
  });

  it("is removed with the account", async () => {
    const a = await seedUserWithToken(env.DB, "a");
    const meeting = crypto.randomUUID();
    const slug = await share(a, meeting);
    expect((await upload(a, meeting, sealed(128))).status).toBe(200);
    expect((await call("/api/v1/account", bearer(a, { method: "DELETE" }))).status).toBe(200);
    expect(await env.MEDIA.head(shareAudioKey(slug))).toBeNull();
    expect((await call(`/share/${slug}/audio`)).status).toBe(404);
  });

  it("stops reading a body without a length once it passes the limit", async () => {
    const chunk = new Uint8Array(10);
    expect(await readChunksLimited(stream(chunk, chunk, chunk), 25)).toBeNull();
    expect((await readChunksLimited(stream(chunk, chunk, chunk), 30))?.length).toBe(3);
  });
});
