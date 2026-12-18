import type { ConsentDescription } from "@cloudflare/workers-oauth-provider";

export const escapeHtml = (value: string) =>
  value.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);

const STYLE = `
  :root { color-scheme: light dark; --bg:#fbfaf8; --fg:#1d1c1a; --muted:#6b6862; --card:#fff; --line:#e6e2db; --accent:#2f5bea; }
  @media (prefers-color-scheme: dark) { :root { --bg:#161513; --fg:#ecebe8; --muted:#a19d96; --card:#1f1e1b; --line:#34322e; --accent:#8aa6ff; } }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--fg); font:16px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  main { max-width: 680px; margin: 0 auto; padding: 48px 16px 64px; }
  h1 { font-size: 28px; margin: 0 0 8px; letter-spacing: -0.01em; }
  h2 { font-size: 18px; margin: 32px 0 8px; }
  p, li { color: var(--fg); }
  input:not([type=checkbox]) { display:block; width:100%; padding:9px; border:1px solid var(--line); border-radius:6px; font:inherit; }
  summary { cursor:pointer; }
  .muted { color: var(--muted); }
  code, .url { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 14px; }
  .url { display:block; padding:12px 14px; background:var(--card); border:1px solid var(--line); border-radius:8px; overflow-wrap:anywhere; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:12px; padding:20px; }
  a { color: var(--accent); }
  button { font: inherit; padding: 10px 18px; border-radius: 8px; border: 1px solid var(--line); background: var(--card); color: var(--fg); cursor: pointer; }
  button.primary { background: var(--accent); border-color: var(--accent); color: #fff; }
  .warn { border-left: 3px solid #d98b00; padding-left: 12px; }
  .downloads { display:flex; flex-wrap:wrap; gap:10px; margin: 20px 0 8px; }
  a.button { display:inline-block; text-decoration:none; padding: 10px 18px; border-radius: 8px; border: 1px solid var(--line); background: var(--card); color: var(--fg); font-weight: 600; }
  a.button.primary { background: var(--accent); border-color: var(--accent); color: #fff; }
`;

function page(title: string, body: string): string {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title><style>${STYLE}</style></head>
<body><main>${body}</main></body></html>`;
}

export const HTML_HEADERS = {
  "Content-Type": "text/html; charset=utf-8",
  "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
};

/** Always the newest Android build: each GitHub release attaches it under this fixed name. */
export const ANDROID_DOWNLOAD_URL = "https://github.com/shashankanil/openscribe/releases/latest/download/OpenScribe-Android.apk";

export function landingPage(publicUrl: string, downloadUrl: string): string {
  const mcp = `${publicUrl}/mcp`;
  return page(
    "OpenScribe Cloud",
    `<h1>OpenScribe Cloud</h1>
<p class="muted">Ask Claude, ChatGPT and other AI assistants about your OpenScribe notes and meetings.</p>
<div class="downloads">
  <a class="button primary" href="${escapeHtml(downloadUrl)}">Download for macOS</a>
  <a class="button" href="${ANDROID_DOWNLOAD_URL}">Download for Android</a>
</div>
<p class="muted">The Android app pairs with OpenScribe on your Mac (Settings → Phone): hold to dictate into your Mac, and share the clipboard both ways. Open this page on your phone and tap Download for Android, or scan the code under Phone on your Mac.</p>

<h2>1. Turn on sync in the app</h2>
<p>Install <a href="${escapeHtml(downloadUrl)}">OpenScribe for macOS</a>, open Settings, and sign in with Google under Cloud sync. Turn on Sync notes and meetings. Screenshots and recordings have separate switches. Older apps may start syncing immediately after sign-in. Update before connecting.</p>

<h2>2. Connect your assistant</h2>
<p>Use this MCP server URL. You'll be asked to sign in with the same Google account.</p>
<code class="url">${escapeHtml(mcp)}</code>
<ul>
  <li><strong>Claude (claude.ai or Claude Desktop)</strong>: Settings → Connectors → Add custom connector → paste the URL.</li>
  <li><strong>ChatGPT</strong>: Settings → Apps &amp; Connectors → Advanced → Developer mode, then Create → paste the URL, authentication OAuth.</li>
  <li><strong>Claude Code</strong>: <code>claude mcp add --transport http openscribe ${escapeHtml(mcp)}</code>, then run <code>/mcp</code> to sign in.</li>
</ul>

<h2>What assistants can do</h2>
<p>Assistants can search synced notes, read summaries and transcripts, find decisions and list follow-ups. They cannot edit or delete your library. A separate permission lets an assistant view synced screenshots and retrieve recording links.</p>
<h2>Try asking</h2>
<ul><li>What decisions did we make in the last 14 days?</li>
<li>List my follow-ups from this week and cite the meetings.</li>
<li>What should I know before my next onboarding review?</li></ul>
<p><a href="/openscribe-walkthrough.mp4">Watch the sample library walkthrough</a> (63 seconds, synthetic meetings)</p>
<h2>Troubleshooting</h2>
<p>For missing results, check that the Google accounts match and select Sync now on your Mac. For missing files, check the media switches and reconnect with file access. To revoke access, disconnect OpenScribe in your assistant. To erase your synced library and revoke all grants, select Delete cloud data in OpenScribe.</p>
<p><a href="https://github.com/shashankanil/openscribe/issues">Get support on GitHub</a>. Leave private notes, links and tokens out of public reports.</p>

<p class="muted">Prefer to keep everything on your Mac? The app also ships a local MCP server that works offline.</p>
<p class="muted"><a href="/privacy">Privacy</a> · <a href="/terms">Terms</a></p>`,
  );
}

export function privacyPage(): string {
  return page(
    "Privacy · OpenScribe Cloud",
    `<h1>Privacy</h1>
<p class="muted">OpenScribe Cloud is an optional companion to the OpenScribe app for macOS.</p>
<h2>What we store</h2>
<ul>
  <li><strong>Your Google account basics</strong>: your Google account ID, email address and name, used only to sign you in and keep your data separate from everyone else's. We request only the <code>openid</code>, <code>email</code> and <code>profile</code> scopes.</li>
  <li><strong>Documents you choose to sync</strong>: the notes and meeting summaries, transcripts and action items that the app uploads after you turn on Cloud sync. Older versions of the Mac app start syncing text when you sign in.</li>
  <li><strong>Optional media</strong> includes day note screenshots and meeting recordings, captions, file sizes and timestamps. Older app versions enabled media automatically. The updated cloud service requires an explicit opt-in from the app for new uploads.</li>
  <li><strong>Phone Link</strong> stores paired device identifiers, names, token hashes and temporary encrypted clipboard images when used.</li>
  <li><strong>Sessions</strong>: tokens for the app and for AI assistants you connect. App tokens are stored only as one-way hashes.</li>
</ul>
<h2>How it is used</h2>
<p>Your documents are returned only to you: to the app, and to AI assistants you connect yourself through the MCP connector, after you sign in with the same Google account. Connected assistants get read-only access. We don't sell your data, use it for advertising, or use it to train models.</p>
<h2>Where it lives</h2>
<p>Cloudflare processes requests and stores account data, documents and sessions in D1 and KV, and files in private R2 storage. Google processes sign-in. Connected assistants receive the content they request under their own privacy policies. If you grant file access, they can also see synced screenshots and recordings. Anyone with a signed media link can open it for up to one hour. Document citations require sign-in.</p>
<h2>Shared meetings</h2>
<p>Creating a meeting link sends an encrypted snapshot of the sections you choose, independent of library sync. The snapshot can optionally include the meeting audio, also encrypted with the link’s key. We store the encrypted snapshot and audio, meeting ID, account ID and expiration. The decryption key is in the link. Anyone with the full link can read, play and save a copy. Links expire after seven days and can be replaced or revoked in the meeting. The encrypted audio is deleted when its link expires, is replaced or is revoked. Editing or deleting the local meeting does not update the snapshot. Revoke before deleting locally. Deleting your cloud account removes its shares.</p>
<h2>Retention and deletion</h2>
<p>We keep your account and synced library until you delete them. Synced deletions remove document contents and related media, retaining an ID and timestamps to prevent stale uploads. Phone Link clipboard images expire after two days. Assistant access tokens last one hour and refresh tokens expire after 60 idle days or one year. App sessions last until revoked.</p>
<p>Pausing sync or signing out stops uploads but leaves existing cloud data and assistant grants in place. Disconnect in your assistant to stop its access. In OpenScribe settings, Delete cloud data removes your cloud account, documents, files, phone pairings and grants. Local originals and copies already received by an assistant are separate. Use that provider’s controls to remove its copies.</p>
<h2>Contact</h2>
<p>Questions: open an issue at <a href="https://github.com/shashankanil/openscribe/issues">github.com/shashankanil/openscribe</a>.</p>`,
  );
}

export function termsPage(): string {
  return page(
    "Terms · OpenScribe Cloud",
    `<h1>Terms of service</h1>
<p>OpenScribe Cloud is provided free of charge, as is, without warranties of any kind. It may change or be discontinued, so keep your own copy of anything important: your library always remains on your Mac.</p>
<p>You are responsible for the content you sync and for having permission to record and store it, including meeting recordings and transcripts that involve other people.</p>
<p>Don't use the service to break the law, to attack or overload it, or to access anyone else's data. Accounts that do may be removed.</p>
<p>You can stop using the service and delete your data at any time from the app (Settings → Cloud sync → Delete cloud data). See also the <a href="/privacy">privacy notice</a>.</p>`,
  );
}

const sampleFields = `<p><label>Sample account<input name="login" type="email" required autocomplete="off"></label></p>
<p><label>Sample password<input name="password" type="password" required autocomplete="off"></label></p>`;
const mediaField = `<p><label><input type="checkbox" name="media" value="yes"> Also allow access to synced screenshots and meeting recordings</label></p>`;

export function samplePage(): string {
  return page("OpenScribe sample", `<h1>Open sample document</h1><form method="post">${sampleFields}<button>View document</button></form>`);
}

export function consentPage(details: ConsentDescription, handle: string, sample = false): string {
  const name = escapeHtml(details.clientName);
  const origin = details.clientDomain
    ? `Published by <strong>${escapeHtml(details.clientDomain)}</strong>.`
    : "This app registered itself, so its name isn't verified.";
  return page(
    `Connect ${details.clientName} to OpenScribe`,
    `<div class="card">
<h1>Allow ${name} to read your OpenScribe notes?</h1>
<p>${origin} Access will be sent to <strong>${escapeHtml(details.redirectHost)}</strong>.</p>
${details.redirectIsLoopback ? '<p class="warn"><strong>This sends access to an app on your computer.</strong> Continue only if you just started connecting from it.</p>' : ""}
<p>${name} can search and read all synced notes, summaries, decisions, action items and transcripts, including future updates. It cannot change or delete anything.</p>
<p>File access is optional. Anyone with a generated file link can open it for up to one hour. Disconnect in your assistant to stop access. <a href="/privacy" target="_blank" rel="noopener">Privacy notice</a></p>
<form method="post" action="/authorize">
  <input type="hidden" name="handle" value="${escapeHtml(handle)}">
  ${mediaField}
  <p><button class="primary" name="decision" value="approve">Continue with Google</button> <button name="decision" value="deny">Cancel</button></p>
</form>
${sample ? `<details><summary>Use a sample account</summary><p>For directory testing only. Never enter your Google password here.</p>
<form method="post" action="/authorize"><input type="hidden" name="handle" value="${escapeHtml(handle)}">
${sampleFields}${mediaField}<button name="decision" value="sample">Connect sample library</button></form></details>` : ""}
</div>`,
  );
}

export function errorPage(message: string): string {
  return page("OpenScribe Cloud", `<div class="card"><h1>Something went wrong</h1><p>${escapeHtml(message)}</p></div>`);
}

export function documentPage(title: string, markdown: string): string {
  return page(title || "OpenScribe", `<p class="muted">OpenScribe · Private document</p>
<pre style="white-space:pre-wrap;overflow-wrap:anywhere;font:inherit">${escapeHtml(markdown)}</pre>`);
}
