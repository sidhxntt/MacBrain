# Engineering implementation guide

This is the code-facing companion to [Features](features.md), [Engineering challenges](engineering-challenges.md) and [Architecture](architecture.md). It names the owning components, the safety boundary, and the test evidence for each feature group. Architecture holds the full request path, the layer-by-layer status and the open gaps; this page does not repeat them. Paths use the Swift target name `NotchBrain`, which is also the product name. Source files are under `Sources/NotchBrain/`, tests under `Tests/NotchBrainTests/`.

| Feature group | Primary ownership | Safety / failure boundary | Verification evidence |
| --- | --- | --- | --- |
| Sidebar and activation | `Services/SidebarPanelController.swift`, `SidebarPanel.swift`, `OverlayWindowPolicy.swift`, `ActivationBarController.swift`, `ActivationBarPanel.swift`, `Support/ActivationBarGeometry.swift`, `SidebarGeometry.swift` | AppKit owns window state; SwiftUI cannot silently alter panel level or display placement. | `SidebarPanelControllerTests`, `SidebarGeometryTests`, `OverlayWindowPolicyTests`, `ActivationBarGeometryTests`, `ActivationBarInteractionTests`, `ActivationPolicyTests`. |
| Workspace and user state | `Stores/ChatStore.swift`, `SourceLibraryStore.swift`, `MemoryStore.swift`, `InferenceStore.swift`, `MainWorkspaceStore.swift`, `OnboardingStore.swift` | `@MainActor` stores publish user-facing state; domain I/O stays in services and actors. | Chat, source-library, memory, inference, workspace and onboarding store tests. |
| Local sources and consent | `Models/SourceConnector.swift`, `Services/SourceConnectors.swift`, `AppleProductivityConnectors.swift`, `AppleMailLocalStoreConnector.swift`, `MessagesConnector.swift`, `BrowserProfileConnector.swift`, `AppleLibraryConnectors.swift`, `LocalFileIndexer.swift`, `SecurityScopedLocalAccess.swift` | Every connector has an explicit kind, configuration and status; a failed or denied read is isolated to that source, and a permission failure sets it to `needsAuthorization`. A new install connects nothing. | Source connector, Mail, Messages, browser profile, calendar, lifecycle, fresh-install and adversarial (`ConnectorAdversarialE2ETests`) tests. |
| Indexing and persistence | `LocalSourceCoordinator.swift`, `SyncWatchdog.swift`, `ConnectorRefreshScheduler.swift`, `IndexingJobCoordinator.swift`, `DocumentChunker.swift`, `FolderIndexingRules.swift`, `LocalSourceRepository.swift`, `NotchBrainDatabase.swift`, `LexicalRankFunction.swift`, `EmbeddingVectorIndex.swift`, `Models/EmbeddingIndex.swift` | Actor-owned SQLite transactions commit complete source state; removal and failed refresh cannot expose a partial index; a stalled sync fails on its watchdog and keeps the last committed state; a chunker or embedding-index change re-chunks or re-embeds automatically. | Database, source-index commit, indexing-job, `SyncWatchdogTests`, `DocumentChunkerTests`, `ChunkerUpgradeTests`, `EmbeddingBackfillTests`, `EmbeddingVectorStorageTests`, `EmbeddingVectorIndexTests`, `FolderIndexSizeControlTests`, `GitIgnoreScanTests`, local-file-indexer, refresh-scheduler and initial-sync tests. |
| Routing and scope | `LocalQueryPlanner.swift`, `SourceVocabulary.swift`, `FollowUpResolver.swift`, `StructuredQueryRouter.swift`, `StructuredConnectorOperations.swift`, `DatePhraseResolver.swift`, `ConnectorQueryService.swift`, `LocalSourceCapabilityResponder.swift`, `LocalFileReadTool.swift` | One deterministic route per question, chosen before any search. Typed queries are read-only and run without the model; an empty result falls back to evidence search. The model never writes SQL or picks a tool. | `LocalQueryPlannerTests`, `StructuredOperationsTests`, `ConnectorStructuredQueryTests`, `DatePhraseResolverTests`, `FollowUpResolverTests`, `ConnectorQueryServiceTests`, `LocalSourceCapabilityResponderTests`. |
| Retrieval and relevance gate | `HybridEvidenceRetriever.swift`, `LexicalSearch.swift`, `QuestionIntentClassifier.swift`, `EvidenceAcceptancePolicy.swift` | Search sees only eligible, committed sources; keyword and vector lists are fused by reciprocal rank; the intent check labels a question PERSONAL or GENERAL (1.5 s), and the rule gate decides when it gives no label; a failed vector search falls back to keywords. Graph expansion exists but is off by default. | `HybridEvidenceRetrieverTests`, `LexicalFirstRetrievalTests`, `HybridRelevanceGateTests`, `QuestionIntentGateTests`, `Round8GateTests`, `EvidenceAcceptancePolicyTests`, `PersonalRoutingTests`, `FollowUpRetrievalTests`, `SourceAccessRetrievalTests`, `PublicQuestionLeakBarrageTests`, `KnowledgeGraphTests`. |
| Citations and answering | `StreamingChatResponder.swift`, `Models/PromptBudgetPolicy.swift`, `PromptTokenEstimator.swift`, `EvidencePromptFormatter.swift`, `NotFoundSentinel.swift`, `LocalKnowledgeResponder.swift`, `CitationValidator.swift`, `CitationSupportCheck.swift`, `ContentFreeReplyCheck.swift`, `Support/ChatCitationCard.swift` | Evidence is bounded by an estimated token budget before prompting. Rendered citations must resolve to accepted evidence and be supported by it. An unsupported or content-free reply gets one corrective retry, then the excerpts are shown. A not-found answer is a fixed reply, never a guess. If the model is unavailable, the user gets the evidence or a recovery message. | Streaming, `PromptBudgetPolicyTests`, `EvidencePromptFormatterTests`, `NotFoundReplyTests`, `CitationSupportTests`, `ContentFreeReplyCheckTests`, citation-card, renderer, `RealBackendQuestionAcceptanceTests` and `ProductionPromptBarrageTests`. |
| Inference and setup | `OllamaClient.swift`, `OllamaProvider.swift`, `Models/InferenceProvider.swift`, `InferenceStore.swift`, `Views/OllamaSetupView.swift` | Only the local Ollama endpoint (`127.0.0.1:11434`) is used; timeout, retry and cancellation are explicit, and there is no cloud fallback. The intent check calls `OllamaClient` directly, not through `InferenceProvider`. | Ollama client, live integration (opt-in), setup view, inference store and streaming tests. |
| Context and live-Mac facts | `Stores/ContextSafeguards.swift`, `LiveMacContextProvider.swift`, `SystemQueryService.swift` | Attached context is request-scoped, visible as chips, bounded, and each chip can be removed. It is not redacted. Live Mac facts are answered without the model. | `ContextSafeguardsTests`, `LiveMacContextTests`, `SystemProfileTests`, `SystemQueryServiceTests`, fresh-install system tests. |
| Sessions, memories, and caching | `LocalChatSessionRepository.swift`, `LocalMemoryRepository.swift`, `ResponseCachingResponder.swift`, `ResponseCachePolicy.swift` | Memory is persisted apart and managed by the user; it is not sent to the model. Cached answers are keyed on pipeline version (11), chat model, embedding index, source revision, local day, time zone, recent history and the prompt. Date-dependent, follow-up and not-found answers, fallbacks and refusals are never cached. | Chat-store/session, `MemoryStoreTests`, `ResponseCachingResponderTests`, `ResponseCachePolicyTests` and database tests. |
| Real-data eval | `RealDataEvalTests.swift`, `RealDataEvalRunner.swift`, `EvalScoring.swift`, `EvalPreparation.swift`, `EvalDatabaseSnapshot.swift`, `EvalDerivedExpectations.swift` (all in `Tests/`), `Models/RetrievalTrace.swift` | Opt-in only (`make eval`, `make eval-prepared`); runs on a private copy of the index; results hold IDs and metrics, never content; the trace sink is `nil` in the app. | `EvalScoringTests`, `EvalPreparationTests`, `EvalDerivedExpectationTests`, `RealDataEvalHarnessTests`, `RetrievalTraceTests`. |

`ChatQueryIntentRouter` is not on the production path. Tests and the barrages still call it, and `LiveMacQueryRouter` is reached only through `ChatQueryIntentRouter`. `SourceQueryScope` is used in production only by `LocalSourceCapabilityResponder` (for "what can you access" questions); the planner's source scope comes from `SourceVocabulary`.

## End-to-end request flow

```text
user question + optional context chips
        │
ResponseCachingResponder ── privacy refusal / exact cache hit
        │
LocalQueryPlanner (PrivacyPromptPolicy, SourceVocabulary, FollowUpResolver)
        ├── restricted / casual / system / capability
        ├── StructuredQueryRouter → ConnectorQueryService (typed, no model)
        │        └── empty result → evidence search
        ▼
evidence search: LocalFileReadTool, else
HybridEvidenceRetriever (BM25F + vectors, RRF) ∥ QuestionIntentClassifier
        │
EvidenceAcceptancePolicy ── nothing accepted → fixed not-found reply
        │
PromptBudgetPolicy → OllamaProvider / OllamaClient (streamed)
        │
CitationSupportCheck + ContentFreeReplyCheck → one retry → else excerpts
        │
CitationValidator → ChatStore → citation cards → LocalChatSessionRepository
```

The ordering is intentional. Routing and source scope happen before retrieval. The intent check and the relevance gate happen before generation. The support check and citation validation happen before rendering. No model path gains filesystem or connector authority. The step-by-step version is in [Architecture: request path](architecture.md#request-path-one-question-from-activation-to-answer).

## Measured status

- `make test` at 53f708c: 594 XCTest tests with 0 failures, and 769 Swift Testing tests with 1 known load-sensitive issue that passes alone.
- Real-data eval at 53f708c, full index: 47/55 answers correct (43/55 counting only the expected item), 0 leaks, citations supported 34/34 and 33/34, MRR 0.76. The 55 questions are silver truth written by Claude, and the file was revised on 2026-12-28.
- Held-out gate sets v1 and v2 are unchanged at 53f708c. The unseen v4 set fails: general-question leaks 19/130 (14.6%, target ≤5%), generic-"I" 8/20 (target ≤2/20), personal recall 101/120 (0.84, passes). The held-out harness runs locally, outside `make`.
- Not built: a reranker, a defence or tests against instructions hidden in indexed content, a semantic cache, a canned reply for greetings (they reach the model once a day), write actions or tools for the model, and a release gate or CI.

Details: [Answer-accuracy report](../plans/2026-12-20-answer-accuracy-report.md) and [Architecture](architecture.md).

## Verification boundary

`make test` is the broad local regression command. It proves deterministic behavior in the test environment, not TCC dialogs, full-screen and Spaces behavior, a local Ollama install, browser-profile format compatibility, or performance on a real personal corpus. Live Ollama tests are opt-in (`NOTCHBRAIN_LIVE_OLLAMA=1`), and `make eval` is run by hand. Nothing blocks a change on a score. The remaining checks belong to the manual acceptance work in [Development and verification](development.md) and [Phase 10](phases/phase-10-hardening-release.md).
