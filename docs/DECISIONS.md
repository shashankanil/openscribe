# Decision log

Decisions found in meeting summaries are written to a decision store. Only decisions go there; action
items go to ticket platforms (Linear, Jira, Plain) and decisions never do.

## Obsidian: the starter store

Obsidian is the first store because it is local files: no account, no API key, nothing leaves the Mac.

Settings → Meetings & AI → Obsidian vault folder (and a subfolder, `Decisions` by default).

For each summarized meeting OpenScribe writes:

- `Decisions/YYYY-MM-DD <meeting title>.md` with frontmatter (`type: decisions`, meeting id, date,
  attendees) and the meeting's decisions inside
  `<!-- openscribe:decisions:begin -->` … `<!-- openscribe:decisions:end -->`.
- `Decisions/Decision Log.md`, newest meeting first, one block per meeting between
  `<!-- openscribe:meeting:<id>:begin -->` and `…:end -->`, linking to the meeting note.

Each decision has a jump link, `[09:58](openscribe://meeting/<id>?t=598)`, that opens OpenScribe and plays
the audio from that moment.

Re-summarizing a meeting replaces only OpenScribe's managed blocks. Anything you write outside them is
kept. If the vault folder is missing, the summary still finishes and the app shows that the decisions
couldn't be written.

Code: `Sources/OpenScribeInsights/Decisions/DecisionStore.swift` (`DecisionStore` protocol,
`ObsidianDecisionStore`).

## Notion: planned, not built

Notion is the planned extension. It will be another `DecisionStore` (a Notion database with one row per
decision: text, meeting, date, people, topic, jump link) using a Notion integration token stored in
CredentialStore. It is not built yet, and nothing in the app talks to Notion today.
