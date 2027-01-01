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
- **Citation support check.** `CitationSupportCheck` needs each cited sentence's numbers, dates, names and identifiers to appear in its blocks. A failing or uncited answer gets one corrective request; then its supported lines are kept, or one sentence and the closest sources are shown instead.
- **Structured operations.** Date, person and status questions go to typed read-only queries (`StructuredQueryRouter`, `DatePhraseResolver`). See [typed operations](../architecture.md#structured-data-via-typed-operations).
- **Chat.** A follow-up runs fresh retrieval, and model output is never evidence. Attached context reaches the prompt but is never searched. `PromptBudgetPolicy` fits each turn into an 8,192-token window. A response cache, keyed on `pipelineVersion` (now 19), skips date-dependent questions and follow-ups.
- **Close-out (January 2027).** The history holds whole exchanges, and only those a question continues. Known secrets are hidden in every answer. Records are marked as data. Source chips follow the answer, the rows behind a count start closed, and answers can be rated. An answer still being written is dropped when the user leaves its chat.
- **Evals.** `make eval` scores single questions and `make eval-conversations` whole conversations, on a private copy of the index. The figures are on [Answer quality](../answer-quality.md).

Still not done from these phases:

- Memories are stored but never sent to the model.
- The planner routes live questions.
- The active-app chip holds the app name and bundle ID, not the window title. The repository chip looks from MacBrain's own working folder, not from the app the user is in.

## Verification and boundary

Focused suites cover each part: `HybridEvidenceRetrieverTests`, `FederatedRetrievalTests`, `HybridRelevanceGateTests`, `EvidenceAcceptancePolicyTests`, `QuestionIntentGateTests`, `CitationSupportTests`, `StructuredOperationsTests`, `StreamingChatResponderTests`, `ChatStoreTests`, `FollowUpRetrievalTests`, `KnowledgeGraphTests` (4 tests), `MemoryStoreTests` (2), `ContextSafeguardsTests` (3) and `LiveMacContextTests` (1). The leak barrages are `ProductionPromptBarrageTests` and `PublicQuestionLeakBarrageTests`. Since the close-out also `ConversationCorrectnessTests`, `AnswerPresentationTests`, `SecretRedactorTests` and `PromptInjectionTests`.

Live checks are opt-in: `MACBRAIN_LIVE_OLLAMA=1`, `MACBRAIN_REAL_BACKEND_QUESTIONS=1`, and `make eval`. `make gate` compares the last eval result but runs none of them ([Layer 9](../architecture.md#layer-9-observability-and-evals)). No suite can prove every model sentence correct or every corpus relevant. Opening the original source stays the final check.
