# Meeting intelligence

After a meeting's transcript is ready, OpenScribe asks Claude Code for a structured summary: topics with
time ranges, decisions, action items with owners and due dates, open questions, a parking lot, follow-up
email drafts, sentiment and energy cues, and links back into the audio. Talk time, attendance, speaker
turns, audio cues and language tags are measured on the Mac and never guessed by the model.

None of this gates recording or transcription. The existing language-model summary still runs. When
Claude Code is missing, signed out or unreachable, the meeting waits in a queue and the rest of the app
works as before.

## How Claude Code is controlled

OpenScribe talks to Claude Code **only through ACP** (Agent Client Protocol), using the official
`@agentclientprotocol/claude-agent-acp` adapter. It never runs the `claude` CLI, reads its output, or
uses any undocumented interface.

```
OpenScribe ──stdio JSON-RPC (ACP)──▶ claude-agent-acp ──▶ Claude Code (user's own login)
     ▲                                     │
     └──── stdio MCP ◀── openscribe-mcp --evidence <meeting>/ai   (read-only evidence tools)
```

- `initialize` (protocol 1, client can read files, cannot write) → `session/new` with the meeting's `ai/`
  folder as `cwd`, the evidence MCP server, and `_meta.claudeCode.options.disallowedTools` (Bash, Write,
  Edit, WebFetch, WebSearch, Task and friends) → `session/prompt`.
- Every `session/request_permission` is answered by `PermissionPolicy`: reads inside the meeting folder
  and the evidence server's own `mcp__openscribe-evidence__…` tools are allowed; everything else is rejected.
  A tool is recognized by the name the agent gives it, in the request or when it announced the call, never by
  its title.
  `fs/read_text_file` only serves `transcript.json`, `transcript.md` and `context.json`.
- The adapter does not accept audio, so audio stays local. What the model gets from the audio is evidence
  computed on the Mac: speaker turns, overlaps, silences and loudness changes, served by MCP tools
  (`transcript_window`, `speaker_turns`, `audio_cues`, `search_meetings`).

Code: `Sources/OpenScribeInsights/Harness/` (harness-neutral `Harness` / `HarnessSession` protocols;
Claude Code is the first `ACPAgentDefinition`). Another ACP agent can be added by writing a new
definition; nothing else changes.

### Choosing the agent and model

- **Agent** (Settings → Meetings & AI): Claude Code is the default. "Custom ACP agent" takes any command
  that speaks ACP over stdio (name, command, arguments), so other harnesses work without code changes.
  `AgentRegistry` builds the harness; unknown ids fall back to Claude Code. The unavailable messages name
  the agent in use ("Claude Code not detected…" by default).
- **Model and effort** use ACP session config options: the agent lists them on `session/new` and
  OpenScribe sets them with `session/set_config_option`, so the pickers show whatever the agent offers.
  Claude Code (adapter 0.115.0) offers Default (Opus 5.5), Opus 5.5, Sonnet 5.5, Haiku 5.5, Fable 5.2 and
  older models, plus Effort (Low → Max). "Default" leaves the agent's own choice. A value the agent doesn't
  offer is skipped, never fatal. The summary records the model that wrote it ("Claude Code · Haiku 5.5").
- Claude Code sessions are also set to the adapter's ask-first mode, so every permission request reaches
  OpenScribe's `PermissionPolicy` instead of the adapter's auto mode.
- Sign-in is checked with ACP's `auth/status` when the agent advertises it (the adapter opens sessions
  without a login and would otherwise fail only at the first prompt).

### Borrowed from T3 Code (MIT, commit 282678e)

| OpenScribe | T3 Code pattern |
| --- | --- |
| `ACPConnection` (JSON-RPC over stdio, pending requests by id) | `packages/effect-acp/src/protocol.ts` |
| Permission reply `{outcome:{outcome:"selected", optionId}}` | `packages/effect-acp/src/_generated/schema-v1.gen.ts` (`RequestPermissionOutcome`) |
| Spawning the agent with an explicit PATH, auth retry, `session/cancel` | `packages/provider-acp/src/server/AcpSessionRuntime.ts` (spawn ~1282–1323, auth 2428–2470, cancel 2651–2682) |
| Availability probe with a disposable session and timeout | `packages/provider-acp-registry/src/server/probe.ts:522+` |
| Failure classification | `packages/provider-core/src/server/failure.ts:195–208` |
| Linear personal key without `Bearer`, `issueCreate` | `packages/issue-tracker-linear/src/server/LinearApi.ts:251+` |
| Jira project search, createmeta, POST issue, errors | `packages/issue-tracker-jira/src/server/JiraApi.ts` |

## When Claude Code isn't available

Checked before every session (a disposable probe) and again after any failure partway through.

| Case | Message | What happens |
| --- | --- | --- |
| Adapter or Node not found | Claude Code not detected. Install it to enable AI summaries. | Meeting waits; checked again when the app becomes active or the Mac wakes. |
| Adapter reports auth required | Claude Code isn't logged in. Log in to enable AI summaries. | Same. |
| Won't start, times out, or drops partway | Couldn't reach Claude Code. AI summary will retry. | Retries after 30 s, 2 min, 10 min, 30 min, 1 h, then waits for Retry. |

The transcript, audio and basic summary are always kept. The queue is saved in
`MeetingMemory/summary-queue.json` and survives restarts. The messages appear at the top of the meeting's
Summary tab and in Settings → Meetings & AI.

Setup for the user (free, uses their existing Claude subscription):

```
npm install -g @agentclientprotocol/claude-agent-acp
claude    # log in once, in a terminal
```

**Open question:** the adapter accepts `--hide-claude-auth`. OpenScribe doesn't pass it today. If
OpenScribe is given to other people, decide whether to pass it so the adapter never offers its own login.

## Pipeline for one meeting

1. Transcript ready → `MeetingIntelligence.enqueue` (`MeetingController.onTranscriptReady`).
2. `MeetingDiarizer` (FluidAudio 0.18.4, on device) finds speaker turns per track and a voice embedding
   per speaker. M1… are microphone voices, S1… are system-audio voices. The main microphone voice is the
   user.
3. Stored voiceprints (`MeetingMemory/voiceprints.json`, mode 0600, cosine ≥ 0.72 with a 0.05 margin)
   name known voices. Naming a voice in the app saves its print if "remember voices" is on.
4. `LanguageTagger` tags each entry (Devanagari, Kannada, Tamil, Telugu scripts; romanized Hindi and
   Kannada words; NaturalLanguage on macOS). Summaries are written in the chosen language; quotes stay as
   spoken.
5. Carry-over: open action items and questions from earlier meetings with the same people, and topic
   threads that look related.
6. Redaction (on by default): phone numbers, cards (Luhn), Aadhaar (Verhoeff), PAN, IBAN, passwords and
   keys, and custom terms become `[phone 1]`-style placeholders before anything leaves the Mac. The map
   stays in `ai/.redactions.json` and values are restored in the saved summary.
7. ACP session → JSON reply → lenient parse → one repair turn if needed → restore redactions, add talk
   time, attendance and language → `ai/insights.json`.
8. Memory (`MeetingMemory/memory.json`) ingests items, threads and decisions; decisions go to Obsidian.

## Connectors

- **Tickets (action items only):** Linear, Jira, Plain, each connected by pasting an API key (Linear
  personal API key; Jira site + email + API token; Plain API key). No OAuth app, registration or
  verification is needed. `MeetingIntelligence.connect` checks the key with one read-only call (Linear
  `viewer`, Jira `/rest/api/3/myself`, Plain `myWorkspace`) and saves it only if the platform accepts it.
  If OAuth sign-in is added later, the API key stays as the fallback.
   `TicketDraft` can only be made from an action
  item, so decisions and questions can't reach a ticket platform. Every ticket needs the user to confirm
  it. A ref that already has a ticket is never created twice. Keys live in CredentialStore under
  `ticket.linear`, `ticket.jira`, `ticket.plain`.
- **Decision log:** Obsidian (see `docs/DECISIONS.md`). Notion is planned, not built.

## What was verified where

On Linux (this repo's CI host can do the same): the `OpenScribeInsights` target and its tests, which
cover ACP framing, all three unavailable cases (with a scripted agent), the stall watchdog, the retry
queue and restart, parsing, redaction, language tagging, talk time, attendance, cues, voiceprints, memory,
briefs, search, Obsidian output, the evidence server and ticket request shapes.

Only on a Mac:

- [x] `swift build` of the app target (AppKit, AVFoundation, EventKit, FluidAudio) and `swift test`
      (MacBook Air, macOS 26.3, Swift 6.2.1).
- [x] Adapter installed; live ACP probes report ready, not signed in, and unreachable when the adapter dies
      partway. One real summary with Haiku: "Claude Code · Haiku 5.5", phone number redacted.
- [ ] Install the adapter and log in; record a 2-minute call with two people; check `ai/insights.json`
      appears and topics cover the meeting without gaps.
- [ ] Uninstall or rename `claude-agent-acp`, record a meeting → it waits with "not detected"; reinstall,
      bring the app to the front → it runs.
- [ ] Log out of Claude Code → "isn't logged in"; log in → runs on next activation.
- [ ] Kill the adapter process during a summary → "Couldn't reach Claude Code"; retried after 30 s.
- [ ] First run downloads the diarization models; second meeting reuses them.
- [ ] Name a voice, record again with the same person → named automatically.
- [ ] Hindi/English mixed meeting → summary in English, quotes as spoken.
- [ ] Obsidian vault set → `Decisions/<date> <title>.md` and `Decision Log.md` written; edits outside the
      managed block survive a re-summary.
- [ ] Settings → Model: pick Haiku, summarize a meeting → `generatedBy` says "Claude Code · Haiku 5.5".
- [ ] Paste a wrong Linear key → refused, not saved; paste the right one → "Connected as <name>".
- [ ] Linear/Jira with a test project: create one ticket from an action item; click Create twice quickly →
      one ticket. Plain needs a real workspace to confirm its GraphQL shapes.
- [ ] Click an `openscribe://meeting/<id>?t=…` link in Obsidian → app plays from that moment.
