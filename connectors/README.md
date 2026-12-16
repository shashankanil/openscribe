# OpenScribe connector release guide

## Claude directory

Use the [Claude developer portal](https://claude.ai/directory/manage/new/plugin) and choose the hosted MCP server. The server connects directly, so this route does not depend on a GitHub release of the plugin. The Claude Code package and marketplace in this repository provide a second installation path once published.

| Field | Value |
| --- | --- |
| Name | OpenScribe |
| Category | Productivity |
| Short description | Find notes and decisions |
| Endpoint | `https://openscribe-cloud.shashankmay6.workers.dev/mcp` |
| Transport | Streamable HTTP |
| Authorization | OAuth with dynamic registration, PKCE and `openscribe:read` |
| Setup and support | [Setup guide](https://openscribe-cloud.shashankmay6.workers.dev/) · [GitHub issues](https://github.com/shashankanil/openscribe/issues) |
| Notices | [Privacy](https://openscribe-cloud.shashankmay6.workers.dev/privacy) · [Terms](https://openscribe-cloud.shashankmay6.workers.dev/terms) |
| Icon | [512 × 512 PNG](claude/.claude-plugin/icon.png) |
| Walkthrough | [Sample MCP results](https://openscribe-cloud.shashankmay6.workers.dev/openscribe-walkthrough.mp4) |

### Listing description

Find the meeting where your team made a decision, check the transcript and see who owns each follow-up. OpenScribe searches the notes and meetings you sync from your Mac. Connect with the Google account you use in OpenScribe. Access is read-only. You can separately allow access to synced screenshots and recordings. Unsynced notes stay on your Mac.

### Reviewer instructions

Start a connection, expand **Use a sample account** on OpenScribe's consent screen and enter the dedicated review credentials in that section. Select file access for the image test, then choose **Connect sample library**. No Google login, installation or personal library is needed for sample data. Use the same sample login when opening a sample citation. The sample library resets its example dates on login.

| Example request | Expected result |
| --- | --- |
| What did we decide about Atlas onboarding? | Remove the billing step. The pilot starts with 20 teams. |
| Which Atlas follow-ups belong to Mira? | Send invitations on Friday and share the revised flow with Jules. The checklist belongs to Jules. |
| Find my Atlas activation target and cite the note. | The target is 80%. Open the private citation for Atlas success measures. |
| Check what Mira said in the onboarding review transcript. | She proposed removing billing and sharing the revised flow with Jules. |
| Show the sample screenshot on the Atlas success measures note. | With file permission, return the small test PNG. Without it, no file should be returned. |

The decision tool reads explicit bullets under Decisions headings. For other formats, search for the topic and inspect the source. Meeting recall uses synced summaries and action items. It does not send the local memory database or Obsidian vault to the server.

Provide reviewer credentials only in the portal's private review fields. Use a verified publisher contact and complete any domain challenge shown there. Review the terms with the account owner before acceptance. The local CLI checks and the directory's own review are separate.

## Rebuild and check

From the repository root, run `connectors/package.sh` with Claude Code, Node and zip installed. It validates both Claude manifests and checks the server versions and OAuth URLs before packaging an explicit allowlist. Output goes under `dist/connectors`. Verify using `cd cloud && npm run typecheck && npm test`, then run `node connectors/check-live.mjs` from the root for the deployed sample test.

The live check dynamically registers a loopback client and exercises OAuth, all eight tools and a sample citation. It reads `~/.config/openscribe/directory-review.json` outside the repository, containing `login` and `password`. The sample login is `reviewer@openscribe.example`. Only the SHA-256 hex digest of the random high-entropy password goes in `OAUTH_KV` under `publishing:review-password-sha256`. Removing that key disables new sample sign-ins. Already-issued grants remain scoped to synthetic data. Never include credentials, session cookies, signed media URLs or OAuth tokens in packages, recordings or public issues.

## ChatGPT and Codex

Upload `dist/connectors/openscribe-openai.zip` at [OpenAI Plugins](https://platform.openai.com/plugins) using the verified publisher organization. The ZIP follows the [Codex layout](https://developers.openai.com/plugins/deploy/submission) and includes the OAuth endpoints, icon, support and privacy links, five positive cases, three negative cases and a narrated-by-text walkthrough of actual MCP responses. The video demonstrates the API results, not a ChatGPT screen recording.

Store the exact dashboard challenge in `OAUTH_KV` at `publishing:openai-challenge`. Check `/.well-known/openai-apps-challenge`, then finish verification. The route returns 404 before configuration. Connect with the sample account, scan the tools and exercise each prompt in the intended client. Check source links, the read-only behavior and file permission both ways before requesting review.

## MCP Registry and direct installs

Use `server.json` with the [official publisher](https://modelcontextprotocol.io/registry/quickstart) under the GitHub identity that owns `io.github.shashankanil`. This publishes only server metadata. Check the name and current version before publishing. Claude and OpenAI make independent review decisions.

For a direct Claude Code installation run `claude mcp add --transport http openscribe https://openscribe-cloud.shashankmay6.workers.dev/mcp`. For Codex run `codex mcp add openscribe --url https://openscribe-cloud.shashankmay6.workers.dev/mcp` followed by `codex mcp login openscribe`. Other Streamable HTTP clients can use the same endpoint with OAuth. The Mac app still includes the offline stdio option.
