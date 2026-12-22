# Architecture

## Product boundary

NotchBrain is a native macOS app, not a remote service. SwiftUI owns presentation; AppKit owns panel/window behavior; local actors and services own durable data, connector I/O, retrieval, and inference boundaries. The MVP is a local retrieval assistant, not an autonomous agent with invisible filesystem or external-action authority.

## Runtime layers

```text
SwiftUI sidebar, workspaces, and settings
        ↓ @MainActor stores
ChatStore · SourceLibraryStore · MemoryStore · InferenceStore
        ↓ typed services and actors
panel policy · connectors · source coordinator · retrieval · intent check · relevance gate · typed queries · responder
        ↓ local dependencies
SQLite / FTS5 (BM25F) / stored vectors + in-memory vector index · Ollama HTTP on 127.0.0.1 · macOS permission frameworks
```

Views do not parse browser databases, perform SQL, choose window level, read a connector, or parse Ollama streams. Stores publish user-facing state. Services carry domain policy and use protocols/models as test seams. The architecture supports a failure in one connector or provider without invalidating every other local capability.

## Source-to-answer flow

1. A user selects a source or attaches temporary context intentionally.
2. A connector returns normalized documents with stable identity and provenance.
3. The source coordinator runs the sync under a progress-based watchdog, then hashes, chunks (structural chunker v2), and reconciles documents in SQLite.
4. A complete commit updates source health and makes that state retrieval eligible; the embedding backfill then gives new chunks vectors in batches.
5. The query planner and source scope select the relevant local route and authorized corpus. Date, person, and status questions go to typed connector queries.
6. For an evidence search, keyword (BM25F) and vector candidates are gathered together and fused by reciprocal rank fusion into bounded `RetrievalEvidence`.
7. The intent check labels the question personal or general; the relevance gate (`EvidenceAcceptancePolicy`) accepts or rejects the evidence under that label, or alone when no label comes back.
8. Search-only returns evidence, or the streaming responder sends bounded evidence/context and today's date to the local provider. A personal question with nothing accepted gets a fixed not-found reply instead.
9. Citation validation and the support check (with one corrective retry) run, and the chat store renders source cards and persists the local session, including the chunk IDs the answer was grounded in.

## Persistence and consistency

`NotchBrainDatabase` is the single local persistence foundation. It holds connector records, sources, documents, chunks, embeddings, graph records, indexing jobs, conversations, messages, citations, memories, and migrations. FTS/vector records reference stable local IDs. Multi-record mutations use SQLite transactions; a reconciled generation preserves unchanged rows, updates changed rows, removes absent rows, and updates health as one commit. Migrations are append-only (schema 30). Index-format changes (chunker version, embedding index identifier) are detected on launch and re-chunk or re-embed automatically.

The database target name is currently `NotchBrain`; that is an implementation identifier, not the public product name. A connector failure preserves the last verified generation. Source removal deletes its retrieval state rather than leaving orphaned FTS content.

## Concurrency and degradation

`@MainActor` UI stores do not own long-running work. Actors serialize database and coordinator state; async services support cancellation. A failed vector/graph route falls back to lexical retrieval; an intent check that times out (1.5 s) or fails leaves the rule gate to decide; an unavailable local inference provider leaves search-only/evidence behavior available; an inaccessible connector becomes source-local health state. Context, evidence, and conversation are bounded before a provider request, and diagnostics avoid source/prompt content.

## Security boundary

The app receives access through explicit connector configuration, security-scoped folder access, and macOS permissions. Source selection does not authorize unrelated live context. The model receives only an assembled local prompt; it does not hold a database handle or connector permission. Future external write actions must pass through an explicit confirmation boundary.
