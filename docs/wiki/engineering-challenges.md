# Engineering challenges: how NotchBrain earns trust locally

NotchBrain may look like a sidebar, but its difficult work happens between a user granting narrowly scoped access and a model rendering a claim with a citation. The app must keep macOS desktop behavior predictable, personal data consentful, local search internally consistent, and model output tied to evidence.

Each section states the user-facing failure first, then the underlying engineering problem, the repository treatment, evidence, and the boundary that remains. The [implementation guide](implementation-guide.md) maps these claims to the owning code and tests. The [architecture](architecture.md) page shows how the pieces fit, layer by layer, with a status for each.

## Useful terms

| Term | Meaning in NotchBrain |
| --- | --- |
| Connector | An opt-in adapter that translates one local source family into normalized documents. |
| Committed generation | A complete, transactionally stored view of a source that retrieval is allowed to use. |
| Evidence | A retrieved excerpt with source provenance that may support a citation. |
| Context attachment | Visible, temporary user-approved input such as copied text or active-app metadata. |
| Memory | Explicitly managed durable information; it is not source evidence. |
| Lexical retrieval | Exact-term search, useful for identifiers, paths, and literal phrases. |
| Semantic retrieval | Vector similarity, useful for paraphrase and conceptual recall. |
| Relevance gate | The check that decides whether retrieved local evidence may shape an answer at all. |
| Intent check | A short local-model call that labels a question PERSONAL or GENERAL for the gate. |

## 1. Making a sidebar behave like a macOS feature, not a rogue window

### The problem

A panel must be reachable beside any application without stealing focus at the wrong time, disappearing across displays, intercepting clicks outside its visible shape, or becoming stranded after a screen change.

### Why it was difficult

SwiftUI is appropriate for the changing chat surface but does not own `NSPanel` lifecycle, window level, display frames, focus, Spaces, or global activation. Treating those as view-state details couples rendering to window-manager behavior that cannot be reliably unit-tested from a view hierarchy.

### How NotchBrain handles it

`SidebarPanelController` owns AppKit construction and presentation. `OverlayWindowPolicy`, `SidebarGeometry`, `ActivationBarGeometry`, screen-provider abstractions, and click-shield policy make the rules explicit. SwiftUI views receive presentation state rather than deciding their own window level or coordinates. The activation bar and panel are independent surfaces with focused interaction policies.

### How it is verified

`SidebarPanelControllerTests`, `SidebarGeometryTests`, `OverlayWindowPolicyTests`, `ActivationBarGeometryTests`, `ActivationBarInteractionTests`, and `DesktopSidebarMetricsTests` exercise placement, policy, and state transitions without requiring a physical display.

### Remaining boundary

Automated geometry is not a substitute for manual acceptance across multiple monitors, changing scale/arrangement, full-screen apps, Spaces, and real shortcut permissions.

## 2. Refreshing personal data without half-built search

### The problem

A folder or connector scan may be slow, denied access, cancelled, interrupted, or observe files changing mid-run. If retrieval sees a partly replaced index, citations can point to stale or internally inconsistent documents.

### Why it was difficult

File discovery, hashing, chunking, embedding, graph extraction, FTS maintenance, stale pruning, and connector-health updates are separate operations. A source may also be deleted while an actor has yielded to SQLite. “Just replace the index” is unsafe when an interruption falls between document and chunk writes.

### How NotchBrain handles it

`LocalSourceCoordinator`, `IndexingJobCoordinator`, `LocalSourceRepository`, and `NotchBrainDatabase` normalize source data then commit a reconciled generation in SQLite transactions. Unchanged items stay local; changed and missing external IDs are reconciled only after a completed scan. A reentrancy check prevents an in-flight commit from resurrecting a source removed by the user. Health records last verified state and errors, so a failed refresh preserves prior verified search rather than presenting partial content as current. A sync with no progress for 120 seconds fails and keeps the last verified generation. Every vector carries an embedding index identifier, so a model change re-embeds old vectors. Each document stores its chunker version, so a chunker change re-chunks only the affected sources.

### How it is verified

`SourceIndexCommitTests`, `LocalFileIndexerTests`, `IndexingJobCoordinatorTests`, `SourceLibraryStoreInitialSyncTests`, `FreshInstallConnectorE2ETests`, `ConnectorLifecycleTests`, `ChunkerUpgradeTests`, `EmbeddingBackfillTests`, and database tests cover transactions, cancellation/recovery, stale pruning, initial sync, re-chunking, re-embedding, and source removal behavior.

### Remaining boundary

The five-minute refresh scheduler is a deliberate MVP trade-off, not low-latency filesystem observation. It runs only while the app runs. The re-embed trigger keys on the model name, not the weights digest. A live acceptance run must still cover large/corrupt sources, bookmark revocation, and files changing while a real connector reads them.

## 3. Finding exact facts and remembered ideas in the same corpus

### The problem

“Where is PR #482?” needs exact matching; “what did we decide about annual billing?” may use none of the original words. A single ranking strategy makes one of those questions poor.

### Why it was difficult

Semantic matches can feel plausible while overlooking identifiers; lexical results can over-rank repeated boilerplate. Returning too much context also consumes unified memory and increases the chance that a model treats weak material as proof. Search always returns a "best" match, even for a general question such as "what is Kubernetes?", so rank alone cannot say whether local data belongs in the answer.

### How NotchBrain handles it

`HybridEvidenceRetriever` runs the FTS5 (BM25F) and vector lists in parallel and fuses them by reciprocal rank fusion. It also gathers candidates per connector kind, so a small source is not crowded out. A timed-out vector search falls back to keywords. Hand-tuned orderings then cap results per document, thin near-duplicate passages and recurring bulk mail, and promote records inside a date range. `EvidenceAcceptancePolicy` is the relevance gate: it uses raw BM25 and cosine scores, the question's wording, and the intent check's PERSONAL/GENERAL label, never rank. Source eligibility is enforced before this, in `LocalSourceRepository`. `DeterministicGraphExtractor` still builds a local graph at index time, but graph expansion in retrieval is off by default.

### How it is verified

`LexicalFirstRetrievalTests`, `HybridEvidenceRetrieverTests`, `FederatedRetrievalTests`, `EvidenceAcceptancePolicyTests`, `HybridRelevanceGateTests`, `QuestionIntentGateTests`, `PublicQuestionLeakBarrageTests`, `KnowledgeGraphTests`, `SourceQueryScopeTests`, and `ConnectorAdversarialE2ETests` cover exact-match priority, fallback, gate decisions, general-question leaks, eligibility, provenance, and scope boundaries. The real-data eval scores retrieval apart from answers (section 8).

### Remaining boundary

Ranking quality is corpus-dependent. There is no reranker, and full-scale MRR is 0.76. The gate fails the unseen held-out v4 set: 19/130 general questions (14.6%, target ≤5%) and 8/20 generic-"I" questions (target ≤2/20) let local evidence in. Personal recall is 0.84 and passes. Most leaks are general questions the intent check labels personal. This is the main open risk; see the [answer-accuracy report](../plans/2026-12-20-answer-accuracy-report.md).

## 4. Keeping a fluent answer tied to real evidence

### The problem

A local model can generate polished prose that is unsupported, misattribute a source, or silently blend a saved memory with a document. Citation chips alone do not prove the answer they decorate is grounded.

### Why it was difficult

The model only sees a prompt, while the UI needs a stable source card, safe location, excerpt, and citation identifier. Streaming means the app must handle partial text, cancellation, failure, and source availability without fabricating a completed answer.

### How NotchBrain handles it

`StreamingChatResponder` builds a bounded evidence/context prompt and streams through `ChatStore`. `EvidencePromptFormatter` writes each excerpt as a delimited source block with sanitised headers. The grounded prompt asks the model to answer only from those blocks, name conflicting values, and reply `NOT_IN_SOURCES` when the blocks lack the answer; that token becomes a fixed not-found reply. `CitationValidator` maps citations to accepted `RetrievalEvidence`; `ChatCitationCard` renders source metadata. `CitationSupportCheck` then requires each cited sentence's numbers, dates, emails, identifiers, URLs, and names to appear in its blocks. A failing answer gets one corrective request; if that fails too, the raw evidence is shown. `LocalKnowledgeResponder` and search-only routes remain useful when generation cannot run. `LocalMemoryRepository` is a distinct persistence path, so memories cannot automatically become evidence.

### How it is verified

`CitationSupportTests`, `EvidencePromptFormatterTests`, `NotFoundReplyTests`, `ConnectorCitationMetadataTests`, `ChatCitationCardTests`, `StreamingChatResponderTests`, `AssistantMessageContentTests`, `RealBackendQuestionAcceptanceTests`, and `ProductionPromptBarrageTests` cover citation mapping, support checks, not-found replies, source cards, and streaming. In the round-5 real-data runs, 34/34 and 33/34 cited answers passed the support check.

### Remaining boundary

Citation validation proves a shown citation resolves to an accepted excerpt; it cannot prove every sentence is a logically valid inference. The support check is lexical, so a paraphrased wrong claim with no number or name passes. Mail, messages, and web pages are written by other people, yet the prompt does not mark source text as data rather than instructions, and no test indexes hostile instructions. Today the worst case is a wrong answer, because there are no actions. Users must retain the ability to inspect the original source.

## 5. Running local models within a shared unified-memory budget

### The problem

On Apple silicon, macOS, active applications, model weights, token cache, embedding work, and NotchBrain share one memory pool. A model that loads successfully can still make the desktop feel unusable or fail mid-response.

### Why it was difficult

Provider setup, chat streaming, embeddings, connection retries, timeouts, model roles, and system-profile questions all cross a local HTTP boundary. A local-only product cannot quietly fall back to a hosted provider when this fails.

### How NotchBrain handles it

`InferenceProvider`, `OllamaClient`, `OllamaProvider`, `InferenceStore`, and `StreamingChatResponder` keep provider behavior behind typed status and error models. Chat and embedding models are selected separately (`qwen3:8b` and `nomic-embed-text` by default); `PromptBudgetPolicy` fits each prompt into an 8,192-token window. The intent check reuses the chat model with the same `num_ctx`, so Ollama does not reload between the check and the answer. `InferenceStore` warns when a model may leave too little unified memory. Streaming supports cancellation, a `ChatStore` watchdog, and two transient local-connection retries. If Ollama is absent or unavailable, the app reports recovery guidance and keeps evidence/search paths available. See [architecture](architecture.md) Layers 1 and 5.

### How it is verified

`OllamaClientTests`, `OllamaLiveIntegrationTests` (opt-in), `OllamaSetupViewTests`, `InferenceStoreTests`, `StreamingChatResponderTests`, `PromptBudgetPolicyTests`, `SystemProfileTests`, and `SystemQueryServiceTests` exercise setup states, request/stream parsing, timeout and retry behavior, cancellation, and model-role handling.

### Remaining boundary

The exact model, RAM pressure, disk availability, and Ollama installation are machine-specific. Models are pinned by Ollama tag, not weights digest, and the intent check calls `OllamaClient` directly rather than through `InferenceProvider`. The documented real-Ollama acceptance pass is still required; bundled MLX or `llama.cpp` inference is planned rather than implemented.

## 6. Offering useful live context without creating surveillance

### The problem

Clipboard, active-app, browser, selected-text, and screen features can improve a question—but a system assistant becomes invasive if it collects them continuously or hides what will be sent to a model.

### Why it was difficult

macOS authorization is fragmented: folders, Accessibility/Automation, Full Disk Access, contacts, photos, calendars, and browser storage each fail differently. A connector that has permission to read one source must not become broad permission to inspect the rest of the Mac.

### How NotchBrain handles it

`ContextSafeguards`, `LocalLiveMacContextProvider`, `SourceVocabulary` (the planner's source scope), `SecurityScopedLocalAccess`, and connector-specific status make consent and data category explicit. Attachments are visible, bounded, and removable. Clipboard and selected text expire after one request; other chips stay until removed. Attachments are never searched or routed on. Nothing in them is redacted. Connectors start disconnected; permission failure becomes recoverable health. Browser profile discovery is explicit, source selection is separate from other live-context capabilities, and query scope excludes unauthorized sources.

### How it is verified

`ContextSafeguardsTests`, `LiveMacContextTests`, `SourceAccessRetrievalTests`, `BrowserProfileCatalogTests`, `BrowserProfileConnectorTests`, `FreshInstallSystemE2ETests`, and connector adversarial/end-to-end tests cover explicit attachment, access filtering, discovery, and clean-install behavior.

### Remaining boundary

TCC prompts and Full Disk Access cannot be fully simulated in unit tests. A permission revoked in System Settings is noticed only at the next sync. The app is not sandboxed, and folder sources index `.env` and PEM key files unless Git ignores them. Release acceptance must confirm denial, revocation, reauthorization, and removal paths on a clean macOS account. See [Privacy and permissions](privacy-and-permissions.md).

## 7. Answering dates, counts, and people exactly

### The problem

"How many meetings do I have next week?" or "What did Mail get from this sender in March?" needs a complete list, not the top six excerpts. A model counting excerpts gets it wrong.

### Why it was difficult

Date phrases are relative to the clock and time zone. A typed query must stay read-only, scoped to eligible sources, and must not let the model write SQL. A mixed question needs both a filter and a topic.

### How NotchBrain handles it

`LocalQueryPlanner` sends date, person, status, and folder questions to `StructuredQueryRouter`. It calls typed read-only functions on `LocalSourceRepository` for events, mail, messages, reminders, notes, and photos. Each can list, count, or take the newest, oldest, or next. `DatePhraseResolver` turns phrases into ranges with an injected clock. These routes answer without the model. An empty result falls back to evidence search.

### How it is verified

`StructuredOperationsTests`, `StructuredDatedCountTests`, `StructuredFixRoundOneTests`, `StructuredFixRoundTwoTests`, `ConnectorStructuredQueryTests`, `ConnectorQueryServiceTests`, and `DatePhraseResolverTests`.

### Remaining boundary

The router picks the operation by rules, so a mixed question ("what did someone say about the budget last week") goes to evidence search. Filtered counts are checked only against hand-written facts.

## 8. Measuring accuracy without fooling ourselves

### The problem

Unit tests can pass while real answers are wrong. Tuning against one question set can also make a gate look good on that set and fail elsewhere.

### Why it was difficult

The real index holds private data, so it cannot go into the repository or CI. Ground truth has to be written by someone, and the local model is too slow to rerun hundreds of questions after every change.

### How NotchBrain handles it

`make eval` runs the production pipeline over a private copy of the index. It scores retrieval (hit@6, hit@16, MRR, evidence hit) apart from answers, with exact checks and a leak check for general questions. Separate held-out gate sets, written by an author who never saw the code, measure general-question leaks and personal recall. Prompt and pipeline changes bump the response cache's `pipelineVersion` (now 11). Results are recorded in the [answer-accuracy report](../plans/2026-12-20-answer-accuracy-report.md).

### How it is verified

At 53f708c the full-scale eval answers 47/55 correctly in two runs (43/55 when only citations of the expected item count), with 0 leaks. Two of round 5's four gains came from eval-file edits, not product changes. Held-out v1 and v2 are unchanged; v1 still has 5/20 generic-"I" leaks against a ≤2/20 target. The unseen v4 set fails (section 3). `RealDataEvalHarnessTests` and `EvalScoringTests` cover the harness itself.

### Remaining boundary

There is no release gate: no CI, no hooks, and no script that blocks on a score. Ground truth is silver, written by Claude and not reviewed by the user. There are no indirect-injection, identity, or false-refusal eval cases. See [architecture](architecture.md) Layer 9 and [Development and verification](development.md).

## Lessons that apply across the project

1. Persist a complete, verified local state before making it searchable.
2. Treat a local model as a fallible presentation layer, not an evidence store.
3. Make consent and scope visible in the product model, not an implied side effect.
4. Keep native window policy, retrieval policy, persistence, and inference behind separate testable boundaries.
5. Label automated evidence, manual runtime evidence, and future architecture separately.
6. Judge a gate on questions its tuner never saw; a set used for tuning stops being a test.
