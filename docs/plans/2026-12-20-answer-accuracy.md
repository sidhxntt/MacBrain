# Answer-accuracy implementation plan

Spec: `docs/plans/answer-accuracy-handoff.md` (the handoff). Section numbers below (5.1, 6.4, ...) refer to it. Read the sections your task names before you start.

## Global Constraints

- Swift 6, SwiftPM, macOS 14+. Zero third-party dependencies (Accelerate and other Apple frameworks are fine).
- Source paths are `Sources/MacBrain/...`, tests `Tests/MacBrainTests/...`.
- Do not rename any remaining `MacBrain` identifier: bundle ID `com.macbrain.app`, logger subsystem, `MacBrain.Ollama.*` UserDefaults keys, signing identity, `Application Support/MacBrain/macbrain.sqlite`, `Application Support/MacBrain/local-sources.json`.
- Migrations are append-only. Never edit an existing migration. A new migration takes the next free number after the highest one in `MacBrainDatabase.swift` at the time you start.
- Section 7 guarantees hold: source isolation (`eligibleSourceIDs`, explicit scope narrows every path), public questions never pull local content (replaced on 2026-12-31, see "Amendment 2026-12-31: personal first"), Ollama only on `127.0.0.1`, no source text / prompts / answers in logs, sources searchable only after verified commit. Do not weaken any assertion in `SourceAccessRetrievalTests`, `ConnectorAdversarialE2ETests`, `LexicalFirstRetrievalTests`, `EvidenceAcceptancePolicyTests`, `ProductionPromptBarrageTests`, `SourceIndexCommitTests`, `ConnectorLifecycleTests`. If your change would require it, stop and report BLOCKED with the reason.
- Never read or print the user's personal content. The real DB lives at `~/Library/Application Support/MacBrain/macbrain.sqlite`; do not open it from tests run by `make test`.
- Tests: `make test` must pass except the pre-existing timing-sensitive failure `ChatStoreTests.testBurstStreamingCoalescesPublishedTranscriptUpdates` (fails on the baseline commit; not yours to fix). Iterate with `swift test --disable-sandbox --filter <Suite>` (see the Makefile for the cache env vars `make test` sets).
- When you change an existing test's assertion, list it in your report with the reason. Only the tests a task names as encoding old behaviour may change their assertions freely.
- Index-format changes (Tasks 6 and 7) must be detected on launch and trigger re-chunking / re-embedding automatically; the user should not have to delete files.
- Keep the provider seam clean: new query operations are typed functions with named arguments (future tool layer). Do not build any agent, tool-calling loop, or action layer.
- Commit with conventional-commit subjects. End every commit message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Task 1: Real-data eval harness (handoff 4b, 4c)

Build an opt-in harness that scores the real pipeline against the user's own questions. No real data is needed to build it; it must also work when run later on an older commit (the baseline will be measured retroactively at this task's commit, so keep it self-contained).

Requirements:
1. **Questions file.** `eval/questions.local.json` (gitignored), plus a committed `eval/questions.example.json` with 2–3 obviously fake entries and `eval/README.md` explaining how to fill it. Generate `eval/questions.local.json` as a template of ~30 entries built from the templates in `question-to-ask.md`, with every user-specific field left as an empty string / `TODO` for the user to fill. Schema per entry: `id` (string), `question`, `connector` (connector kind string as used by the app), `expectedItemTitle` (case-insensitive substring of the document title; empty for count/capability questions), `expectedFacts` (array of strings that must appear in the answer), `category` (`lookup` | `structured` | `followUp` | `public`), optional `followUpOf` (id of the entry whose question is asked first in the same conversation), optional `notes`. `public` entries are general-knowledge questions and pass only when no local evidence is cited (leak check).
2. **.gitignore**: add `eval/*.local.json` and `eval/results/`.
3. **Trace seam.** Add an injectable, optional retrieval-trace sink to the answer pipeline (`StreamingChatResponder` and whatever it delegates to) that receives, per question: the plan/route, the ordered candidate list before truncation (up to 16) and the evidence list actually passed to the model, each as chunk ID + document ID + source ID + connector kind + document title, plus the terminal category and the final answer text and its citation IDs mapped to evidence. Default is nil / no-op; production behaviour unchanged. The sink must never log anything; it is an in-memory callback.
4. **Harness.** `Tests/MacBrainTests/RealDataEvalTests.swift`, skipped unless `MACBRAIN_EVAL=1`. It copies the real DB (`macbrain.sqlite` + `-wal` + `-shm`) and `local-sources.json` from `~/Library/Application Support/MacBrain/` (overridable with `MACBRAIN_EVAL_DATA_DIR`) into a temp dir and runs against the copy, so it never mutates the user's index. Chat model from `MACBRAIN_LIVE_CHAT_MODEL` (default `qwen3:8b`), Ollama at `127.0.0.1`. The response cache is bypassed. Follow-up entries run in one conversation after their parent.
5. **Scoring per question:** hit@6 and hit@16 (expected title matched within the first 6 / 16 candidates for the expected connector), evidence hit (expected item among evidence passed to the model), answer correctness (all `expectedFacts` appear after normalisation: lowercase, Unicode-fold, collapse whitespace, strip punctuation except within numbers/emails; AND a citation resolves to the expected item when `expectedItemTitle` is set), route, terminal category, latency. Entries with `TODO` fields are skipped and counted.
6. **Output:** `eval/results/<yyyyMMdd-HHmmss>-<git short sha>.md` (summary table overall and per connector: n, hit@6, hit@16, evidence hit, answer correctness, leak failures) and a sibling `.json` with per-question metrics. The results files contain question IDs and metrics only, not answers or evidence text. Print only the summary table to the test log.
7. `make eval` target running the harness with `MACBRAIN_EVAL=1`.
8. Unit-test the pure parts (normaliser, fact matcher, title matcher, hit@k, report rendering, questions-file decoding incl. TODO skipping) in the normal suite with synthetic data.
9. Remove nothing from `RealBackendQuestionAcceptanceTests`.

## Task 2: Fresh retrieval for follow-ups; separate attached context (handoff 5.1, 5.5)

- 5.1 exactly as specified: always run fresh retrieval; for true follow-ups, retrieval query = previous user question + new question, merged; never use model output as evidence. Persist chunk IDs with assistant messages if needed (new migration, append-only) so a follow-up can re-include the original chunks alongside the fresh ones. Tighten `isGroundedFollowUp` so that a self-contained question ("when is my dentist appointment") is not treated as a follow-up (e.g. require a pronoun/deictic reference without a new content noun phrase, or a "tell me more"/"what about" opener); include tests for both directions.
- 5.5 exactly as specified: `ChatStore.sendDraft()` passes the question and the attached context separately; planner, lexical and vector search use the question only; attached context still reaches the model prompt, labelled as user-provided context.
- Tests encoding the old behaviour that may change: `StreamingChatResponderTests.testGroundedShortFollowUpReusesPersistedSourceCardsWithoutEmbedding`, `QueryPlanResponderTests.testCasualAndGroundedFollowUpPlansEachTerminateOnce`.
- Keep the Task 1 trace sink working (route, candidates, evidence).

## Task 3: Date in prompt, answer length, history budget, per-document cap (handoff 5.2, 5.3, 5.4)

- 5.2: `SystemProfile.promptContext` adds local date (ISO and human), weekday and time, from an injectable clock.
- 5.3: `num_predict` 1024 (update `OllamaClientTests`); bound history by characters so history + evidence + system prompt fits `num_ctx` 8192 with headroom (document the budget arithmetic in a comment, chars≈tokens×3.5 is acceptable as an estimate).
- 5.4: replace per-connected-source cap with a per-document cap (default 2 chunks per document), pass whole chunks (no 1,000-char truncation of a 1,200-char chunk); raise `contextCharacterBudget` only as far as the budget arithmetic above allows. Update `HybridEvidenceRetrieverTests` accordingly.

## Task 4: Response-cache versioning (handoff 5.6)

- Add a pipeline version constant to `ResponseCacheKey` material; bump it whenever retrieval/prompting changes (document this next to the constant).
- New migration that clears `response_cache`.
- Do not cache prompts whose answer depends on the date (date words: today, tomorrow, yesterday, now, this/next/last week/month/year, weekday names, "upcoming", "next event", "due", "recent", "latest", "newest") nor `connector` operations that depend on `now` (nextEvent, firstDueReminder, newest).
- Eval harness bypass from Task 1 keeps working.

## Task 5: Robust embedding jobs and coverage (handoff 6.1)

Not measurable on this machine yet (no populated DB); implement from the code reading, with tests that reproduce the failure mode (a large job and a failing embed call).
- Embed in batches of 32 chunks per `/api/embed` request; persist per-batch progress so a crash resumes; retry failed jobs with exponential backoff (cap attempts, e.g. 5, then mark failed but still eligible for the backfill on next launch).
- Backfill on launch and after each sync: chunks with no embedding for the current index identifier, or with a stale identifier, get queued.
- Surface embedding coverage (embedded / total live chunks) per source in source health (`ConnectorIndexHealth` or equivalent) — counts only.
- Add a diagnostics script `scripts/index-diagnostics.sh` that runs the handoff 4a aggregate queries read-only against the real DB (counts only, never content).

## Task 6: Vector storage and embedding inputs (handoff 6.2, 6.3)

- Store vectors as raw little-endian Float32, L2-normalised at write time. New migration; old JSON vectors are treated as stale and re-embedded via the Task 5 backfill.
- `index_identifier` encodes model name + prefix scheme + header scheme + format version, so any change is detected and re-embedded.
- Prefixes `search_document: ` / `search_query: ` as part of embedding-model configuration (for `nomic-embed-text`; other models get none unless configured). Verify against the current nomic-embed-text model card before hard-coding.
- Embed a short header (title, date, connector kind) plus chunk text.
- In-memory normalised matrix per (source revision, index identifier), invalidated on index commit; dot products with Accelerate (`vDSP`/BLAS); filter by eligible source IDs and identifier before scoring.
- Add a micro-benchmark test (synthetic 50k × 768 vectors) asserting top-k search under 150 ms in release-ish conditions, or skip it when run in debug with a clear message; report the measured number.

## Task 7: Keyword index and chunking (handoff 6.5, 6.7)

- New migration rebuilding `chunks_fts` with `tokenize='porter unicode61 remove_diacritics 2'`, columns: `chunk_id UNINDEXED`, `title`, `body`, `meta` (selected metadata VALUES only: sender, recipients, attendees, location, folder, list, calendar, chat, author, url host — no keys, no IDs, no paths). Recreate the migration-12-style index on the new shadow table. Rank with weighted `bm25()` (title > meta > body is the starting point).
- Query expression: AND-preferring with OR fallback (e.g. try all terms; if under N hits, fall back to OR), stopwords removed, prefix matching for terms ≥ 4 chars only if it measurably helps the existing tests.
- Update all four `searchableText` insert sites.
- `DocumentChunker`: structural splitting on headings, blank-line paragraphs, then sentences, up to the existing 1,200 limit with overlap only when a single paragraph must be split. Chunk IDs change; detect the chunker version and force a full re-index on launch (verified-generation rules still apply).
- Carry raw BM25 scores out of the lexical search for Task 8.

## Task 8: Hybrid candidate union, real scores, relevance gate, graph off (handoff 6.4, 6.6)

- Gather lexical and vector candidates together for every `evidenceSearch` (scoped and unscoped), with scope/eligibility filters applied to both.
- Fuse with reciprocal rank fusion (k=60) for ordering; keep raw BM25 and cosine on each candidate.
- Acceptance gate and the low-confidence flag use real scores: accept a candidate set when (strong lexical match per existing `EvidenceAcceptancePolicy` rules) OR (top cosine ≥ a calibrated threshold AND the question is personal/possessive or scoped). Pick thresholds from synthetic fixtures and document them; they will be re-tuned from the eval.
- Public questions ("What is Kubernetes?") with semantically similar local notes must still not pull local content: keep and extend the leak tests with a case where vector similarity is high but the question is generic.
- Graph expansion disabled in ranking behind a configuration flag (default off).
- Rerank (6.8) is out of this task.

## Task 9: Date normalisation and date-phrase resolver (handoff 8, part 1)

- Normalise Mail `sentDate`, Notes `modified`, Messages `date` (verify its current format from the connector code) to ISO 8601 with offset at ingestion. Parse AppleScript `date as text` output robustly across locales where the connector can request a locale-independent form instead (prefer changing the AppleScript to emit components, e.g. year/month/day/time numbers, over parsing localised text). Bump the connector/source format version so a re-sync happens.
- `DatePhraseResolver` driven by an injected clock and calendar: today, tomorrow, yesterday, this/next/last week, weekday names (next occurrence, and "last <weekday>"), month names (with year inference), "on <date>", "between X and Y". Returns a typed `DateInterval`-like range. Thorough unit tests incl. week-start locale and year boundaries.

## Task 10: Typed structured operations and scope widening (handoff 8, part 2)

- New typed operations with named arguments on top of `MacBrainDatabase.documents(...)`: events(in: range, attendee:), mail(from:, to:, in: range), messages(from:, in: range), reminders(status:, dueIn: range), notes(modifiedIn: range, folder:). Each returns typed results the responder renders with citations.
- Planner: route questions with date phrases / person filters to these operations; widen scope detection so nouns are enough ("meeting(s)", "event", "appointment" → calendar; "email from", "mail" → mail; "texted", "message from" → messages; "todo", "reminder" → reminders).
- Fall back to evidence search when an operation returns nothing.
- Must respect eligibility/scope like every other path (add cases to the isolation tests rather than editing existing ones).

## Task 11: Citation support check and no-evidence reply (handoff 9.1, 9.2)

- 9.1: support check per cited sentence: numbers, dates, email addresses, identifiers and capitalised names must appear (normalised) in the cited excerpt(s). On failure retry once with a corrective instruction, then fall back to the existing fallback.
- 9.2: when the question is clearly about the user's own data (possessive/personal, or scoped) and no evidence is accepted, reply deterministically that nothing was found in the connected sources (name the scope if any) instead of calling the model.
- 9.3 only if trivial after 9.1: stream grounded answers sentence by sentence, holding back only the unverified tail. Otherwise leave and say so in the report.

## Connector fixes (run after Task 1, before Task 2)

Added 2026-12-20 after live diagnosis on the user's machine. Evidence files (read them): `/private/tmp/claude-501/-Users-sidhxntt-Desktop-Code-Products-NotchBrain/116e7ba5-36e1-4623-a201-8e6e14492afc/scratchpad/sync-calendar-diagnosis.md` and `.../scratchpad/connector-audit.md`. The verified atomic-commit guarantee (section 7) still binds: a source becomes searchable only after a complete, verified generation commit. A permission denial must surface as needsAuthorization/permissionDenied, never as "Ready · no indexed items".

## Task C1: Sync watchdog, folder scan scale, retry backoff, Git bounds

- Replace the fixed 120 s wall-clock `syncTimeout` (`LocalSourceCoordinator.swift:18`, `withTimeout` :399-434) with a progress-based watchdog: connectors report a heartbeat (per file / per batch / per row page); fail only after 120 s without progress. Keep an overall safety cap (e.g. 2 h) for runaway scans.
- `LocalFileIndexer.scan` checks `Task.checkCancellation()` in enumeration and read loops; a timed-out or cancelled scan stops promptly.
- Folder exclusions: add `.venv`, `venv`, `__pycache__`, `site-packages`, `target`, `.next`, `.nuxt`, `.turbo`, `.cache`, `coverage`, `.gradle`, `.idea` to the existing excluded directory names. Extensionless files are indexed only if they sniff as text (no NUL byte in the first 8 KiB and valid UTF-8); binaries are skipped.
- Failed sources that never succeeded retry with exponential backoff (5 min, 10, 20, … capped at 2 h) instead of every 300 s forever; `recoverInterruptedSyncs` also picks up `.failed` sources on launch (subject to backoff).
- Git: kill the `git` Process on cancellation/timeout; bound `git log` (e.g. `--max-count=5000`); TCC denial maps to needsAuthorization.
- Notes AppleScript must not run on the MainActor (UI freeze); map -1712 (timeout) and missing app to distinct errors.
- Tests for each behaviour with fakes (no real user data): watchdog resets on heartbeat and fires without one; cancellation stops scan; exclusions and binary sniffing; backoff schedule; git process termination.

## Task C2: Calendar window, browser/Books/SQLite error handling, empty vs failed

- Calendar: EventKit predicates span at most ~4 years; `distantPast..distantFuture` returns []. Fetch in ≤ 1-year slices covering the past 2 years and next 1 year (configurable), dedupe by `calendarItemIdentifier` + occurrence start. "No calendars visible" (0 calendars) reports distinctly from "0 events".
- SQLite reader (`AppleLibraryConnectors.swift:244-284`): open read-only with a busy timeout; when the DB is locked (Chromium/Firefox History while the browser runs), copy the DB (+ `-wal`, `-shm`) to a private temp dir and read the copy, then delete it. Map "locked/busy" distinctly from permission denial (FDA).
- Browser connector: stop swallowing errors with `try?` (`BrowserProfileConnector.swift:54,57,68,71,74,87,168`); permission and read failures surface as errors; a profile that is genuinely empty shows empty. Safari: read `History.db` (history_items + history_visits) in addition to Bookmarks.plist, with the same FDA handling.
- Books: missing DB → sourceUnavailable, not empty Ready.
- Presentation: distinguish "no items found" (scan succeeded, 0 items) from failures in `ConnectorPresentationState`.
- Tests with fixture DBs/plists in temp dirs (locked-DB copy path, error mapping, Safari history parsing, calendar slicing with a fake event store).

## Task C3: Mail and Messages content completeness

- Mail stores previews only. Read full message bodies from the `.emlx` files under `~/Library/Mail/V*/…` matched to Envelope Index rows (ROWID → `<id>.emlx` / `.partial.emlx`), parse MIME (text/plain preferred, else text/html stripped to text; decode quoted-printable/base64 and charsets), cap body at 64 KiB. Fall back to the preview when the file is missing. Index subject + sender + recipients + date + body so chunking produces real multi-chunk documents.
- Mail sync is incremental: don't re-walk all history on every sync (use the max ROWID/date watermark plus a periodic full reconcile, consistent with the verified-generation commit rules).
- Messages: rows with NULL `text` but non-NULL `attributedBody` are currently dropped (`AppleLibraryConnectors.swift:47`). Decode `attributedBody` (typedstream NSAttributedString: try `NSUnarchiver`/`NSKeyedUnarchiver` as appropriate, with a defensive fallback parser) and index the text.
- Tests with synthetic `.emlx` files (multipart, QP, base64, non-UTF-8 charset) and a synthetic chat.db row with attributedBody only. Never use the user's real mail/messages in tests.

## Amendment 2026-12-31: personal first

Decided by the user on 2026-12-28, written into the plan on 2026-12-31. It replaces one guarantee of section 7. The others stand.

- **Old rule:** a public question never pulls local content.
- **New rule:** an answer never cites or uses a record that is not about the question.

What follows from it:

- The question "is this record about the question?" decides, not "is this question personal?" alone. The intent check stays as one signal, because it earns its place (measurement below).
- Under a general label a record is read only when the question is tied to it: by its title, a person, a code or a date of the user's. A record that only mentions what the question names is not read, however much of the question it holds. Under a personal label every accepted record is kept, however far it is. (Further rules were tried and removed, see "Changed again on 2027-01-01".)
- For a question about the user's own things relevance orders the records and drops none (changed on 2027-01-01, see below).
- A code of six or more capitals and digits, or a number of six or more digits that is not round, is an identifier (`DistinctiveIdentifiers`). Public codes and plain numbers have the same shape (`SHA256`, `ISO27001`, `604800`), so for a question not about the user a bare one admits a record only as a reference: the question calls it a booking, an order or a ticket, or the record names its own code ("PNR: …", "Order ID …") and its characters are mixed (`QX7R2T`). "Your order: RTX4070TI graphics card" names a thing, not a code. The best record of an identifier that is asked about is read first. When search ranked it too low to be chosen it takes the last place; it excludes no other record. An identifier that only qualifies something ("my COVID-19 test") changes nothing.
- A general question whose evidence does not answer it gets a short plain answer without citations. A personal lookup gets a not-found reply, never a guess. So does any question worded about the user, whatever its label, and a request to summarize what the user's records say.

Tests that encode the old rule may change only to encode the new one. The suites listed under Global Constraints are otherwise unchanged.

Decisions by measurement, on held-out sets v1, v2 and v4 (450 general and 360 personal questions):

- **The intent check stays.** The same score model fitted without its label lets in about 1.5 to 3.5 times as many general questions with only irrelevant records at the same threshold.
- **No relevance check by the chat model.** Asked which of the found records are about the question, qwen3:8b took 0.6 s at the median. Used as a filter it lost 8 to 26 of the right records per set, where the score rule lost at most one.

### Changed on 2027-01-01: order, do not drop

The first version of this amendment also left out records much weaker than a clearly leading one, and let the records of a booking code exclude the others. Three rounds of rules for it each lost the record that answers in an everyday case, and the model then stated a wrong fact with a citation:

- "When is my car service?" beside a note titled "Car service questions" lost the event "MOT at Hill Garage", and the answer gave the day the note was saved.
- "What time is my cab for the flight on booking QX7R2T?" lost the cab, because the itinerary mail also advertises cabs.

The record that shares the question's words is the closest one in both, so neither words nor cosine tell it from the one that answers. For a question about the user's own things every record the search chose is therefore sent, within the same limits on number and size; only the record of a code the question names may take the last place.

### Changed again on 2027-01-01: rules removed

These rules of this amendment gave wrong answers in everyday cases, and are gone without a replacement:

- **A request for advice labelled personal lost records that hold next to nothing of it.** "When should the rent be paid?" lost the note "Monthly transfer on the 5th", because every "should", "can" or "could" counted as a request for advice. The answer was "not found", or one the model made up ("Where can I park at work?").
- **A general question read a record that holds the name it asks about.** "How many episodes does Severance have?" was answered "2 [S1]" from a note on two episodes left to watch. Neither the share of the words a record holds nor its closeness tells a record about the thing from one that only mentions it.
- **A personal question with "should" or "can" was answered once more without the records.** "How much ibuprofen should Leo take?" got a dose the model made up. It now gets the not-found reply, like any other personal question.

Three narrower ways to read a record under a general label were tried on invented questions the same day and left out: a mail that holds most of the question, half of it in its title ("How long does a Tesla Model Y battery warranty last?" became "one hour", from a mail about a workshop appointment); a chat or note that holds all of it; and further records like one already read, which changed nothing. A question about the user's own record therefore depends on the intent check calling it personal, as it does for "What's the backup plan for Marigold?".
