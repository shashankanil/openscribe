# OpenScribe

Find the meeting where your team made a decision, check what someone said and pull together the next steps. This connector reads the library synced from OpenScribe for macOS. It cannot edit notes, send messages or create tickets.

## Connect

1. Open [OpenScribe for Mac](https://github.com/shashankanil/openscribe/releases/latest) and sign in with Google in the cloud settings. Turn on **Sync notes and meetings** and select **Sync now**.
2. In Claude, add OpenScribe using `https://openscribe-cloud.shashankmay6.workers.dev/mcp` as the custom connector URL. In Claude Code, enable the plugin and use `/mcp` to authenticate.
3. Review access and use the same Google account. File access is optional. Enable it only if you want Claude to see synced screenshots and recordings. Anyone with a generated file link can use it for up to an hour.

## Try it

- Which decisions did we record in the last two weeks? Include the meeting titles and dates.
- Find my latest onboarding review and check the transcript for follow-ups.
- What should I prepare for my next meeting with Mira based on past meetings?

If results are missing, verify the Google account and last sync time on your Mac. For file access, check the media switches and reconnect with the file permission selected. Disconnect in Claude to stop access. **Delete cloud data** in OpenScribe removes the synced library and grants while keeping local originals.

[Setup and troubleshooting](https://openscribe-cloud.shashankmay6.workers.dev/) · [Privacy](https://openscribe-cloud.shashankmay6.workers.dev/privacy) · [Terms](https://openscribe-cloud.shashankmay6.workers.dev/terms) · [Support](https://github.com/shashankanil/openscribe/issues)

Please keep private content, credentials and signed links out of public issues.

## Claude Code

To install from a published copy of this repository with the marketplace enabled, run the following command and authenticate in `/mcp`.

```text
/plugin install openscribe --marketplace shashankanil/openscribe
```
