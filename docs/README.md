# NotchBrain Documentation

## Local AI setup

NotchBrain uses Ollama only through `127.0.0.1`. It never needs a hosted AI account or API key. By default it also knows a bounded local system profile—current account display name, Mac/chip, memory, macOS, disk capacity, locale, and time zone—without indexing personal content. See [Phase 04 — Ollama and Local Model Setup](./MVP/04-ollama.md) for setup, privacy boundaries, and manual acceptance steps.

## Answer accuracy

Answers are built from local evidence through hybrid retrieval (BM25F keyword search and 256-dimension Matryoshka vectors fused by reciprocal rank fusion), a local intent check in front of the relevance gate, typed connector queries for date, person, and status questions, and a citation support check. [Architecture](./architecture.md) describes the pipeline and [Local-first RAG architecture](./local-first-rag-architecture.md#notchbrain-as-one-implementation) walks through it. Accuracy is measured on the user's own data with `make eval` and `make eval-prepared`; the questions file `eval/questions.local.json`, results, and snapshots are gitignored and stay on the Mac. See [eval/README.md](../eval/README.md) and [Beta metrics](./beta-metrics.md#real-data-answer-accuracy).

Measured on 55 real-data questions (silver ground truth written by Claude from the user's own data with the user's authorisation, revised by Claude on 2026-12-28; the user has not reviewed it), qwen3:8b with nomic-embed-text. **At full scale**, on the relaunched real index (`relaunch2-20261223`: 15 sources, 207,651 chunks, all embedded), the final head answers **47/55 (85%)** correctly in two runs (`SCALEfix5-53f708c` and `SCALEfix5-r2-53f708c`, the same 8 wrong in both; 47/55 by the model alone, 2 and 3 excerpt fallbacks). Counting only citations of the expected item it is 43/55 (78%) in both. Retrieval: hit@6 32/35, hit@16 32/35, MRR 0.76, evidence hit 34/37. Citations supported are 34/34 and 33/34, and there were 0 leak failures. This is the figure to expect in production. The eval also credits an answer that cites another item holding every expected fact (for example the same fact in a mail rather than in the expected Messages day); 4 of the 47 are credited that way. The round-4 head scored 46/55 (42/55 by the expected-item rule) in six runs on the earlier eval file (`SCALEfix4-38508c2`, `VER-H1`, `VER-H2`). Against it, round 5 gained 4 and lost 3: 2 gains come from product changes (a short leading note or Messages day shown whole; "which contact" scoped to Contacts) and 2 from the eval-file edits, and the 3 losses (two follow-ups that now fall back, one Notes lookup) are product-side. Earlier full-scale heads: 33/55 (`SCALEderive-ff9a8d6`, round 1), 36/55 (`SCALEfix2-63e5c92`, round 2), 42/55 (`SCALEfix3-d6a9a4b`, round 3). In interleaved A/B runs the round-4 code had a median latency of 3.6–4.1 s against 4.4–4.7 s for the round-2 code, at the same Ollama throughput; the earlier recorded rises were the run environment. The old code on the pre-relaunch production index scored 26/55 (47%, `BASELINEscale-7eab9bb`, keyword search only because that index held almost no vectors). On the small pre-relaunch snapshot (4,232 chunks), answer correct went from 28/55 (51%) at the baseline (`BASELINE-7eab9bb`) to 43/55 (78%) at `FINALsnap-f56698e` (hit@6 25/32 → 32/35, MRR 0.75 → 0.90, 0 leak failures in both); the final head gives 39/55 there, mostly because the eval's Messages targets now point at the full index's day documents. An earlier relaunch run (`FINALrelaunch-f56698e`, 21/55) was invalid because the Code folder source indexed the eval files themselves; the folder connector now skips files Git ignores. See [the final report](plans/2026-12-20-answer-accuracy-report.md#final-verification-and-round-5).

This is the self-contained source of truth for NotchBrain, a native macOS, local-first AI memory and work assistant with a system-wide edge sidebar.

Documentation path in this workspace: `docs/`

## Read in this order

1. [Product requirements](./PRD.md) — product promise, users, scope, examples, and success criteria.
2. [Architecture](./architecture.md) — implementation boundaries, data flow, persistence, retrieval, and testing seams.
3. [Privacy and security](./privacy.md) — non-negotiable data handling and permission rules.
4. [Model support](./model-support.md) — Ollama MVP behavior, hardware limits, and future inference backends.
5. [Local-first RAG architecture](./local-first-rag-architecture.md) — connectors, indexing, hybrid retrieval, Ollama, citations, safeguards, and trade-offs.
6. [MVP execution](./MVP/README.md) — the ordered ten-phase build plan.
7. [Beta metrics](./beta-metrics.md) — measurable validation and release gates.
8. [NotchBrain and Siri AI](./siri-ai-comparison.md) — product positioning and scope comparison.
9. [Post-MVP roadmap](./superpowers/plans/2026-08-23-notch-brain-post-mvp.md) — future work, not MVP requirements.
10. [Agentic macOS action layer](./todos/agentic-action-layer.md) — post-MVP Phase 6 plan for user-authorized system and app actions.
11. [Answer-accuracy plan](./plans/2026-12-20-answer-accuracy.md) and [handoff](./plans/answer-accuracy-handoff.md) — the retrieval, relevance-gate, connector, and eval work behind the current answer pipeline.
12. [Real-data eval](../eval/README.md) — how to measure answer accuracy on your own data.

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
- **Intent check**: one short request to the local chat model that labels a question personal (answered only from local evidence) or general (answered without the user's records).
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
- [NotchBrain and Siri AI](./siri-ai-comparison.md)
- [MVP phase index](./MVP/README.md)
- [MVP phases 01–10](./MVP/01-app-shell.md)
- [MVP implementation plan](./superpowers/plans/2026-08-23-notch-brain.md)
- [Post-MVP implementation plan](./superpowers/plans/2026-08-23-notch-brain-post-mvp.md)
- [Agentic macOS action layer](./todos/agentic-action-layer.md)
- [Answer-accuracy plan](./plans/2026-12-20-answer-accuracy.md)
- [Answer-accuracy handoff](./plans/answer-accuracy-handoff.md)
- [Real-data eval](../eval/README.md)
