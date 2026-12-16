// Runs against the production SAMPLE account only. No Google or desktop credentials.
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";

const host = "https://openscribe-cloud.shashankmay6.workers.dev";
const { login, password } = JSON.parse(readFileSync(homedir() + "/.config/openscribe/directory-review.json"));
const request = async (path, options = {}, status = 200) => {
  const response = await fetch(host + path, { ...options, redirect: "manual", signal: AbortSignal.timeout(20000) });
  assert.equal(response.status, status, `${path.split("?")[0]} returned ${response.status}`);
  return response;
};
const redirect_uri = "http://127.0.0.1:31257/callback";
const resource = host + "/mcp";
const jsonPost = (body, headers = {}) => ({ method: "POST", body: JSON.stringify(body), headers: { "Content-Type": "application/json", ...headers } });
const post = (data, headers = {}) => ({ method: "POST", body: new URLSearchParams(data), headers });
const challenge = await request("/mcp", jsonPost({}), 401);
assert.match(challenge.headers.get("www-authenticate"), /resource_metadata/);
const { client_id } = await (await request("/register", jsonPost({
  client_name: "OpenScribe sample check", redirect_uris: [redirect_uri], token_endpoint_auth_method: "none",
}), 201)).json();
const code_verifier = randomBytes(48).toString("base64url");
const state = randomBytes(32).toString("base64url");
const consent = await request("/authorize?" + new URLSearchParams({
  response_type: "code", client_id, redirect_uri, state, scope: "openscribe:read", resource,
  code_challenge: createHash("sha256").update(code_verifier).digest("base64url"), code_challenge_method: "S256",
}));
const html = await consent.text();
assert.ok(html.includes("Connect sample library") && !html.includes("checked"), "Check sample login and permission defaults");
const handle = html.match(/name="handle" value="([^"]+)"/)[1];
const Cookie = consent.headers.getSetCookie().map(c => c.split(";")[0]).join("; ");
const approved = await request("/authorize", post({ handle, decision: "sample", login, password, media: "yes" }, { Cookie }), 302);
const back = new URL(approved.headers.get("location"));
assert.equal(back.origin + back.pathname, redirect_uri);
assert.equal(back.searchParams.get("state"), state);
const tokens = await (await request("/token", post({
  client_id, redirect_uri, code_verifier, resource, grant_type: "authorization_code", code: back.searchParams.get("code"),
}))).json();
let id = 0;
async function rpc(method, params) {
  const response = await request("/mcp", jsonPost({ jsonrpc: "2.0", id: ++id, method, params }, {
    Authorization: "Bearer " + tokens.access_token, Accept: "application/json, text/event-stream", "MCP-Protocol-Version": "2025-06-18",
  }));
  const body = await response.text();
  const { result } = JSON.parse(body.split("\n").filter(line => line.startsWith("data:")).at(-1)?.slice(5) ?? body);
  assert.ok(result && !result.isError, params.name || method);
  return result;
}
const init = await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "openscribe-check", version: "1" } });
console.log("Authenticated", init.serverInfo);
const { tools } = await rpc("tools/list", {});
assert.equal(tools.length, 8);
assert.ok(tools.every(t => t.annotations.readOnlyHint && !t.annotations.destructiveHint && !t.annotations.openWorldHint));
async function call(name, args) {
  const result = await rpc("tools/call", { name, arguments: args });
  if (["search","fetch"].includes(name)) assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
  console.log("OK", name);
  return result.structuredContent;
}
const hit = (await call("search", { query: "activation" })).results[0];
assert.equal(hit.id, "atlas-note");
const doc = await call("fetch", { id: hit.id });
assert.equal(hit.url, doc.url);
assert.ok(doc.text.includes("80%") && !doc.text.includes("/media/"));
assert.ok((await (await request(new URL(hit.url).pathname, post({ login, password }))).text()).includes("80%"));
const recent = await call("list_recent", {});
assert.equal(recent.documents.length, 3);
const meeting = await call("get_meeting", { id: "atlas-review", includeTranscript: true });
assert.ok(meeting.transcript.includes("billing"));
const actions = await call("list_action_items", {});
assert.equal(actions.actionItems.length, 3);
const decisions = await call("list_decisions", { query: "Atlas" });
assert.equal(decisions.meetings.length, 2);
const memory = await call("recall_meetings", { query: "Mira" });
assert.equal(memory.meetings.length, 2);
const file = await call("get_attachment", { documentId: hit.id, id: doc.attachments[0].id });
assert.equal(file.attachment.contentType, "image/png");
console.log("Sample library, consent, citations and all tools passed.");

if (process.argv.includes("--walkthrough")) {
  const cases = JSON.parse(readFileSync(new URL("./openai/.codex-plugin/plugin.json", import.meta.url)))
    .extensions["com.openai"].review.test_cases;
  const results = [
    [hit.title, doc.text.split("\n").find(line => line.includes("80%")), "Private source link opened with sample sign-in."],
    decisions.meetings.flatMap(item => [item.title, ...item.decisions]),
    [meeting.title, meeting.transcript],
    actions.actionItems.map(item => item.text),
    [doc.title, file.attachment.caption, `Returned ${file.attachment.contentType} · ${file.attachment.bytes} bytes`,
      "The signed file link is omitted from this recording."],
  ];
  const walkthrough = cases.positive.map((item, index) => ({ ...item, result: results[index] }));
  const output = JSON.stringify({ walkthrough, negative: cases.negative });
  assert.ok(!output.includes(password) && !output.includes("/media/") && !output.includes(tokens.access_token));
  writeFileSync(new URL("../dist/connectors/sample-results.json", import.meta.url), output);
}
