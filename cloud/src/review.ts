import { r2Key, upsertAttachmentRow } from "./attachments";
import { sha256Hex, timingSafeEqual } from "./crypto";
import { upsertDocuments } from "./documents";
import { upsertUser } from "./google";

// A fixed, synthetic tenant. This login never accepts a user ID, creates an app
// token, or grants access to a Google account. No digest configured = disabled.
export const REVIEW_USER = "openscribe-directory-demo";
export const REVIEW_LOGIN = "reviewer@openscribe.example";
export const REVIEW_KEY = "publishing:review-password-sha256";

export async function checkReviewer(env: Env, form: FormData): Promise<boolean> {
  const password = form.get("password");
  if (form.get("login") !== REVIEW_LOGIN || typeof password !== "string" || password.length < 32 || password.length > 128) return false;
  const digest = await env.OAUTH_KV.get(REVIEW_KEY);
  return !!digest && timingSafeEqual(await sha256Hex(password), digest);
}

export async function prepareSample(env: Env, now = Date.now()) {
  await upsertUser(env.DB, { sub: REVIEW_USER, email: REVIEW_LOGIN, name: "OpenScribe sample library" });
  const date = (days: number) => new Date(now - days * 86400000).toISOString();
  const updatedAt = date(0);
  const result = await upsertDocuments(env.DB, REVIEW_USER, [
    { id: "atlas-planning", title: "Atlas launch planning", kind: "meeting", createdAt: date(3), updatedAt,
      summary: "## Summary\n\nMira and Jules discussed the Atlas pilot.\n\n## Decisions\n\n- Start with 20 pilot teams before broad release.\n- Keep the invite flow manual during the pilot.",
      actionItems: ["Mira: send the pilot invitations on Friday", "Jules: prepare the onboarding checklist"],
      transcript: "[00:12] Mira\nLet's begin with 20 teams. I will send invitations on Friday.\n[00:26] Jules\nI can prepare the onboarding checklist.", durationSeconds: 840 },
    { id: "atlas-review", title: "Atlas onboarding review", kind: "meeting", createdAt: date(1), updatedAt,
      summary: "## Summary\n\nMira reviewed the onboarding flow.\n\n## Decisions\n\n- Remove the billing step from onboarding.",
      actionItems: ["Mira: share the revised flow with Jules"], body: "Repeat the test with five new teams next week.",
      transcript: "[00:10] Mira\nLet's remove the billing step. I'll share the revised flow with Jules.", durationSeconds: 600 },
    { id: "atlas-note", title: "Atlas success measures", kind: "note", createdAt: date(2), updatedAt,
      body: "Measure time to first project and the percentage of teams that invite a colleague. Target 80% activation." },
  ]);
  if (result.errors.length) throw new Error("Unable to prepare sample documents");
  const png = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), c => c.charCodeAt(0));
  const sha256 = [...new Uint8Array(await crypto.subtle.digest("SHA-256", png))].map(b => b.toString(16).padStart(2,"0")).join("");
  await env.MEDIA.put(r2Key(REVIEW_USER, "atlas-note", "sample"), png, { sha256 });
  await upsertAttachmentRow(env.DB, REVIEW_USER, { documentId: "atlas-note", id: "sample", kind: "screenshot",
    contentType: "image/png", bytes: png.length, sha256, createdAt: now, durationSeconds: 0, caption: "Sample image for testing file access" });
}
