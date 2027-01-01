# Connectors and incremental indexing

## Consent before discovery

MacBrain indexes nothing at first launch. A user chooses an individual connector or source, understands what it reads, grants its relevant access, and can pause, reauthorize, or delete it. Folder access uses security-scoped local access; Apple data uses its platform boundary; browser-profile discovery begins only after an explicit connector action. Mail's local store, Messages and Safari history need Full Disk Access, and Books may. A connector reports that need as health (needs authorization) rather than circumventing it.

## One normalized document contract

Eleven connectors exist: Apple Notes, Apple Mail, Calendar, Reminders, Contacts, browser profiles, Messages, Photos metadata, Books, folders and Git repositories (`LocalSourceCoordinator`). Connector implementations translate native records to `ConnectorDocument`/source vocabulary with stable source identity, display metadata, content, date, location, and provenance. PDF pages, Markdown headings/offsets, repository facts, and browser/Apple labels survive normalization so the citation layer can still explain and open the origin.

## Index lifecycle

`LocalSourceCoordinator` reads a connector, applies exclusions, fingerprints relevant content, and delegates changed work to the local repository/database. `DocumentChunker` (version 2) splits on headings, blank-line paragraphs, then sentences, up to 1,200 characters, and keeps stable identities. Messages day transcripts use their own rules and version (201, see Messages below). Chunker versions are stored per document, so a version change re-chunks and re-embeds only the affected sources: the app resyncs them at launch, and until that sync commits they answer from their old chunks. `IndexingJobCoordinator` tracks resumable embedding/graph work. A reconciled source generation updates changed documents, prunes absent external IDs, refreshes health, and becomes visible atomically.

### Sync watchdog and retries

Connectors report a heartbeat (per file, batch, or row page) through `SyncHeartbeat`. A sync fails only after 120 s without progress, with a 2-hour overall cap, measured on a clock that stands still while the Mac sleeps. A failed sync keeps the last verified generation. A source whose sync keeps failing waits out an exponential backoff (5 minutes, doubling to 2 hours, `SyncRetryBackoff`), whether or not it ever synced. A failed source is retried at launch unless it is still backing off, and an interrupted batched sync restarts from its first page. Folder scans check for cancellation inside enumeration and read loops, and a cancelled `git` process is terminated.

### Embedding jobs

Chunks are embedded in batches of 32 per `/api/embed` request with exponential backoff (2 s doubling to 60 s, 5 attempts). A batch that keeps failing is split until only the chunk the model rejects is set aside (retried after 1 h, doubling to 24 h). Progress is persisted, a long job yields to other index work every 64 batches, and a backfill on launch and after each sync queues every chunk without a vector under the current index identifier. Source health shows embedded / total chunks, and how many could not be embedded.

### Keyword and vector indexes

`chunks_fts` has title, body, and meta columns (metadata values only: sender, recipients, attendees, participants, location, folder, mailbox, list, calendar, a named chat, author, URL host, and a file's relative folder and extension; no keys, IDs, dates or absolute paths). A file's name joins the title column. The table is tokenized with `porter unicode61 remove_diacritics 2` and ranked by `macbrain_bm25f`, a BM25F function with per-column length normalization (title weight 3, meta 2, body 1). Vectors are embedded with the model's task prefix and a title/date/kind header; `nomic-embed-text` keeps 256 of its 768 dimensions. They are stored as normalized Float32 under an index identifier (`EmbeddingIndex`), so a change of model, prefix, dimension, header, or format re-embeds everything. The identifier names the model by tag; the digest of the installed model is recorded beside the vectors, and a different digest deletes them and embeds everything again. Search reads them into an in-memory cosine index (`EmbeddingVectorIndex`, half-precision copies, 512 MB cap); there is no ANN index.

While a source refreshes, retrieval uses its prior verified state. An incomplete scan is not a new source generation. A paused source keeps its local data but is neither refreshed nor used in answers until it is resumed; access revocation removes eligibility until reauthorization and successful sync; deletion removes documents, chunks, embeddings, and FTS records from retrieval.

## Connector specifics

- **Apple Mail** reads Mail's local store (Full Disk Access): the Envelope Index for headers and the `.emlx` / `.partial.emlx` files for full bodies, MIME-decoded (text/plain preferred, HTML stripped, quoted-printable, base64, charsets; 64 KiB cap). Trash is indexed and labelled as Trash; Junk and Drafts are skipped. Every sync reconciles the whole envelope, so deleted or moved mail leaves the index, but reads message files only for new or changed mail, newest first (the newest 20,000 messages are kept; a large first sync continues over several syncs). Fresh mail comes before retries of unreadable files, and per-file denial is counted rather than failing the source.
- **Messages** decodes text kept only in `attributedBody` and builds one document per conversation and day, split after a fixed number of messages; only changed days are rebuilt. Each day document is chunked into windows of whole consecutive messages (about 400 UTF-16 units; the header lines go with the first window, the last message of one window starts the next, and a single oversized message is split by the general rules), so meaning search and keyword ranking can find one message inside a long day. A day whose messages fit one window stays one chunk. Every window keeps the day document's title (chat and day) in its embedding header and keyword title column. Upgrading to these windows (Messages chunker version 201) re-chunks and re-embeds Messages only: on a real index this took under a minute; no other source was touched.
- **Calendar** fetches events in one-year slices from two years back to one year ahead (EventKit cuts one query to four years, so an open-ended range misses recent events). Repeating events are expanded from 30 days back to 90 days ahead and described by one series document outside that window. All-day events keep their local day.
- **Browser profiles** read bookmarks, history, Reading List, downloads, and tabs; Safari history comes from `History.db`. Databases are opened read-only with a busy timeout, and a locked one (Chromium or Firefox while the browser runs) is read from a private temporary copy that is deleted afterwards. Permission, lock, and read failures surface as errors, not as an empty profile.
- **Reminders** (EventKit), **Contacts** (names and communication fields) and **Photos** (metadata only, never the original files) read through their Apple frameworks after the matching permission.
- **Books** reports a missing library as unavailable.
- **Git** indexes tracked files only (`git ls-files`; the folder size rules still apply), bounds `git log` to 5,000 commits, and maps a TCC denial to needs-authorization.
- **Apple Notes** pages its AppleScript (25 notes per script) with yields and heartbeats, and maps a timeout and a missing app to distinct errors.
- Connector metadata dates (Mail received and sent, Notes modified, Messages day, browser visits, Calendar start and end, and others) are stored at ingestion as ISO 8601 UTC instants (`ConnectorMetadataDate`), so typed date queries and "newest" / "oldest" answers compare them as text. All-day events also keep their local days. Text shown to the reader keeps the local offset.

The source list distinguishes "scan succeeded, no items" from a failure.

## Folder size control

Folders read plain text, Markdown, PDF page text (PDFKit), code and config files, and `.srt`/`.vtt` captions (cleaned to text). Files that are not UTF-8 are skipped. There is no OCR and no `.docx`, `.rtf` or `.pages` reading.

A developer folder is mostly output nobody asks about. `FolderIndexingRules` leaves out, by name and size while listing: dependency, build, and tool-cache directories (`node_modules`, `.venv`, `__pycache__`, `target`, `.next`, `.cache`, and others); `out/` and `generated/` next to a build marker; lock files; minified bundles, `*.map`, and chunk files; data dumps (`*.csv`, `*.jsonl`, `*.sqlite*`, `*.db` and similar above 256 KiB, `*.json` above 512 KiB); code files above 1 MB and documents (Markdown, text, PDF) above 10 MB; extensionless files that do not sniff as text; and linked Git worktrees verifiably duplicating a repository the scan also reads (the "Index duplicate Git worktrees" setting includes them). By content, when a file is read: minified files (at least 80% of bytes in lines over 1,000 characters), and chunks past 200 per code file or 1,000 per document. Folder sources share an embedding budget of 150,000 chunks, filled in priority order; the rest stay keyword-searchable, and the source shows how far its semantic index reaches.

Measured: in synthetic tests the size rules cut a large folder from 575,927 to 137,990 chunks and peak memory from 1,095 MB to 350 MB (Task C4). On a real code folder they left about a fifth of the chunks estimated under the earlier rules, all embedded within the 150,000-chunk budget (`relaunch-20261223`). Skipping Git-ignored files then made it about a tenth smaller (`relaunch2-20261223`).

## Git-ignored files

A folder source skips whatever Git ignores (`FolderIndexingRules.respectGitIgnore`, on by default, no per-source switch). `GitIgnoredPaths` asks Git once per work tree per scan (`git ls-files --others --ignored --exclude-standard --directory`), so `.gitignore` at every level, `.git/info/exclude` and the global excludes file all apply. The root's own tree counts when the root or a folder above it holds `.git`, and every nested repository, submodule or linked worktree inside the root uses its own rules, as in Git. An ignored folder is skipped without being listed. Files that become ignored leave the index through the normal verified generation commit, never through a separate delete. The source card shows "N Git-ignored files and folders skipped", and the scan log uses the label `git_ignored`.

Failure keeps the old behaviour: if Git is missing, fails, times out (30 s, then terminated) or is refused access, that work tree keeps all its files and the scan logs `Git ignore rules not applied to one work tree: reason <code>` (`git_unavailable`, `permission_denied`, `timed_out`, `git_failed`), with no paths. The `/usr/bin/git` stub counts as missing unless developer tools are installed, so a background scan never triggers the install dialog. A root that its enclosing repository ignores is scanned in full, because the user chose it (this protects, for example, a home directory that is a dotfiles repository ignoring `*`). The rule is not applied to Git repository sources, which index tracked files only. `.gitignore` files themselves are still indexed, since Git does not ignore them.

Why it exists: the first relaunched index included this repository's gitignored `eval/` files and workspace notes, which hold the eval's expected facts, and that invalidated the relaunch eval (`FINALrelaunch-f56698e`, 21/55). The measured effect on the user's code folder is in the section above.

## From index to answer

This page covers what goes into the index. How it is read is in [Retrieval, citations, and memory](retrieval-citations-memory.md) and [Architecture](architecture.md#layer-3-knowledge-rag). In short:

- `HybridEvidenceRetriever` runs the keyword list (`chunks_fts`, BM25F) and the vector list together, adds per-kind lists so a small source is not crowded out by mail and folders, and fuses them by reciprocal rank fusion (k = 60). There is no reranker.
- An intent check (PERSONAL/GENERAL) and the relevance gate (`EvidenceAcceptancePolicy`) decide which local evidence is used, if any. `CitationSupportCheck` checks each cited sentence against its blocks.
- Date, person, status and folder questions use typed read-only operations over connector metadata (`StructuredQueryRouter`, `StructuredConnectorOperations`), which is why the metadata dates above are normalized.
- Only eligible sources are read: not removed, not paused, not needing authorization, and with a verified index.

The index is measured by `make eval` over a private copy of the index (`make eval-prepared` first re-chunks and embeds the copy the way the current build would). `scripts/index-diagnostics.sh` prints aggregate counts only: live chunks against stored vectors, vectors per index identifier, and jobs per source. The full index used for the eval (`relaunch2-20261223`) holds about 207,600 chunks, all embedded. What it scores is on [Answer quality](answer-quality.md).

## Exclusions and limits

The connector policy excludes dependency/build output and supports user exclusions. Path exclusions exist only for folder and Git sources; one Messages chat or one mail folder cannot be excluded. Do not interpret that as a universal secret scanner: users should explicitly exclude sensitive folders. Credential files (`.env`, private keys, token files, `.ssh` and similar folders) are never indexed, and those an earlier version indexed are removed at the next launch. Content is bounded by the prompt budget before prompt assembly, and logs carry no content. Secrets of a known form are masked when a record is read for a question. Mail, Messages, browser pages and cloned repositories hold text other people wrote. The prompt marks it as data, and it cannot open a source block or a chat turn ([Architecture, Layer 7](architecture.md#layer-7-guardrails)). Connector health exposes item count, committed state, last success, and recovery error so users can judge freshness.
