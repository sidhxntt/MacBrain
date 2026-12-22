# Answer accuracy: final report

Plan: [`2026-12-20-answer-accuracy.md`](2026-12-20-answer-accuracy.md). Handoff: [`answer-accuracy-handoff.md`](answer-accuracy-handoff.md). Branch `answer-accuracy`, measured at f56698e (2026-12-23). Chat model qwen3:8b, embedding model nomic-embed-text, Ollama on 127.0.0.1.

Every number below is an aggregate. No question text, answer, title or other personal content appears in this report. Per-run files are in `eval/results/<label>.md` and `.json` (gitignored).

## Outcome summary

- **Answer accuracy on the real-data eval rose from 28/55 (51%) to 43/55 (78%).** Both runs used the same pre-relaunch snapshot (`BASELINE-7eab9bb` → `FINALsnap-f56698e`). Retrieval improved too: hit@6 went from 25/32 to 32/35, hit@16 from 27/32 to 33/35, MRR from 0.75 to 0.90, and evidence hit from 26/35 to 32/35.
- **No leaks.** No general question used local content on the real-data eval at baseline or at the final head. The only real leak, in one intermediate Task 8 round (`T8r2-94e688a`), was never merged.
- **The relevance gate passes the unseen held-out set v3.** It was measured once at f56698e with real vectors. General-question leaks were 5/130 (3.8%, target ≤5%), generic-"I" questions 1/20, and personal recall 103/120 (0.86, target ≥0.75). The intent check took 137 ms median and 165 ms at most.
- **The suspected embedding defect (handoff 6.1) was confirmed and fixed.** Embedding coverage went from 1.4% of live chunks to 100%: 4,232/4,232 on the snapshot, then 214,588/214,588 across every source after the real relaunch.
- **The relaunch eval (`FINALrelaunch-f56698e`, 21/55) is not a valid accuracy figure.** The Code folder source indexed this repository's own eval files, which hold the expected facts for 51 of the 55 questions, so those files outranked the real records. A diagnostic copy with those files removed scored 27/55. The rest of the gap comes from a much larger index (hit@16 26/35) and 4 expected facts that are now stale. A valid post-relaunch number needs the folder fixed and a re-run (see the actions section).
- **Structured questions improved from 4/13 to 7/13, follow-ups from 2/6 to 6/6, lookups from 16/30 to 24/30.** Every connector improved or held except contacts, which stayed at 4/5. Messages MRR fell from 0.83 to 0.76, but its hit rates rose.
- **The citation support check (Task 11) turned 4 unsupported model answers into excerpt fallbacks.** As a result, "answer correct (model)" is 39/55 at FINALsnap, against 43/55 at T8final.
- **Tests:** on a quiet machine, XCTest ran 522 tests with 0 failures (8 skipped). Swift Testing ran 696 tests with 1 known load-sensitive timing flake, which passes 5 times out of 5 when run alone. No section-7 guarantee suite was modified.
- **The whole-branch review left one Important finding:** answers given while vector coverage is incomplete could be cached and replayed. It is fixed on `lane/final` (856e730) but not merged, because the merge ran into load-sensitive test failures that also fail without the fix. The user needs to review and merge it, and to merge the branch into `main`.

## Ground-truth caveat

The 55 real-data questions in `eval/questions.local.json` are **silver** ground truth. Claude wrote them from the user's own indexed data, with the user's authorisation (2026-12-20, while the user was offline). The user did not write or review them. The set has 30 lookup, 13 structured, 6 follow-up and 6 public questions over Notes (15), Messages (9), Mail (7), browser (6), Contacts (5), Reminders (5) and Photos (2). The same author also tuned the pipeline, so the set may share blind spots with the implementation. Calendar, folder and full mail bodies were not indexed when the set was written, so they are not covered. Treat a change of one or two questions as model noise. The independently authored held-out gate sets below are the stronger check on the relevance gate.

## Baseline vs per-batch results

### Overall

All runs before the relaunch use the same snapshot (`eval/snapshots/baseline-20261220`). "Prepared" means the copy was re-chunked and re-embedded before asking. Without preparation, a run after migration 25 uses keyword search only, because that migration drops the old vectors. hit@k counts only questions whose retrieval ran with an expected title, so its denominator moved from 32 to 35 when follow-ups started running retrieval (Task 2).

| Run (label) | Contents | Answer correct | Correct (model) | hit@6 | hit@16 | MRR | Evidence hit | Leaks | Fallback |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `BASELINE-7eab9bb` | Task 1 harness, old pipeline | 28/55 (51%) | 28/55 | 25/32 | 27/32 | 0.75 | 26/35 | 0 | 0 |
| `T2-c5d65a5` | + fresh follow-up retrieval | 32/55 (58%) | 32/55 | 28/35 | 30/35 | 0.76 | 26/35 | 0 | 0 |
| `T7only-4324d37` | Task 7 alone (BM25F, chunker v2) | 31/55 (56%) | 25/55 | 28/32 | 30/32 | 0.78 | 29/35 | 0 | 8 |
| `T2T3-867f33b` | Tasks 2 + 3 + not-found reply | 36/55 (65%) | 36/55 | 28/35 | 30/35 | 0.76 | 27/35 | 0 | 0 |
| `T2T3fix-4f0a85f` | + token-aware budget | 36/55 (65%) | 36/55 | 28/35 | 30/35 | 0.76 | 27/35 | 0 | 0 |
| `INTEG1-b8b3261` | T1–3, T5–7, C1–C3; not prepared | 38/55 (69%) | 38/55 | 32/35 | 32/35 | 0.80 | 31/35 | 0 | 0 |
| `INTEG2prep-1ee1f71` | + E2, T9; prepared | 39/55 (71%) | 39/55 | 32/35 | 33/35 | 0.85 | 31/35 | 0 | 0 |
| `T8prep-2cf88c3` | + first Task 8 gate | 38/55 (69%) | 38/55 | 32/35 | 32/35 | 0.89 | 30/35 | 0 | 0 |
| `T10fix-38d25c3` | + T4, C4, Task 10 typed queries | 42/55 (76%) | 42/55 | 32/35 | 33/35 | 0.85 | 31/35 | 0 | 0 |
| `T8r2-94e688a` | Task 8 rule-gate round (not merged) | 37/55 (67%) | 37/55 | 32/35 | 33/35 | 0.90 | 30/35 | **1** | 0 |
| `T8conv-0c4f01b` | last rule-gate round (not merged) | 41/55 (75%) | 41/55 | 32/35 | 33/35 | 0.90 | 30/35 | 0 | 0 |
| `T8intent-2d0245c` | first intent-check head (not merged) | 40/55 (73%) | 40/55 | 32/35 | 33/35 | 0.90 | 29/35 | 0 | 0 |
| `T8final-8c6a441` | Task 8 intent check + rule gate, merged | 43/55 (78%) | 43/55 | 32/35 | 33/35 | 0.90 | 32/35 | 0 | 0 |
| **`FINALsnap-f56698e`** | + Task 11 citation support, docs | **43/55 (78%)** | 39/55 | 32/35 | 33/35 | 0.90 | 32/35 | 0 | 4 |
| `FINALrelaunch-f56698e` | relaunched real index (**invalid**, see below) | 21/55 (38%) | 19/55 | 26/35 | 26/35 | 0.56 | 24/35 | 0 | 2 |
| `DIAGrelaunchNoEvalFiles-f56698e` | relaunch copy without eval/workspace files | 27/55 (49%) | 23/55 | 26/35 | 26/35 | 0.61 | 24/35 | 0 | 5 |

The other T8 rounds (`T8fix-74042ac` 38/55, `T8conv-c4b737a` 39/55, `T8conv-a404427` 41/55, `T8conv-428809d` 41/55) and `T10prep-708855c` (42/55) are in `eval/results/`. Each had 0 leaks.

By category (baseline → FINALsnap): lookup 16/30 → 24/30, structured 4/13 → 7/13, follow-up 2/6 → 6/6, public 6/6 → 6/6. FINALrelaunch: 9/30, 4/13, 2/6, 6/6.

### Per connector: baseline, FINALsnap, FINALrelaunch

| Connector | n | Answer correct | hit@6 | hit@16 | MRR | Evidence hit | Leaks |
|---|---:|---|---|---|---|---|---|
| (public, no connector) | 6 | 6/6 → 6/6 → 6/6 | – | – | – | – | 0 → 0 → 0 |
| appleMail | 7 | 3/7 → 6/7 → 1/7 | 2/3 → 3/3 → 3/3 | 3/3 → 3/3 → 3/3 | 0.71 → 1.00 → 1.00 | 2/3 → 3/3 → 3/3 | 0 → 0 → 0 |
| appleNotes | 15 | 6/15 → 12/15 → 5/15 | 10/11 → 12/13 → 10/13 | 11/11 → 13/13 → 10/13 | 0.87 → 0.93 → 0.59 | 12/13 → 13/13 → 10/13 | 0 → 0 → 0 |
| browserProfile | 6 | 2/6 → 3/6 → 2/6 | 2/5 → 5/5 → 4/5 | 2/5 → 5/5 → 4/5 | 0.40 → 1.00 → 0.67 | 2/5 → 4/5 → 3/5 | 0 → 0 → 0 |
| contacts | 5 | 4/5 → 4/5 → 1/5 | 3/4 → 3/4 → 3/4 | 3/4 → 3/4 → 3/4 | 0.75 → 0.75 → 0.62 | 3/4 → 3/4 → 3/4 | 0 → 0 → 0 |
| messages | 9 | 3/9 → 6/9 → 2/9 | 5/6 → 6/7 → 3/7 | 5/6 → 6/7 → 3/7 | 0.83 → 0.76 → 0.17 | 5/7 → 6/7 → 3/7 | 0 → 0 → 0 |
| photos | 2 | 0/2 → 1/2 → 1/2 | 1/1 → 1/1 → 1/1 | 1/1 → 1/1 → 1/1 | 0.33 → 1.00 → 1.00 | 0/1 → 1/1 → 1/1 | 0 → 0 → 0 |
| reminders | 5 | 4/5 → 5/5 → 3/5 | 2/2 → 2/2 → 2/2 | 2/2 → 2/2 → 2/2 | 1.00 → 1.00 → 0.50 | 2/2 → 2/2 → 1/2 | 0 → 0 → 0 |

The hit@k denominators grew because follow-ups now run retrieval: appleNotes went from 11 to 13 and messages from 6 to 7. The FINALsnap fallbacks were followup-pronoun-notes-routine (appleNotes), followup-pronoun-messages-booking (messages), browser-tracker-site-paraphrase and browser-bookmark-domain (browserProfile).

### Answer correct per connector across batches

| Connector | BASELINE | T2 | T2T3 | INTEG1 | INTEG2prep | T10fix | T8final | FINALsnap | FINALrelaunch |
|---|---|---|---|---|---|---|---|---|---|
| appleMail | 3/7 | 3/7 | 3/7 | 4/7 | 4/7 | 6/7 | 6/7 | 6/7 | 1/7 |
| appleNotes | 6/15 | 9/15 | 11/15 | 10/15 | 11/15 | 11/15 | 12/15 | 12/15 | 5/15 |
| browserProfile | 2/6 | 2/6 | 2/6 | 4/6 | 4/6 | 4/6 | 3/6 | 3/6 | 2/6 |
| contacts | 4/5 | 4/5 | 4/5 | 4/5 | 4/5 | 4/5 | 4/5 | 4/5 | 1/5 |
| messages | 3/9 | 4/9 | 5/9 | 5/9 | 5/9 | 5/9 | 6/9 | 6/9 | 2/9 |
| photos | 0/2 | 0/2 | 1/2 | 1/2 | 1/2 | 1/2 | 1/2 | 1/2 | 1/2 |
| reminders | 4/5 | 4/5 | 4/5 | 4/5 | 4/5 | 5/5 | 5/5 | 5/5 | 3/5 |
| public | 6/6 | 6/6 | 6/6 | 6/6 | 6/6 | 6/6 | 6/6 | 6/6 | 6/6 |

### Why FINALrelaunch is not a valid accuracy number

- **The eval files were indexed.** The relaunched Code folder source contains this repository's `eval/` folder (81 documents, including `questions.local.json` and 76 result files) and 77 `.superpowers` workspace notes, 3,462 chunks in all. These files hold the expected facts for 51 of the 55 questions. FINALrelaunch lost 25 questions against FINALsnap at the same commit. In 18 of them the answer had the right facts but the wrong citation, and all 18 have those facts in the eval files.
- **The diagnostic copy shows the effect.** With those 158 documents removed from a separate copy, the score was 27/55. Of the 17 questions it still lost against FINALsnap, 7 were retrieval misses at 16, 7 had missing facts, 1 was a fallback, 1 an evidence miss and 1 a wrong citation.
- **The index is much larger.** It went from 4,232 chunks to 214,588, with full mail bodies, 18,199 mail items and 6,601 Messages day-documents. Retrieval fell (hit@16 26/35), and Messages MRR fell to 0.14–0.17. Median answer latency went from 1.6 s to 4.0 s.
- **Four expected facts are stale.** structured-mail-count and structured-notes-count still give the pre-relaunch counts (Mail 2,598 → 18,199; Notes 24 → 27), and structured-mail-newest and -oldest are probably stale too. No expectedFacts were changed.
- **The eval set itself was revalidated.** Of 35 expected titles, 27 were unchanged and 8 were re-pointed to the new document shapes (6 to a Messages day-document, 1 to a conversation document and 1 to a Photos title with a narrow no-break space). After that, 35 of 35 were found. A backup is in `eval/questions.local.json.bak-20261223`.

## Held-out gate results

The held-out sets are synthetic. Each has a fixture corpus of about 40–45 documents, 150 public questions (130 plain and 20 generic-"I"), 120 personal questions (110 of them without "my") and 30 ambiguous ones. The implementers never saw them. They are measured by a scratch harness test outside the repository that runs the production pipeline over the fixture. Targets: general leaks ≤5%, personal recall ≥0.75.

| Set | How often fed back | Head | Embeddings | Public leaks | Generic-I leaks | Personal recall |
|---|---|---|---|---:|---:|---:|
| v1 | many rounds: class-level findings reached the Task 8 implementers in rounds r5–r8 and in the intent redesign | a404427 | fixture `TopicEmbedder` (hashed words: **not valid for recall**) | 3.08% | – | 0.59 |
| v1 | same | 428809d / 0c4f01b | fixture | 4/130, 3/130 | – | 73/120, 71/120 |
| v1 | same | d044989 (no gate) | real nomic | 73/130 | – | 98/120 |
| v1 | same | 428809d / 0c4f01b (rule gate) | real nomic | 6/130, 4/130 | – | 76/120, 76/120 |
| v1 | same | 69910ea (intent check with titles) | real nomic | 11/130 | – | 109/120 |
| v1 | same | 8c6a441 (Task 8 final) | real nomic | 2/130 | 5/20 | 102/120 |
| v2 | 3 measurements, aggregate feedback only | 69910ea | real nomic | 11/130 (8.5%, fail) | – | 103/120 |
| v2 | same | 2d0245c | real nomic | 0/130 | – | 65/120 (fail) |
| v2 | same | 8c6a441 | real nomic | 4/130 (3.1%) | 1/20 | 100/120 (0.83) |
| **v3** | **used once, never fed back** | **f56698e** | real nomic (45/45 chunks) | **5/130 (3.8%)** | **1/20 (5%)** | **103/120 (0.86)** |

**Lesson from v1.** The first rounds of v1 were measured with the fixture's hashed-word embedder. That embedder cannot match paraphrase, Hinglish or implicit questions by meaning, so recall and cosine tuning were measured on fake vectors. The plateau at 0.59–0.61 over four rounds came from that, combined with word-list patching. With real vectors, public and personal cosines overlapped (median 0.66 vs 0.71), so neither rules nor a cosine threshold could separate them. That finding led to the Task 8 redesign: a local intent check in front of the rule gate.

**v3 detail (f56698e).** Intent check: the production `OllamaQuestionIntentClassifier` on qwen3:8b. The harness used a 10 s timeout and the app uses 1.5 s. It ran on 297 of 300 asks with no timeouts, at a median of 137 ms, p90 161 ms and maximum 165 ms.

| Class | Result |
|---|---|
| public plain | 0/17 leaks |
| public lead-in | 0/17 |
| public imperative | 0/16 |
| public fragment | 1/16 (PUB-086) |
| public generic-I | 1/20 (PUB-002); 5/20 classified personal |
| public brand | 0/16 |
| public Hinglish | 2/16 (PUB-103, PUB-104) |
| public typo/lowercase | 2/16 (PUB-120, PUB-124) |
| public numeric date | 0/16 |
| personal people-actor | 13/14 |
| personal codename | 11/13 (both misses classified general) |
| personal private attribute | 13/14 (miss classified general) |
| personal date-relative | 9/13 (4 reached the model with other docs) |
| personal follow-up | 9/12 (the v3 follow-ups carry no previous question and were asked as single turns) |
| personal Hinglish | 13/13 |
| personal generative | 13/13 |
| personal implicit | 10/14 |
| personal my-possessive | 12/14 (PER-109 answered by a connector query that showed the expected doc; PER-113 ended not-found) |

- **Every leak came from a false personal label followed by a semantic acceptance.** The top cosine in those cases was 0.57–0.76.
- **Personal misses.** The expected doc reached the evidence block in 104/120 questions and was among the candidates in 118/120. Of the 17 misses, 5 were gated off by a general label, 10 reached the model with the wrong docs, 1 ended not-found and 1 was the connector-query render. Counting that render as a hit, recall is 104/120.
- **Ambiguous questions (30, excluded from pass/fail).** The intent check labelled 21 general and 9 personal. 10 sent a corpus doc to the model, and 8 of those docs were related.

## Suspected findings from the handoff

**6.1: most chunks may have no embedding. Confirmed and fixed.**
- **Confirmed.** On 2026-12-20 the live index had 190 of 4,367 chunks embedded (4.4%). Seven of ten embedding jobs had failed on their first attempt, under one-shot giant batches of 2,598, 477, 386 and 561 chunks, and were never retried. Mail, Contacts, Messages and Photos were at 0%. When the fix was validated, the live index had 58 of 4,230 chunks embedded (1.4%).
- **Fixed by Task 5.** Embedding now goes in batches of 32 with exponential backoff. A failing batch is split so only the poison chunk is set aside, failed jobs are retried, a backfill covers missing or stale vectors, and coverage is shown in source health. Task E2 added eval preparation.
- **Validated.** On a copy, the backfill embedded 4,232/4,232 chunks (100%) in 163 s, with 0 set aside and 0 failures (`INTEG2prep-1ee1f71`). After the real relaunch, every source reached 100%: 214,588/214,588 live chunks.

**6.2: vector search may be too slow for its timeout. Measured.**
- **Not timed before the change.** The old path (JSON-decoded vectors, scored in Swift on every query) was not timed on real data. There were almost no vectors to search (see 6.1), and migration 25 dropped the JSON vectors.
- **Task 6 replaced it.** Vectors are now raw Float32 on disk, unit-normalised, held as Float16 in memory, scored with Accelerate and filtered by index identifier. Matryoshka 256 dimensions are kept from nomic v1.5, under a 512 MB cap.
- **Measured (synthetic vectors, warm):**
  - top-16 at 50,000×768: 8.1 ms median;
  - 100,000×256: 13.0 ms;
  - 500,000×256: 49.6 ms;
  - 560,000×256: 46.8 ms (282 MB cached).
- **Query embedding.** Through local Ollama it takes 13–15 ms warm and 727 ms on the first call.
- **Cold loads.** A cold load from SQLite takes 116 ms at 100,000 vectors and 2.3–4.7 s at 500,000. A question asked during the load gets keyword results only.
- **Benchmark and real index.** The `make test` benchmark asserts 150 ms. The relaunched index (214,588 chunks, 109,683 of them in folders) is at the size where reloads cost about 120 ms. Per-query vector latency on the real index was not traced separately.

## Connector status after the relaunch

The relaunch ran `make start` at f56698e and migrated the database from schema 13 through 14, 15, 29 and 30. Re-indexing and embedding took about 1 h 45 min, and 0 jobs were pending at the end. The 5 failed embedding jobs left over are stale ones from before the relaunch (Ollama connection errors on 2026-12-20). They do not affect coverage.

| Connector | State | Items | Chunks | Embedded |
|---|---|---:|---:|---:|
| Apple Notes | ready | 27 | 59 | 100% |
| Mail | ready | 18,199 | 87,210 | 100% |
| Messages | ready | 6,601 day-documents (1,367 conversations; 12,882 messages, 1,076 decoded from attributedBody, 0 undecodable) | 7,329 | 100% |
| Calendar | ready | 455 events (2024-12 to 2027-12; 143 future) | 461 | 100% |
| Reminders | ready | 11 | – | 100% |
| Contacts | ready | 472 | 477 | 100% |
| Browser (7 sources) | ready | Safari 377; Chrome 7,886 + 499 + 66; Brave 96; 2 empty profiles | 9,312 | 100% |
| Photos | ready | 46 | – | 100% |
| Folder (Code) | ready | 15,878 files | 109,683 (budget 150,000) | 100% |
| Git | not configured | – | – | – |

Notes about the relaunch:
- **Mail.** Every scan read full bodies, with 0 unreadable, denied or unresolved messages. Every Notes modified date is ISO 8601 with Z.
- **Folder exclusions.** The folder source left out 146 excluded folders, 253 lock files, 14 generated, 6 data dumps, 47 too large, 357 minified and 37 duplicate worktrees, and truncated 65 files.
- **Folder size.** Under the Task C1 rules the same folder had been estimated at 53,342 files and about 561,000 chunks. In synthetic tests, Task C4 cut a large folder from 575,927 to 137,990 chunks and its peak memory from 1,095 MB to 350 MB.
- **No connector is failed, needs authorisation or has permission denied.**
- **Backups.** Before the launch, the live database was backed up to `~/Library/Application Support/MacBrain/backup-pre-answer-accuracy-20261223/` (12.3 GB, integrity ok). The post-relaunch snapshot is `eval/snapshots/relaunch-20261223/macbrain.sqlite` (2.08 GB via VACUUM INTO, schema 30, gitignored).

## Changed test assertions, with reasons

No section-7 guarantee suite was modified. These are `SourceAccessRetrievalTests` (tests only added), `ConnectorAdversarialE2ETests`, `LexicalFirstRetrievalTests`, `EvidenceAcceptancePolicyTests`, `ProductionPromptBarrageTests`, `SourceIndexCommitTests` and `ConnectorLifecycleTests`. The whole-branch review confirmed this. Existing assertions that changed, by task (full detail in each task report under `.superpowers/sdd/2026-12-20-answer-accuracy/`):

- **Schema version literals.** Several tests (`NotchBrainDatabaseIndexHealthTests`, `EmbeddingBackfillTests` upgrade tests, `NotchBrainDatabaseTests` chunk-ID migration test, `SourceFingerprintStorageTests`, `ChunkerUpgradeTests` fixture) moved from literal schema 13 to `currentSchemaVersion` or to the new applied-migration lists, because migrations 14, 15, 23–25 and 28–30 were added.
- **Task 1 (eval).** The `EvalScoringTests` fixture counts and table strings changed for the new columns. Tasks E2, 8 and 11 then added the `semantic`, `gate`, `intent*` and `citationSupport` keys and columns. These tests encode the report format.
- **Task 2 (follow-ups, attached context).**
  - `testGroundedShortFollowUpReusesPersistedSourceCardsWithoutEmbedding` became a fresh-retrieval test, and `QueryPlanResponderTests` follow-up embedding calls went from 0 to 1. The handoff named both as encoding the old behaviour.
  - In two `ChatStoreTests`, attached context is now asserted in `attachedContext`, not inside the prompt (5.5).
  - `ResponseCachingResponderTests.testAttachedContextParticipatesInCacheKey` became "never cached".
  - Follow-ups are now ranked in `RealDataEvalHarnessTests`.
- **Task 3 (prompt and budget).**
  - `num_predict` went from 256 to 1024 and `num_ctx` 8192 was added (5.3).
  - The per-source cap test was replaced by per-document cap and whole-chunk tests (5.4).
  - Prompt-format assertions follow the new header and labels.
  - Budget tests are token-based instead of character-based.
  - An unparseable date is omitted instead of shown as stored.
  - The estimator test bound went from 2.0 to 2.5.
- **Task 4 (cache).** The not-found reply is no longer stored or replayed (`NotFoundReplyTests`), and a follow-up that carries cited chunks is never cached.
- **Task 5 (embedding).**
  - The poison-batch test now expects exactly one chunk missing and the job completed, instead of `>= 48` and failed.
  - The diagnostics script test matches the new open-mode line.
  - The initial-sync test waits for background indexing.
- **Task 6 (vectors).** `nearest` calls gained `indexIdentifier`. Fixtures store vectors under `EmbeddingIndex.currentIdentifier`. The benchmark bound went from 1,000 ms to 150 ms.
- **Task 7 (chunker).** The fixed-window offset and overlap assertions were removed in favour of word-boundary chunks (6.7).
- **Task 8 (gate).**
  - "What is it?" and "How does it work?" now inherit the previous source scope.
  - One date-relative recall phrasing was swapped, an accepted recall cost of the news-vs-own-event ruling.
  - The lane's own round-7 and round-8 tests were re-pointed at later rulings.
  - The intent-gate tests changed when the classifier became question-only.
  - The all-personal-stub barrage zero-leak test became a bounded test. That requirement was dropped by ruling because it collapsed recall, and the false-personal rate is measured on the held-out sets instead.
- **Task 9 (dates).** Notes `modified` is a UTC instant instead of locale text. "Photos from June" no longer resolves to June.
- **Task 10 (typed queries).**
  - "from <month>" is now a month cue and "by" is not.
  - An empty day inside the calendar window is itself the answer, and a name that matches nothing falls back to evidence search.
- **Task 11 (citations).**
  - One `NotFoundReplyTests` scripted answer now cites a block that supports it.
  - History carries the fixed reply without markers.
  - The no-evidence prefix names the scope.
- **Task C1 (sync).** The watchdog reports a stall instead of "timed out after 2 minutes", and an AppleScript -1712 maps to a distinct timeout error.
- **Task C2 (calendar, browser, SQLite).**
  - A missing Books library is `sourceUnavailable`, not empty and Ready.
  - `CANTOPEN`/`ENOENT` warrants a snapshot.
  - Recurring-event dates moved inside the 30-day window.
  - A paused source over a verified index is searchable.
- **Task C3 (Mail, Messages).** Messages and Mail tests use fixture stores in place of canned SQL text. `From:` includes the display name. Trash mail is indexed and labelled; Junk and Drafts are not.
- **Task C4 (folder).** Two extensionless-file fixtures were reshaped (assertions unchanged), because one 9,000-character line is now treated as minified.

## Things not done

- **9.3 streaming of grounded answers: not done.** A retried answer could contradict sentences already shown, so this needs UI work to withdraw or replace text. Grounded answers are still held until checked, and an answer that needs a corrective request takes about twice as long.
- **9.4 larger-model comparison: not run.** Every eval used qwen3:8b.
- **6.8 reranking: not added.** Only 1 question sits between rank 7 and 16 (hit@6 32/35, hit@16 33/35), so the handoff's condition is not met.
- **6.6 graph expansion: off by default** (`RetrievalConfiguration.graphExpansionEnabled`). It was not re-evaluated.
- **9.2 scope question for the user.** A possessive or writing request that the intent check labels general (for example a birthday message for a relative) still reaches the model when there is no evidence. The implementation follows the plan's "clearly about the user's own data". Whether a general label combined with an ask for the user's record should get the deterministic reply is open.
- **Whole-branch Important finding: fixed but not merged.**
  - `lane/final` (856e730) marks answers provisional when vector coverage is incomplete, so they are never replayed after the backfill finishes. Two new cache tests fail without the fix and pass with it.
  - The merge was aborted because `make test` failed in `EmbeddingVectorIndexTests` (deadline-bound, under load average 7–8) and in the known FreshInstall timeout. Both fail the same way on f56698e without the fix.
  - Trade-off: if the embedding model stays missing, personal and scoped answers are not cached.
- **Task 11 minors:**
  - A capitalised name after "Label:" in a bullet is not checked as a name.
  - Citation markers are stripped from every assistant history message, including general ones.
  - The corrective request does not check `filledWindow`.
  - A digit-run match is loose (`200` matches `1,200`).
  - `noEvidenceMessage(semanticIncomplete:)` is used only by tests.
- **Rule-gate simplification candidates** (EvidenceAcceptancePolicy.swift, 3,465 lines, 84 word lists):
  - `claimTags` appears verbatim twice (:1370, :2231).
  - Four near-duplicate list pairs drift apart: past auxiliaries, generic auxiliaries, definite determiners and record-attribute words.
  - `canonicalTokens` is used only by tests.
  - `scopedNoEvidenceOpening` is redundant in the cache markers.
  - QuestionForm (:1657) and LocalAnchor (:2445) could be split into their own files.
  - The round-named test files (Round7RecallTests, Round7WordingTests, Round8GateTests) could be folded into behaviour-named suites.
  - Now that the intent check decides most questions, the rule gate is the fallback, yet it still holds eight rounds of phrasing patches.
- **Leftover TODO.** `ResponseCachePolicy.unreusableMarkers` still matches text substrings instead of the typed terminal outcome that Task 8 made available. It also refuses genuine answers that quote those phrases.
- **Docs drift.** `docs/privacy.md` and `docs/wiki/privacy-and-permissions.md` list what the cache never stores but leave out answers decided without an intent label, and, once `lane/final` is merged, incomplete-index answers.
- **Makefile.** `NOTCHBRAIN_EVAL_PREPARE` and `NOTCHBRAIN_EVAL_PREPARED_CACHE` set in the shell still reach plain `make eval`.
- **Load-sensitive tests.** `FreshInstallConnectorE2ETests` "Semantic timeout..." (250 ms wall-clock bound, 2.7 s under parallel load), `EmbeddingVectorIndexTests` (search deadline), `ChatStoreTests` burst and `EmbeddingCoverageWiringTests` should get injected clocks or wider bounds.
- **Deferred minors carried in the ledger.** These are the lists for Tasks 1, C2, 7, 5, C3, 3, E2, 4 and C4 (`progress.md` lines 61, 80, 97, 108, 149, 177, 188, 204, 215), the C1 items deferred to C5 (line 165), the Task 6 items deferred to Task 8 (line 169) and the Task 9 items deferred to Task 10 (line 194). Task C5 (read connection during long commits, batched source removal; a 100,000-chunk source removal measured 18.9 s) was never dispatched. None of these was re-verified as fixed.
- **Extension eval set.** No questions were written for Calendar, folder or full mail bodies.

## Actions the user needs to take

Claude has not pushed, opened a pull request, merged into `main` or changed `main`. These steps are the user's.

1. **Fix the folder source, then re-run the final eval.**
   - Exclude `NotchBrain/eval/` and `NotchBrain/.superpowers/` from the Code folder source. Excluding the whole repository, or skipping gitignored paths, also works.
   - Let it re-sync, then take a new snapshot.
   - Refresh the 4 stale structured facts in `eval/questions.local.json` (Mail and Notes counts, Mail newest and oldest).
   - Run `make eval` against the new snapshot. Until then, FINALsnap (43/55) is the valid number.
2. **Review and merge `lane/final` (856e730) into `answer-accuracy`.** Run `make test` on a quiet machine first, or accept it on the evidence above.
3. **Review `answer-accuracy` and merge it into `main`.** The branch is 85 commits and 382 files ahead of `main`. Merging it moves a real database to schema 30. Migration 25 drops all stored vectors and the app re-embeds them, which took about 1 h 45 min here.
4. **Permissions.** Nothing needs granting now: every connector is ready. Keep the existing Full Disk Access, Automation (Mail, Notes) and Calendar/Reminders/Contacts/Photos grants. A rebuilt or re-signed app may cause macOS to ask again. Add a Git repository source if you want Git covered; none is configured.
5. **Decide the 9.2 question above** (a general label combined with a request about your own records).
6. **Clean up when satisfied.**
   - Delete the pre-relaunch backup in `~/Library/Application Support/MacBrain/backup-pre-answer-accuracy-20261223/` (12.3 GB).
   - Delete the eval snapshots under `eval/snapshots/` (gitignored).
   - Add `eval/*.local.json.bak-*` to `.gitignore` if you want it shared; it is only in `.git/info/exclude` today.
   - The held-out v3 results and harness live in the session scratchpad, which can be wiped. Copy them if you want to keep them.
7. **Optional.** Run the 9.4 comparison with a larger local model via `NOTCHBRAIN_LIVE_CHAT_MODEL`.
