# Notch Brain Architecture

## Product boundary

Notch Brain is a native macOS app. SwiftUI owns presentation; AppKit owns system-level window behavior. The MVP is a local RAG assistant, not a general autonomous agent.

## Runtime layers

```text
SidebarPanel / SwiftUI views
        ↓ stable view models and service protocols
Application services
  ShortcutManager · PermissionManager · ContextManager · ConversationStore
        ↓ async interfaces
Local knowledge service
  LocalSourceCoordinator · Connectors · DocumentChunker · IndexingJobCoordinator
  HybridEvidenceRetriever · QuestionIntentClassifier · EvidenceAcceptancePolicy
  StructuredQueryRouter · CitationValidator · ResponseCachingResponder
  MemoryStore · InferenceProvider
        ↓
SQLite database + FTS5 (BM25F) + stored vectors / in-memory vector index + local Ollama HTTP API
```

The UI must not know SQLite schemas, Ollama request formats, connector internals, or embedding details. Services expose typed models, async streams for progress/tokens, cancellation, and actionable errors.

## MVP components

- **Sidebar shell**: an edge-attached `NSPanel` or borderless `NSWindow`, always-on-top within the intended scope, resizable, focusable, multi-display aware, and dismissible.
- **Activation**: global shortcut and optional edge activation; permission failures explain recovery.
- **Context manager**: explicit clipboard/selected-text capture plus active app/window and repository/branch metadata when available. Each item has source, timestamp, size, expiration, and redaction state.
- **Source coordinator**: accepts user-selected sources, runs each connector sync under a progress-based watchdog (a sync fails only after 120 s without a heartbeat, with a 2 h overall cap; the clock stands still while the Mac sleeps), hashes content, commits a complete verified generation, prunes stale records, and retries failed sources with exponential backoff (5 min doubling to 2 h). A cancelled or stalled scan stops promptly and never exposes a half-built source.
- **Connectors**: Markdown/plain text, PDF, folders, Git repositories (`git log` bounded to 5,000 commits, the `git` process killed on cancel), Apple Notes, Mail, Calendar, Reminders, Contacts, browser profiles, Messages, Photos metadata, Books, and meeting transcripts. Each returns normalized documents with stable source identity, display metadata, and dates normalized to ISO 8601 with an offset. See [connectors and indexing](./wiki/connectors-and-indexing.md) for per-connector behavior.
- **Chunker**: `DocumentChunker` version 2 splits on headings, blank-line paragraphs, then sentences, up to 1,200 characters, overlapping only when one paragraph must be split. A version change re-chunks affected sources on their next sync.
- **Keyword index**: `chunks_fts` with `porter unicode61 remove_diacritics 2`, columns title, body, and meta (selected metadata values only: sender, recipients, attendees, location, folder, list, calendar, chat, author, URL host). Ranked by `notchbrain_bm25f`, a field-weighted BM25 registered on each connection (title 3, meta 2, body 1, per-column length normalization); SQLite's weighted `bm25()` is the fallback when the function cannot be installed. Queries prefer AND and fall back to OR.
- **Embeddings**: `IndexingJobCoordinator` embeds in batches of 32 per `/api/embed` request, retries with exponential backoff (2 s doubling to 60 s, 5 attempts), bisects a failing batch to set aside only the input the model cannot embed, persists progress so a crash resumes, and backfills on launch and after each sync. Each chunk is embedded with a title/date/kind header and the model's task prefix. For `nomic-embed-text` the first 256 of 768 dimensions are kept (Matryoshka). Vectors are stored as L2-normalized little-endian Float32 under an index identifier naming model, prefix scheme, dimensions, header scheme, and storage format; any change re-embeds. Folder sources share a ranked embedding budget of 150,000 chunks; the rest stay keyword-searchable. Source health shows embedding coverage as counts.
- **Vector index**: `EmbeddingVectorIndex` keeps per-source matrices of 16-bit floats in memory under a 512 MB cap (`MacBrain.VectorIndex.memoryLimitMB`), scores with Accelerate, filters by eligible source IDs and index identifier before scoring, updates incrementally, waits at most 1.5 s for sources still loading, and drops its cache under critical memory pressure.
- **Retrieval**: `HybridEvidenceRetriever` gathers keyword and vector candidates together (16 of each) for every evidence search, scoped or not, with scope and eligibility applied to both lists, and fuses them by reciprocal rank fusion (`k` = 60). Raw BM25 and cosine scores travel with each candidate. Vector matches below cosine 0.45 are not candidates. Near-duplicates are dropped, each document contributes at most 2 whole chunks, and the set is capped by the evidence budget (6 items by default). Candidate generation is federated by connector kind when more than one kind is in scope: each kind also gets its own top-16 vector list from the same vector pass, and each kind holding at most 10% of the scope (at most 25% together) its own top-16 keyword list; a kind's list is fused only when it adds a chunk the global lists missed, so mail, code-folder and browser chunks cannot crowd a small source out of the candidates. In the hybrid evidence each document takes one slot before any second chunk and leads with its strongest chunk; bulk kinds (mail, folder, Git, browser) keep at most 3 of 6 slots while competitive chunks of other kinds wait, unless a bulk chunk is the only confident one; and bulk mails that share a title and sender (a recurring digest) hold at most 2 slots. For a question with a date and a topic, records dated in the range are moved ahead only when they match the topic, at most 2 per kind and 3 in all ahead of the fused top 3; a question that is only a date keeps the earlier dated ordering. The federated lists and the documents-first order apply to the hybrid search only; the keyword stage that the relevance gate reads keeps its global lists. Graph expansion is off by default (`graphExpansionEnabled`).
- **Intent check and relevance gate**: `OllamaQuestionIntentClassifier` asks the selected chat model, with temperature 0 and a 1.5 s timeout, whether the question is PERSONAL or GENERAL. It sees only the question and, for a follow-up, the previous question. A personal label sends the question through the personal acceptance path (keyword rules for personal questions, meaning at cosine ≥ 0.60, or a tie to the user's record) and ends in a fixed not-found reply when nothing passes. A general label keeps only evidence tied to the user's own record. Without a label (timeout, error, a named source, a follow-up to a cited answer, a typed route's fallback) the rule gate `EvidenceAcceptancePolicy` decides alone, and an answer it decided because the check gave no label is not cached.
- **Typed connector queries**: `StructuredQueryRouter` sends date, person, and status questions to typed operations with named arguments (`events(in:attendee:)`, `mail(from:to:in:)`, `messages(from:in:)`, `reminders(status:dueIn:)`, `notes(modifiedIn:folder:)`), using `DatePhraseResolver` for phrases such as "next week", "last Friday", "since June", or "between X and Y". Nouns alone widen the scope ("meetings" → Calendar, "texted" → Messages). The results are rendered with their items as sources; an empty result falls back to evidence search. Every operation respects source eligibility and scope.
- **Answering**: `StreamingChatResponder` streams answer deltas from a prompt holding today's local date, weekday, and time, bounded history, and evidence with stable `[S#]` IDs, inside `num_ctx` 8,192 with `num_predict` 1,024 and 512 tokens of headroom (`PromptBudgetPolicy`; Ollama is called with `truncate: false` so an overflow fails instead of silently dropping the prompt's start). When the excerpts lack the answer the model replies `NOT_IN_SOURCES` and the user gets a fixed not-found sentence with the closest matches. Before the prompt is built, `EvidencePresentation` lays the accepted evidence out: the user's own small records before bulk mail, folder, Git and browser blocks (records dated in a dated question's range stay first), and, when more than one block is shown, bulk excerpts of 800 characters or more cut to about 600 characters around the densest run of question terms, marked `[…]`. The instruction asks the model to give each conflicting value with its block's title, date and citation ID. Search-only mode returns evidence without generation.
- **Citation support check**: `CitationValidator` checks that a rendered `[S#]` resolves to accepted evidence, and `CitationSupportCheck` that every web address, email address, date, identifier, number, and capitalized name in a cited sentence appears, normalized, in the blocks it cites, and that every cited ID is a block's. A name the user's question writes, or one of 4 or more letters inside a cited block's web address, email address or file name, holds without a whole-word match. A failing cited answer is retried once with a corrective instruction naming the unsupported claims, then falls back to showing up to 3 excerpts, led by the blocks the failed replies cited. Earlier assistant answers are sent as history without their citation markers. A question about the user's own data with no accepted evidence gets a deterministic reply, without a model call, that names the sources when the question was limited to them.
- **Response cache**: `ResponseCachingResponder` keys answers on `pipelineVersion` (bumped with every retrieval, prompt, or chat-option change), the chat model, the embedding index identifier, the source revision, the local day, and the time zone. `ResponseCachePolicy` never caches date-dependent questions, follow-ups, attached context, live or file routes, not-found replies, evidence fallbacks, or cut-off answers. A migration cleared the cache written before versioning.
- **Memory**: explicit save, inspect, edit, delete, forget, and export. Memories never masquerade as source evidence.

## Data flow

1. User opens the panel and optionally attaches visible context. The question and the attached context travel separately: planning and search use the question only, and the attached context reaches the prompt labelled as user-provided.
2. The planner routes the question: system, connector capability, typed connector query, evidence search, casual, or restricted.
3. A typed connector query answers from stored fields directly; otherwise keyword search runs, then meaning-based search and the intent check run side by side, and fusion orders the candidates. A follow-up searches the earlier question plus the new one and may carry over at most 2 chunks the previous answer cited.
4. The relevance gate, steered by the intent label, accepts or rejects local evidence. Nothing accepted for a question about the user's own data ends in a fixed not-found reply; a general question goes to the model without local content.
5. The responder fits accepted evidence and conversation turns into the token budget, preserving source IDs and excerpts.
6. The provider receives a structured prompt that requires evidence-grounded claims and the not-found signal when evidence is insufficient.
7. Tokens stream to the UI; source cards can appear as soon as retrieval completes. Citations are validated (and checked for support) before the answer is final.
8. Conversation state stores the query, the chunk IDs each answer was grounded in, response, model metadata, and errors locally.

An optional in-memory trace sink (`RetrievalTrace`) records the route, ranked candidates, evidence, gate decision, and terminal for the real-data eval. It is `nil` in production and never logs.

## Persistence

SQLite is the sole MVP persistence foundation. Logical records include sources, documents, chunks, embeddings, indexing jobs, conversations, messages, citations, memories, settings, and schema migrations. FTS5 and vector storage reference stable document/chunk IDs. Writes that update multiple records use transactions; interrupted indexing must not expose half-written documents. Migrations are append-only; the schema is at version 30. Index-format changes (chunker version, embedding index identifier) are detected on launch: affected sources re-chunk on their next sync and the embedding backfill re-embeds chunks whose vectors are missing or stale, with no manual reset. Chunks the model cannot embed are recorded with a retry delay (1 h doubling to 24 h) instead of blocking the job.

Source identity is based on connector type plus canonical location and content metadata. Re-indexing updates changed documents; deletion or movement marks stale records and removes them from retrieval after a successful indexing pass.

## Concurrency and failure boundaries

Indexing, embedding, retrieval, and generation run off the main actor. UI updates are delivered through observable state or async sequences and remain cancellable. A failed connector affects only its source; a failed graph/vector path falls back to keyword search; an unanswered intent check falls back to the rule gate; unavailable Ollama leaves search-only mode usable. While meaning-based search is still being prepared for a source, a personal question with no keyword match says so instead of reporting "not found". Errors carry recovery guidance and are safe to display without leaking content into logs.

## Testing seams

Use protocols for panel/display behavior, shortcut registration, permissions, filesystem access, clock, database, embeddings, inference, and source opening. Unit tests cover chunking, hashing, BM25F ranking, fusion, the relevance gate and intent labels (with a scripted classifier), typed queries and date phrases, context budgets, citation mapping and support, cache policy, redaction, memory commands, and migration behavior. The opt-in real-data eval (`make eval`, `make eval-prepared`; see [eval/README.md](../eval/README.md)) runs the real pipeline over a private copy of the user's index. Integration tests use temporary databases and fixture repositories/documents. Manual acceptance covers multi-monitor behavior, permissions, Ollama setup, streaming cancellation, and clean-machine release installation.

## Future extensions

Screenshots/OCR, richer browser/editor live context, calendar/reminder/email write actions, reranking, external service actions, and bundled MLX/`llama.cpp` inference plug into the same connector, action, context-provider, or `InferenceProvider` boundaries. They require explicit consent and must not change MVP defaults.
