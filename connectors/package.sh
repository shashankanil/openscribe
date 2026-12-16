#!/bin/bash
# Only the listed files are distributable. Never sweep demo secrets or local files into a ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/dist/connectors"
mkdir -p "$out"
claude plugin validate .
claude plugin validate --profile directory ./connectors/claude
node --input-type=module <<'JS'
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
const read = path => JSON.parse(readFileSync("connectors/" + path));
const server = read("server.json");
const claude = read("claude/.claude-plugin/plugin.json");
const plugin = read("openai/.codex-plugin/plugin.json");
const endpoint = server.remotes[0].url;
assert.equal(read("claude/.mcp.json").mcpServers.openscribe.url, endpoint);
const mcp = read("openai/.mcp.json").mcpServers.openscribe;
assert.equal(mcp.url, endpoint);
const auth = mcp.extensions["com.openai"].auth;
assert.equal(auth.client.mode, "dcr");
for (const [field, path] of Object.entries({authorizationUrl:"authorize",registrationUrl:"register",tokenUrl:"token"}))
  assert.equal(auth[field], new URL("/"+path, endpoint).href);
assert.equal(server.version, plugin.version);
assert.equal(server.version, claude.version);
assert.ok(readFileSync("cloud/src/mcp.ts","utf8").includes(`SERVER_VERSION = "${server.version}"`));
assert.ok(plugin.interface.shortDescription.length <= 30);
const cases = plugin.extensions["com.openai"].review.test_cases;
assert.equal(cases.positive.length, 5);
assert.equal(cases.negative.length, 3);
JS
rm -f "$out/openscribe-claude.zip" "$out/openscribe-openai.zip"
(cd connectors/claude && zip -Xq "$out/openscribe-claude.zip" .claude-plugin/plugin.json .claude-plugin/icon.png .mcp.json README.md LICENSE)
(cd connectors/openai && zip -Xq "$out/openscribe-openai.zip" .codex-plugin/plugin.json .mcp.json assets/logo.png)
cp connectors/server.json "$out/server.json"
(cd "$out" && shasum -a 256 openscribe-claude.zip openscribe-openai.zip server.json > SHA256SUMS.txt && shasum -a 256 -c SHA256SUMS.txt)
