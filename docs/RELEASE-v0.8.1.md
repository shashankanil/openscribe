OpenScribe v0.8.1 makes AI meeting summaries with Claude Code work reliably. It's also much easier to set up.

### Fixes

- **AI summaries no longer depend on the basic summary.** Before, Claude Code only ran when the basic summary was also on for that meeting. If you had turned off "summarize meetings", or a calendar meeting was recorded without auto-summary, Claude Code was never asked. AI summaries now follow only their own switch in Settings → Meetings & AI.
- **No more meetings stuck on "AI summary queued".** A meeting that finished while another was being summarized waited until you switched back to OpenScribe. It now runs straight after the first.
- **Summaries can't get held up by speaker detection.** The first AI summary downloads the speaker-detection models. If that download is slow, the summary now goes ahead without speaker detail after a few minutes instead of waiting.

### Easier setup

- **One-click setup.** If Claude Code's adapter isn't installed, click **Set up** in Settings → Meetings & AI, or on the meeting's banner. OpenScribe installs the adapter into its own folder: no Terminal, no admin password. It needs Node.js 22 or later (`brew install node`, or from nodejs.org), and it tells you if Node.js is missing or too old. Claude Code itself still needs to be signed in: run `claude` once.
- **Get an AI summary for older meetings.** Meetings recorded before AI summaries, or while they were off, now show **Get AI summary** on their Summary tab.

### Install

OpenScribe 0.6.0 and later update themselves: choose **Install and relaunch** when it's offered, or quit the app to install on the way out. On older versions, download the DMG or ZIP below and replace the app in Applications. Settings, keys, notes and meetings stay where they are.

**After updating, macOS may ask again for permissions.** Turn OpenScribe back on in System Settings → Privacy & Security → **Accessibility** and **Screen & System Audio Recording**, and allow the microphone when asked. If OpenScribe is already listed, remove it with **−** and add it again. Your settings, API keys, notes and meetings are kept.

Opening a freshly downloaded copy: if macOS says it can't verify the app, go to System Settings → Privacy & Security and click **Open Anyway**.

Requires an Apple silicon Mac running macOS 14 or later. The app is not notarized.
