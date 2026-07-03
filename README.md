# Atrium

> A second brain for your AI. Capture anything in seconds — Atrium's AI files it into living contexts per life area and project, ready to hand to any AI agent.

**Platforms:** iOS · iPadOS · macOS (universal Swift app, single App Store entry)
**Status:** In App Review — launching on the App Store.

This is a public showcase repository. The full source code lives in a private repo — happy to grant read-only access on request for technical interviews.

---

## What it does

Every conversation with ChatGPT, Claude & Co. starts from zero: your projects, decisions and context live in your head, and you re-explain them every time. Atrium fixes that.

You capture text, links, photos, files and voice notes — via share sheet, widget, Siri, global hotkey (macOS) or clipboard. An AI pipeline classifies each capture into the matching life area or project and maintains **living context files**: current state, key facts, decisions with reasoning, open questions. Each area and project becomes a small second brain that stays current without manual filing.

Those contexts are built to be *used*:

- **Context packs** — a configurable Markdown bundle you can share into any AI tool
- **Hand-off files** — an AI-generated, complete project briefing (goal, current state, steps so far, decisions, next steps) so an agent can continue with zero prior knowledge
- **MCP server** (macOS) — agents like Claude Code read your contexts directly and file new entries through the same AI pipeline the app uses

| iPhone | Mac |
|---|---|
| ![History on iPhone](screenshots/iphone-history.png) | ![History on Mac](screenshots/mac-history.png) |

![Area context on iPad](screenshots/ipad-context.png)

---

## Why I built it

I work with AI agents daily, across many parallel projects — client work, side projects, personal life. The bottleneck was never the model; it was *context transfer*. Notes apps store text, but they don't maintain the distilled state an agent needs. I wanted a system where:

- **Capturing costs nothing** — one tap/shortcut from anywhere, sorting is the AI's job
- **Knowledge stays mine** — plain Markdown files in an open vault, no lock-in, synced through my own iCloud
- **AI edits are never silent** — every change is a reviewable changeset with diff and rollback
- **Contexts are products, not archives** — always ready to hand to a human or an agent

---

## Architecture

```mermaid
flowchart TB
    subgraph Capture["Capture surfaces"]
        Share["Share Extension"]
        Widget["Widgets"]
        Siri["Siri / App Intents"]
        Hotkey["Global hotkey (macOS)"]
        MCP["MCP server (agents)"]
    end

    subgraph Core["Core"]
        CS["CaptureService"]
        Vault["Markdown Vault<br/>(single source of truth,<br/>iCloud Drive + NSFileCoordinator)"]
        Index["SwiftData index<br/>(derived, always rebuildable)"]
        Pipeline["AI pipeline<br/>closed operation set,<br/>validated, changesets + rollback"]
        Semantic["Semantic search<br/>(on-device sentence embeddings)"]
    end

    subgraph Outputs["Outputs"]
        Contexts["Living contexts<br/>per area / project"]
        Packs["Context packs"]
        Handoff["Hand-off files (AI)"]
    end

    subgraph Cloud["Pro backend"]
        Convex["Convex proxy<br/>(entitlement check, fair-use metering)"]
        Anthropic["Anthropic API"]
        RC["RevenueCat"]
    end

    Capture --> CS --> Vault
    Vault <--> Index
    Vault --> Pipeline --> Contexts
    Vault --> Semantic
    Contexts --> Packs & Handoff
    Pipeline -.-> Convex --> Anthropic
    RC -.-> Convex
```

---

## Tech stack

| Layer | Tech |
|---|---|
| UI | SwiftUI (iOS, iPadOS, macOS from one codebase), Swift 6 strict concurrency |
| Storage | Markdown + YAML frontmatter vault as source of truth; SwiftData as derived index |
| Sync | iCloud Drive (user's private container), NSFileCoordinator, NSMetadataQuery, conflict merging via NSFileVersion |
| AI | Provider abstraction: Anthropic / OpenAI / Gemini (BYO key) or managed proxy; closed set of validated operations, changesets with diff + rollback |
| Search | On-device semantic search (Apple NLEmbedding sentence vectors, per-language) + full text |
| System integration | Share Extension, WidgetKit, App Intents/Siri, global hotkey, custom URL scheme, MCP server (Swift CLI sharing the app's pipeline) |
| Monetization | RevenueCat (subscriptions + lifetime), server-side entitlement checks |
| Backend | Convex (TypeScript): AI proxy, RevenueCat REST entitlement verification, monthly fair-use metering |
| Build | XcodeGen, TestFlight automation script, App Store Connect API tooling |

---

## Selected engineering decisions

### 1. The vault is the truth, the database is a cache

All knowledge lives as human-readable Markdown files. The SwiftData index is derived and can be rebuilt from the vault at any time (one button in settings). This makes sync trivial to reason about — only files sync, never database state — and guarantees no lock-in: users can open their vault in any editor.

### 2. AI that can't overwrite you

The AI never edits files freely. It emits operations from a closed, validated set (`append_fact`, `create_decision`, …); every application produces a **changeset** with before/after snapshots, a unified diff, and one-tap rollback. Conflicting information becomes an explicit conflict entry instead of a silent overwrite — the same rule the iCloud sync-conflict merger follows.

### 3. On-device semantic search — and a rejected first approach

The obvious choice, mean-pooled `NLContextualEmbedding` vectors, failed in testing: cosine scores were heavily anisotropic (unrelated documents ~0.9) and rankings were unreliable. Apple's per-language `NLEmbedding` sentence vectors separate cleanly (relevant ~0.45–0.55, unrelated below ~0.35). The index detects each chunk's language (German/English), embeds queries per language, and refreshes incrementally via content hashing — fully offline.

### 4. Agents as first-class users

The macOS MCP server isn't a read-only viewer: it shares the app's actual capture and AI pipeline, so agents like Claude Code can read area/project contexts and file new entries that are processed exactly like in-app captures — headless, with the same changeset audit trail. The AI-generated **hand-off files** close the loop: a complete project briefing an agent can continue from without any prior knowledge.

### 5. Subscriptions verified server-side

The AI proxy (Convex) verifies the "Atrium Pro" entitlement against the RevenueCat REST API per anonymous app-user ID (cached, 1h TTL) and applies a monthly fair-use quota before forwarding to Anthropic — the API key never ships in the app, and a stolen user ID can't bypass metering.

---

## Snippets

A few representative excerpts from the private codebase:

- [`snippets/semantic-index.swift`](snippets/semantic-index.swift) — the on-device semantic search actor (language-aware embeddings, incremental refresh, calibrated thresholds)
- [`snippets/ai-proxy.ts`](snippets/ai-proxy.ts) — Convex HTTP action: entitlement check, fair-use metering, Anthropic forwarding
- [`snippets/handoff-prompt.swift`](snippets/handoff-prompt.swift) — the hand-off generation contract (structure-enforced, hallucination-guarded)
