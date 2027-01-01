# Engineering challenges: how MacBrain earns trust locally

MacBrain may look like a chat window, but its difficult work happens between a user granting narrowly scoped access and a model rendering a claim with a citation. The app must keep macOS desktop behavior predictable, personal data consentful, local search internally consistent, and model output tied to evidence.

Each section states the user-facing failure first, then the underlying engineering problem, the repository treatment, evidence, and the boundary that remains. The [implementation guide](implementation-guide.md) maps these claims to the owning code and tests. The [architecture](architecture.md) page shows how the pieces fit, layer by layer, with a status for each.

## Useful terms

| Term | Meaning in MacBrain |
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

This is history: the edge sidebar was removed on 2027-01-01, and MacBrain is now one ordinary window. The section stays because the lessons hold for any floating panel.

### The problem

A panel must be reachable beside any application without stealing focus at the wrong time, disappearing across displays, intercepting clicks outside its visible shape, or becoming stranded after a screen change.

### Why it was difficult

SwiftUI is appropriate for the changing chat surface but does not own `NSPanel` lifecycle, window level, display frames, focus, Spaces, or global activation. Treating those as view-state details couples rendering to window-manager behavior that cannot be reliably unit-tested from a view hierarchy.

### How MacBrain handled it

`SidebarPanelController` owned AppKit construction and presentation. `OverlayWindowPolicy`, `SidebarGeometry`, `ActivationBarGeometry`, screen-provider abstractions, and click-shield policy made the rules explicit. SwiftUI views received presentation state rather than deciding their own window level or coordinates. The activation bar and panel were independent surfaces with focused interaction policies.

### How it was verified

`SidebarPanelControllerTests`, `SidebarGeometryTests`, `OverlayWindowPolicyTests`, `ActivationBarGeometryTests`, and `ActivationBarInteractionTests` exercised placement, policy, and state transitions without requiring a physical display.

### Remaining boundary

Automated geometry was not a substitute for manual acceptance across multiple monitors, changing scale/arrangement, full-screen apps, Spaces, and real shortcut permissions.

## 2. Refreshing personal data without half-built search

### The problem

A folder or connector scan may be slow, denied access, cancelled, interrupted, or observe files changing mid-run. If retrieval sees a partly replaced index, citations can point to stale or internally inconsistent documents.

### Why it was difficult

File discovery, hashing, chunking, embedding, graph extraction, FTS maintenance, stale pruning, and connector-health updates are separate operations. A source may also be deleted while an actor has yielded to SQLite. “Just replace the index” is unsafe when an interruption falls between document and chunk writes.

### How MacBrain handles it

`LocalSourceCoordinator`, `IndexingJobCoordinator`, `LocalSourceRepository`, and `MacBrainDatabase` normalize source data then commit a reconciled generation in SQLite transactions. Unchanged items stay local; changed and missing external IDs are reconciled only after a completed scan. A reentrancy check prevents an in-flight commit from resurrecting a source removed by the user. Health records last verified state and errors, so a failed refresh preserves prior verified search rather than presenting partial content as current. A sync with no progress for 120 seconds fails and keeps the last verified generation. Every vector carries an embedding index identifier, so a model change re-embeds old vectors. Each document stores its chunker version, so a chunker change re-chunks only the affected sources.

### How it is verified

`SourceIndexCommitTests`, `LocalFileIndexerTests`, `IndexingJobCoordinatorTests`, `SourceLibraryStoreInitialSyncTests`, `FreshInstallConnectorE2ETests`, `ConnectorLifecycleTests`, `ChunkerUpgradeTests`, `EmbeddingBackfillTests`, and database tests cover transactions, cancellation/recovery, stale pruning, initial sync, re-chunking, re-embedding, and source removal behavior.

### Remaining boundary

The five-minute refresh scheduler is a deliberate MVP trade-off, not low-latency filesystem observation. It runs only while the app runs. The index is embedded again when the model name or the installed model's digest changes. A live acceptance run must still cover large/corrupt sources, bookmark revocation, and files changing while a real connector reads them.

## 3. Finding exact facts and remembered ideas in the same corpus

### The problem

“Where is PR #482?” needs exact matching; “what did we decide about annual billing?” may use none of the original words. A single ranking strategy makes one of those questions poor.

### Why it was difficult

Semantic matches can feel plausible while overlooking identifiers; lexical results can over-rank repeated boilerplate. Returning too much context also consumes unified memory and increases the chance that a model treats weak material as proof. Search always returns a "best" match, even for a general question such as "what is Kubernetes?", so rank alone cannot say whether local data belongs in the answer.

### How MacBrain handles it

`HybridEvidenceRetriever` runs the FTS5 (BM25F) and vector lists in parallel and fuses them by reciprocal rank fusion. It also gathers candidates per connector kind, so a small source is not crowded out. A timed-out vector search falls back to keywords. Hand-tuned orderings then cap results per document, thin near-duplicate passages and recurring bulk mail, and promote records inside a date range. `EvidenceAcceptancePolicy` is the relevance gate: it uses raw BM25 and cosine scores, the question's wording, and the intent check's PERSONAL/GENERAL label, never rank. For the user's own questions it orders the accepted records and drops none, because the record that answers often uses other words than the question; rules that dropped weaker ones were tried three times and hid answers each time. Source eligibility is enforced before this, in `LocalSourceRepository`. `DeterministicGraphExtractor` still builds a local graph at index time, but graph expansion in retrieval is off by default.

### How it is verified

`LexicalFirstRetrievalTests`, `HybridEvidenceRetrieverTests`, `FederatedRetrievalTests`, `EvidenceAcceptancePolicyTests`, `HybridRelevanceGateTests`, `QuestionIntentGateTests`, `PublicQuestionLeakBarrageTests`, `KnowledgeGraphTests`, `SourceQueryScopeTests`, and `ConnectorAdversarialE2ETests` cover exact-match priority, fallback, gate decisions, general-question leaks, eligibility, provenance, and scope boundaries. The real-data eval scores retrieval apart from answers (section 8).

### Remaining boundary

Ranking quality is corpus-dependent. There is no reranker, and full-scale MRR is 0.79. On the held-out v4 set 13 of 150 general questions (8.7%, target ≤5%) cite only unrelated records, mostly because the intent check calls them personal; personal recall there is 0.83. See [Answer quality](answer-quality.md).

## 4. Keeping a fluent answer tied to real evidence

### The problem

A local model can generate polished prose that is unsupported, misattribute a source, or silently blend a saved memory with a document. Citation chips alone do not prove the answer they decorate is grounded.

### Why it was difficult

The model only sees a prompt, while the UI needs a stable source card, safe location, excerpt, and citation identifier. Streaming means the app must handle partial text, cancellation, failure, and source availability without fabricating a completed answer.

### How MacBrain handles it

`StreamingChatResponder` builds a bounded evidence/context prompt and streams through `ChatStore`. `EvidencePromptFormatter` writes each excerpt as a delimited source block with sanitised headers. The grounded prompt asks the model to answer only from those blocks, name conflicting values, and reply `NOT_IN_SOURCES` when the blocks lack the answer; that token becomes a fixed not-found reply. `CitationValidator` maps citations to accepted `RetrievalEvidence`; `ChatCitationCard` renders source metadata. `CitationSupportCheck` then requires each cited sentence's numbers, dates, emails, identifiers, URLs, and names to appear in its blocks. A failing or uncited answer gets one corrective request; then its supported lines are shown, or one sentence and the closest sources, never their raw text. A record's own day (edited, sent, visited) is labelled as that and does not count as the date of an event. `LocalKnowledgeResponder` and the typed routes remain useful when generation cannot run. `LocalMemoryRepository` is a distinct persistence path, so memories cannot automatically become evidence.

### How it is verified

`CitationSupportTests`, `EvidencePromptFormatterTests`, `NotFoundReplyTests`, `WrongFactTests`, `ConnectorCitationMetadataTests`, `ChatCitationCardTests`, `StreamingChatResponderTests`, `AssistantMessageContentTests`, `RealBackendQuestionAcceptanceTests`, and `ProductionPromptBarrageTests` cover citation mapping, support checks, not-found replies, source cards, and streaming. At fcfe901, 34/34 cited answers of the real-data eval passed the support check.

### Remaining boundary

Citation validation proves a shown citation resolves to an accepted excerpt; it cannot prove every sentence is a logically valid inference. The support check is lexical, so a wrong claim with no number or name passes, and a promise ("the refund will arrive") can be taken for the result. Two sets of word lists that tried to catch this were built and removed, because they rejected right answers. Mail, messages, and web pages are written by other people; the prompt marks them as data and hostile records are tested, but a local model can still be misled. Today the worst case is a wrong answer, because there are no actions. Users must retain the ability to inspect the original source.

## 5. Running local models within a shared unified-memory budget

### The problem

On Apple silicon, macOS, active applications, model weights, token cache, embedding work, and MacBrain share one memory pool. A model that loads successfully can still make the desktop feel unusable or fail mid-response.

### Why it was difficult

Provider setup, chat streaming, embeddings, connection retries, timeouts, model roles, and system-profile questions all cross a local HTTP boundary. A local-only product cannot quietly fall back to a hosted provider when this fails.

### How MacBrain handles it

`InferenceProvider`, `OllamaClient`, `OllamaProvider`, `InferenceStore`, and `StreamingChatResponder` keep provider behavior behind typed status and error models. Chat and embedding models are selected separately (`qwen3:8b` and `nomic-embed-text` by default); `PromptBudgetPolicy` fits each prompt into an 8,192-token window. The intent check reuses the chat model with the same `num_ctx`, so Ollama does not reload between the check and the answer. `InferenceStore` warns when a model may leave too little unified memory. Streaming supports cancellation, a `ChatStore` watchdog, and two transient local-connection retries. If Ollama is absent or unavailable, the app reports recovery guidance and keeps evidence/search paths available. See [architecture](architecture.md) Layers 1 and 5.

### How it is verified

`OllamaClientTests`, `OllamaLiveIntegrationTests` (opt-in), `OllamaSetupViewTests`, `InferenceStoreTests`, `StreamingChatResponderTests`, `PromptBudgetPolicyTests`, `SystemProfileTests`, and `SystemQueryServiceTests` exercise setup states, request/stream parsing, timeout and retry behavior, cancellation, and model-role handling.

### Remaining boundary

The exact model, RAM pressure, disk availability, and Ollama installation are machine-specific. Models are chosen by Ollama tag; a changed digest behind the tag is noticed. The intent check calls `OllamaClient` directly rather than through `InferenceProvider`. The documented real-Ollama acceptance pass is still required; bundled MLX or `llama.cpp` inference is planned rather than implemented.

## 6. Offering useful live context without creating surveillance

### The problem

Clipboard, active-app, browser, selected-text, and screen features can improve a question—but a system assistant becomes invasive if it collects them continuously or hides what will be sent to a model.

### Why it was difficult

macOS authorization is fragmented: folders, Accessibility/Automation, Full Disk Access, contacts, photos, calendars, and browser storage each fail differently. A connector that has permission to read one source must not become broad permission to inspect the rest of the Mac.

### How MacBrain handles it

`ContextSafeguards`, `LocalLiveMacContextProvider`, `SourceVocabulary` (the planner's source scope), `SecurityScopedLocalAccess`, and connector-specific status make consent and data category explicit. Attachments are visible, bounded, and removable. Clipboard and selected text expire after one request; other chips stay until removed. Attachments are never searched or routed on. Nothing in them is searched for secrets. Connectors start disconnected; permission failure becomes recoverable health. Browser profile discovery is explicit, source selection is separate from other live-context capabilities, and query scope excludes unauthorized sources.

### How it is verified

`ContextSafeguardsTests`, `LiveMacContextTests`, `SourceAccessRetrievalTests`, `BrowserProfileCatalogTests`, `BrowserProfileConnectorTests`, `FreshInstallSystemE2ETests`, and connector adversarial/end-to-end tests cover explicit attachment, access filtering, discovery, and clean-install behavior.

### Remaining boundary

TCC prompts and Full Disk Access cannot be fully simulated in unit tests. A revoked permission is noticed when the next question is asked (Notes and Books: at the next sync). The app is not sandboxed. Release acceptance must confirm denial, revocation, reauthorization, and removal paths on a clean macOS account. See [Privacy and permissions](privacy-and-permissions.md).

## 7. Answering dates, counts, and people exactly

### The problem

"How many meetings do I have next week?" or "What did Mail get from this sender in March?" needs a complete list, not the top six excerpts. A model counting excerpts gets it wrong.

### Why it was difficult

Date phrases are relative to the clock and time zone. A typed query must stay read-only, scoped to eligible sources, and must not let the model write SQL. A mixed question needs both a filter and a topic.

### How MacBrain handles it

`LocalQueryPlanner` sends date, person, status, and folder questions to `StructuredQueryRouter`. It calls typed read-only functions on `LocalSourceRepository` for events, mail, messages, reminders, notes, and photos. Each can list, count, or take the newest, oldest, or next. `DatePhraseResolver` turns phrases into ranges with an injected clock. These routes answer without the model. An empty result falls back to evidence search.

### How it is verified

`StructuredOperationsTests`, `StructuredDatedCountTests`, `StructuredFixRoundOneTests`, `StructuredFixRoundTwoTests`, `ConnectorStructuredQueryTests`, `ConnectorQueryServiceTests`, and `DatePhraseResolverTests`.

### Remaining boundary

The router picks the operation by rules, so a mixed question ("what did someone say about the budget last week") goes to evidence search. Filtered counts are checked only against hand-written facts.

## 8. Measuring accuracy without fooling ourselves

### The problem

Unit tests can pass while real answers are wrong. Tuning against one question set can also make a gate look good on that set and fail elsewhere.

### Why it was difficult

Single questions also hide what only a conversation shows: after another topic, the same question used to get a worse answer. The real index holds private data, so it cannot go into the repository or CI. Ground truth has to be written by someone, and the local model is too slow to rerun hundreds of questions after every change.

### How MacBrain handles it

`make eval` runs the production pipeline over a private copy of the index. It scores retrieval (hit@6, hit@16, MRR, evidence hit) apart from answers, with exact checks and a leak check for general questions. `make eval-conversations` types 30 scripted conversations into the app's own chat store, and checks every turn for earlier topics, raw evidence, unrelated citations and secrets. Held-out sets, written by an author who never saw the code, measure unrelated records and personal recall. A change counts as better only beyond the run-to-run variation of about 3 turns. Prompt and pipeline changes bump the response cache's `pipelineVersion` (now 19). Results are on [Answer quality](answer-quality.md).

### How it is verified

At fcfe901: 52/55 single questions, 0 leaks, 127/143 conversation turns on the known set. On 25 conversations kept apart until the end it is 85/135 (63%; 92 after a check by hand): the known set had become the one the product was tuned on. The scorer itself was wrong in both directions and was corrected once; the same answers score 2 to 3 turns higher with the corrected one, and that share is always reported apart. `RealDataEvalHarnessTests`, `EvalScoringTests` and `ConversationEvalScoringTests` cover the harness itself.

### Remaining boundary

The release gate (`make gate`) is local and compares the last single-question result; there is no CI and no threshold for conversations. Ground truth is silver, written by Claude and not reviewed by the user, and the same author tuned the pipeline. Sets that were measured several times are no longer unseen. See [architecture](architecture.md) Layer 9 and [Development and verification](development.md).

## 9. Keeping a whole conversation straight

### The problem

A general question got the right answer and, after it, a line about the to-do list asked about earlier. The same question asked twice got a worse answer the second time. A follow-up lost the record it pointed at.

### Why it was difficult

To keep source text out of general answers, the history left out earlier answers that came from the user's records, but kept their questions. The model saw open questions and answered them all. The opposite fault is as bad: a follow-up without its history has nothing to refer to.

### How MacBrain handles it

`ConversationHistory` sends whole exchanges only: a question with its answer, or neither. A question answered from records carries only the exchanges it continues (`FollowUpResolver`). One answered without records carries the exchange just before it, because no word list knows every follow-up. An answer read from a source that may no longer be used leaves with its question. In the app, an answer still being written when the user leaves the chat is dropped, and Retry replaces the question instead of asking it twice.

### How it is verified

`ConversationCorrectnessTests`, `SourceUseWhilePausedTests`, `ChatStoreTests` and `make eval-conversations`. The conversation the user recorded passes 9 of 9 turns in each of three runs at fcfe901; it passed 2 or 3 before.

### Remaining boundary

In unseen conversations follow-ups are the weakest large group: 19 of 39 passed, and a short one often takes another record. Which questions continue which is decided by wording rules, in English and a little Hinglish, and by the local model's label. Older exchanges are dropped, not summarised.

## 10. Hiding secrets without hiding ordinary text

### The problem

An unrelated follow-up once printed a note with passwords, because an answer that failed its check was replaced by raw evidence.

### Why it was difficult

"PIN" is also a postal code, "pass" also a mountain, and a list under "Keys" may be about music. A rule that reads the question can be talked around; a rule that reads the record hides ordinary facts.

### How MacBrain handles it

Raw evidence is never shown in place of an answer. `SecretRedactor` and `CredentialListMask` read only the record, never the question: known secret forms are replaced by `[hidden secret]` before the text reaches a prompt, an answer, a preview or a cached reply. Two larger versions were written and deleted, one that judged the question's wording and one that recognised addresses, because both hid too much or too little.

### How it is verified

`SecretRedactorTests` holds several hundred ordinary texts that must stay and about 90 secrets with their exact masked form, and bounds the time a hostile text can take. No secret was shown in the last conversation runs.

### Remaining boundary

It is a safety net. A secret in an unknown form, or behind a label in another language, stays visible. See [`docs/privacy.md`](../privacy.md#exclusions-and-sensitive-data).

## Lessons that apply across the project

1. Persist a complete, verified local state before making it searchable.
2. Treat a local model as a fallible presentation layer, not an evidence store.
3. Make consent and scope visible in the product model, not an implied side effect.
4. Keep native window policy, retrieval policy, persistence, and inference behind separate testable boundaries.
5. Label automated evidence, manual runtime evidence, and future architecture separately.
6. Judge a gate on questions its tuner never saw; a set used for tuning stops being a test.
7. Remove a rule that fails an everyday case instead of adding an exception to it. Word lists grow and do not get better.
8. Fix what the user sees first. A right answer under twenty rows of evidence reads as a wrong one.
