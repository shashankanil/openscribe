import { env, exports } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { issueAppCode, issueAppToken, redeemAppCode } from "../src/app-auth";
import { pkceChallenge, randomToken } from "../src/crypto";
import { changesSince, deleteDocument, upsertDocuments, type BatchResult, type ChangesPage } from "../src/documents";
import { GOOGLE_TOKEN_URL } from "../src/google";
import { BASE, makeDoc, resetDb, seedUser, seedUserWithToken } from "./helpers";

const call = (path: string, init?: RequestInit) => exports.default.fetch(new Request(`${BASE}${path}`, { redirect: "manual", ...init }));
const changes = (token: string, query = "") => call(`/api/v1/documents${query}`, { headers: { Authorization: `Bearer ${token}` } });
const upload = async (token: string, documents: unknown[]) => {
  const res = await call("/api/v1/documents/batch", {
    method: "POST",
    body: JSON.stringify({ documents }),
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
  });
  return (await res.json()) as BatchResult;
};

beforeEach(() => resetDb(env.DB));
afterEach(() => vi.restoreAllMocks());

describe("change feed", () => {
  it("carries a note from one device to another, then its edit and deletion", async () => {
    const phone = await seedUserWithToken(env.DB, "u1");
    const mac = await seedUserWithToken(env.DB, "u1");
    const note = makeDoc({ title: "From the phone", body: "Buy mangoes", tags: ["home"] });
    const created = await upload(phone, [{ ...note, baseRev: 0 }]);
    expect(created.results).toEqual([{ index: 0, id: note.id, status: "accepted", rev: 1 }]);

    const first = (await (await changes(mac)).json()) as ChangesPage;
    expect(first).toMatchObject({ cursor: 1, hasMore: false, documents: [{ ...note, rev: 1 }] });

    await upload(mac, [{ ...note, body: "Buy mangoes and limes", baseRev: 1 }]);
    const second = (await (await changes(phone, "?since=1")).json()) as ChangesPage;
    expect(second.documents).toMatchObject([{ id: note.id, body: "Buy mangoes and limes", rev: 2 }]);

    await deleteDocument(env.DB, "u1", note.id);
    const third = (await (await changes(mac, "?since=2")).json()) as ChangesPage;
    expect(third.documents).toMatchObject([{ id: note.id, deleted: true, title: "", body: "", rev: 3 }]);
    expect(await (await changes(mac, "?since=3")).json()).toMatchObject({ documents: [], cursor: 3, hasMore: false });
  });

  it("pages in revision order without gaps or repeats", async () => {
    await seedUser(env.DB, "u1");
    const docs = Array.from({ length: 7 }, (_, i) => makeDoc({ id: `d${i}` }));
    await upsertDocuments(env.DB, "u1", docs);
    const seen: string[] = [];
    let since = 0;
    for (let more = true; more; ) {
      const page = await changesSince(env.DB, "u1", since, 3);
      seen.push(...page.documents.map((d) => d.id));
      since = page.cursor;
      more = page.hasMore;
    }
    expect(seen).toEqual(docs.map((d) => d.id));
  });

  it("caps a page by size but always returns at least one document", async () => {
    await seedUser(env.DB, "u1");
    const big = "x".repeat(600_000);
    await upsertDocuments(env.DB, "u1", Array.from({ length: 8 }, (_, i) => makeDoc({ id: `d${i}`, transcript: big })));
    const page = await changesSince(env.DB, "u1", 0, 200);
    expect(page.documents).toHaveLength(6);
    expect(page.hasMore).toBe(true);
    expect((await changesSince(env.DB, "u1", page.cursor, 200)).documents).toHaveLength(2);
  });

  it("keeps accounts apart, each with its own revisions", async () => {
    const one = await seedUserWithToken(env.DB, "u1");
    const two = await seedUserWithToken(env.DB, "u2");
    await upload(one, [{ ...makeDoc({ id: "same" }), title: "Private to one", baseRev: 0 }]);
    expect(await (await changes(two)).json()).toMatchObject({ documents: [], cursor: 0 });
    const own = await upload(two, [{ ...makeDoc({ id: "same" }), title: "Private to two", baseRev: 0 }]);
    expect(own.results[0]).toMatchObject({ status: "accepted", rev: 1 });
    expect(await (await changes(one)).json()).toMatchObject({ documents: [{ title: "Private to one" }] });
  });

  it("names a new library after the account's cloud data was deleted", async () => {
    const token = await seedUserWithToken(env.DB, "u1");
    const before = (await (await changes(token)).json()) as ChangesPage;
    expect((await call("/api/v1/account", { method: "DELETE", headers: { Authorization: `Bearer ${token}` } })).status).toBeLessThan(300);
    await new Promise((resolve) => setTimeout(resolve, 5));
    const again = await seedUserWithToken(env.DB, "u1");
    const after = (await (await changes(again)).json()) as ChangesPage;
    expect(after.library).not.toBe(before.library);
  });

  it.each(["?since=-1", "?since=abc", "?since=1.5", "?limit=0", "?limit=201", "?limit=x"])("rejects %s", async (query) => {
    expect((await changes(await seedUserWithToken(env.DB, "u1"), query)).status).toBe(400);
  });

  it("refuses a token that came through a link, which can still upload", async () => {
    await seedUser(env.DB, "u1");
    const old = await issueAppToken(env.DB, "u1");
    expect((await upload(old, [makeDoc()])).accepted).toBe(1);
    const res = await changes(old);
    expect(res.status).toBe(403);
    expect(await res.json()).toMatchObject({ error: "sign_in_again" });
  });

  it("needs an app token", async () => {
    expect((await call("/api/v1/documents")).status).toBe(401);
  });
});

describe("baseRev", () => {
  it("refuses a write based on an old revision, whatever the clock says", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d" });
    await upsertDocuments(env.DB, "u1", [{ ...doc, baseRev: 0 }]);
    await upsertDocuments(env.DB, "u1", [{ ...doc, body: "Mac", baseRev: 1 }]);
    const late = await upsertDocuments(env.DB, "u1", [{ ...doc, body: "Phone", updatedAt: "2099-01-01T00:00:00.000Z", baseRev: 1 }]);
    expect(late).toMatchObject({ accepted: 0, skipped: 1, results: [{ status: "conflict", rev: 2 }] });
    expect((await changesSince(env.DB, "u1", 0, 10)).documents).toMatchObject([{ body: "Mac", rev: 2 }]);
  });

  it("accepts a current write from a device whose clock is behind, and keeps updatedAt moving", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d", updatedAt: "2026-06-01T00:00:00.000Z" });
    await upsertDocuments(env.DB, "u1", [{ ...doc, baseRev: 0 }]);
    const edit = await upsertDocuments(env.DB, "u1", [{ ...doc, body: "Slow clock", updatedAt: "2020-01-01T00:00:00.000Z", baseRev: 1 }]);
    expect(edit.results).toMatchObject([{ status: "accepted", rev: 2 }]);
    expect((await changesSince(env.DB, "u1", 0, 10)).documents).toMatchObject([{ body: "Slow clock", updatedAt: "2026-06-01T00:00:00.001Z" }]);
  });

  it("refuses to create over an existing document or edit a missing one", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d" });
    const reply = await upsertDocuments(env.DB, "u1", [
      { ...doc, baseRev: 0 },
      { ...doc, body: "again", baseRev: 0 },
      { ...makeDoc({ id: "missing" }), baseRev: 4 },
      { id: "broken" },
    ]);
    expect(reply.results).toMatchObject([
      { index: 0, status: "accepted", rev: 1 },
      { index: 1, status: "conflict", rev: 1 },
      { index: 2, status: "conflict", rev: 0 },
      { index: 3, status: "invalid" },
    ]);
    expect((await changesSince(env.DB, "u1", 0, 10)).documents).toHaveLength(1);
  });

  it("still takes uploads from older Macs, which send no baseRev", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d", updatedAt: "2026-06-01T00:00:00.000Z" });
    await upsertDocuments(env.DB, "u1", [doc]);
    const reply = await upsertDocuments(env.DB, "u1", [doc, { ...doc, body: "newer", updatedAt: "2026-06-02T00:00:00.000Z" }]);
    expect(reply.results).toMatchObject([{ status: "stale", rev: 1 }, { status: "accepted", rev: 2 }]);
  });
});

describe("an older Mac beside a two-way device", () => {
  const later = () => new Date(Date.now() + 1000).toISOString();

  it("can't overwrite or bring back what the phone changed, and is told so", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d", updatedAt: "2026-06-01T00:00:00.000Z" });
    await upsertDocuments(env.DB, "u1", [doc]);
    await upsertDocuments(env.DB, "u1", [{ ...doc, body: "Phone", baseRev: 1 }]);
    const mac = await upsertDocuments(env.DB, "u1", [{ ...doc, body: "Old Mac copy", updatedAt: later() }], Date.now() + 5000);
    expect(mac).toMatchObject({ accepted: 0, results: [{ status: "conflict", rev: 2 }], errors: [{ index: 0, id: "d" }] });
    await upsertDocuments(env.DB, "u1", [{ ...doc, deleted: true, baseRev: 2 }]);
    await upsertDocuments(env.DB, "u1", [{ ...doc, updatedAt: later() }], Date.now() + 9000);
    expect((await changesSince(env.DB, "u1", 0, 10)).documents).toMatchObject([{ deleted: true, rev: 3 }]);
  });

  it("isn't locked out by a device with a fast clock", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d", updatedAt: "2099-01-01T00:00:00.000Z" });
    await upsertDocuments(env.DB, "u1", [doc], 1_000_000);
    const edit = await upsertDocuments(env.DB, "u1", [{ ...doc, body: "later", updatedAt: new Date(2_000_000).toISOString() }], 2_000_000);
    expect(edit.accepted).toBe(1);
  });

  it("keeps the feed readable for the largest date a client can send", async () => {
    await seedUser(env.DB, "u1");
    const doc = makeDoc({ id: "d", updatedAt: "+275760-09-13T00:00:00.000Z" });
    await upsertDocuments(env.DB, "u1", [{ ...doc, baseRev: 0 }]);
    await upsertDocuments(env.DB, "u1", [{ ...doc, body: "again", baseRev: 1 }]);
    expect((await changesSince(env.DB, "u1", 0, 10)).documents).toMatchObject([{ body: "again" }]);
  });
});

describe("sign-in with a one-time code", () => {
  const verifier = () => randomToken(48);

  it("never puts the token in the redirect", async () => {
    const secret = verifier();
    const state = randomToken(16);
    const start = await call(
      `/app/login?redirect_uri=openscribe%3A%2F%2Fauth&state=${state}&code_challenge=${await pkceChallenge(secret)}&code_challenge_method=S256`,
    );
    expect(start.status).toBe(302);
    const googleState = new URL(start.headers.get("Location")!).searchParams.get("state")!;
    const claims = { iss: "https://accounts.google.com", aud: env.GOOGLE_CLIENT_ID, sub: "g1", email: "g1@example.com", exp: Math.floor(Date.now() / 1000) + 3600 };
    const original = globalThis.fetch;
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) =>
      (input instanceof Request ? input.url : String(input)) === GOOGLE_TOKEN_URL
        ? Response.json({ id_token: `e30.${btoa(JSON.stringify(claims)).replace(/=+$/, "")}.sig` })
        : original(input, init),
    );
    const done = await call(`/callback?code=c&state=${encodeURIComponent(googleState)}`, {
      headers: { Cookie: start.headers.getSetCookie().map((c) => c.split(";")[0]).join("; ") },
    });
    const redirect = new URL(done.headers.get("Location")!);
    expect(redirect.searchParams.get("state")).toBe(state);
    expect(redirect.searchParams.get("token")).toBeNull();
    expect(redirect.href).not.toContain("osk_");

    const exchange = () =>
      call("/app/token", { method: "POST", body: JSON.stringify({ code: redirect.searchParams.get("code"), verifier: secret }) });
    const res = await exchange();
    expect(res.status).toBe(200);
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const { token } = (await res.json()) as { token: string };
    expect((await changes(token)).status).toBe(200);
    expect((await exchange()).status).toBe(400); // once only
  });

  it.each([
    "&code_challenge=short&code_challenge_method=S256",
    `&code_challenge=${"a".repeat(43)}`,
    `&code_challenge=${"a".repeat(43)}&code_challenge_method=plain`,
    "&code_challenge_method=S256",
  ])("refuses a bad challenge instead of falling back: %s", async (query) => {
    expect((await call(`/app/login?redirect_uri=openscribe%3A%2F%2Fauth&state=abcdefgh12345678${query}`)).status).toBe(400);
  });

  it("refuses the wrong verifier, which also uses the code up", async () => {
    await seedUser(env.DB, "u1");
    const secret = verifier();
    const code = await issueAppCode(env.DB, "u1", await pkceChallenge(secret));
    expect(await redeemAppCode(env.DB, code, verifier())).toBeNull();
    expect(await redeemAppCode(env.DB, code, secret)).toBeNull();
  });

  it("refuses an expired code, and gives two racing requests one token", async () => {
    await seedUser(env.DB, "u1");
    const secret = verifier();
    const challenge = await pkceChallenge(secret);
    expect(await redeemAppCode(env.DB, await issueAppCode(env.DB, "u1", challenge, Date.now() - 121_000), secret)).toBeNull();
    const code = await issueAppCode(env.DB, "u1", challenge);
    const both = await Promise.all([redeemAppCode(env.DB, code, secret), redeemAppCode(env.DB, code, secret)]);
    expect(both.filter(Boolean)).toHaveLength(1);
  });

  it.each(["", "null", "[]", "{", '{"code":1,"verifier":2}'])("answers %j with invalid_grant", async (body) => {
    const res = await call("/app/token", { method: "POST", body });
    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "invalid_grant" });
  });
});
