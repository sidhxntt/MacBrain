# Answer accuracy: final report

Plan: [`2026-12-20-answer-accuracy.md`](2026-12-20-answer-accuracy.md). Handoff: [`answer-accuracy-handoff.md`](answer-accuracy-handoff.md). Branch `answer-accuracy`, measured on the snapshot at f56698e and at full scale at 4f55d4d (round 1) and 63e5c92 (round 2), all on 2026-12-23, and at d6a9a4b (round 3) and 38508c2 (round 4) on 2026-12-27. Chat model qwen3:8b, embedding model nomic-embed-text, Ollama on 127.0.0.1.

Every number below is an aggregate. No question text, answer, title or other personal content appears in this report. Per-run files are in `eval/results/<label>.md` and `.json` (gitignored).

## Outcome summary

- **At full scale the final head answers 46/55 (84%) correctly. This is the best honest production figure.** It was measured as `SCALEfix4-38508c2` on the relaunched real index (`relaunch2-20261223`, 207,651 chunks, all embedded). 45/55 come from the model alone, with 2 excerpt fallbacks, 34/35 final citations supported and 0 leaks. Retrieval is unchanged since round 2: hit@6 32/35, hit@16 33/35, MRR 0.78, evidence hit 34/37. Median latency is 4.4 s (p90 5.8 s), up from 3.8 s; the cause is not isolated. See [Full scale, round 4](#full-scale-round-4).
- **The strict figure is 42/55 (76%).** Since round 3 the eval also credits an answer that cites another block holding every expected fact, as the model saw it. 4 of the 46 are credited that way. They are Messages questions answered from a mail or folder copy of the same fact, and none of them names Messages, so they are correct for the user. Counting only citations of the expected item, the expected-item citation hit is 27/37 in both rounds, and answers went 36 (round 2) → 38 (round 3) → 42 (round 4), with no question lost.
- **Round 4 gained 4 answers and lost none** (42 → 46). `lane/b2` (dated and typed counts: Photos by capture date, Messages by day or by sender, a dated count never answered with the undated total) recovered all 3 of its structured targets, so structured went from 9/13 to 12/13. A Notes follow-up that fell back in round 3 is now a correct model answer. That gain is not attributed. `lane/b1` (choosing the chunk and recurring-mail copy that hold the question's words) recovered none of its 3 targets, and one of them now falls back. The response cache pipeline version is 10.
- **Round 4's two investigations found no bug.** The round-3 latency rise (+541 ms) came from the run environment: Ollama throughput fell during the run, under memory pressure. The round-3 code costs about 10–20 ms per question and makes prompts smaller. The Chrome profile that fell from 8,127 to 374 chunks had its history and downloads cleared in Chrome itself on 2026-12-24, and NotchBrain mirrored that as designed.
- **Round 3 fixed the answer stage, not retrieval.** A diagnosis of all 19 wrong answers at 63e5c92 found the losses stable (4 runs, the same 19 IDs) and the prompt budget innocent (nothing dropped). Three lanes were merged: `lane/a1` (eval scorer), `lane/a2` (own records before bulk mail, folder and browser blocks; long bulk excerpts cut to the matched part; conflicting values named; same-title copies newest first) and `lane/a3` (the support check accepts names restated from the question or inside an address; the fallback leads with the cited blocks). Messages went from 2/9 to 6/9 and fallbacks from 6 to 2.
- **Full scale is now above the snapshot figure:** 46/55 against 43/55 at `FINALsnap-f56698e`, which is a different, smaller index that was not re-measured after round 1. By the expected-item rule it is 42 against 43, and by the model check 45 against 39. Of the 9 still wrong at full scale, 5 have the expected item in the evidence, 1 is a browser count with no count route, and 3 are retrieval misses.
- **Round 2** merged four scale fixes (`lane/s1`, `s4`, `s5`, `s6`) and lifted the full-scale figure from 33/55 (`SCALEderive-ff9a8d6`) to 36/55 (`SCALEfix2-63e5c92`). See [Full scale, round 2](#full-scale-round-2).
- **From `SCALEderive-ff9a8d6` on, 5 structured truths are computed from the index under test** (`derive`: three counts, newest mail, oldest mail). Earlier full-scale runs (`SCALEbase-b13e986` 33/55, `SCALEfix-4f55d4d` 32/55) scored those 5 against hand-refreshed values, so they are not exactly comparable on them. Re-scored with `derive`, the round-1 head gives 33/55.
- **The old code on the pre-relaunch production index scored 26/55 (47%)** (`BASELINEscale-7eab9bb`). That index held only 58 vectors, so the run used keyword search only. It is a different, smaller index (2,598 mails, 403 Messages items), so treat 26 → 46 as indicative, not a same-index comparison.
- **On the small snapshot, answer accuracy rose from 28/55 (51%) to 43/55 (78%).** Both runs used the same pre-relaunch snapshot of 4,232 chunks (`BASELINE-7eab9bb` → `FINALsnap-f56698e`). Retrieval improved too: hit@6 went from 25/32 to 32/35, hit@16 from 27/32 to 33/35, MRR from 0.75 to 0.90, and evidence hit from 26/35 to 32/35. The round-2 and round-3 fixes were not re-measured on this snapshot.
- **The first relaunch eval (`FINALrelaunch-f56698e`, 21/55) was invalid, and Task C5 fixed its cause.** The Code folder source had indexed this repository's own eval files, which hold the expected facts. The folder connector now skips files Git ignores. On the re-sync this cut the folder from 15,901 to 15,120 items, and the repository's `eval/` files and workspace notes from 163 items to the 2 files Git tracks.
- **No leaks.** No general question used local content on the real-data eval at baseline, at the final head on the snapshot, or in any full-scale run, including `SCALEfix4-38508c2`. The only real leak, in one intermediate Task 8 round (`T8r2-94e688a`), was never merged.
- **The relevance gate passes the unseen held-out set v3.** It was measured once at f56698e with real vectors. General-question leaks were 5/130 (3.8%, target ≤5%), generic-"I" questions 1/20, and personal recall 103/120 (0.86, target ≥0.75). The intent check took 137 ms median and 165 ms at most. **Held-out v1 at 38508c2** gives the same scores as d6a9a4b and 63e5c92: leaks 2/130 and 5/20 with the same IDs as the reference, and personal recall 100/120. No row changed its leaked, hit, terminal, intent or connector render. The round-2 measurement was 101/120. The one-row drift appears at every commit re-run since, and is attributed to the classifier on the newer Ollama.
- **The suspected embedding defect (handoff 6.1) was confirmed and fixed.** Embedding coverage went from 1.4% of live chunks to 100%: 4,232/4,232 on the snapshot, 214,588/214,588 after the first relaunch, 204,352/204,352 after the Git-ignore re-sync, 207,913/207,913 after the Messages re-chunk, 202,029/202,029 on the live index after the round-3 restart, and 202,832/202,832 after the round-4 restart.
- **By category at full scale (`SCALEfix4-38508c2`):** lookup 22/30, structured 12/13, follow-up 6/6, public 6/6. Round 3 was 22/30, 9/13, 5/6 and 6/6, and round 2 was 16/30, 9/13, 5/6 and 6/6. On the snapshot (`FINALsnap-f56698e`): 24/30, 7/13, 6/6, 6/6.
- **The citation support check (Task 11) turns unsupported model answers into excerpt fallbacks.** "Answer correct (model)" is 39/55 at FINALsnap against 43/55 at T8final. At full scale it is 45/55 with 2 fallbacks (round 3: 41/55 with 2; round 2: 33/55 with 6).
- **Tests:** `make test` at the round-4 head 38508c2 ran to completion. XCTest had 0 failures. Swift Testing ran 753 tests and failed only on load timeouts in 3 suites, and each suite passes alone: the known `EmbeddingVectorIndexTests` ranking deadline, the known FreshInstall "Semantic timeout...", and one parameterised `ConnectorAdversarialE2ETests` case, which is new to the list. No section-7 guarantee suite was modified.
- **The response cache pipeline version is now 10** (38508c2), so no answer from an earlier pipeline is replayed. Answers given while vector coverage is incomplete are never cached (`lane/final`, merged as ad11e2a).
- **The app is running on the round-4 build** (38508c2). After the restart all 15 sources re-synced (all ready, no indexing job pending) and 202,832/202,832 live chunks are embedded. Merging into `main` is the user's call.

## Ground-truth caveat

The 55 real-data questions in `eval/questions.local.json` are **silver** ground truth. Claude wrote them from the user's own indexed data, with the user's authorisation (2026-12-20, while the user was offline). The user did not write or review them. The set has 30 lookup, 13 structured, 6 follow-up and 6 public questions over Notes (15), Messages (9), Mail (7), browser (6), Contacts (5), Reminders (5) and Photos (2). The same author also tuned the pipeline, so the set may share blind spots with the implementation. Calendar, folder and full mail bodies were not indexed when the set was written, so they are not covered. Treat a change of one or two questions as model noise. The independently authored held-out gate sets below are the stronger check on the relevance gate.

## Full scale, round 4

Round 3 (next section) left the full-scale head at 42/55 (38/55 counting only citations of the expected item) and two open questions: a +541 ms median latency rise, and a Chrome profile that fell from 8,127 to 374 chunks across the restart. Round 4 investigated both, built two fix lanes for root causes round 3 had left (RC5 chunk and copy choice, RC7 dated and typed counts), merged both, and measured the result on the same index and the same prepared cache as `SCALEfix3-d6a9a4b`.

### Latency investigation (round 3)

The full write-up is `.superpowers/sdd/2026-12-20-answer-accuracy/scale4-latency.md` (metrics only). **Verdict: the round-3 rise came from the run environment, not from code. No code fix.**

- **The delta grows with run position.** The two runs asked the same 55 questions in the same order. The per-question delta had a median of +333 ms and a mean of +495 ms. For the LLM-routed questions, the median delta by run quartile was +70, +322, +559 and +1,124 ms. A fixed code cost would be about the same everywhere in the run.
- **Questions that round-3 code never touches slowed too.** The 6 public questions have no evidence, no layout and no support check, yet they rose by +384 to +1,399 ms. The 13 connector-query questions (no model call) were flat. The questions that needed a corrective retry at 63e5c92 and not at d6a9a4b got 85–196 ms faster.
- **Ollama slowed during the run.** Its log for SCALEfix3 shows 4 llama-server starts, one memory eviction with about 6 GiB free and no swap free, prompt evaluation rising from 1.17 to 1.61 ms per token and generation from 20.8 to 28.8 ms per token, and 30-token intent calls stalling for 1.0–1.4 s.
- **The round-3 code is cheap and makes prompts smaller.** In debug micro-benchmarks, the layout, support check, fallback and eval block parse cost about 10–20 ms per question, under 4% of the rise. Support-check retries went from 3 to 0 and fallbacks from 6 to 2. The bulk trim cut a synthetic prompt from 5,927 to 3,162 estimated tokens. Answer length stayed about the same (median about 30 generated tokens).
- **The controlled A/B/A/B re-run was invalid and was stopped after its first leg.** Swap rose to 12.8 of 13.3 GB, Ollama started llama-server 20 times, semantic search failed on 19 of 36 questions, and the median was 7.1 s. The partial result is kept as `eval/results/LAT4a1-INVALIDmempressure-63e5c92` and is not used.
- **Optional harness follow-ups:** record Ollama's `prompt_eval_count`, `eval_count` and `load_duration` per question in the eval JSON, and mark a run as not comparable when any question has `semanticSearch.failed` or the models are evicted mid-run.

### Browser profile drop

The full write-up is `.superpowers/sdd/2026-12-20-answer-accuracy/scale4-browser.md` (aggregates, IDs and timestamps only). **Verdict: this is not a bug. Chrome's own history and download list for this profile were cleared on the browser side, and NotchBrain mirrored that as designed.**

- **Which source:** `BE6A83F7`, Chrome, the `Default` profile. Its configuration is identical to the relaunch2 snapshot's. It is ready, with no error.
- **When:** between the relaunch2 snapshot (2026-12-23 04:51 IST) and the first new visit (2026-12-24 08:12Z).
- **The deletion pattern is a browser-side clear.** In the snapshot, history had 7,367 visited URL rows and 76 never-visited rows. On the live index, 75 of the 76 never-visited rows survive with unchanged content hashes, and 0 of the 7,367 visited rows survive. Every new row has an ID above the snapshot's maximum. No row from 2026-12-01 to 2026-12-23 is left, against 2,854 December rows in the snapshot. All 443 downloads are gone, and the 11 current ones have new IDs. Chrome's "Clear browsing data" (history and downloads) leaves exactly this. A torn copy would not.
- **The read was not partial.** The only browser read event was an expected private-copy read on `SQLITE_BUSY`. There was no read, copy or file-check failure for the app. `last_error` is NULL, and two later syncs agreed (373, then 397 documents, growing only with new visits). The `History` file is the same file Chrome created in August, so this is not a new profile.
- **No code changed it.** No commit since the snapshot touches browser reads, reconcile or `LocalLibraryAccess`. The connector reads `urls` by last visit with a 10,000-row cap and no date window. 7,443 rows is under the cap.
- **Not checked directly:** Chrome's own tables were not queried. The sandbox refuses the profile folder, and a private-copy aggregate read was denied. The conclusion rests on the app's index, file metadata and logs.
- **Optional, separate from this incident:** the 10,000-URL cap silently drops older history on heavier profiles, which is a product decision. `LocalLibraryAccess.withSnapshot` copies files while Chrome may be writing and could use the SQLite backup API instead.

### Lanes

| Lane (head) | Cause | Change | Review | Merged |
|---|---|---|---|---|
| `lane/b1` (cd54272) | RC5 | `HybridEvidenceRetriever` chooses a document's chunks, and which copies of a recurring mail are kept, by the larger of the keyword list's coverage and a raw coverage of the question's words (title, metadata and chunk text). The leading own record offers its first 2 chunks together. For at most 2 recurring bulk mail groups with no candidate copy holding every question word, a narrow probe (every title term and at least one other question word, within the scope, up to 64 chunks) can swap in a better-matching copy within the group's own places. The gate, the bulk-share rule and the round-3 layout are unchanged. hit@6 and hit@16 cannot change by construction | Approved | 8a3f16c |
| `lane/b2` (822db9f, on 5123fd0) | RC7 | A count question with a resolvable date never falls back to the undated connector count. New typed Photos operation by capture date, with a split by media type. Messages counts by day or by sender go to the typed Messages query: counting verbs, the sender as subject ("has X sent me"), role words ("from the sender X"), and phone numbers matched by digits. "How many messages" leads with the number of messages, not conversation days. Fix round 1: forms of "be", pronouns and adverbs are never a sender, and "exchange" and "thread" stay topics outside Messages | Approved after fix round 1 | e93956f |

Integration: both lanes were merged with `--no-ff` without conflicts (they touch different files). 38508c2 bumps the response cache pipeline version from 9 to 10, because b1 changes which chunk and copy become evidence and b2 changes structured routing and answer text. No lane adds a migration, needs a re-index or was reverted. **`make test` at 38508c2 ran to completion** under the test lock. XCTest had 0 failures. Swift Testing ran 753 tests in 83 suites and recorded 6 issues in 3 suites, all load timeouts, and each suite passes alone: `EmbeddingVectorIndexTests` ranking deadline (4 issues, known; 14/14 alone), FreshInstall "Semantic timeout..." (known; 5/5 alone) and one parameterised `ConnectorAdversarialE2ETests` case that timed out (not on the known list; the suite passes alone, 2 tests and 198 cases). The make target exited 2 because of these. No section-7 suite was modified.

Lane deferrals (detail in `task-b1-report.md`, `task-b2-report.md`):
- b1: raw coverage is computed for every fused candidate, although only multi-chunk documents and recurring groups read it (about 7 ms for 60 chunks in a standalone benchmark). The probe adds up to 2 groups × (1–2 FTS queries + 1 column query + a header read), and that cost is unmeasured on the real index. The probe's database calls use `try?`, so a failure skips the probe with no log line. Probed copies carry no cosine, so a question accepted on meaning alone drops them. Their coverage signals come from the raw word match, not from FTS. The strongest-chunk ordering now uses raw coverage at every strength, also in the keyword stage the gate reads.
- b2: the date resolver runs on every connector-step prompt, not only count questions (microseconds). "How many emails did we exchange" still goes to evidence search. A lowercase name that is also a structural word is not read as a sender. A Photos split skips items with an empty media type, so it may not add up to the total. A contact name whose stored handle is only a number or address still falls back, because a Contacts lookup would cross the scope rule.

RC3, RC6 and RC8 were not built.

### Results

`SCALEfix4-38508c2` reused the prepared cache of `relaunch2-20261223` (207,651 of 207,651 chunks embedded, schema 30, chunker 2, Messages chunker 201) with qwen3:8b and nomic-embed-text. It skipped no question, and semantic search failed on none.

| Run | Answer correct (any rule) | Answer correct (expected item only) | Correct (model) | hit@6 | hit@16 | MRR | Evidence hit | Citation hit (any rule / expected item) | Citation supported | Leaks | Fallback | Latency median / p90 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `SCALEfix2-63e5c92` | 36/55 (65%) | 36/55 | 33/55 | 32/35 | 33/35 | 0.78 | 34/37 | – / 27/37 | 31/34 | 0 | 6 | 3,247 / 4,670 ms |
| `SCALEfix3-d6a9a4b` | 42/55 (76%) | 38/55 | 41/55 | 32/35 | 33/35 | 0.78 | 34/37 | 31/37 / 27/37 | 35/35 | 0 | 2 | 3,788 / 5,264 ms |
| **`SCALEfix4-38508c2`** | **46/55 (84%)** | **42/55 (76%)** | 45/55 | 32/35 | 33/35 | 0.78 | 34/37 | 31/37 / 27/37 | 34/35 | 0 | 2 | 4,439 / 5,773 ms |
| `FINALsnap-f56698e` (snapshot, for reference) | 43/55 (78%) | 43/55 | 39/55 | 32/35 | 33/35 | 0.90 | 32/35 | – (expected item only) | 31/33 | 0 | 4 | 2,210 / 3,821 ms |

"Expected item only" is the old scoring rule. It drops the answers credited only because they cite another block that holds every expected fact. In SCALEfix3 and SCALEfix4 these are the same 4 Messages questions. SCALEfix2's expected-item citation figure is derived from the per-question comparison.

Per connector, SCALEfix3 → SCALEfix4 (retrieval and citation columns did not change on any connector):

| Connector | n | Answer correct, any rule | Answer correct, expected item | Correct (model) | Fallback | Citation hit, any rule / expected item | hit@6 | MRR | Evidence hit |
|---|---:|---|---|---|---|---|---|---|---|
| (public, no connector) | 6 | 6/6 → 6/6 | 6/6 → 6/6 | 6/6 → 6/6 | 0 → 0 | – | – | – | – |
| appleMail | 7 | 6/7 → 6/7 | 6/7 → 6/7 | 6/7 → 6/7 | 0 → 0 | 4/5 / 4/5 | 3/3 | 0.61 | 5/5 |
| appleNotes | 15 | 11/15 → 12/15 | 11/15 → 12/15 | 10/15 → 11/15 | 2 → 2 | 11/13 / 11/13 | 13/13 | 0.89 | 13/13 |
| browserProfile | 6 | 3/6 → 3/6 | 3/6 → 3/6 | 3/6 → 3/6 | 0 → 0 | 4/5 / 4/5 | 5/5 | 0.68 | 4/5 |
| contacts | 5 | 4/5 → 4/5 | 4/5 → 4/5 | 4/5 → 4/5 | 0 → 0 | 3/4 / 3/4 | 3/4 | 0.75 | 3/4 |
| messages | 9 | 6/9 → 8/9 | 2/9 → 4/9 | 6/9 → 8/9 | 0 → 0 | 6/7 / 2/7 | 5/7 | 0.64 | 6/7 |
| photos | 2 | 1/2 → 2/2 | 1/2 → 2/2 | 1/2 → 2/2 | 0 → 0 | 1/1 / 1/1 | 1/1 | 1.00 | 1/1 |
| reminders | 5 | 5/5 → 5/5 | 5/5 → 5/5 | 5/5 → 5/5 | 0 → 0 | 2/2 / 2/2 | 2/2 | 1.00 | 2/2 |

By category, SCALEfix3 → SCALEfix4, any rule (expected item only):
- lookup: 22/30 → 22/30 (19 → 19). Citation hit 24/30 / 21/30 in both runs. Citation supported 30/30 → 29/30, fallbacks 0 → 1.
- structured: 9/13 → 12/13 (9 → 12). Citation 2/2 / 2/2.
- follow-up: 5/6 → 6/6 (4 → 5). Model answers 4 → 5, fallbacks 2 → 1. Citation 5/5 / 4/5.
- public: 6/6 → 6/6.

Reading the numbers:
- **4 answers gained, none lost.**
  - b2 recovered all 3 of its RC7 targets: structured-messages-from-sender (now a typed Messages count, so it no longer runs semantic search; hence 36/36 semantic against 37/37), structured-messages-on-date and structured-photos-on-date.
  - followup-pronoun-notes-idea is now an accepted, correct model answer, where SCALEfix3 had an excerpt fallback. RC3, the fix proposed for it, was not built, so the gain is not attributed. It may come from b1's second chunk for the leading note, or from model variation.
- **b1 recovered none of its 3 RC5 targets on the full index.** notes-target-count-paraphrase, notes-checklist-site-paraphrase and mail-preview-app-paraphrase are still wrong. Evidence hit, hit@6, citation hit and expected-item citation hit did not change on any question. notes-target-count-paraphrase went from a model answer to an excerpt fallback: one of its two cited sentences was unsupported and the retry did not fix it. It was wrong before too, but this is why citation supported fell to 34/35 and lookup fallbacks rose to 1. Which chunk or copy b1 put in each prompt was not traced in this run.
- **Against SCALEfix2: 10 gained, none lost.**
- **Full scale is now above the snapshot figure** (46/55 against 43/55 at `FINALsnap-f56698e`; 42 against 43 by the expected-item rule). The snapshot was not re-measured after round 1 and is a different, smaller index, so this is not like for like.
- **The 9 still wrong:**
  - 5 have the expected item in the evidence: browser-tracker-site-paraphrase, mail-preview-app-paraphrase, notes-checklist-site-paraphrase, notes-deadline-paraphrase and notes-target-count-paraphrase.
  - 1 is structured: structured-browser-count. Browser history has no count route, so it goes to evidence search.
  - 3 are retrieval misses: browser-archive-count, contacts-rental-paraphrase and messages-error-code.
- **Latency rose again: median +651 ms (3,788 → 4,439), p90 +509 ms.** The slowest question was faster (9.3 → 8.5 s). The cause was not isolated, and the pattern differs from round 3:
  - The per-question delta has a median of +403 ms and a mean of +447 ms.
  - For the LLM-routed questions, the median delta by run quartile is +1,389, +560, +453 and +105 ms. So the delta is front-loaded rather than growing through the run.
  - The 6 public questions, which no round-4 code touches, moved by −585 to +887 ms. The 13 connector-query questions moved by 0 to +89 ms.
  - Swap was 4.9 of 6 GB used before the run.
  - This points mainly at the environment again: a cold or contended model early in the run. But b1's recurring-mail probe and raw-coverage pass run on most hybrid searches, and their cost on the real index is unmeasured. A code share of a few tens of milliseconds cannot be ruled out.
  - Re-measure SCALEfix3 and SCALEfix4 heads back to back, with healthy memory, before tuning.
- **Ablations: none.** The plan calls for one only when a round shows no gain. SCALEfix4 gained 4. An ablation of b1 alone (SCALEfix4 without it) would show whether b1 is neutral on the full index. It was not run.

### Held-out v1 at 38508c2

Held-out v1 (270 rows, real nomic-embed-text, production qwen3:8b intent check) gives the same scores as d6a9a4b:
- General-question leaks: 2/130 (pub-030, pub-099).
- Generic-"I" leaks: 5/20 (pub-074, pub-078, pub-079, pub-085, pub-086).
- Personal recall: 100/120. The expected document is in the evidence for 102 and among the candidates for 115. The 20 misses have the same IDs as at d6a9a4b.
- No row changed its leaked, hit, evidence hit, terminal, intent label, intent decision or connector render. One row (per-093, generative) swapped one non-expected evidence document for another and still hits.
- By phrasing class: codename 11/14, date-relative 9/16, follow-up 9/12, generative 13/14, Hinglish 11/12, implicit 5/10. My-possessive, people-actor and private-attribute are at full recall.
- Intent-check latency: median 271 ms, p90 367 ms, max 636 ms (163 / 187 / 565 ms at d6a9a4b).
- The run is valid: 0 rows had the classifier unavailable, and the Ollama log has no out-of-memory lines.

### Restart on the round-4 build

`make stop` and `make start` at 38508c2 (2026-12-27 20:27; the build was already current). Checked with aggregate SQL (`scripts/index-diagnostics.sh` and counts only):
- At 20:35 all 15 sources had a successful sync after the launch with no error, no indexing job was pending or running, and 202,832/202,832 live chunks were embedded (100%) under the current index identifier. 714 vectors were written after the launch (20:27–20:35). The 2 failed embedding jobs are the old ones (Ollama unreachable) and do not affect coverage.
- Live chunks went from 202,235 just before the restart to 202,832: the folder source grew by 594 chunks (101,551 → 102,145) and three browser profiles by 1 each. Every other source kept its count. No chunker version changed in round 4, so nothing was re-chunked or re-embedded for the new build.
- Browser profile chunk counts after the restart: 575, 449, 416, 129, 74, 1 and 0 (1,644 in all over 7 profiles; 1,641 before the restart). The Chrome `Default` profile whose history was cleared in Chrome (`BE6A83F7`) holds 449, up from 374 at the round-3 restart and 397 at 19:26 as new visits arrive; the relaunch2 snapshot still holds 8,127 for it.
- Swap was 13.2 of 14.3 GB used at the restart, so the machine was under memory pressure; the app and Ollama kept running.

### What remains

- **Answer stage, 5 questions with the item in evidence.** These are RC5 (notes-target-count-paraphrase, notes-checklist-site-paraphrase, mail-preview-app-paraphrase: b1 did not recover them, so trace which chunk and copy reached each prompt at 38508c2) and the RC2 cases the layout did not fix (notes-deadline-paraphrase, browser-tracker-site-paraphrase). notes-target-count-paraphrase now also falls back on an unsupported sentence.
- **Structured: browser counts (RC6), 1 question.** Browser history has no count route.
- **Retrieval, 3 questions.** browser-archive-count (false general label, RC6), contacts-rental-paraphrase (RC8) and messages-error-code (the question's wording narrows the scope to the folder source).
- **RC3 (one corrective request for an uncited reply)** was not built. Its target question now passes for another reason, so the fix is unproven at full scale.
- **Latency.** The median at full scale is now 4.4 s (p90 5.8 s). Run the A/B/A/B script (`lat4tools/abrun.sh` in the session scratchpad) when swap is under about 5 GB, add per-question Ollama token and load counts to the eval JSON, and measure b1's probe cost on the real index.
- **An ablation of b1** to confirm it is neutral on the full index, or to remove it if it only adds latency.
- **Load-sensitive tests:** `ConnectorAdversarialE2ETests` joins the list (one case timed out under `make test` load).
- **Lane deferrals** for b1 and b2 are listed under [Lanes](#lanes) above.
- **Eval file follow-ups** (these need the user's permission to edit `eval/questions.local.json`): state the unit in structured-messages-on-date ("how many messages"). Add `alternateItemTitles` where a Messages fact is duplicated in other sources.

## Full scale, round 3 (answer stage)

Round 2 (next section) left the full-scale head at 36/55 with retrieval close to the snapshot: in 9 of the 10 questions lost against `FINALsnap-f56698e` the expected item reached the evidence. Round 3 diagnosed every wrong answer at 63e5c92, built three fix lanes for the answer stage (one of them in the eval scorer), merged all three, and measured the result on the same index (`relaunch2-20261223`, the same prepared cache key `b3251eff925f` as `SCALEfix2-63e5c92`).

### Diagnosis

The full write-up, with IDs and metrics only, is `.superpowers/sdd/2026-12-20-answer-accuracy/scale3-diagnosis.md`. It ran the exported 63e5c92 code with a diagnostic seam that recorded each prompt's block layout, where the expected fact sat, each attempt's verdict and which blocks were cited. What-if re-asks reused the exact prompt with one change.

- **The losses are stable.** 4 diagnostic runs each gave 36/55 with the same 19 wrong IDs as `SCALEfix2-63e5c92`. Re-asking the same prompts gave 1 hit in 152.
- **The prompt budget is not the cause.** `PromptBudgetPolicy` dropped no block and truncated no excerpt in any prompt. The median prompt is 3,594 estimated tokens against a budget of 6,656, and no window boundary cut an expected fact.
- **Where the 19 fail:**

  | Stage | Questions | What happens |
  |---|---:|---|
  | (a) fact not in the prompt | 4 | the wrong chunk or same-title copy of the expected item was chosen (3), or the item was not retrieved (1) |
  | (b) fact in the prompt, wrong answer | 4 | the model takes a distractor block or the older of two same-title mails |
  | (c) check or fallback | 1 | an uncited follow-up reply goes straight to the raw-evidence fallback |
  | (d) wrong citation only | 5 | the answer is right and cites a mail or folder copy of the fact, but the scorer required the Messages item |
  | (f) gate or intent | 2 | a false general label drops the expected item; browser counts are not routed to a count |
  | (g) structured counts | 3 | a count drops the date, and there is no typed Messages count by sender or day |

- **Root causes:**

  | Cause | Questions | Kind | Fix proposed |
  |---|---:|---|---|
  | RC1 | 5 | eval | credit a cited block that holds every expected fact as the prompt showed it; keep the strict expected-item hit as its own metric |
  | RC2 | 4 | product | own records before bulk blocks, bulk excerpts trimmed to about 600 characters around the question's terms, a conflicting-values instruction, same-title copies newest first |
  | RC3 | 1 | product | one corrective request for an uncited reply before the fallback |
  | RC4 | 2 | product | the support check accepts names restated from the question or inside an address token; the fallback leads with the cited blocks |
  | RC5 | 3 | product | a second chunk for a leading small document; for recurring-title mails, the copy with the best raw match |
  | RC6 | 2 | product + eval | keep a strong top candidate under a general label; route browser counts; drop thousands separators in scoring |
  | RC7 | 3 | product + eval | date-aware and typed counts for Photos and Messages; state the unit in the eval entry |
  | RC8 | 1 | product | a per-kind keyword list for contacts |

  The what-ifs measured the RC2 combination at +3 gained and 0 lost over the 37 prompts with evidence, a corrective request for uncited replies at 3/3 accepted, and a cited-first fallback recovering one browser question. Messages "evidence 6/7, answers 2/9" was mostly RC1, a scoring artefact: on run 1 the RC1 rule flipped 5 questions (41/55).

### Lanes

| Lane (head) | Cause | Change | Review | Merged |
|---|---|---|---|---|
| `lane/a1` (81f004a) | RC1 | Eval only (Tests/ and `eval/README.md`). `citationHit` now holds when the answer cites the expected item, an optional `alternateItemTitles` entry, or a block that, as the prompt showed it, holds every expected fact. With one fact, the block must also share at least 30% (and at least 2) of the context words of a line of the expected item, and a question that names a source only accepts that source or the expected connector. The strict rule is reported separately as `citationHitExpected`, with `citationHitBasis` per question. `factsMatched` is still required | Approved | 8f99f04 |
| `lane/a2` (97fc7ca) | RC2 | `EvidencePresentation`, applied when the prompt is built (after the gate): own records before bulk kinds (mail, folder, Git, browser), keeping fused order within each group and the dated-first prefix of a dated question; with two or more blocks, a bulk excerpt of 800 characters or more cut to about 600 around the densest run of question terms, marked `[…]`, with no cut when no term matches or the question asks for every labelled field; IDs renumbered when the order changes. The conflict instruction now asks for each value with its block's title, date and ID. Recurring-title mail copies are shown newest first | Approved | 7f336dc |
| `lane/a3` (4ae8664) | RC4 | `CitationSupportCheck` takes the question: a name the question writes is not the model's claim, and a name of 4 or more letters holds inside a cited block's host, URL, email or file token (query and fragment excluded). The fallback leads with the blocks the failed replies cited, at most 3 | Approved | 85481e3 |

Integration: the three lanes were merged with `--no-ff` in that order without conflicts. Git auto-merged `StreamingChatResponder.swift`, where a2 and a3 edit different functions; the support check and the fallback both read `assembly.evidence`, which is a2's laid-out, renumbered evidence, so the citation IDs agree. d6a9a4b bumps the response cache pipeline version from 8 to 9, because a2 and a3 change the answer text for the same evidence. No lane adds a migration and none was reverted. **`make test` at d6a9a4b has not completed**: the integration run was stopped while still compiling. Each lane passed `make test` at its own head (XCTest 553, 554 and 551 tests with 0 failures; Swift Testing 734 tests failing only the known load-sensitive tests, which pass alone).

RC3 and RC5 to RC8 were not built in this round.

### Results

`SCALEfix3-d6a9a4b` ran on the same prepared copy of `relaunch2-20261223` as `SCALEfix2-63e5c92` (Messages re-chunked to 10,628 chunks, 4,864 chunks embedded in 38 s; every other connector kept its chunks and vectors), with qwen3:8b and nomic-embed-text, and skipped no question.

| Run | Answer correct | Correct (model) | hit@6 | hit@16 | MRR | Evidence hit | Citation hit (any rule / expected item) | Citation supported | Leaks | Fallback | Latency median / p90 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `SCALEfix2-63e5c92` | 36/55 (65%) | 33/55 | 32/35 | 33/35 | 0.78 | 34/37 | – (expected item only) | 31/34 | 0 | 6 | 3,247 / 4,670 ms |
| **`SCALEfix3-d6a9a4b`** | **42/55 (76%)** | 41/55 | 32/35 | 33/35 | 0.78 | 34/37 | 31/37 / 27/37 | 35/35 | 0 | 2 | 3,788 / 5,264 ms |
| `FINALsnap-f56698e` (snapshot, for reference) | 43/55 (78%) | 39/55 | 32/35 | 33/35 | 0.90 | 32/35 | – (expected item only) | 31/33 | 0 | 4 | 2,210 / 3,821 ms |

**Scored the old way, `SCALEfix3-d6a9a4b` gives 38/55.** 4 of its 42 correct answers are credited only by the new fact-block rule: three Messages lookups and one Messages follow-up, each citing a mail or folder copy that holds every expected fact. Counting only citations of the expected item, as every earlier run did, the round-3 product change is 36 → 38 (+3 product gains, −1 follow-up that is now a model answer citing a mail copy where it was an excerpt fallback before). 42/55 is the better production figure because none of these 4 questions names Messages, so a grounded answer from another of the user's sources is correct for the user. Earlier runs were not re-scored with the new rule.

Per connector, SCALEfix2 → SCALEfix3 (retrieval columns did not change on any connector):

| Connector | n | Answer correct | Correct (model) | Fallback | Citation hit, any rule / expected item (SCALEfix3) | hit@6 | MRR | Evidence hit |
|---|---:|---|---|---|---|---|---|---|
| (public, no connector) | 6 | 6/6 → 6/6 | 6/6 → 6/6 | 0 → 0 | – | – | – | – |
| appleMail | 7 | 5/7 → 6/7 | 5/7 → 6/7 | 0 → 0 | 4/5 / 4/5 | 3/3 | 0.61 | 5/5 |
| appleNotes | 15 | 10/15 → 11/15 | 9/15 → 10/15 | 3 → 2 | 11/13 / 11/13 | 13/13 | 0.89 | 13/13 |
| browserProfile | 6 | 3/6 → 3/6 | 2/6 → 3/6 | 2 → 0 | 4/5 / 4/5 | 5/5 | 0.68 | 4/5 |
| contacts | 5 | 4/5 → 4/5 | 4/5 → 4/5 | 0 → 0 | 3/4 / 3/4 | 3/4 | 0.75 | 3/4 |
| messages | 9 | 2/9 → 6/9 | 1/9 → 6/9 | 1 → 0 | 6/7 / 2/7 | 5/7 | 0.64 | 6/7 |
| photos | 2 | 1/2 → 1/2 | 1/2 → 1/2 | 0 → 0 | 1/1 / 1/1 | 1/1 | 1.00 | 1/1 |
| reminders | 5 | 5/5 → 5/5 | 5/5 → 5/5 | 0 → 0 | 2/2 / 2/2 | 2/2 | 1.00 | 2/2 |

By category, SCALEfix2 → SCALEfix3 (FINALsnap): lookup 16/30 → 22/30 (24/30), with model answers 15 → 22 and fallbacks 3 → 0; structured 9/13 → 9/13 (7/13); follow-up 5/6 → 5/6 (6/6), with model answers 3 → 4 and fallbacks 3 → 2; public 6/6 → 6/6 (6/6).

Reading the numbers:
- **6 answers gained, none lost.**
  - From the scorer (a1, fact-block basis): messages-alert-threshold-paraphrase, messages-booking-venue-paraphrase, messages-version-bump.
  - From the evidence layout (a2), citing the expected item: messages-assigned-person, mail-preview-ip (two same-title mails; the answer now gives the expected value), notes-which-note-phrase (the answer now states the fact).
  - messages-error-code, the fifth RC1 question, did not flip: the facts match, but the cited folder copies do not pass the context-word check, and the question's wording still narrows the scope to the folder source.
- **Fallbacks 6 → 2, and every final citation is supported (35/35).** browser-bookmark-domain and followup-pronoun-messages-booking are now accepted model answers. browser-tracker-site-paraphrase and notes-checklist-site-paraphrase no longer fall back, because the support check accepts names restated from the question or inside an address (a3), but both are still wrong: the first answer omits the site, and the second now states the fact while citing a block that is not the expected item. The 2 fallbacks left are followup-pronoun-notes-routine (correct) and followup-pronoun-notes-idea (the uncited follow-up, RC3, not built).
- **Retrieval did not move**, as intended: hit@6, hit@16, MRR and evidence hit are identical to SCALEfix2 on every connector.
- **Against FINALsnap: 4 gained, 5 lost** (42 against 43; by the model check 41 against 39). Gained: browser-course-author-paraphrase, notes-which-note-phrase, structured-mail-in-month, structured-notes-newest. Lost: browser-tracker-site-paraphrase, followup-pronoun-notes-idea, mail-preview-app-paraphrase, notes-checklist-site-paraphrase, notes-deadline-paraphrase. In all 5 losses the expected item is in the evidence, so the answer stage fails, not retrieval. FINALsnap used a different, smaller index (evidence denominator 35 against 37), so this is not like for like.
- **The 13 still wrong:** 6 with the expected item in the evidence (browser-tracker-site-paraphrase, followup-pronoun-notes-idea, mail-preview-app-paraphrase, notes-checklist-site-paraphrase, notes-deadline-paraphrase, notes-target-count-paraphrase), 4 structured (structured-browser-count; structured-messages-from-sender, which falls back to evidence search; structured-messages-on-date and structured-photos-on-date, connector counts that drop the date) and 3 retrieval misses (browser-archive-count, contacts-rental-paraphrase, messages-error-code).
- **Latency rose: median +541 ms, p90 +594 ms**, and the slowest question took 9.3 s (structured-browser-count, which still goes to evidence search over 6 blocks). The cause was not isolated. The round-3 code adds no model call and fewer replies needed a corrective retry, so the run conditions are the likelier cause: the runs were 4 days apart, and Ollama had been updated (0.40.21) in between. Re-measure both heads back to back before tuning.
- **Ablations: none.** The plan called for one only if SCALEfix3 showed no gain. Which lane accounts for which gain is read from `citationHitBasis` and the connector, not measured.

### Held-out v1 at d6a9a4b

Held-out v1 (270 rows, real nomic-embed-text, production qwen3:8b intent check with a 10 s timeout) was run at d6a9a4b and, as a same-day reference, at 63e5c92. Both commits give identical results: general-question leaks 2/130 (pub-030, pub-099), generic-"I" leaks 5/20 (the same 5 IDs as before), personal recall 100/120 (expected document in the evidence 102/120, among the candidates 115/120). No row changed its leaked, hit, terminal, intent label or connector render. Only 4 personal rows swapped one non-expected evidence document for another, which is what the new layout does, and all 4 still hit. Intent-check latency was 163 ms median, 187 ms p90 and 565 ms at most at d6a9a4b. The round-2 reference was 101/120; the one-row difference (per-072, a follow-up the intent check now labels general on both turns) appears at both commits and is attributed to the classifier on the newer Ollama. A first 63e5c92 run was discarded as invalid: Ollama ran out of Metal memory partway through, and the intent check returned unavailable on 48 rows. The analysis script now counts unavailable intent checks, and both reported runs show 0.

### Restart on the round-3 build

`make stop` and `make start` at d6a9a4b (2026-12-27 19:10). The app had not run since 2026-12-23, so the first refresh tick (5 minutes after launch) re-synced all 15 sources and embedded what had changed. Checked with aggregate SQL (`scripts/index-diagnostics.sh` and counts only):
- At 19:18 all 15 sources had a successful sync after the launch with no error, no indexing job was pending or running, and 202,029/202,029 live chunks were embedded (100%) under the current index identifier. 9,186 vectors were written after the launch. The 2 failed embedding jobs are old ones (Ollama unreachable) and do not affect coverage.
- Live chunks went from 207,942 before the restart to 202,029. The folder source grew by 1,673 chunks and Messages by 146; one browser profile went from 8,127 to 374 chunks. Round 4 traced this to Chrome itself: the profile's history and download list were cleared on the browser side on 2026-12-24. 75 of 76 never-visited URL rows were kept and 0 of 7,367 visited rows, new visits start at 2026-12-24 08:12Z, and the index mirrors the browser as designed (see [Browser profile drop](#browser-profile-drop)). Other sources moved by a few chunks.
- No chunker version changed in round 3, so nothing was re-chunked for the new build. Ollama was started as the desktop app (`open -a Ollama`) so it outlives the session.

### What remains

- **Answer stage, 6 questions with the item in evidence.** RC3 (corrective request for an uncited reply; followup-pronoun-notes-idea, measured 3/3 in the what-if), RC5 (chunk and same-title copy choice; notes-target-count-paraphrase, notes-checklist-site-paraphrase, mail-preview-app-paraphrase) and the RC2 cases the layout did not fix (notes-deadline-paraphrase takes the date from a distractor block; browser-tracker-site-paraphrase cites the right block but omits the site).
- **Structured counts (RC6, RC7), 4 questions.** Browser history has no count route; Photos and Messages counts drop the date; there is no typed Messages count by sender. structured-messages-on-date also needs its unit stated in the eval entry.
- **Retrieval, 3 questions.** browser-archive-count (false general label, RC6), contacts-rental-paraphrase (RC8) and messages-error-code (`SourceVocabulary` narrows the scope to the folder source from the question's wording).
- **`make test` at d6a9a4b** must be run to completion under the test lock before merging.
- **Latency**: re-measure SCALEfix2 and SCALEfix3 heads back to back, with the app quit, before tuning.
- **Lane deferrals** (detail in `.superpowers/sdd/2026-12-20-answer-accuracy/task-a*-report.md`):
  - a1: with two or more facts, a fact found only in a block's header (people, weekday) counts without a context check; a failed fact-line read is dropped silently (it errs strict, but should be counted in the summary); the fact-line scan reads every matching document per question (eval runtime only).
  - a2: summary and recap questions also get bulk excerpts cut to about 600 characters; the kept dated prefix uses `request.question` where the gate used `stage.question`; newest-first copies can move a group's strongest copy past fused rank 3 and out of its protection; carried-over follow-up chunks are not kept behind fresh ones; mail-preview-ip's truth is specific to one snapshot.
  - a3: a name only has to occur somewhere inside an address token, so a short invented name can hold by chance (for example inside a longer host name); a wrong premise restated from the question now passes the check; the hyphen-joined name branch has no direct test.
- **Eval file follow-ups** (need the user's permission to edit `eval/questions.local.json`): `alternateItemTitles` and day-qualified Messages titles where the fact is duplicated in other sources.

## Full scale, round 2

Round 1 (two sections down) left the final head at 32/55 on the full index, against 43/55 on the snapshot. Round 2 re-scored that head with `derive` truths, built four fix lanes for the root causes round 1 left open, merged all four, and measured the result on the same index (`relaunch2-20261223`).

### Lanes

| Lane (head) | Cause | Change | Review | Merged |
|---|---|---|---|---|
| `lane/s1` (7601f1e; earlier f63c823, 1835fc9) | RC1 | Federated candidates: each connector kind gets its own top-16 vector list from the same vector pass, and each kind holding at most 10% of the scope (at most 25% together) its own top-16 keyword list, ranked in one grouped pass. A kind's list is fused only when it adds a chunk the global list missed. Hybrid evidence takes one chunk per document before second chunks. Meaning search starts first and the vector pass scores beside the keyword lists | **Approved.** Not approved in round 1 for its latency residual. It now passes the controller's latency gate (release build, synthetic 202k-chunk index, 27 ms embed): worst gated row +16.7 ms against a +30 ms bound | 8d30fac |
| `lane/s4` (2d74aaf) | RC2 | Dated records promoted for a question with a date and a topic must match the topic (a shared content word or cosine ≥ 0.45), at most 2 per kind, and at most 3 go ahead of the fused top 3. Date-only questions, the gate and the `.dateRange` acceptance path are unchanged | Approved | a7e5c43 |
| `lane/s5` (ba9d557) | RC4 | Messages day documents stay one per conversation and day (same titles and IDs) but are chunked into windows of whole consecutive messages, about 400 UTF-16 units, with one message repeated between windows. Messages chunker version 201; every other kind stays at 2, so only Messages is re-chunked and re-embedded. The embedding header already carries the chat and day, so no other vector changes | Approved | c75bd6d |
| `lane/s6` (4fd810c) | RC5 + RC3 minor | Bulk mails that share a normalised title and sender hold at most 2 evidence slots (their strongest matches). The bulk-share confidence guard runs first, so the only confident bulk chunk is never held back | Approved | 41f28cb |

Integration: the four lanes were merged with `--no-ff` in that order. s6 conflicted with s1 in `HybridEvidenceRetriever.makeResult`; the resolution added a batched header read (`NotchBrainDatabase.documentHeaders(ids:)`, no text column) for bulk candidates only, and kept both lanes' ordering (strongest chunk first, recurring-title collapse, then documents first). 63e5c92 bumps the response cache pipeline version from 7 to 8. No lane adds a migration and none was reverted. `make test` at 63e5c92: XCTest 543 tests, 0 failures (8 skipped); Swift Testing 734 tests, failing only the two known load-sensitive tests, which pass alone.

### Results

`SCALEderive-ff9a8d6` is the round-1 code (ff9a8d6 differs from 4f55d4d only in docs) re-scored with `derive`. **From this run on, 5 structured truths are computed from the index under test** (followup-switch-to-count, structured-notes-count, structured-mail-count, structured-mail-newest, structured-mail-oldest), and they now count toward evidence hit, so its denominator is 37. Earlier full-scale runs scored those 5 against hand-refreshed values and are not exactly comparable on them; apart from that re-score, SCALEderive matches SCALEfix question for question. `SCALEfix2-63e5c92` ran on a prepared copy of the same snapshot: the preparation re-chunked Messages only (6,601 documents, 7,329 → 10,628 chunks) and embedded 4,864 new chunks in 39 s; every other connector kept its chunks and vectors.

| Run | Answer correct | Correct (model) | hit@6 | hit@16 | MRR | Evidence hit | Citation supported | Leaks | Fallback | Latency median / p90 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `SCALEfix-4f55d4d` (round 1) | 32/55 (58%) | 28/55 | 26/35 | 26/35 | 0.61 | 25/35 | 31/34 | 0 | 5 | 3,601 / 5,532 ms |
| `SCALEderive-ff9a8d6` | 33/55 (60%) | 29/55 | 26/35 | 26/35 | 0.61 | 27/37 | 31/34 | 0 | 6 | 2,295 / 3,980 ms |
| **`SCALEfix2-63e5c92`** | **36/55 (65%)** | 33/55 | 32/35 | 33/35 | 0.78 | 34/37 | 31/34 | 0 | 6 | 3,247 / 4,670 ms |
| `FINALsnap-f56698e` (snapshot, for reference) | 43/55 (78%) | 39/55 | 32/35 | 33/35 | 0.90 | 32/35 | 31/33 | 0 | 4 | 2,210 / 3,821 ms |

Semantic search ran on 37/37 eligible questions. p90 is nearest-rank.

Per connector, SCALEderive → SCALEfix2:

| Connector | n | Answer correct | hit@6 | MRR | Evidence hit |
|---|---:|---|---|---|---|
| (public, no connector) | 6 | 6/6 → 6/6 | – | – | – |
| appleMail | 7 | 6/7 → 5/7 | 3/3 → 3/3 | 1.00 → 0.61 | 5/5 → 5/5 |
| appleNotes | 15 | 8/15 → 10/15 | 10/13 → 13/13 | 0.66 → 0.89 | 10/13 → 13/13 |
| browserProfile | 6 | 3/6 → 3/6 | 4/5 → 5/5 | 0.67 → 0.68 | 3/5 → 4/5 |
| contacts | 5 | 4/5 → 4/5 | 3/4 → 3/4 | 0.75 → 0.75 | 3/4 → 3/4 |
| messages | 9 | 1/9 → 2/9 | 3/7 → 5/7 | 0.14 → 0.64 | 4/7 → 6/7 |
| photos | 2 | 1/2 → 1/2 | 1/1 → 1/1 | 1.00 → 1.00 | 1/1 → 1/1 |
| reminders | 5 | 4/5 → 5/5 | 2/2 → 2/2 | 0.75 → 1.00 | 1/2 → 2/2 |

By category, SCALEfix → SCALEderive → SCALEfix2 (FINALsnap): lookup 13/30 → 13/30 → 16/30 (24/30), structured 9/13 → 9/13 → 9/13 (7/13), follow-up 4/6 → 5/6 → 5/6 (6/6), public 6/6 → 6/6 → 6/6 (6/6). Lookup hit@6 went from 21/30 to 27/30 and lookup MRR from 0.59 to 0.74; follow-up MRR from 0.73 to 1.00.

Reading the numbers:
- **SCALEderive → SCALEfix2: 5 answers gained, 2 lost.** Gained: browser-model-name-paraphrase, messages-trip-destination-paraphrase, notes-app-invites-paraphrase, notes-todo-gateway, reminders-priority-paraphrase. Lost: browser-tracker-site-paraphrase, mail-preview-ip. Retrieval gained hit@6 on 6 questions (the first four gains plus messages-version-bump and notes-deadline-paraphrase) and lost none.
- **The 1-question gain SCALEfix → SCALEderive is the `derive` re-score** (followup-switch-to-count), not a code change.
- **Against FINALsnap: 3 answers gained, 10 lost.** Gained: browser-course-author-paraphrase, structured-mail-in-month, structured-notes-newest. Lost: browser-tracker-site-paraphrase, followup-pronoun-notes-idea, mail-preview-app-paraphrase, mail-preview-ip, messages-alert-threshold-paraphrase, messages-assigned-person, messages-booking-venue-paraphrase, messages-version-bump, notes-checklist-site-paraphrase, notes-deadline-paraphrase. In 9 of the 10 the expected item is in the evidence. messages-assigned-person and messages-booking-venue-paraphrase have it at rank 1 without a citation hit, messages-version-bump at rank 3 without a citation, and mail-preview-ip at rank 1 with a citation but a wrong answer. Only messages-alert-threshold-paraphrase is a retrieval miss (rank 7).
- **Mail ranking moved.** appleMail MRR fell from 1.00 to 0.61 with hit@6 still 3/3: mail-preview-app-paraphrase moved from rank 1 to 3 and lost its citation. That is the federated lists and the recurring-title collapse giving slots to other kinds.
- **Latency.** SCALEfix2 is faster than round 1 (median 3.6 → 3.2 s, p90 5.5 → 4.7 s) but about 1 s slower at the median than SCALEderive and FINALsnap. SCALEderive reused a warm prepared index and took about 2 minutes, so a warm model or cache probably shaped its latency; treat that comparison with caution. Messages now has about 45% more chunks, and the federated lists add candidates to each prompt.
- **Ablations: none.** The plan called for an ablation only if SCALEfix2 showed no gain over SCALEderive; it gained 3 answers and 6 hit@6, so no lane was measured alone. Which lane accounts for which gain is inferred from the connector, not measured.

### Held-out v1 at 63e5c92

Held-out v1 (270 rows, real nomic-embed-text, production qwen3:8b intent check with a 10 s timeout): general-question leaks 2/130 (pub-030, pub-099) and generic-"I" leaks 5/20, both with the same IDs as the 8c6a441 and 4f55d4d references. Personal recall 101/120 against 102/120. Three date-relative rows flipped: per-052 now hits; per-056 lost semantic acceptance after its candidates changed (top cosine unchanged at 0.674) and ends not-found; per-058 still reaches the model but its expected document fell from rank 2 to 12 and out of the 6 slots. This fits the round-2 changes to fusion and dated-record promotion; the responsible commit was not isolated. The intent check changed no row (median 135 ms, p90 161 ms, max 169 ms). By phrasing class: date-relative 9/16, codename 11/14, implicit 5/10, follow-up 10/12, generative 13/14, Hinglish 11/12; my-possessive, people-actor and private-attribute at full recall.

### Restart on the final build

`make start` at 63e5c92 (2026-12-23 07:08). The app re-chunked and re-embedded Messages only, checked with aggregate SQL against counts taken before the restart:
- Messages: 6,601 documents now at chunker version 201; 7,329 → 10,628 live chunks, 4,864 of them new chunk rows; 4,864 new vectors written between 07:08:15 and 07:09:02 (47 s).
- Every other connector: the same live chunk count, the same chunk row IDs (count, maximum and sum unchanged), chunker version 2, and 0 vectors written since the restart.
- Whole index: 15/15 sources ready, 207,913/207,913 live chunks embedded (100%), no indexing job pending or running. The 4 failed embedding jobs are the stale ones from before the first relaunch and do not affect coverage. The live index has 262 more folder chunks than the relaunch2 snapshot (99,709 against 99,447) from ordinary folder changes since.

### What remains

- **Answering, not retrieval, is now the main gap at full scale.** The expected item reaches the evidence in 34/37 questions, but the model often cites another block or misses the fact (Messages: retrieval MRR 0.64, answers 2/9). Candidates: trim bulk and neighbouring Messages windows to the matched part, drop overlapping same-document windows from the evidence, and check how the model picks among 6 blocks.
- **Held-out v1 recall down by one on date-relative questions** (101/120). Isolate which round-2 commit moves per-056 and per-058 before the next gate change.
- **Lane deferrals** (detail in `.superpowers/sdd/2026-12-20-answer-accuracy/task-s*-report.md`):
  - s4: the fused top 3 can sit behind up to 3 promoted dated records, so a tight prompt budget can drop a top-3 candidate first; the `.dateRange` acceptance path still promotes dated records without the topic check or per-kind cap.
  - s5: a long group-chat header is not counted toward the first window's 400-unit budget; the one-message overlap can spend prompt budget on duplicate text.
  - s6: placeholder titles and senders ("No subject", "Unknown sender") form one recurring group; dropped copies can leave fewer than 6 evidence blocks.
  - s1: with an embed faster than about 20 ms the grouped keyword pass is on the critical path (up to +48 ms, synthetic); the latency figures are synthetic, not from the real index; duplicated vector-pass and revision-parsing code in `NotchBrainDatabase`.
- **Latency.** Median 3.2 s at full scale against 2.2 s on the snapshot. Measure with the app quit and in a release build before tuning.
- **Not re-measured:** the round-2 head on the small snapshot, and held-out v3 (used once, by design).

## At full scale (relaunch2)

This section is round 1. Its "Root causes not fixed" list is superseded by [Full scale, round 2](#full-scale-round-2): RC1, RC2, RC4 and RC5 now have merged fixes.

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
- **Round 4, `lane/b2` (RC7).** Three Messages count answers in `StructuredFixRoundOneTests` and `StructuredFixRoundTwoTests` changed wording only: a question about the user's sent messages now leads with the number of messages ("You sent 2 messages in 1 conversation …" in place of "I found 1 conversation (2 messages) …"). The sums checked are the same. `lane/b1` changed no existing assertion.

## Things not done

- **9.3 streaming of grounded answers: not done.** A retried answer could contradict sentences already shown, so this needs UI work to withdraw or replace text. Grounded answers are still held until checked, and an answer that needs a corrective request takes about twice as long.
- **9.4 larger-model comparison: not run.** Every eval used qwen3:8b.
- **6.8 reranking: not added.** Only 1 question sits between rank 7 and 16 (hit@6 32/35, hit@16 33/35), so the handoff's condition is not met.
- **6.6 graph expansion: off by default** (`RetrievalConfiguration.graphExpansionEnabled`). It was not re-evaluated.
- **9.2 scope question for the user.** A possessive or writing request that the intent check labels general (for example a birthday message for a relative) still reaches the model when there is no evidence. The implementation follows the plan's "clearly about the user's own data". Whether a general label combined with an ask for the user's record should get the deterministic reply is open.
- **Accuracy at full scale.** The final head scores 46/55 on the full index (42/55 counting only citations of the expected item), against 43/55 on the snapshot. Round 4 built RC5 and RC7. RC7 recovered its 3 targets and RC5 none. RC3, RC6 and RC8 are not built. See [What remains](#what-remains).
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

1. **Expect about 46/55 (84%) on your full index.** That counts an answer that cites another of your sources holding the same fact, for example a mail instead of the expected Messages day. Counting only the expected item, it is 42/55. The weak spots left:
   - 5 answers where the found item is in the evidence but the answer misses the fact;
   - browser history counts, which have no count route;
   - 3 retrieval misses.
2. **`make test` at 38508c2 has run to completion.** Only load timeouts failed, and each of those suites passes alone. If you want a clean run, re-run it on a quiet machine before merging. `ConnectorAdversarialE2ETests` timed out once under load and is now on the load-sensitive list.
3. **Review `answer-accuracy` and merge it into `main`.** The final head is 38508c2, plus this report.
   - Merging moves a real database to schema 30. Migration 25 drops all stored vectors and the app re-embeds them, which took about 1 h 45 min here.
   - Messages chunker version 201 re-chunks Messages once more, which took under a minute here.
   - Your live database is already at schema 30 with Messages at version 201, because the app runs from this branch.
   - Cache pipeline version 10 means earlier cached answers are not replayed.
   - Round 4 needs no re-index.
4. **Your Chrome history clear (browser investigation).** Chrome's history and download list for its `Default` profile were cleared in Chrome on 2026-12-24, and NotchBrain now holds only what Chrome holds. Nothing in the app needs fixing. Two things are yours to do:
   - **If you did not mean to clear it,** NotchBrain cannot restore it into Chrome.
   - **If you did mean to clear it,** the deleted history is still on disk in this work's copies. These are the eval snapshots `eval/snapshots/relaunch2-20261223` and `relaunch-20261223` (7,886 documents for that profile in each), `relaunch-20261223-noevalfiles` and the prepared eval cache `~/Library/Caches/notchbrain-evalcache/prepcache-s5`. Delete them (step 9) once you no longer need the full-scale eval.
   - **Optional:** allow an aggregate read of a copy of Chrome's `History` file (counts and date range of `visits`, the `downloads` count, `PRAGMA freelist_count`) if you want the clear confirmed from Chrome's own tables. The sandbox and the auto-mode classifier blocked that read here.
   - **Optional:** a heavier profile than this one would lose its oldest history to the connector's 10,000-URL cap. Raising the cap is a product decision.
5. **Optionally allow the eval file edits** that rounds 3 and 4 left alone, in `eval/questions.local.json`:
   - state the unit in structured-messages-on-date ("how many messages");
   - add `alternateItemTitles` and day-qualified Messages titles where a fact is duplicated in other sources.
6. **Look at the remaining causes** in [What remains](#what-remains):
   - RC5 (b1 did not recover its targets; trace which chunk and copy reached each prompt);
   - RC2 leftovers;
   - RC3 (uncited follow-up replies);
   - RC6 (browser counts, a false general label);
   - RC8 (contacts retrieval);
   - an ablation of b1;
   - the lane deferrals;
   - latency: median 4.4 s at full scale. Re-measure back to back with healthy memory before tuning. Swap was 13.2 of 14.3 GB used at the round-4 restart, so close other large apps first.
7. **Permissions.** Nothing needs granting now: every connector is ready. Keep the existing Full Disk Access, Automation (Mail, Notes) and Calendar/Reminders/Contacts/Photos grants. A rebuilt or re-signed app may cause macOS to ask again. Developer tools must stay installed for the Git-ignore rule to apply; without them folders are indexed in full. Add a Git repository source if you want Git covered; none is configured.
8. **Decide the 9.2 question above** (a general label combined with a request about your own records).
9. **Clean up when satisfied.**
   - Worktrees and lane branches: 6 worktrees remain under `~/Library/Caches/notchbrain-worktrees/` (`a1`, `a2`, `a3`, `b1`, `b2` and the eval worktree `evalrun`; `git worktree list`), and 34 `lane/*` and `eval/*` branches, among them `lane/a1` to `lane/a3`, `lane/b1`, `lane/b2` and `eval/t8c`. Every merged lane is in `answer-accuracy`; `lane/pipe`, `lane/pipe-t2fix` and `lane/docs` are older work. Remove with `git worktree remove <path>` and `git branch -D <branch>` once `answer-accuracy` is merged.
   - Delete the pre-relaunch backup in `~/Library/Application Support/MacBrain/backup-pre-answer-accuracy-20261223/` (12.3 GB).
   - Delete the eval snapshots under `eval/snapshots/` (gitignored): `prerelaunch-20261223` (4.8 GB), `relaunch2-20261223`, `relaunch-20261223` and `relaunch-20261223-noevalfiles` (1.9 GB each), and the three small baseline copies (about 50 MB). Keep `relaunch2-20261223` if you want to re-run the full-scale eval.
   - The prepared full-scale eval cache (`~/Library/Caches/notchbrain-evalcache/prepcache-s5`, 1.9 GB, reused by `SCALEfix2`, `SCALEfix3` and `SCALEfix4`) can be deleted once you no longer re-run the full-scale eval. The held-out v1 and v3 results and harnesses live in the session scratchpad, which can be wiped; copy them if you want to keep them. The round-3 held-out run left two exported source folders there (`heldout-v1/src-63e5c92`, `src-d6a9a4b`, about 0.5 GB each) that can be deleted. The round-4 held-out run left `.superpowers/sdd/2026-12-20-answer-accuracy/heldout-v1-harness/src-38508c2` (about 0.5 GB, gitignored), which can be deleted too.
   - Delete the questions-file backups `eval/questions.local.json.bak-20261223`, `.bak2-20261223` and `.bak3-20261223` once you no longer need them. Add `eval/*.local.json.bak*` to `.gitignore` if you want the pattern shared; it is only in `.git/info/exclude` today.
10. **Optional.** Run the 9.4 comparison with a larger local model via `NOTCHBRAIN_LIVE_CHAT_MODEL`.
