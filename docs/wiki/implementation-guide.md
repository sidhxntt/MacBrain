# Engineering implementation guide

This is the code-facing companion to [Features](features.md) and [Engineering challenges](engineering-challenges.md). It identifies the owning components, the safety boundary, and the available verification evidence. Paths use the current Swift target name `NotchBrain`, which is also the published product name.

| Feature group | Primary ownership | Safety / failure boundary | Verification evidence |
| --- | --- | --- | --- |
| Sidebar and activation | `Services/SidebarPanelController.swift`, `SidebarPanel.swift`, `OverlayWindowPolicy.swift`, activation-bar and geometry helpers | AppKit owns window state; SwiftUI cannot silently alter panel level or display placement. | `SidebarPanelControllerTests`, `SidebarGeometryTests`, `OverlayWindowPolicyTests`, activation-bar tests. |
| Workspace and user state | `Stores/ChatStore.swift`, `SourceLibraryStore.swift`, `MemoryStore.swift`, `InferenceStore.swift`, `MainWorkspaceStore.swift` | `@MainActor` stores publish user-facing state; domain I/O remains in services/actors. | Store, workspace, chat, memory, onboarding, and preferences tests. |
| Local sources and consent | `Models/SourceConnector.swift`, `Services/SourceConnectors.swift`, Apple/browser/file connectors, `SecurityScopedLocalAccess.swift` | Every connector has an explicit type/configuration/status; failed or denied access is isolated to that source. | Source connector, browser profile, structured query, lifecycle, fresh-install, and adversarial tests. |
| Indexing and persistence | `LocalSourceCoordinator.swift`, `SyncWatchdog.swift`, `IndexingJobCoordinator.swift`, `DocumentChunker.swift`, `FolderIndexingRules.swift`, `LocalSourceRepository.swift`, `NotchBrainDatabase.swift`, `LexicalRankFunction.swift`, `EmbeddingVectorIndex.swift`, `Models/EmbeddingIndex.swift` | Actor-owned SQLite transactions commit complete source state; removal and failed refresh cannot expose a partial index; a stalled sync fails on its watchdog without replacing the committed state; index-format changes re-chunk and re-embed automatically. | Database, source-index commit, indexing-job, `SyncWatchdogTests`, `DocumentChunkerTests`, `ChunkerUpgradeTests`, `EmbeddingBackfillTests`, `EmbeddingVectorStorageTests`, `EmbeddingVectorIndexTests`, `FolderIndexSizeControlTests`, local-file-indexer, scheduler, and initial-sync tests. |
| Retrieval and scope | `HybridEvidenceRetriever.swift`, `LexicalSearch.swift`, `QuestionIntentClassifier.swift`, `EvidenceAcceptancePolicy.swift`, `FollowUpResolver.swift`, `StructuredQueryRouter.swift`, `StructuredConnectorOperations.swift`, `DatePhraseResolver.swift`, `ConnectorQueryService.swift`, `SourceQueryScope.swift` | Search sees only authorized committed sources; keyword and vector candidates are fused by rank; general questions never pull local content that only shares a topic; the rule gate decides when the intent check gives no label; semantic/graph degradation falls back to lexical retrieval. | Lexical-first, `HybridRelevanceGateTests`, `QuestionIntentGateTests`, `Round8GateTests`, evidence-policy, `FollowUpRetrievalTests`, `StructuredOperationsTests`, `DatePhraseResolverTests`, scope, connector-query, and graph tests. |
| Citations and answering | `StreamingChatResponder.swift`, `PromptBudgetPolicy.swift`, `PromptTokenEstimator.swift`, `EvidencePromptFormatter.swift`, `NotFoundSentinel.swift`, `LocalKnowledgeResponder.swift`, `CitationValidator.swift`, `CitationSupportCheck.swift`, `ChatCitationCard.swift` | Evidence is bounded by an estimated token budget before prompting; rendered citations must resolve to accepted evidence and, with the support check, be supported by it (one corrective retry, then the excerpts); a not-found answer is a fixed reply, never a guess; search-only survives provider failure. | Streaming, `PromptBudgetPolicyTests`, `NotFoundReplyTests`, `CitationSupportTests`, citation-card, renderer, real-backend question, and prompt-barrage tests. |
| Inference and setup | `OllamaClient.swift`, `OllamaProvider.swift`, `InferenceProvider.swift`, `InferenceStore.swift`, `OllamaSetupView.swift` | Only a local Ollama endpoint is used; timeout/retry/cancellation are explicit and no cloud fallback is implied. | Ollama client/live integration/setup, inference store, and streaming tests. |
| Context and live-Mac routing | `ContextSafeguards.swift`, `LiveMacContextProvider.swift`, `LiveMacQueryRouter.swift`, `SystemQueryService.swift` | Context is request-scoped, visible, bounded, redacted, and independently disableable. | Context-safeguards, live-Mac context/router, system-profile, and fresh-install system tests. |
| Sessions, memories, and caching | `LocalChatSessionRepository.swift`, `LocalMemoryRepository.swift`, `ResponseCachingResponder.swift`, `ResponseCachePolicy.swift` | Memory is separately persisted and user-managed; cached responses are keyed on pipeline version, models, source revision, and local day rather than silently outliving pipeline or source changes; date-dependent, follow-up, and not-found answers are never cached. | Chat-store/session, memory-store, response-cache, `ResponseCachePolicyTests`, and database tests. |
| Real-data eval | `Tests/NotchBrainTests/RealDataEvalTests.swift`, `RealDataEvalRunner.swift`, `EvalScoring.swift`, `EvalPreparation.swift`, `Models/RetrievalTrace.swift` | Opt-in only; runs on a private copy of the index; results hold IDs and metrics, never content; the trace sink is `nil` in production. | `EvalScoringTests`, `EvalPreparationTests`, `RealDataEvalHarnessTests`, `RetrievalTraceTests`. |

## End-to-end request flow

```text
user query + optional visible context
        │
ChatQueryIntentRouter / LocalQueryPlanner
        │
SourceQueryScope + LiveMacQueryRouter
        │
        ├── StructuredQueryRouter → typed connector operations ──┐
        │                                                         │
HybridEvidenceRetriever (BM25F + vectors, RRF)                    │
        │                                                         │
QuestionIntentClassifier → EvidenceAcceptancePolicy               │
        │                         │                               │
        │          search-only / not-found reply                  │
        ▼                                                         │
StreamingChatResponder → OllamaProvider/OllamaClient              │
        │                                                         │
CitationValidator (+ support check) → ChatStore → SwiftUI citation cards
        │
LocalChatSessionRepository / NotchBrainDatabase
```

The important ordering is intentional: routing and source scope happen before retrieval; the intent check and evidence acceptance happen before generation; citation validation happens before rendering; persistence receives the resulting local session state. No model path gains filesystem or connector authority.

## Verification boundary

`make test` is the broad local regression command. It proves deterministic behavior covered by the test environment, not TCC dialogs, full-screen/Spaces behavior, a local Ollama installation, browser-profile format compatibility, or performance under a real personal corpus. Those conditions belong to the manual acceptance work in [Development and verification](development.md) and [Phase 10](phases/phase-10-hardening-release.md).
