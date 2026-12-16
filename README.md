# Atrium

![Atrium: a memory for you and your AI agents, kept as Markdown you own. Two iPad screens: the agent list with tasks for Claude Code, and an answer from Ask Atrium that cites its sources.](assets/hero.png)

Atrium keeps what you capture as plain Markdown, files it into your areas and projects with AI, and lets coding agents read that context, pick up work and record results, with every change reviewable and reversible.

[![App Store](https://img.shields.io/badge/App_Store-live-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://apps.apple.com/de/app/atrium-ai-context/id6778931055)
![Platforms](https://img.shields.io/badge/platforms-iOS_·_iPadOS_·_macOS_26-111111?style=flat-square)
![Swift](https://img.shields.io/badge/Swift_6-SwiftUI_·_SwiftData-F05138?style=flat-square&logo=swift&logoColor=white)
![Tests](https://img.shields.io/badge/tests-123_Swift_Testing-2EA44F?style=flat-square)
![MCP](https://img.shields.io/badge/MCP-stdio_·_25_tools-6E56CF?style=flat-square)

## At a glance

<table>
<tr><td width="150"><strong>Status</strong></td><td>Live on the App Store for iPhone, iPad and Mac, version 2.3 (first release July 2026). German UI. Free, with Atrium Pro as subscription or one-time purchase.</td></tr>
<tr><td width="150"><strong>Role</strong></td><td>Designed and built by Arman Samary: product, UI, vault and sync, AI pipeline, MCP server, backend, release.</td></tr>
<tr><td width="150"><strong>Stack</strong></td><td>One universal SwiftUI app, Swift 6, SwiftData, NaturalLanguage, Vision, Speech, PDFKit, WidgetKit, App Intents. A small TypeScript backend on Convex. RevenueCat and FabBar as packages.</td></tr>
<tr><td width="150"><strong>Size</strong></td><td>About 33k lines of Swift and 4k lines of TypeScript, with 123 tests (December 2026).</td></tr>
<tr><td width="150"><strong>Interesting for</strong></td><td>Reviewable AI edits, undo that respects later user edits, MCP design for agents with write access, local-first data.</td></tr>
</table>

## What it does

- **Capture from anywhere.** Text, links, photos, PDFs, files and voice notes, through the share sheet, widgets, Siri and Shortcuts, the clipboard, or a global shortcut on the Mac. OCR and PDF text extraction run on the device, and voice notes are transcribed with Apple's speech recognition.
- **AI files it for you.** A model assigns each note to an area or project and updates its current state, facts, tasks and decisions. You choose: review every proposal, or let Atrium apply confident ones and ask about the rest.
- **Everything is reviewable.** Proposals, contradictions, finished agent tasks and agent questions wait on the "Today" page. Every applied change has a diff and can be taken back.
- **Agents work from your context.** On the Mac, a local MCP server lets Claude Code, Codex and other clients read projects, take tasks from an agent list, record decisions, and ask you questions instead of guessing. Atrium can also start your agent at a scheduled time.
- **Ask your own knowledge.** Questions are answered from your notes with cited sources. Semantic search runs on the device in German and English.
- **Your files, your sync.** The vault is open Markdown in iCloud Drive. Context packs and hand-off files export a project for any other AI tool.

![Two iPad screens from Atrium: a project overview with its current state, and the review page with an agent result waiting for approval.](assets/gallery.png)

<sub>UI shown in German. Screens from the App Store set for version 2.2, cropped to the app.</sub>

## The hard parts

### 1. The vault is the truth, the database is a cache

**Problem.** Notes must stay readable outside the app, survive iCloud sync between devices, and never get locked into a database format.

**Tried and rejected.** Syncing a database next to the files. Two sync systems with different consistency models drift apart, and an open SQLite file must never travel through iCloud Drive.

**Decision.** Markdown files with YAML front matter are the only source of truth. SwiftData is a derived index that can be rebuilt from the vault at any time, and the semantic index lives outside the vault so it never syncs. Sync applies only the files iCloud reports as added, changed or removed.

**Trade-off.** Every write is a file write with coordination, and the index can briefly lag the files. Tests cover that unfinished states survive a full index rebuild.

### 2. The model proposes, Atrium applies

**Problem.** A language model that edits files directly will sooner or later overwrite something the user wrote, or write outside the place it should.

**Decision.** The model returns typed operations from a closed set of twelve (`append_fact`, `create_decision`, `create_task`, …). A validator rejects unknown types and targets, never writes outside the vault, lets a manual choice of area or project win over the model, skips near-duplicate tasks and decisions, and turns contradictions into a question ("What is right?") instead of an overwrite. Below a confidence of 0.6, Atrium asks even in auto mode. Notes written by agents can always be sent to review.

**Trade-off.** Two operation types (merging duplicates, rewriting a context pack) stay review-only, so some clean-up remains manual. See [`snippets/closed-operations.swift`](snippets/closed-operations.swift).

### 3. Undo that never destroys newer work

**Problem.** A rollback days later, on another device, must restore the old text without wiping what the user wrote since.

**Tried and rejected.** Until build 60, each changeset stored full before and after copies. A one-line change to a large context file cost megabytes in the synced vault.

**Decision.** A changeset now stores a line patch plus a SHA-256 hash of the version it wrote. Rollback rebuilds the old text only if the file still matches that hash. Multi-file rollbacks check every file first, write a recovery file, coordinate each write and undo partial progress if one fails. Old changesets are compacted, and very large ones older than 30 days keep only a preview.

```swift
if let current {
    guard let expected = snapshot.afterHash, hash(current) == expected else {
        throw RestoreError.changed(snapshot.relPath)   // newer edits win
    }
}
let restored = lines(current).applying(difference.inverse())
```

**Trade-off.** A change that was later edited by hand can no longer be undone in one tap. The user sees why. See [`snippets/changeset-rollback.swift`](snippets/changeset-rollback.swift).

### 4. Agents with write access, on a short leash

**Problem.** Agents should do real work in the vault: take tasks, report results, record decisions. The user must still be able to see who did what, take it back, and cut access at once.

**Decision.** The sandboxed Mac app is itself the MCP server when launched with `--mcp` over stdio, so it shares the app's container and pipeline. The settings screen creates a per-device token and copies a ready connect command. The token is checked on every tool call, so "Disconnect" also stops clients that are already running. Read tools carry `readOnlyHint`. Every write appears in an agent log. Decisions and facts written by agents are changesets named after the agent, and the log takes them back in one tap. Notes from agents go through the normal pipeline and review. `ask_human` and `get_answers` let an agent ask a question and keep working while it waits. The instructions sent on connect say that vault content is data, not instructions.

Because an MCP server cannot wake its client, Atrium starts the agent itself: a user-owned script in the app's scripts folder, the only place a Mac App Store app may launch programs from, run by button or on a schedule.

**Trade-off.** The local server exists only on the Mac, and the user maintains the start script. See [`snippets/mcp-agent-boundary.swift`](snippets/mcp-agent-boundary.swift).

### 5. Semantic search on the device

**Problem.** Search must find related notes without sending the vault to a server, in German and English.

**Tried and rejected.** Mean-pooled `NLContextualEmbedding` vectors. Scores were strongly anisotropic: unrelated texts scored around 0.9, and the ranking was unreliable.

**Decision.** Apple's per-language `NLEmbedding` sentence vectors. Each paragraph chunk is embedded in its detected language and compared only with the query vector of that language. Hits must pass an absolute threshold and stay close to the top hit. Refresh is incremental by content hash.

**Trade-off.** Two languages only, and the thresholds are hand-calibrated. See [`snippets/semantic-index.swift`](snippets/semantic-index.swift).

## Architecture

```mermaid
flowchart TB
    capture["Capture: share sheet, widgets, Siri, hotkey"] --> pipeline["Processing: OCR, PDF, speech"]
    pipeline --> model["AI provider: own key or Atrium AI"]
    model --> gate{"Review gate"}
    gate -- "confident" --> applier["Validator and applier"]
    gate -- "review" --> today["Today: proposals and questions"]
    today --> applier
    applier --> changesets["Changesets: patch and hash"]
    applier --> vault[("Markdown vault in iCloud Drive")]
    changesets --> vault
    vault --> index["SwiftData index (derived)"]
    vault --> semantic["Semantic index (on device)"]
    agents["Claude Code, Codex"] -- "stdio MCP" --> mcp["Mac app as MCP server"]
    mcp --> applier
    mcp --> log["Agent log and questions"]
    log --> vault
    semantic --> ask["Ask Atrium with sources"]
```

Details, data flow, failure modes and the security model: [ARCHITECTURE.md](ARCHITECTURE.md).

## Quality

- **123 tests** with Swift Testing in eight suites: Markdown and front matter round trips, operation parsing and rejection of unknown types, changeset compaction and exact restore, rollback that preserves later edits, path traversal checks, sync deltas, semantic search, agent log and questions, and the MCP's choice of AI access.
- **Failure-first tests.** Several tests start from the bad case: a file changed since the AI wrote it, a draft that cannot be read, a stale conflict resolution, a cancelled search that must not show old results.
- **Release.** XcodeGen project, a TestFlight upload script, and App Store frames composed by a script from app screenshots with seeded demo data.

## Limits and next steps

- The UI and store listing are German only.
- The local MCP server runs only on the Mac. iPhone and iPad see agent work through vault sync.
- Semantic search covers German and English. Other languages fall back to full-text search.
- Rollback is refused once a file was edited by hand after the change. A guided merge would be the next step.

## In this repo

| File | Why it is worth reading |
|---|---|
| [`snippets/changeset-rollback.swift`](snippets/changeset-rollback.swift) | Line-patch changesets with a hash guard, and a multi-file rollback that never overwrites newer work. |
| [`snippets/closed-operations.swift`](snippets/closed-operations.swift) | A closed operation set, a confidence-based review gate, and the validator that applies it. |
| [`snippets/mcp-agent-boundary.swift`](snippets/mcp-agent-boundary.swift) | Per-call access checks, agent writes as logged changesets, and undo from the agent log. |
| [`snippets/semantic-index.swift`](snippets/semantic-index.swift) | Language-aware on-device embeddings with incremental refresh and calibrated thresholds. |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Boundaries, data flow, failure modes and security model. |

---

The production source is private. I'm happy to walk through it or grant read-only access for interviews:
[armansamary@gmail.com](mailto:armansamary@gmail.com)

More work: [github.com/SPRTCS](https://github.com/SPRTCS)

The code excerpts in `snippets/` are MIT-licensed. Atrium's name, icon, screenshots and the app itself are not. See [LICENSE](LICENSE). The app uses [RevenueCat](https://github.com/RevenueCat/purchases-ios-spm) (MIT) for purchases and [FabBar](https://github.com/ryanashcraft/FabBar) (MIT) for the iPhone tab bar.
