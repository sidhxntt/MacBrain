# Phase 5: connectors and incremental indexing

## Problem

MacBrain needs rich local sources without treating the user’s whole disk or every application database as an implicit corpus.

## Treatment

There are 11 connector kinds: Apple Notes, Apple Mail, Calendar, Reminders, Contacts, browser profiles, Messages, Photos metadata, Apple Books, folders, and Git repositories. Nothing is indexed until the user adds a source. Folders, Git repositories, and browser profiles can be added more than once.

Each connector turns its records into a `ConnectorDocument`: a stable external ID, title, text, source label, dates, metadata, and a content hash. The metadata keeps what a citation needs to open the origin, such as a path or sender. Chunks keep offsets, and PDF pages and line ranges where they apply.

`LocalSourceCoordinator` runs each sync and commits the result as one source generation:

- Folder and Git sources compare file fingerprints, send only changed documents, and list the IDs still present. Anything not listed leaves the index (`commitReconciledSourceGeneration`).
- The other connectors commit their full scan (`commitSourceGeneration`). Batched connectors such as Photos build the next generation in batches and publish it at the end.
- A generation becomes searchable only after its documents, chunks, and health row commit together. Until then, questions use the last verified generation (`ConnectorIndexHealth.isSearchable`).

Index work after a commit is durable. Embedding and graph jobs live in the `indexing_jobs` table and run in `IndexingJobCoordinator`, so a crash or relaunch resumes them. `ConnectorRefreshScheduler` refreshes every connected source about every 5 minutes, at most 3 at once. Each source keeps its own status (ready, syncing, paused, needs authorization, failed) and health: item and chunk counts, last success, last error.

## Later changes

The answer-accuracy work (December 2026) changed the index side:

- Mail now reads Mail's local store (Envelope Index and `.emlx` files) with Full Disk Access. It keeps the newest 20,000 messages.
- `DocumentChunker` version 2 splits by headings, paragraphs, then sentences. Messages day documents are split into windows of whole messages (about 400 UTF-16 units, version 201). The version is stored per document, so a chunker change re-chunks only the affected sources.
- Every vector carries an embedding index identifier (model, prefix, dimensions, header, format). A vector under another identifier counts as missing, so a model change re-embeds. A backfill fix took embedding coverage from 1.4% of chunks to 100%.
- A sync fails after 120 s without progress or 2 hours in all, and keeps the last verified generation. Sources that never synced retry from 5 minutes, doubling to 2 hours.
- `FolderIndexingRules` leaves out build output, lock files, minified files, and large dumps. Folder sources share a 150,000-chunk embedding budget. Folders also skip Git-ignored files, after the repository's own gitignored eval files were indexed and invalidated one eval run.
- Connector dates are written as ISO 8601 at ingestion, so typed date queries sort correctly. Those typed read-only queries (`StructuredConnectorOperations`) run over the indexed records.

The close-out keeps credential files (`.env`, private keys, token files) out of folder and Git sources and removes those an earlier version had indexed. A source paused during a sync stays paused, except Photos during its very first sync. The digest of the embedding model is recorded, and a new one rebuilds the vectors.

At the round-5 restart all 15 configured sources synced without error and the live index's 244,601 chunks were all embedded. (The eval snapshot `relaunch2-20261223`, used for the round-5 scores, is older and holds 207,651 chunks.) For the current design, see [Connectors and indexing](../connectors-and-indexing.md) and the [Knowledge (RAG) layer](../architecture.md#layer-3-knowledge-rag), including [Freshness](../architecture.md#freshness).

## Verification and boundary

Twelve focused suites cover this phase, 124 tests in all, and they pass at fcfe901: `ConnectorLifecycleTests`, `ConnectorAdversarialE2ETests`, `BrowserProfileCatalogTests`, `SourceIndexCommitTests`, `ConnectorRefreshSchedulerTests`, `FreshInstallConnectorE2ETests`, `IndexingJobCoordinatorTests`, `ConnectorIndexHealthTests`, `SyncWatchdogTests`, `GitIgnoreScanTests`, `ChunkerUpgradeTests`, and `EmbeddingBackfillTests`. The adversarial test runs 198 cases: facts, source type, citations, freshness, permissions, and cross-source isolation for every connector kind. `SourceConnectorTests`, `FolderIndexSizeControlTests`, and the Mail and Messages suites add connector detail.

Tests of timeouts move a clock by hand, so they no longer depend on how busy the Mac is. `CredentialExclusionTests` and `SourceUseWhilePausedTests` cover what the close-out added. Indexed text is treated as untrusted when it is read for an answer, not when it is indexed (see [Guardrails](../architecture.md#layer-7-guardrails)).

Storage-format drift, very large libraries, and all permission combinations still need live acceptance. See [Development and verification](../development.md).
