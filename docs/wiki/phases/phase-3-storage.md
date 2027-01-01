# Phase 3: local storage

## Problem

Sources, chunks, FTS rows, vectors, jobs, conversations, citations, and memories must survive restarts without allowing an interrupted write to corrupt retrieval.

## Treatment

`MacBrainDatabase` is an actor over one local SQLite file (`Application Support/MacBrain/macbrain.sqlite`). It opens with foreign keys on, WAL journaling and a 120-second busy timeout, so parallel connector scans wait for the single writer instead of failing.

- **Migrations.** Ordered and append-only. Each one runs in its own transaction and records itself in `schema_migrations` and `PRAGMA user_version`. A file from a newer build is refused (`unsupportedSchema`), not opened.
- **Transactions.** Multi-record changes use `BEGIN IMMEDIATE` and roll back on any error.
- **Source generations.** `LocalSourceRepository` hands each scan to `MacBrainDatabase.commitSourceGeneration` (or the reconciled form for file sources). One transaction writes the documents, chunks, FTS rows, connector record, and source health. Before it commits, it checks that the live chunk count equals the FTS row count. A failed check or write leaves the previous verified generation searchable.
- **FTS cleanup.** FTS5 virtual tables do not take part in foreign-key cascades. Removing a source or a chunk deletes its `chunks_fts` rows and vectors explicitly. The foreign-key cascade removes the rest.
- **Chats and memories.** `LocalChatSessionRepository` stores conversations and messages. `LocalMemoryRepository` stores memories. They are separate tables and record types. Citations have no table of their own: each message stores its grounding source and chunk IDs.

## Later changes

The schema grew from version 1 to 30. The main additions:

- Source index state and app metadata (11), the FTS5 table rebuilt with title, body and meta columns and a per-document chunker version (15), embedding failures (23), file fingerprints moved out of the record JSON (24), embeddings rebuilt with per-source change counters (25), cited chunk IDs on messages and in the response cache (28, 29), and embedding budgets (30).
- Every vector carries an index identifier, so a model or format change re-embeds by itself. A chunker change re-chunks only the affected sources.
- The response cache lives in the same file and is trimmed to 500 entries.
- The later answer-accuracy rounds and the close-out added no migration; the schema is still 30. Sources an answer read are stored in the existing grounding column of a message, and ratings in a file beside the database, so that no upgrade was needed. It added read paths: a batched header read without the text column for hybrid retrieval, and structured candidate queries for typed operations. The eval harness copies the database through SQLite's online backup API, so the live index is never changed. See the [accuracy report](../../plans/2026-12-20-answer-accuracy-report.md).

How these tables serve search, the relevance gate and citations is in [Architecture, Layer 3](../architecture.md#layer-3-knowledge-rag), under [Ingest, clean, and metadata](../architecture.md#ingest-clean-and-metadata) and [Chunk, embed, and index](../architecture.md#chunk-embed-and-index).

## Verification and boundary

Temporary-database tests cover the deterministic storage contract: `MacBrainDatabaseTests` (migration, writer wait, atomic writes, chat restore, a message migrated from before chunk IDs), `SourceIndexCommitTests` (a failed generation keeps the old index), `ChunkerUpgradeTests`, `SourceFingerprintStorageTests`, `EmbeddingVectorStorageTests`, `MacBrainDatabaseIndexHealthTests`, `ResponseCachePolicyTests`, and `MemoryStoreTests`. Some tests migrate to an older version first to check an upgrade. Injected failure points stop a write half way. At the current code these suites pass (run without `EmbeddingVectorStorageTests`: 15 XCTest and 46 Swift Testing tests, 0 failures). The last full `make test`, at fcfe901, passed.

No test fills the disk or kills the process mid-write, and there is no CI. Disk exhaustion, interrupted termination, and upgrading a real database stay manual release checks. See [Shipping and operating](../architecture.md#shipping-and-operating).
