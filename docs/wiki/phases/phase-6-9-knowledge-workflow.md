# Phases 6–9: evidence, graph, chat, memory, and live context

## Problem

Useful answers need more than finding text. Results must rank exact and conceptual matches, keep a path back to the source, and fit a local model's context. A remembered preference must stay apart from source-backed evidence. Live context from the Mac must be opt-in and visible.

## Treatment

The plans are `docs/MVP/06-retrieval-citations.md` to `docs/MVP/09-context-safeguards.md`. Only the phase 6 checklist is ticked there. The boxes for phases 7–9 are still unchecked, but most of their code exists:

- **Phase 6, evidence and citations.** Keyword search (SQLite FTS5) and vector search over local embeddings. Each `RetrievalEvidence` carries a citation ID, title, source type, location, date, excerpt and score. The prompt has a token budget and asks for citation IDs. `CitationValidator` maps each rendered citation to accepted evidence, and `CitationSourceLocation` opens the exact source.
- **Phase 7, knowledge graph.** Graph tables sit in the same SQLite file: entities, aliases, mentions and relationships, each with a source chunk and a confidence. `DeterministicGraphExtractor` runs as an index job beside embedding for every changed chunk. It uses patterns only: `# Project:`, `# Decision:` and `# Topic:` headings, GitHub repository paths, file paths, ISO dates, and two-word capitalised names repeated in a chunk. The only relationship it writes is `works_on`. A mention is deleted with its chunk. The local model never extracts graph facts.
- **Phase 8, chat and memories.** Answers stream, with stop, retry, copy and clear. Chat sessions are saved in SQLite and can be renamed, pinned, closed and restored. Citation cards sit beside each answer. Memories are managed in Settings (`MemoryManagerView`): save, edit, forget, delete all after a confirmation, and export as JSON or Markdown. There are no memory commands in chat.
- **Phase 9, live context and safeguards.** The composer offers four context chips (`ContextSafeguards`): selected text (needs Accessibility), clipboard, active app, and Git repository. Chips are visible and removable. Selected text and clipboard expire after one request. The repository chip is sent only when the question uses a word such as "repo", "branch", "commit", "git" or "diff". Live Mac facts come from `SystemQueryService` on the system route, with no model call. `InferenceStore` warns about models above 12 GB and can unload the idle chat model. The vector index frees its memory under memory pressure.

## Later changes

The answer-accuracy work (December 2026, rounds 1–5) rebuilt most of phase 6. Details are in [Architecture, Layer 3](../architecture.md#layer-3-knowledge-rag) and [Retrieval, citations, and memory](../retrieval-citations-memory.md). Results are in `docs/plans/2026-12-20-answer-accuracy-report.md`.

- **Hybrid retrieval.** Every evidence search now runs keyword (BM25F) and vector lists together and fuses them by reciprocal rank fusion (k = 60). Eligibility applies to both lists. A bug that left 1.4% of chunks embedded was fixed; coverage is 100%. A vector made under another model or format is re-embedded. There is no reranker.
- **Graph off.** Graph expansion is behind `graphExpansionEnabled`, which defaults to off, and the app never turns it on. So phase 7's graph is still built at index time, but it does not change answers.
- **Relevance gate and intent check.** A local PERSONAL/GENERAL label (`OllamaQuestionIntentClassifier`, 1.5 s timeout) steers `EvidenceAcceptancePolicy`. A personal question with no accepted evidence gets a fixed not-found reply. See [the relevance gate](../architecture.md#retrieve-rerank-and-the-relevance-gate).
- **Citation support check.** `CitationSupportCheck` needs each cited sentence's numbers, dates, names and identifiers to appear in its blocks. A failing answer gets one corrective request, then the raw evidence is shown.
- **Structured operations.** Date, person and status questions go to typed read-only queries (`StructuredQueryRouter`, `DatePhraseResolver`). See [typed operations](../architecture.md#structured-data-via-typed-operations).
- **Chat.** A follow-up runs fresh retrieval, and model output is never evidence. Attached context reaches the prompt but is never searched. `PromptBudgetPolicy` fits each turn into an 8,192-token window. A response cache, keyed on `pipelineVersion` (now 11), skips date-dependent questions and follow-ups.
- **Eval harness.** `make eval` scores retrieval and answers on a private copy of the index. At 53f708c it gives 47/55 correct (43/55 counting only the expected item), 0 leaks, and citations supported 34/34 and 33/34. The 47 uses an eval file revised on 2026-12-28, and the questions are silver truth written by Claude.
- **Held-out gate sets.** v1 and v2 are unchanged at 53f708c. The unseen v4 set fails: general-question leaks 19/130 (14.6%, target ≤5%), generic-"I" leaks 8/20, personal recall 0.84.

Still not done from these phases:

- Memories are stored but never sent to the model.
- `ChatQueryIntentRouter` and the `LiveMacQueryRouter` it calls are used only by tests. The planner routes live questions.
- Greetings still call the chat model.
- The active-app chip holds the app name and bundle ID, not the window title. The repository chip looks from NotchBrain's own working folder, not from the app the user is in.
- Nothing marks indexed text as data, not instructions, and no test indexes hostile text. See [Layer 7](../architecture.md#layer-7-guardrails).

## Verification and boundary

Focused suites cover each part: `HybridEvidenceRetrieverTests`, `FederatedRetrievalTests`, `HybridRelevanceGateTests`, `EvidenceAcceptancePolicyTests`, `QuestionIntentGateTests`, `CitationSupportTests`, `StructuredOperationsTests`, `StreamingChatResponderTests`, `ChatStoreTests`, `FollowUpRetrievalTests`, `KnowledgeGraphTests` (4 tests), `MemoryStoreTests` (2), `ContextSafeguardsTests` (3) and `LiveMacContextTests` (1). The leak barrages are `ProductionPromptBarrageTests` and `PublicQuestionLeakBarrageTests`. At 53f708c, `make test` ran 594 XCTest tests with 0 failures and 769 Swift Testing tests with 1 known load-sensitive issue.

Live checks are opt-in: `NOTCHBRAIN_LIVE_OLLAMA=1`, `NOTCHBRAIN_REAL_BACKEND_QUESTIONS=1`, and `make eval`. No release gate runs them ([Layer 9](../architecture.md#layer-9-observability-and-evals)). No suite can prove every model sentence correct or every corpus relevant. Opening the original source stays the final check.
