# Answer accuracy: final report

Plan: [`2026-12-20-answer-accuracy.md`](2026-12-20-answer-accuracy.md). Handoff: [`answer-accuracy-handoff.md`](answer-accuracy-handoff.md). Branch `answer-accuracy`, measured on the snapshot at f56698e and at full scale at 4f55d4d (both 2026-12-23). Chat model qwen3:8b, embedding model nomic-embed-text, Ollama on 127.0.0.1.

Every number below is an aggregate. No question text, answer, title or other personal content appears in this report. Per-run files are in `eval/results/<label>.md` and `.json` (gitignored).

## Outcome summary

- **At full scale the final head answers 32/55 (58%) correctly. This is the honest production figure.** It was measured as `SCALEfix-4f55d4d` on the relaunched real index (`relaunch2-20261223`: 15 sources, 204,352 chunks, all embedded), with the structured facts refreshed for that index. Retrieval there: hit@6 26/35, hit@16 26/35, MRR 0.61, evidence hit 25/35. Median latency is 3.6 s (p90 5.5 s). See [At full scale (relaunch2)](#at-full-scale-relaunch2).
- **The old code on the pre-relaunch production index scored 26/55 (47%)** (`BASELINEscale-7eab9bb`). That index held only 58 vectors, so the run used keyword search only. It is a different, smaller index (2,598 mails, 403 Messages items), so treat 26 → 32 as indicative, not a same-index comparison.
- **On the small snapshot, answer accuracy rose from 28/55 (51%) to 43/55 (78%).** Both runs used the same pre-relaunch snapshot of 4,232 chunks (`BASELINE-7eab9bb` → `FINALsnap-f56698e`). Retrieval improved too: hit@6 went from 25/32 to 32/35, hit@16 from 27/32 to 33/35, MRR from 0.75 to 0.90, and evidence hit from 26/35 to 32/35.
- **The gap from 43 to 32 is retrieval at scale.** Mail, code-folder and browser chunks crowd small sources such as Notes and Messages out of the global candidate lists. Lookups fell from 24/30 to 13/30 and Messages MRR from 0.76 to 0.14. The two scale fixes that were merged (S2, eval truths computed from the index; S3, evidence slots for competitive small sources) did not move retrieval: `SCALEbase-b13e986` 33/55 and `SCALEfix-4f55d4d` 32/55 are within noise. The candidate-generation fix for the main cause (RC1, `lane/s1`) was not approved in review and is not merged.
- **The first relaunch eval (`FINALrelaunch-f56698e`, 21/55) was invalid, and Task C5 fixed its cause.** The Code folder source had indexed this repository's own eval files, which hold the expected facts. The folder connector now skips files Git ignores. On the re-sync this cut the folder from 15,901 to 15,120 items, and the repository's `eval/` files and workspace notes from 163 items to the 2 files Git tracks.
- **No leaks.** No general question used local content on the real-data eval at baseline, at the final head on the snapshot, or at full scale. The only real leak, in one intermediate Task 8 round (`T8r2-94e688a`), was never merged.
- **The relevance gate passes the unseen held-out set v3.** It was measured once at f56698e with real vectors. General-question leaks were 5/130 (3.8%, target ≤5%), generic-"I" questions 1/20, and personal recall 103/120 (0.86, target ≥0.75). The intent check took 137 ms median and 165 ms at most. **Held-out v1 at 4f55d4d shows no regression:** 2/130, 5/20 and 102/120, the same as at 8c6a441, row for row.
- **The suspected embedding defect (handoff 6.1) was confirmed and fixed.** Embedding coverage went from 1.4% of live chunks to 100%: 4,232/4,232 on the snapshot, 214,588/214,588 after the first relaunch, and 204,352/204,352 after the Git-ignore re-sync.
- **On the snapshot, structured questions improved from 4/13 to 7/13, follow-ups from 2/6 to 6/6, lookups from 16/30 to 24/30.** Every connector improved or held except contacts, which stayed at 4/5. At full scale: structured 9/13, follow-ups 4/6, lookups 13/30.
- **The citation support check (Task 11) turned 4 unsupported model answers into excerpt fallbacks.** As a result, "answer correct (model)" is 39/55 at FINALsnap, against 43/55 at T8final. At full scale it is 28/55, with 5 fallbacks.
- **Tests:** on a quiet machine at f56698e, XCTest ran 522 tests with 0 failures (8 skipped). At 4f55d4d, XCTest ran 537 tests with 0 failures (8 skipped) and Swift Testing ran 708 tests. Its only issues were in two known load-sensitive tests (`EmbeddingVectorIndexTests` ranking deadline, FreshInstall "Semantic timeout..."), and both suites pass when run alone. No section-7 guarantee suite was modified.
- **The whole-branch review's Important finding is fixed and merged.** Answers given while vector coverage is incomplete are no longer cached and replayed (`lane/final` 856e730, merged as ad11e2a). The response cache pipeline version is now 7, so no answer from the earlier pipeline is replayed.
- **The app is running on the final build** (4f55d4d). All 15 sources are ready, 204,352/204,352 chunks are embedded, and no indexing job is pending. Merging into `main` is the user's call.

## Ground-truth caveat

The 55 real-data questions in `eval/questions.local.json` are **silver** ground truth. Claude wrote them from the user's own indexed data, with the user's authorisation (2026-12-20, while the user was offline). The user did not write or review them. The set has 30 lookup, 13 structured, 6 follow-up and 6 public questions over Notes (15), Messages (9), Mail (7), browser (6), Contacts (5), Reminders (5) and Photos (2). The same author also tuned the pipeline, so the set may share blind spots with the implementation. Calendar, folder and full mail bodies were not indexed when the set was written, so they are not covered. Treat a change of one or two questions as model noise. The independently authored held-out gate sets below are the stronger check on the relevance gate.

## At full scale (relaunch2)

### Why FINALrelaunch was invalid, and the C5 fix

`FINALrelaunch-f56698e` (21/55) ran on the first relaunched index. Its Code folder source contained this repository's `eval/` folder (the questions file and the result files) and the `.superpowers` workspace notes. These hold the expected facts for 51 of the 55 questions, so they outranked the real records (detail in [Why FINALrelaunch is not a valid accuracy number](#why-finalrelaunch-is-not-a-valid-accuracy-number)).

Task C5 (2f77137, merged as b13e986) makes the folder connector skip whatever Git ignores. For each work tree under a folder source it asks Git for the ignored paths (`.gitignore` at every level, `.git/info/exclude`, the global excludes file). Nested repositories, submodules and linked worktrees each use their own rules. Ignored folders are not listed at all. Ignored files leave the index through the normal verified generation commit. If Git is missing, fails, times out (30 s) or is refused access, that work tree keeps all its files and the scan logs a reason code with no paths. A folder that its enclosing repository ignores is scanned in full, because the user chose it. The rule is on by default and has no per-source switch.

On the user's index, the re-sync with C5:
- cut the Code folder source from 15,901 to 15,120 items and from 110,406 to 99,447 chunks;
- skipped 177 Git-ignored files and folders (shown on the source card);
- left 2 items under the repository's `eval/` (the 2 files Git tracks, `eval/README.md` and `eval/questions.example.json`, which hold no expected facts) where there had been 89, and 0 under `.superpowers/sdd` where there had been 74.

After the re-sync all 15 sources were ready with 0 pending jobs, and 204,352/204,352 chunks were embedded. The snapshot `eval/snapshots/relaunch2-20261223/macbrain.sqlite` (1.9 GB, schema 30, gitignored) was taken with the app quit.

**Structured truths refreshed.** Counts and newest/oldest facts in the questions file had been written for the 4,232-chunk snapshot. 8 of the 13 structured entries were refreshed from aggregate SQL on relaunch2 (counts for notes, mail and browser; newest and oldest mail; newest note; mail in a month; messages on a date). Only `expectedFacts` and notes changed. Backup: `eval/questions.local.json.bak2-20261223`. Task S2 also added an optional `derive` field so the harness can compute count, newest and oldest truths from the index under test. The local questions file does not use it yet ("Expectations computed from this index: 0").

### Scale diagnosis

The drop was reproduced exactly at f56698e (27/55 on the full index without the eval files, 43/55 on the snapshot, the same verdict on every question). A fusion simulator rebuilt the production fused rank for all 35 questions that have an expected title, so the what-if figures rest on real candidate lists. The full write-up, with IDs and metrics only, is `.superpowers/sdd/2026-12-20-answer-accuracy/scale-diagnosis.md`.

| Expected item (35 questions) | Snapshot | Full index |
|---|---:|---:|
| in the lexical top 16 | 32 | 22 |
| in the semantic top 16 | 32 | 26 |
| in neither list | 2 | 8 |
| in the fused top 16 and in the 6 blocks the model sees | 33 | 26 |
| bulk slots (mail, folder, browser) in the fused top 16 of non-bulk questions, mean / median | 7.5 / 7 | 12.1 / 15 |
| slots from the question's own connector, median | 6 | 2 |

Several chunks of one document taking slots is minor (extra same-document chunks 1.7 → 2.3 per top 16), and deduping per document alone changes nothing. The relevance gate and the intent check dropped none of the 12 lost lookups.

The 17 lost questions by root cause:

| Cause | Lost | What happens |
|---|---:|---|
| RC1 | 7 | Bulk sources push small sources out of the global top-16 lexical and top-16 semantic lists. Within its own connector the expected item is rank 1–3 for 33 of 35 questions. |
| RC6 | 5 | Structured facts were written for the 4.2k-chunk snapshot. An eval problem, not a product regression. |
| RC3 | 3 | The expected block is in the evidence but behind bulk blocks; the model cites another block, or the wrong chunk of the item is chosen. |
| RC4 | 2 | Messages are stored as one document per day, so meaning search no longer finds a single message. |
| RC2 | 1 (+2 contributing) | The date-range path fills the slots with bulk records dated in the range (Messages day documents, mail). |
| RC5 | 1 | 112 mails share the expected title, and 5 of the 6 slots hold copies without the fact. |

The best simulated fix needs no re-embedding: add a top-16 lexical and a top-16 semantic list per connector next to the global lists, fuse with RRF, and dedupe per document. Simulated on the full index, hit@16 and expected-in-6 go from 27/35 to 32/35 and MRR from 0.59 to 0.67. A cheaper variant (per-connector semantic lists plus lexical lists for small connectors only) reaches MRR 0.79 with 31/35. The snapshot MRR stays at 0.91. The expected item would reach the 6 blocks for 10 of the 12 lost lookups, an estimated 6 to 8 answers.

**Latency (evidence route, medians, snapshot → full index, diagnostic run):** keyword top 16 3 → 155 ms (BM25F scores every match); hybrid stage 28 → 198 ms; query embedding 28 → 26 ms; vector search over 211k vectors 2 → 20 ms (debug build); first-search vector cache load 62 → 808 ms; model first token 1,732 → 2,235 ms; prompt 4,842 → 9,034 chars (evidence 1,243 → 4,885); end to end 3,022 → 3,579 ms. Vector search is not the bottleneck. The main code costs are bulk blocks doubling the prompt (about +0.5 s to the first token) and about 0.15 s per keyword pass over 214k chunks. The diagnosis's own eval run had a 4.0 s median and 9.8 s p90, with contention from the live app indexing at the same time and sharing Ollama.

### Fix lanes

| Lane | Cause | Change | Outcome |
|---|---|---|---|
| `lane/s1` (f63c823, 1835fc9) | RC1 | Per-kind semantic lists for every kind and per-kind keyword lists for small kinds (≤10% of the scope each, ≤25% together), fused with the global lists; documents first in the hybrid evidence | **Not approved, not merged.** Simulated 32/35 in the 6 blocks, MRR 0.75; never measured on the real index |
| `lane/s2` (c51debc, merged baec9f4) | RC6 | Eval harness computes `derive` truths (count, newest, oldest) from the index under test with independent SQL | Merged. Eval only |
| `lane/s3` (30e9a83, b09969e, merged 2f078ee) | RC3 | Bulk kinds (mail, folder, Git, browser) keep at most 3 of 6 evidence slots while competitive chunks of other kinds wait; each document leads with its strongest chunk | Merged. Cache pipeline version 6 → 7 (4f55d4d) |

### Results at full scale

`BASELINEscale-7eab9bb` is the old code (Task 1 harness, old pipeline) on the pre-relaunch production index (`prerelaunch-20261223`, a compacted copy of the pre-relaunch backup, schema 13), with the questions file as it was before the refresh. Its counts match that index, so its truths are fair for it. That index is mostly the folder source (34,286 items) with 2,598 mails and 403 Messages items, and it held 58 vectors, so the run was keyword-only. `SCALEbase-b13e986` (C5 merged, before the scale fixes) and `SCALEfix-4f55d4d` (final head) ran on `relaunch2-20261223` with the refreshed truths. hit@k counts only questions whose retrieval ran with an expected title; the old harness did not run retrieval for follow-ups, hence 32 against 35.

| Run | Answer correct | Correct (model) | hit@6 | hit@16 | MRR | Evidence hit | Leaks | Fallback | Latency median / p90 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `BASELINEscale-7eab9bb` | 26/55 (47%) | 26/55 | 25/32 | 27/32 | 0.50 | 25/35 | 0 | 2 | 3,024 / 5,037 ms |
| `SCALEbase-b13e986` | 33/55 (60%) | 29/55 | 26/35 | 26/35 | 0.61 | 24/35 | 0 | 5 | 3,580 / 5,266 ms |
| **`SCALEfix-4f55d4d`** | **32/55 (58%)** | 28/55 | 26/35 | 26/35 | 0.61 | 25/35 | 0 | 5 | 3,601 / 5,532 ms |
| `FINALsnap-f56698e` (snapshot, for reference) | 43/55 (78%) | 39/55 | 32/35 | 33/35 | 0.90 | 32/35 | 0 | 4 | 2,210 / 3,821 ms |

Semantic search ran on 37/37 eligible questions in both relaunch2 runs. By category (BASELINEscale → SCALEbase → SCALEfix): lookup 14/30 → 14/30 → 13/30, structured 4/13 → 9/13 → 9/13, follow-up 2/6 → 4/6 → 4/6, public 6/6 → 6/6 → 6/6.

Per connector, BASELINEscale → SCALEbase → SCALEfix:

| Connector | n | Answer correct | hit@6 | MRR | Evidence hit |
|---|---:|---|---|---|---|
| (public, no connector) | 6 | 6/6 → 6/6 → 6/6 | – | – | – |
| appleMail | 7 | 3/7 → 6/7 → 6/7 | 3/3 → 3/3 → 3/3 | 0.61 → 1.00 → 1.00 | 3/3 → 3/3 → 3/3 |
| appleNotes | 15 | 5/15 → 8/15 → 8/15 | 10/11 → 10/13 → 10/13 | 0.74 → 0.66 → 0.66 | 10/13 → 10/13 → 10/13 |
| browserProfile | 6 | 1/6 → 3/6 → 3/6 | 2/5 → 4/5 → 4/5 | 0.27 → 0.67 → 0.67 | 2/5 → 3/5 → 3/5 |
| contacts | 5 | 4/5 → 4/5 → 4/5 | 3/4 → 3/4 → 3/4 | 0.25 → 0.75 → 0.75 | 3/4 → 3/4 → 3/4 |
| messages | 9 | 3/9 → 2/9 → 1/9 | 4/6 → 3/7 → 3/7 | 0.41 → 0.14 → 0.14 | 5/7 → 3/7 → 4/7 |
| photos | 2 | 0/2 → 1/2 → 1/2 | 1/1 → 1/1 → 1/1 | 0.33 → 1.00 → 1.00 | 0/1 → 1/1 → 1/1 |
| reminders | 5 | 4/5 → 3/5 → 3/5 | 2/2 → 2/2 → 2/2 | 0.42 → 0.75 → 0.75 | 2/2 → 1/2 → 1/2 |

Reading the numbers:
- **SCALEbase → SCALEfix is noise.** One answer lost (messages-assigned-person), one evidence hit gained (messages-alert-threshold-paraphrase), hit@6 and MRR unchanged. The S3 evidence share did not move retrieval on this index, because the lost items mostly never reach the fused list (RC1).
- **SCALEfix against FINALsnap:** 3 answers gained and 14 lost. 7 evidence hits and 6 hit@6 were lost with no gains, all in Notes, Messages, browser and Reminders lookups. The 6 hit@6 losses are the same before and after the scale fixes.
- **SCALEfix against BASELINEscale:** 15 answers gained (mostly structured and follow-ups, which the old pipeline could not answer) and 9 lost (mostly Messages and Notes paraphrase lookups). The indexes differ, so this is indicative only.
- **Wrong answers, not wrong truths.** photos-on-date, messages-on-date and messages-from-sender have failed in every run since f56698e. browser-count is sent to evidence search instead of the connector count, so its refreshed truth fails.
- **Latency.** The full index adds about 1.4 s to the median against the snapshot (2.2 → 3.6 s). Its causes are the doubled prompt and the keyword pass (above). The app was running during the runs and shares Ollama.

### Held-out v1 regression at 4f55d4d

Held-out set v1, run at the integration head 4f55d4d with real nomic-embed-text vectors and the production qwen3:8b intent check (270 rows): general-question leaks 2/130, generic-"I" leaks 5/20, personal recall 102/120. All three match the 8c6a441 reference exactly, with the same leaking and missed IDs and the same intent decision and terminal on every row. The only difference: on 17 personal rows, 1 or 2 non-expected documents in the 6 slots were swapped for others (mostly mail or notes replaced by other kinds), which is what the S3 bulk share is expected to do. No hit changed. Intent-check latency was 132 ms median and 170 ms at most.

### Root causes not fixed

- **RC1, candidate generation (7 lost, most of the MRR drop).** `lane/s1` implements the per-connector lists but was not approved and is not merged. It is the largest expected gain and needs a full-scale eval before merging.
- **RC2, date-range insertion.** Dated bulk records still displace accepted evidence. Proposed: dated records must also match the topic, at most 2 per kind, never displacing the fused top 3.
- **RC4, Messages day documents.** Messages MRR is 0.14. Splitting day documents into windows of a few messages needs re-chunking and re-embedding of Messages only (about 7–10k chunks, 5–6 minutes), and the expected titles would change again.
- **RC5, same-title mails.** Mails that share a title and sender are not collapsed.
- **RC3, partly.** S3 is merged, but the model's choice of block is unchanged and no gain was measured.
- **Latency.** Bulk blocks are not trimmed to a window around the match, and the keyword pass is not shared between the global and per-connector lists. Latency should be measured with the app quit and in a release build before tuning further.

### Lane/final cache fix merged

The whole-branch review's Important finding is fixed and merged. `lane/final` (856e730, "never replay answers given while meaning-based search could not see every item") was merged into `answer-accuracy` as ad11e2a. A personal or scoped answer given while vectors were still being built is marked provisional and never stored, so it cannot be replayed after the backfill finishes. Two new cache tests over the whole streaming responder fail without the fix and pass with it. `make test` after the merge: all XCTest suites with 0 failures; Swift Testing 696 tests with 5 issues, all in the two known load-sensitive tests, which pass alone (14/14 and 5/5). The response cache pipeline version went from 6 to 7 at 4f55d4d for S3, so answers cached before the final build are not replayed. After `make start` on 4f55d4d, all 15 sources were ready, 204,352/204,352 chunks embedded, and no indexing job was pending.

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
- **Four expected facts are stale.** structured-mail-count and structured-notes-count still give the pre-relaunch counts (Mail 2,598 → 18,199; Notes 24 → 27), and structured-mail-newest and -oldest are probably stale too. No expectedFacts were changed for FINALrelaunch. They were refreshed later for relaunch2 (see [At full scale](#at-full-scale-relaunch2)).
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

After C5 (relaunch2, 2026-12-23) the Code folder holds 15,120 items and 99,447 chunks, 177 Git-ignored files and folders are skipped, and the whole index is 204,352 chunks, all embedded. The other connectors are unchanged.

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
- **Accuracy at full scale.** The final head scores 32/55 on the full index against 43/55 on the snapshot. The fixes for RC1, RC2, RC4 and RC5 are not merged (see [Root causes not fixed](#root-causes-not-fixed)).
- **Whole-branch Important finding: now merged** (ad11e2a, see above). Trade-off: if the embedding model stays missing, personal and scoped answers are not cached.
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
- **Docs drift.** `docs/privacy.md` and `docs/wiki/privacy-and-permissions.md` list what the cache never stores but leave out answers decided without an intent label. `docs/privacy.md` now names incomplete-index answers; the wiki page does not yet.
- **Makefile.** `NOTCHBRAIN_EVAL_PREPARE` and `NOTCHBRAIN_EVAL_PREPARED_CACHE` set in the shell still reach plain `make eval`.
- **Load-sensitive tests.** `FreshInstallConnectorE2ETests` "Semantic timeout..." (250 ms wall-clock bound, 2.7 s under parallel load), `EmbeddingVectorIndexTests` (search deadline), `ChatStoreTests` burst and `EmbeddingCoverageWiringTests` should get injected clocks or wider bounds.
- **Deferred minors carried in the ledger.** These are the lists for Tasks 1, C2, 7, 5, C3, 3, E2, 4 and C4 (`progress.md` lines 61, 80, 97, 108, 149, 177, 188, 204, 215), the C1 items deferred to C5 (line 165), the Task 6 items deferred to Task 8 (line 169) and the Task 9 items deferred to Task 10 (line 194). The originally deferred C5 items (read connection during long commits, batched source removal; a 100,000-chunk source removal measured 18.9 s) were never dispatched; the C5 lane that ran instead did Git-ignore-aware folder indexing. None of these was re-verified as fixed.
- **Extension eval set.** No questions were written for Calendar, folder or full mail bodies.

## Actions the user needs to take

Claude has not pushed, opened a pull request, merged into `main` or changed `main`. These steps are the user's.

The folder-source fix (C5) and the `lane/final` merge from the previous list are done.

1. **Expect about 32/55 (58%) on your full index, not 43/55.** Lookups in Notes and Messages are the weak spot at full scale. The snapshot figure only holds for a small index.
2. **Review `answer-accuracy` and merge it into `main`.** The branch is 96 commits and 388 files ahead of `main`. Merging it moves a real database to schema 30. Migration 25 drops all stored vectors and the app re-embeds them, which took about 1 h 45 min here. Your live database is already at schema 30, because the app runs from this branch.
3. **Decide on `lane/s1` (RC1, per-connector candidate lists).** It is the largest expected gain at full scale (simulated 27 → 32 of 35 expected items in the 6 blocks) but was not approved in review. Review it, then run `make eval` against `eval/snapshots/relaunch2-20261223` before merging. Compare with `SCALEfix-4f55d4d` and re-run the held-out v1 check for leaks.
4. **Consider the remaining scale fixes:** RC4 (split Messages day documents; re-embeds Messages only, about 5–6 minutes), RC2 (date-range insertion), RC5 (same-title mails), and the latency items (trim bulk blocks, one shared keyword pass).
5. **Optional: add `derive` to the five count and newest/oldest entries in `eval/questions.local.json`** (see `eval/README.md`), so those truths follow the index automatically instead of being refreshed by hand.
6. **Permissions.** Nothing needs granting now: every connector is ready. Keep the existing Full Disk Access, Automation (Mail, Notes) and Calendar/Reminders/Contacts/Photos grants. A rebuilt or re-signed app may cause macOS to ask again. Developer tools must stay installed for the Git-ignore rule to apply; without them folders are indexed in full. Add a Git repository source if you want Git covered; none is configured.
7. **Decide the 9.2 question above** (a general label combined with a request about your own records).
8. **Clean up when satisfied.**
   - Delete the pre-relaunch backup in `~/Library/Application Support/MacBrain/backup-pre-answer-accuracy-20261223/` (12.3 GB).
   - Delete the eval snapshots under `eval/snapshots/` (gitignored): `prerelaunch-20261223` (4.8 GB), `relaunch2-20261223`, `relaunch-20261223` and `relaunch-20261223-noevalfiles` (1.9 GB each), and the three small baseline copies (about 50 MB).
   - Delete the questions-file backups `eval/questions.local.json.bak-20261223` and `.bak2-20261223` once you no longer need them. Add `eval/*.local.json.bak*` to `.gitignore` if you want the pattern shared; it is only in `.git/info/exclude` today.
   - The held-out v1 and v3 results and harnesses live in the session scratchpad, which can be wiped. Copy them if you want to keep them.
9. **Optional.** Run the 9.4 comparison with a larger local model via `NOTCHBRAIN_LIVE_CHAT_MODEL`.
