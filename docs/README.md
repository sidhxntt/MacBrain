# MacBrain Documentation

## Local AI setup

MacBrain uses Ollama only through `127.0.0.1`. It never needs a hosted AI account or API key. By default it also knows a bounded local system profile—current account display name, Mac/chip, memory, macOS, disk capacity, locale, and time zone—without indexing personal content. See [Phase 04 — Ollama and Local Model Setup](./MVP/04-ollama.md) for setup, privacy boundaries, and manual acceptance steps.

## Answer accuracy

Answers are built from local evidence through hybrid retrieval (BM25F keyword search and 256-dimension Matryoshka vectors fused by reciprocal rank fusion), a local intent check in front of the relevance gate, typed connector queries for date, person, and status questions, a history of whole exchanges, and a citation support check. [Architecture](./architecture.md) describes the pipeline and [Local-first RAG architecture](./local-first-rag-architecture.md#macbrain-as-one-implementation) walks through it. Accuracy is measured on the user's own data with `make eval`, `make eval-prepared` and `make eval-conversations`; the questions and conversations files, results, and snapshots are gitignored and stay on the Mac. See [eval/README.md](../eval/README.md) and [Beta metrics](./beta-metrics.md#real-data-answer-accuracy).

At fcfe901 (1 January 2027), on the full real index, **52/55** single questions and **127/143** turns of 30 conversations are answered correctly with qwen3:8b and nomic-embed-text. The conversation figure moves by about 3 turns between runs. On conversations nobody had worked with it is **85/135** (63%; 92, or 68%, after a check by hand). The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them. See [Answer quality](./wiki/answer-quality.md) for all figures and known mistakes, and the [close-out report](./plans/2026-12-31-closeout-report.md) for how they came about.

This is the self-contained source of truth for MacBrain, a native macOS, local-first AI memory and work assistant with a system-wide edge sidebar.

Documentation path in this workspace: `docs/`

## Read in this order

1. [Product requirements](./PRD.md) — product promise, users, scope, examples, and success criteria.
2. [Architecture](./architecture.md) — implementation boundaries, data flow, persistence, retrieval, and testing seams.
3. [Privacy and security](./privacy.md) — non-negotiable data handling and permission rules.
4. [Model support](./model-support.md) — Ollama MVP behavior, hardware limits, and future inference backends.
5. [Local-first RAG architecture](./local-first-rag-architecture.md) — connectors, indexing, hybrid retrieval, Ollama, citations, safeguards, and trade-offs.
6. [MVP execution](./MVP/README.md) — the ordered ten-phase build plan.
7. [Beta metrics](./beta-metrics.md) — measurable validation and release gates.
8. [MacBrain and Siri AI](./siri-ai-comparison.md) — product positioning and scope comparison.
9. [Post-MVP roadmap](./superpowers/plans/2026-08-23-macbrain-post-mvp.md) — future work, not MVP requirements.
10. [Agentic macOS action layer](./todos/agentic-action-layer.md) — post-MVP Phase 6 plan for user-authorized system and app actions.
11. [Answer-accuracy plan](./plans/2026-12-20-answer-accuracy.md) and [handoff](./plans/answer-accuracy-handoff.md) — the retrieval, relevance-gate, connector, and eval work behind the current answer pipeline.
12. [Close-out report](./plans/2026-12-31-closeout-report.md) — what the last round changed, the scores before and after, what was tried and removed, and what only the owner can do.
13. [Answer quality](./wiki/answer-quality.md) — the current figures in one place.
14. [Real-data eval](../eval/README.md) — how to measure answer accuracy on your own data.
15. [Operating rules](./operating-rules.md) — top jobs, never-do list, autonomy level, and data map on one page.
16. [Runbook](./runbook.md) — what to do when something breaks.
17. [Release checklist](./release-checklist.md) — from a clean commit to a version for other people.

## Relative MVP difficulty

Difficulty is relative to this project’s current native macOS, local-only scope.

| Phase | Area | Difficulty | Why |
|---|---|---:|---|
| 01 | App shell | 4/10 | Native window, navigation, and visual polish are contained. |
| 02 | Global activation and permissions | 7/10 | AppKit overlay behavior, focus, and macOS permission states are platform-sensitive. |
| 03 | SQLite storage | 6/10 | Schema migrations, durability, and recovery need discipline but are well-bounded. |
| 04 | Ollama provider | 8/10 | Local model availability, streaming, cancellation, hardware limits, and setup failure paths. |
| 05 | Indexing | 8/10 | Incremental file discovery, connector permissions, deletion, provenance, and reliable background refresh. |
| 06 | Retrieval and citations | 10/10 | Hybrid ranking, evidence budgets, answer grounding, exact citations, and quality evaluation are core product risk. |
| 07 | Knowledge graph | 9/10 | Entity/relationship extraction and graph expansion must improve retrieval without adding false confidence. |
| 08 | Chat and memories | 5/10 | Conversation UX is straightforward; durable memories still need clear user control. |
| 09 | Live context and safeguards | 9/10 | Privacy boundaries, redaction, app integration, cancellation, and memory/resource limits must all hold together. |
| 10 | Hardening and release | 8/10 | Signing, clean-machine setup, recovery, privacy validation, and release reliability expose cross-phase failures. |

**Hardest:** Phase 06, then Phases 07 and 09.
**Easiest:** Phase 01, then Phases 08 and 03.

## Authority and scope

The MVP is the first shippable product: native SwiftUI/AppKit shell, Ollama, user-selected local sources, SQLite-backed hybrid retrieval, citations, local conversations, memories, and explicit current-context capture. Screenshots, email/calendar/reminder write actions, autonomous coding actions, and bundled inference are post-MVP. Read-only Mail, Calendar, Reminders, Contacts, Messages, Photos metadata, Books, and browser-profile connectors exist as opt-in sources.

When documents disagree, use this precedence:

1. User-approved requirements in [PRD](./PRD.md).
2. Implementation constraints in [architecture](./architecture.md), [privacy](./privacy.md), and [model support](./model-support.md).
3. MVP phase exit criteria in [MVP](./MVP/README.md).
4. Execution plans and roadmap notes, which must be updated when they conflict with the canonical documents.

All data stays on the Mac by default. No hosted model or silent whole-disk indexing is part of the MVP.

## Working vocabulary

- **Source**: a user-authorized file, folder, repository, or explicitly captured context item.
- **Document**: normalized source metadata and content tracked by the index.
- **Chunk**: bounded searchable text derived from a document.
- **Evidence**: retrieved chunks passed to the answerer and mapped to citations.
- **Relevance gate**: the rules (`EvidenceAcceptancePolicy`) that decide whether retrieved chunks may be used for a question at all, steered by the local intent check's personal or general label.
- **Intent check**: one short request to the local chat model that labels a question personal (answered only from local evidence) or general (answered without the user's records, unless it points at one by a code, a person, a date of the user's or words about their own things).
- **Typed connector query**: a date, person, or status operation over a connector's stored fields (events, mail, messages, reminders, notes) that answers structured questions directly.
- **Memory**: assistant-created durable information, separate from indexed source content.
- **Context capture**: one explicit, visible addition such as selected text, clipboard text, active app, or repository/branch metadata.

## Complete document inventory

- [PRD](./PRD.md)
- [Architecture](./architecture.md)
- [Privacy](./privacy.md)
- [Model support](./model-support.md)
- [Local-first RAG architecture](./local-first-rag-architecture.md)
- [Beta metrics](./beta-metrics.md)
- [MacBrain and Siri AI](./siri-ai-comparison.md)
- [MVP phase index](./MVP/README.md)
- [MVP phases 01–10](./MVP/01-app-shell.md)
- [MVP implementation plan](./superpowers/plans/2026-08-23-macbrain.md)
- [Post-MVP implementation plan](./superpowers/plans/2026-08-23-macbrain-post-mvp.md)
- [Agentic macOS action layer](./todos/agentic-action-layer.md)
- [Answer-accuracy plan](./plans/2026-12-20-answer-accuracy.md)
- [Answer-accuracy handoff](./plans/answer-accuracy-handoff.md)
- [Answer-accuracy report](./plans/2026-12-20-answer-accuracy-report.md)
- [Close-out report](./plans/2026-12-31-closeout-report.md)
- [Wiki pages](./wiki/index.md)
- [Real-data eval](../eval/README.md)
- [Operating rules](./operating-rules.md)
- [Runbook](./runbook.md)
- [Release checklist](./release-checklist.md)
