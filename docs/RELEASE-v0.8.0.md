OpenScribe v0.8.0 adds meeting intelligence: after a meeting, Claude Code writes a structured summary you can act on. It also fixes the floating pill on Macs with more than one display.

### Meeting intelligence

- **A summary you can navigate.** A TL;DR with the line that mattered most, then a timeline of the topics discussed. Click a topic to read it, or press **Play from** to hear that moment.
- **Actions tab.** Action items with owners and due dates, decisions, open questions and parked topics. Each has a link back to the moment in the recording. Items left open come back in the next meeting with the same people.
- **Tickets, with your say-so.** Turn an action item into a Linear, Jira or Plain ticket. You review every ticket before it's created, and decisions never go to ticket tools. Connect a tool by pasting its API key in Settings → Meetings & AI; there's no app to register.
- **Decision log.** Decisions can be written to your Obsidian vault, one note per meeting plus a running log.
- **Who said what.** Talk time per speaker, measured on your Mac. Name a voice once and later meetings recognize it; the voice is kept only on this Mac.
- **Follow-up drafts.** Short emails per topic, ready to copy or open in Mail. OpenScribe never sends email.
- **Your choice of model.** Settings → Meetings & AI lists the models Claude Code offers. Pick Haiku for faster summaries that use less of your plan. Other agents that speak the Agent Client Protocol work too.

#### Setup

Meeting intelligence uses your own Claude Code login, so there's nothing extra to pay for beyond your Claude plan. Install the Claude Code adapter once in Terminal:

```
npm install -g @agentclientprotocol/claude-agent-acp
```

Then make sure Claude Code is signed in (run `claude` once). OpenScribe checks in Settings → Meetings & AI and shows **Ready · signed in** when it can reach Claude Code.

Without Claude Code, everything else works as before and meetings keep their usual summary. Each meeting waits for its AI summary and runs once Claude Code is available.

#### Privacy

- Audio never leaves your Mac for AI summaries. Claude Code gets the transcript and timing details, such as who spoke when.
- Phone numbers, card and bank numbers, Aadhaar, PAN, passwords and keys are replaced with placeholders before anything is sent. You can add your own words to always hide.
- API keys for ticket tools are kept in your Mac's secure store.

### Fixes

- The floating pill now stays on the display it belongs to. On Macs with an external display, it could appear at the far right edge of the wrong screen or vanish off screen.

### Install

OpenScribe 0.6.0 and later update themselves: choose **Install and relaunch** when it's offered, or quit the app to install on the way out. On older versions, download the DMG or ZIP below and replace the app in Applications. Settings, keys, notes and meetings stay where they are.

**After updating, macOS asks again for permissions.** This release has a different signature from earlier ones, so macOS treats it as a new app. Turn OpenScribe back on in System Settings → Privacy & Security → **Accessibility** and **Screen & System Audio Recording**, and allow the microphone when asked. If OpenScribe is already listed, remove it with **−** and add it again. Your settings, API keys, notes and meetings are kept.

Opening a freshly downloaded copy: if macOS says it can't verify the app, go to System Settings → Privacy & Security and click **Open Anyway**.

Requires an Apple silicon Mac running macOS 14 or later. The app is not notarized.
