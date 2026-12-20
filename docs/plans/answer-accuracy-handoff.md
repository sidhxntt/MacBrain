# NotchBrain: answer-accuracy handoff

Written 2026-12-20 from a full read of the repo (branch `rename-notchbrain`, HEAD `db44dcf` plus an uncommitted rename, since committed as `7f0c7ff`). Nothing was built or run while writing this; every finding below comes from reading the code. Items marked **Suspected** have not been measured and must be confirmed before you fix them.

## 1. The job

NotchBrain is a native macOS app (Swift 6, SwiftUI/AppKit, SwiftPM, macOS 14+) that answers questions from the user's own data using a local Ollama model. Connectors, indexing and the chat UI all work. **The problem is that answers about the user's real data are frequently wrong.** The job is to make them accurate.

Done means:

- A real-data eval set exists (section 4) with a recorded baseline, and the final run shows a large, measured improvement in both retrieval hit rate and answer correctness.
- The existing deterministic suite still passes (`make test`).
- The source-isolation and "public questions don't leak local content" guarantees still hold (section 7).

**Out of scope:** the agentic action layer, voice input, tool-calling agent loops, new connectors, UI redesign, hosted models. The user wants an action layer eventually, so prefer designs that won't block it (typed query operations, a clean provider protocol), but build none of it now.

## 2. Before you change anything

1. (Done) The rename was committed as `7f0c7ff`.
2. **Leave the remaining `MacBrain` identifiers alone.** Bundle ID `com.macbrain.app`, the logger subsystem, the UserDefaults keys `MacBrain.Ollama.*`, the signing identity, and the data directory `Application Support/MacBrain/macbrain.sqlite` still use the old name. Changing the bundle ID resets macOS permissions; changing the path orphans the user's index.
3. `make test` wraps `swift test --disable-sandbox` with cache env vars. Baseline on 2026-12-20: build OK, 280 XCTest with 1 failure (`ChatStoreTests.testBurstStreamingCoalescesPublishedTranscriptUpdates`, `("25") is greater than ("8")`, appears timing-sensitive), 94 Swift Testing tests passed.
4. **The live database holds the user's real mail, messages and notes.** Aggregate queries (counts, job states) are fine. Do not dump document text into logs or the transcript.

Useful commands: `make start`, `make build`, `make test`, `make telemetry` (streams the `com.macbrain.app` log subsystem: route, `lexical_count`, acceptance reason, terminal state and timings, never content). Live Ollama tests: `NOTCHBRAIN_LIVE_OLLAMA=1 swift test --filter OllamaLiveIntegrationTests`.

## 3. How a question is answered today

All paths below are under `Sources/NotchBrain/`.

1. `Stores/ChatStore.swift` `sendDraft()` builds `requestPrompt` and calls the responder.
2. `Services/ResponseCachingResponder.swift` may return a cached answer.
3. `Services/StreamingChatResponder.swift` `stream(to:conversation:)` is the pipeline:
   - `Services/LocalQueryPlanner.swift` picks a `LocalQueryPlan` (`Models/LocalQueryPlan.swift`): `restricted`, `system`, `connectorCapability`, `connector(operation)`, `evidenceSearch(scope)`, or `casual`. Routing is phrase lists; source scope comes from `Services/SourceVocabulary.swift`.
   - For `evidenceSearch`: optional follow-up inheritance → lexical search → `Services/EvidenceAcceptancePolicy.swift` → hybrid enrichment via `Services/HybridEvidenceRetriever.swift` (only if lexical already found something) → prompt assembly in `messages(...)` → Ollama → `Services/CitationValidator.swift` → answer, or `directEvidenceFallback` (a raw excerpt dump).
4. Storage and search live in `Services/NotchBrainDatabase.swift` (SQLite, FTS5 table `chunks_fts`, `embeddings` table, migrations 1–13 at the bottom of the file).
5. Indexing: connectors → `Services/DocumentChunker.swift` → FTS rows at commit time → `Services/IndexingJobCoordinator.swift` runs embedding and graph jobs afterwards.
6. Model calls: `Services/OllamaClient.swift`. Defaults are `qwen3:8b` for chat and `nomic-embed-text` for embeddings (`Stores/InferenceStore.swift`).

`Services/ChatQueryIntentRouter.swift` and `Services/LiveMacQueryRouter.swift` are dead code (nothing in the app calls the router). Don't spend time there.

## 4. Step 0: measure first

The current tests pass while real answers fail, because the fixtures use unique tokens such as `AUR-LOCAL-042` that keyword search always finds, and `Tests/NotchBrainTests/RealBackendQuestionAcceptanceTests.swift` only asserts that a response is non-empty and didn't time out.

**4a. Index diagnostics on the real database (counts only).** Chunks vs embeddings; `indexing_jobs` by kind/state; the same per source. If embeddings cover only a fraction of chunks, finding 6.1 is confirmed. (2026-12-20: could not run — no populated database exists on this machine yet.)

**4b. A real eval set.** 20–30 real questions from the user with the correct answer and where it lives (connector and item title). Only the user knows the truth; never invent expected answers. `question-to-ask.md` at the repo root has templates. Store the file outside git (gitignored).

**4c. A harness that scores two things separately:**

- **Retrieval hit:** is the expected item among the evidence passed to the model? Report hit@6 and hit@16.
- **Answer correctness:** do the expected facts (substring or simple normalised match) appear in the final answer, with a citation to the expected item?

Also record the route and terminal category for each question, and bypass the response cache during eval runs. Record the baseline in a results table and re-run after every batch.

## 5. Batch 1: context-assembly bugs

**5.1 Follow-ups are answered from the previous answer, not from sources.**
`LocalQueryPlanner.isGroundedFollowUp` returns true for any prompt of 12 tokens or fewer, when the last assistant message has `groundingSourceIDs`, if the prompt contains any of: that, those, it, them, tell me more, what about, why, when, who, where, how. `StreamingChatResponder.inheritedEvidence(from:)` then builds evidence whose `excerpt` is the first 1,200 characters of the model's own previous answer (the same text for every source card), and the fresh search is skipped. So after one cited answer, "when is my dentist appointment" is answered from the previous topic, and errors compound.
*Fix:* always run fresh retrieval on the new prompt. For true follow-ups, build the retrieval query from the previous user question plus the new one, and merge. Never use model output as evidence. If you want the original chunks back, persist chunk IDs with the assistant message (migration 10 added `messages.grounding_source_ids`, which holds citation IDs like `S1`, not chunk IDs).
*Tests that encode the old behaviour:* `StreamingChatResponderTests.testGroundedShortFollowUpReusesPersistedSourceCardsWithoutEmbedding`, `QueryPlanResponderTests.testCasualAndGroundedFollowUpPlansEachTerminateOnce`.

**5.2 The model is never told the date.**
`SystemProfile.promptContext` (`Models/SystemProfile.swift`) includes locale and time zone but no current date or time. Add local date, weekday and time. Then make sure time-relative answers aren't served from the cache on a later day (5.6).

**5.3 Answers are capped at 256 tokens.**
`OllamaChatOptions.notchBrainDefaults` in `OllamaClient.swift`: temperature 0.2, `num_ctx` 8192, `num_predict` 256. Long answers are cut off, sometimes before the citation, which triggers the excerpt-dump fallback. Raise it (around 1,024). `OllamaClientTests` asserts `"num_predict":256`.
Also check the context budget: `PromptBudgetPolicy.boundedHistory` (`Models/ContextAttachment.swift`) limits history to 8 messages but not by size, so long history plus 6,000 characters of evidence can exceed `num_ctx`. Bound history by characters.

**5.4 At most two excerpts per connector.**
`RetrievalConfiguration` (`Models/RetrievalEvidence.swift`) defaults: `candidateLimit` 16, `contextCharacterBudget` 6,000, `maximumEvidencePerSource` 2, `lowConfidenceThreshold` 0.35. In `HybridEvidenceRetriever.makeResult`, "source" is the connected source, so all of Apple Notes or all of Mail contributes two chunks at most. Each excerpt is also cut to budget ÷ limit = 1,000 characters of a 1,200-character chunk. Make the cap per document, and pass whole chunks. `HybridEvidenceRetrieverTests` sets `maximumEvidencePerSource: 1`.

**5.5 Attached context pollutes routing and search.**
`ChatStore.sendDraft()` appends clipboard or selected-text context to the prompt string (`"[User opted-in local context — use only when relevant]\n..."`) and passes the combined string to the responder, so the planner and the keyword search run over the clipboard text as well. Pass the question and the attached context separately; route and search on the question only.

**5.6 The response cache will replay old wrong answers.**
`ResponseCacheKey` hashes model + source revision + last 8 messages + prompt. Nothing in it changes when the pipeline changes. Add a pipeline version to the key material and clear `response_cache` in a migration. Don't cache prompts whose answer depends on the date.

## 6. Batch 2: retrieval

Several items here change the index format. Land the format changes together so the user re-indexes and re-embeds once.

**6.1 Suspected: most chunks may have no embedding.**
`IndexingJobCoordinator.enqueue` creates one job per sync containing every changed chunk ID. `process` sends all of those texts in a single `/api/embed` request. `OllamaClient.makeRequest` sets a 30-second timeout. On failure the job is marked `.failed`, and `NotchBrainDatabase.pendingIndexingJobs()` only selects `pending` and `processing`, so failed jobs are never retried. A first sync of a large mailbox would therefore fail once and leave that source with no vectors.
*Fix:* embed in batches (for example 32–64 chunks per request), persist progress, retry failures with backoff, add a backfill for chunks with no embedding or with an `index_identifier` that differs from the current model, and surface embedding coverage in source health.

**6.2 Suspected: vector search is too slow to finish inside its timeout.**
`NotchBrainDatabase.nearestChunks` loads every embedding row, JSON-decodes each vector (vectors are stored as JSON inside a BLOB, see `insert(_ embedding:)`), and computes cosine similarity in Swift, on every query. `StreamingChatResponder.retrieveEvidence` gives the whole hybrid step, including embedding the query, 3 seconds (`retrievalTimeout`), then falls back to keyword results.
*Fix:* store vectors as raw Float32, normalised at write time; keep an in-memory matrix cached per source revision; use Accelerate for the dot products; filter by `index_identifier`. The package has zero third-party dependencies; keep it that way unless justified.

**6.3 `nomic-embed-text` is called without task prefixes.**
Chunks and queries are embedded as bare text. This model family expects `search_document: ` and `search_query: ` prefixes. Make the prefixes part of the embedding-model configuration, and encode them in `index_identifier` so old vectors are detected and re-embedded. Also embed a short header (title, date, source type) with each chunk; today only `chunk.text` is embedded.

**6.4 Meaning-based search can never rescue a keyword miss.**
In `StreamingChatResponder.stream`: for an unscoped question, if keyword search finds nothing or `EvidenceAcceptancePolicy` rejects it, retrieval stays empty and the model answers from general knowledge. For a scoped question with no keyword hit, the user gets "I couldn't find matching material". Hybrid search only runs when keyword search already succeeded (`shouldEnrichLexicalEvidence`).
*Fix:* gather keyword and vector candidates together, then gate on real relevance. The gate matters: it is what stops "What is Kubernetes?" from pulling in local notes (section 7).
Related: `HybridEvidenceRetriever.search` throws away real scores. It uses rank-based weights (0.60 keyword, 0.40 vector, 0.15 graph, plus up to 0.08 for recency), so the top keyword hit always scores above the 0.35 "low confidence" threshold and the confidence flag means nothing. Carry BM25 and cosine scores through, use reciprocal rank fusion or calibrated thresholds, and base acceptance and the confidence flag on them.

**6.5 Keyword search is crude and its index is noisy.**
- `chunks_fts` is `fts5(chunk_id UNINDEXED, normalized_text)` with the default tokenizer, so there is no stemming.
- The query (`broadSearchExpression`) is an OR of every non-stopword term.
- `searchableText(for:document:)` indexes title, source label, external ID, path, and every metadata **key and value**, alongside the chunk text. Words like "date", "sender", "location" and "completed" therefore match nearly every record.
*Fix:* new migration that rebuilds `chunks_fts` with `tokenize='porter unicode61 remove_diacritics 2'` and separate columns for title, body and selected metadata values, ranked with weighted `bm25()`. Drop metadata keys. Migration 12 created an index on the shadow table `chunks_fts_content(c0)`; recreate it. `searchableText` is used at four insert sites.

**6.6 Graph expansion adds arbitrary chunks.**
`graphRelatedChunks` returns up to four chunks that share any entity with a candidate, with no ordering. `Services/DeterministicGraphExtractor.swift` treats every ISO date and every file path as an entity. Turn it off in ranking until the eval shows it helps, or restrict it to person and project entities ordered by overlap.

**6.7 Chunks are fixed character windows.**
`DocumentChunker`: 1,200 UTF-16 units with 160 overlap, cut wherever the count lands. Split on headings, paragraphs and sentences up to the limit. Chunk IDs are a hash of offsets and text, so this forces a full re-index.

**6.8 Reranking.** Add only if the eval shows the right chunk inside the top 16 but outside the top 6 after the fixes above.

## 7. Guarantees to keep

- **Source isolation.** Retrieval only uses sources that are authorised and have a verified index (`LocalSourceRepository.eligibleSourceIDs`); explicit scope narrows every path. Covered by `SourceAccessRetrievalTests` and the 198-case `ConnectorAdversarialE2ETests`.
- **Public questions don't leak local content.** `LexicalFirstRetrievalTests`, `EvidenceAcceptancePolicyTests`, `ProductionPromptBarrageTests`.
- **Local only.** Ollama via `127.0.0.1`; no hosted service; no source text, prompts or answers in logs.
- **Verified generations.** A source is searchable only after an atomic, verified commit (`SourceIndexCommitTests`, `ConnectorLifecycleTests`).
- **Migrations are append-only.** Never edit existing migrations.

If a fix requires changing what one of these tests asserts, stop and report why.

## 8. Batch 3: structured questions

Today only five structured operations exist (`ConnectorQueryOperation`: count, newest, oldest, nextEvent, firstDueReminder). Everything else, including "what meetings do I have on Friday" and "emails from Riya last week", becomes a text search over blobs. Scope detection also needs literal phrases such as "my calendar" or "calendar event"; "meetings on Friday" gets no scope at all.

What exists to build on: `NotchBrainDatabase.documents(sourceIDs:metadataDateKey:after:metadataEquals:ascending:limit:)` already filters on metadata with `json_extract`, and `ConnectorQueryService` already takes an injectable `now`.

Metadata keys by connector: Calendar `start`, `end`, `location`, `attendees`, `calendar`; Reminders `due`, `completed`, `completedAt`, `priority`, `list`; Mail `sender`, `recipients`, `sentDate`, `threadID`, `mailbox`; Messages `senderOrHandle`, `date`, `chat`; Notes `modified`, `folder`, `account`; browser `url`, `timestamp`, `dataType`; Git `commit`, `author`, `date`, `branches`.

**Date formats are inconsistent.** Calendar and Reminders store ISO 8601. Mail (`sentDate`) and Notes (`modified`) store AppleScript's `date ... as text` output, which is locale-dependent and not sortable. Messages (`date`) was not checked; verify its format. Normalise to ISO 8601 at ingestion; this needs a re-sync.

Add: date-range operations (before, after, between), person filters (sender, attendee), completion status, and a small date-phrase resolver (today, tomorrow, this week, last week, weekday names, month names) driven by the injected clock. Define each operation as a typed function with named arguments; that shape is what a future tool layer would call. Widen scope detection so the question's nouns ("meeting", "email from") are enough.

## 9. Batch 4: answer checks and model

**9.1 Citations are not verified.** `CitationValidator.hasValidCitation` only checks that an ID like `[S1]` appears and is known. Add a support check: numbers, dates, email addresses, identifiers and names in a cited sentence must appear in the cited excerpt. On failure, retry once, then fall back.

**9.2 Personal questions with no evidence go to the model anyway.** With no accepted evidence, the system prompt says to answer from general knowledge. When the question is clearly about the user's own data and nothing was found, reply deterministically that nothing was found in the connected sources.

**9.3 Grounded answers don't stream.** `StreamingChatResponder.forward` buffers the entire answer whenever evidence exists. Latency, not accuracy; fix only if cheap after 9.1.

**9.4 Model size, last.** After retrieval is fixed, run the eval with a larger local model via `NOTCHBRAIN_LIVE_CHAT_MODEL` and compare (M5 Pro, 24 GB). Recommend a change only if the eval shows a clear gain.
