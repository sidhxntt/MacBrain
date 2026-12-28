# Notch Brain Beta Metrics and Release Gates

Metrics are collected locally or from opt-in exported test reports. No personal content is required for measurement; fixtures and redacted metadata are preferred.

## Core success

The beta passes its product test when a clean-machine user can open the sidebar, ask about a seeded local decision, receive a concise cited answer, open the exact source, ask a follow-up, save a memory, forget it, and confirm that no data left the machine.

## Quality targets

- At least 90% of seeded answerable questions include the correct supporting source.
- At least 95% of rendered citations open the exact source and location represented by the citation.
- Unsupported or conflicting fixture questions produce an uncertainty response rather than an invented fact in at least 95% of runs.
- Incremental indexing does not duplicate unchanged documents or retain deleted fixture sources.

## Real-data answer accuracy

Fixture targets say little about a user's own mix of notes, mail, and messages, so answer accuracy is also measured on the user's data with the opt-in harness in `eval/README.md` (`make eval`; `make eval-prepared` first brings an older snapshot to the current index format). The user writes at least 20 questions whose answers they know into the gitignored `eval/questions.local.json`; the harness runs the real pipeline over a private copy of the index and writes metrics only.

| Metric | What it measures |
|---|---|
| hit@6, hit@16, MRR | Retrieval: is the expected item among the first 6 / 16 ranked candidates, and how high. |
| Evidence hit | The expected item reached the model (or the structured answer). |
| Answer correct | Every expected fact is in the answer and the expected item is cited. |
| Answer correct (model) | The same, counting raw-excerpt fallbacks as wrong. |
| Leak failures | General questions that used local content. Target: 0. |
| Fallback | Answers that are raw excerpts instead of model text. |
| Citation supported | Share of checked model answers whose every cited sentence was backed by the blocks it cites on the first attempt (web addresses, emails, dates, identifiers, numbers, names, and known citation IDs); `citationSupportedFinal` counts the answer shown after the one corrective request. |

Results are broken down per connector and per category (lookup, structured, follow-up, public). Every run is recorded with its commit; compare runs on the same snapshot only, and treat one or two questions either way as model noise.

Measured on 55 real-data questions (silver ground truth written by Claude from the user's own data with the user's authorisation, revised by Claude on 2026-12-28; the user has not reviewed it), qwen3:8b with nomic-embed-text. **At full scale**, on the relaunched real index (`relaunch2-20261223`: 15 sources, 207,651 chunks, all embedded), the final head answers **47/55 (85%)** correctly in two runs (`SCALEfix5-53f708c` and `SCALEfix5-r2-53f708c`, the same 8 wrong in both; 47/55 by the model alone, 2 and 3 excerpt fallbacks). Counting only citations of the expected item it is 43/55 (78%) in both. Retrieval: hit@6 32/35, hit@16 32/35, MRR 0.76, evidence hit 34/37. Citations supported are 34/34 and 33/34, and there were 0 leak failures. This is the figure to expect in production. The eval also credits an answer that cites another item holding every expected fact (for example the same fact in a mail rather than in the expected Messages day); 4 of the 47 are credited that way. The round-4 head scored 46/55 (42/55 by the expected-item rule) in six runs on the earlier eval file (`SCALEfix4-38508c2`, `VER-H1`, `VER-H2`). Against it, round 5 gained 4 and lost 3: 2 gains come from product changes (a short leading note or Messages day shown whole; "which contact" scoped to Contacts) and 2 from the eval-file edits, and the 3 losses (two follow-ups that now fall back, one Notes lookup) are product-side. Earlier full-scale heads: 33/55 (`SCALEderive-ff9a8d6`, round 1), 36/55 (`SCALEfix2-63e5c92`, round 2), 42/55 (`SCALEfix3-d6a9a4b`, round 3). In interleaved A/B runs the round-4 code had a median latency of 3.6–4.1 s against 4.4–4.7 s for the round-2 code, at the same Ollama throughput; the earlier recorded rises were the run environment. The old code on the pre-relaunch production index scored 26/55 (47%, `BASELINEscale-7eab9bb`, keyword search only because that index held almost no vectors). On the small pre-relaunch snapshot (4,232 chunks), answer correct went from 28/55 (51%) at the baseline (`BASELINE-7eab9bb`) to 43/55 (78%) at `FINALsnap-f56698e` (hit@6 25/32 → 32/35, MRR 0.75 → 0.90, 0 leak failures in both); the final head gives 39/55 there, mostly because the eval's Messages targets now point at the full index's day documents. An earlier relaunch run (`FINALrelaunch-f56698e`, 21/55) was invalid because the Code folder source indexed the eval files themselves; the folder connector now skips files Git ignores. See [the final report](plans/2026-12-20-answer-accuracy-report.md#final-verification-and-round-5).

By category, baseline → final (`BASELINE-7eab9bb` → `FINALsnap-f56698e`): lookup 16/30 → 24/30, structured 4/13 → 7/13, follow-up 2/6 → 6/6, public 6/6 → 6/6. At full scale (`SCALEfix5-53f708c`, revised eval file): lookup 25/30, structured 12/13, follow-up 4/6, public 6/6 (round 4, `SCALEfix4-38508c2`: 22/30, 12/13, 6/6, 6/6; round 3, `SCALEfix3-d6a9a4b`: 22/30, 9/13, 5/6, 6/6; round 2, `SCALEfix2-63e5c92`: 16/30, 9/13, 5/6, 6/6; round 1, `SCALEfix-4f55d4d`: 13/30, 9/13, 4/6, 6/6).

Answer correct by connector, baseline → final on the snapshot (`BASELINE-7eab9bb` → `FINALsnap-f56698e`), and the final head at full scale (`SCALEfix5-53f708c`, revised eval file; round 4 `SCALEfix4-38508c2` in brackets):

| Connector | n | Answer correct | hit@16 | MRR | Evidence hit | Full scale: answer / MRR |
|---|---:|---|---|---|---|---|
| appleMail | 7 | 3/7 → 6/7 | 3/3 → 3/3 | 0.71 → 1.00 | 2/3 → 3/3 | 7/7 (6/7) / 0.28 |
| appleNotes | 15 | 6/15 → 12/15 | 11/11 → 13/13 | 0.87 → 0.93 | 12/13 → 13/13 | 11/15 (12/15) / 0.89 |
| browserProfile | 6 | 2/6 → 3/6 | 2/5 → 5/5 | 0.40 → 1.00 | 2/5 → 4/5 | 3/6 (3/6) / 0.68 |
| contacts | 5 | 4/5 → 4/5 | 3/4 → 3/4 | 0.75 → 0.75 | 3/4 → 3/4 | 5/5 (4/5) / 0.88 |
| messages | 9 | 3/9 → 6/9 | 5/6 → 6/7 | 0.83 → 0.76 | 5/7 → 6/7 | 8/9 (8/9) / 0.62 |
| photos | 2 | 0/2 → 1/2 | 1/1 → 1/1 | 0.33 → 1.00 | 0/1 → 1/1 | 2/2 (2/2) / 1.00 |
| reminders | 5 | 4/5 → 5/5 | 2/2 → 2/2 | 1.00 → 1.00 | 2/2 → 2/2 | 5/5 (5/5) / 1.00 |
| public (no connector) | 6 | 6/6 → 6/6 | – | – | – | 6/6 (6/6) / – |

Answer correct across batches on the same snapshot: baseline 28/55 (`BASELINE-7eab9bb`), follow-up fix 32/55 (`T2-c5d65a5`), prompt and budget fixes 36/55 (`T2T3-867f33b`), first integration 38/55 (`INTEG1-b8b3261`), prepared embeddings 39/55 (`INTEG2prep-1ee1f71`), typed queries 42/55 (`T10fix-38d25c3`), intent check 43/55 (`T8final-8c6a441`), final 43/55 (`FINALsnap-f56698e`, 4 answers now shown as excerpts by the citation support check). Leaks stayed at 0 in every merged batch. At full scale (`relaunch2-20261223`) the C5 merge scored 33/55 (`SCALEbase-b13e986`) and the round-1 head 32/55 (`SCALEfix-4f55d4d`), within noise of each other; scored with index-computed truths the round-1 head gives 33/55 (`SCALEderive-ff9a8d6`), the round-2 head 36/55 (`SCALEfix2-63e5c92`), the round-3 head 42/55 (`SCALEfix3-d6a9a4b`; 38/55 counting only citations of the expected item), the round-4 head 46/55 (`SCALEfix4-38508c2`; 42/55 by the expected-item rule), and the round-5 head 47/55 twice on the eval file revised on 2026-12-28 (`SCALEfix5-53f708c`; 43/55 by the expected-item rule). Full table: [the final report](plans/2026-12-20-answer-accuracy-report.md#baseline-vs-per-batch-results).

### Relevance gate on held-out questions

The gate is also measured on a held-out set of synthetic questions that was never shown to the people tuning it: general questions next to local notes on the same topic, personal questions with and without "my", and ambiguous ones. Targets: general-question leak rate at most 5%, personal-question recall at least 0.75, no added leaks on the real-data eval, and median intent-check latency at most 0.5 s.

Held-out v3 (`heldout-v3-final`: 300 synthetic questions, never fed back, measured once at f56698e with real nomic-embed-text vectors): general-question leaks 5/130 (3.8%), generic-"I" leaks 1/20, personal recall 103/120 (0.86). Both targets are met. The earlier v2 set (measured 3 times, aggregate feedback only) gave 4/130 leaks and 100/120 recall at 8c6a441, the Task 8 merge. Held-out v1 and v2 at the final head (53f708c) match the round-4 head row for row: v1 2/130 leaks, 5/20 generic-"I", recall 101/120; v2 4/130, 1/20, 98/120. **The unseen v4 set fails its leak targets.** v4 (round 5, run once per commit) asks 150 general and 120 personal questions over 184 real documents from the live index, most general questions sharing a topic with one of them. At 53f708c general-question leaks are 19/130 (14.6%, target ≤5%) and generic-"I" 8/20, with personal recall 101/120 (0.84); f56698e leaks on exactly the same rows, so this is a property of the intent check since Task 8, not of the scale rounds. Most leaks are general questions the intent check labels personal (Hinglish, fragments and generic-"I" phrasings most often).

Measured intent-check latency on qwen3:8b, warm: median 137 ms, p90 161 ms, max 165 ms, no timeouts over 297 held-out asks (`heldout-v3-final`, f56698e); median 172 ms on the real-data eval (`T8final-8c6a441`). A cold model takes about 5 s to load, so the first question after a cold start falls back to the rule gate.

## Responsiveness and reliability

- Sidebar activation feels immediate and does not block on indexing or model startup.
- Search returns initial evidence before or alongside generation whenever the provider is available.
- Cancellation stops visible generation and leaves a recoverable conversation state.
- Clean-machine setup, migration, restart recovery, permission denial, provider outage, malformed files, and interrupted indexing each have a passing acceptance case.
- No reproducible data-loss, silent-indexing, or cross-source authorization defect remains open.

## Resource targets

- Indexing remains responsive during normal foreground use.
- Context assembly stays within the selected model’s configured budget.
- The app surfaces memory pressure and provides a smaller-model or search-only fallback.
- Indexing and generation do not produce unbounded queues or retain cancelled request content.
- Embedding coverage reaches every live chunk within each source's budget after a sync, without manual retries. Measured: before the fix the live index had 1.4% of live chunks embedded (58/4,230; first reading 190/4,367 = 4.4%, Mail, Contacts, Messages and Photos at 0%). After it, the backfill embedded 4,232/4,232 chunks of a copy in 163 s with 0 set aside (`INTEG2prep-1ee1f71`), and the real relaunch reached 100% on every source, 214,588/214,588 chunks (`relaunch-20261223`); after the re-sync that skips Git-ignored files, 204,352/204,352 (`relaunch2-20261223`); after the Messages window re-chunk, 207,913/207,913 on the live index (Messages only re-embedded, 4,864 vectors in 47 s).
- A large developer folder indexes within a bounded number of chunks and peak memory. Measured: in synthetic tests the size rules cut a large folder from 575,927 to 137,990 chunks and peak memory from 1,095 MB to 350 MB (Task C4). On the user's code folder, about 53,000 files and an estimated 561,000 chunks under the earlier rules became 15,878 files and 109,683 chunks after the relaunch, all embedded within the 150,000-chunk budget (`relaunch-20261223`). Skipping Git-ignored files then took it from 15,901 items and 110,406 chunks (just before the change) to 15,120 items and 99,447 chunks, with 177 ignored files and folders skipped (`relaunch2-20261223`).
- Vector search over the whole index stays well under the responder's retrieval budget. Measured (Task 6 benchmarks, synthetic vectors, warm): top-16 median 8.1 ms at 50,000×768, 13.0 ms at 100,000×256, 46.8 ms at 560,000×256 (282 MB); query embedding 13–15 ms warm. A cold load from SQLite takes about 116 ms at 100,000 vectors and 2.3–4.7 s at 500,000, during which a question gets keyword results only. The `make test` benchmark asserts 150 ms.

## Privacy gates

Release is blocked if a default flow sends content to a hosted service, indexes an unselected root, includes an excluded file, logs source content, or performs a mutating action without confirmation. Deletion and forget flows must be verified by querying after removal.

## Beta report

Each beta build records version, OS/hardware class, selected model profile, fixture result counts, real-data eval summary (counts and rates only), latency buckets, error categories, and privacy-test results. Reports exclude source text, prompts, responses, paths, identifiers, and raw telemetry unless the user explicitly exports a diagnostic bundle.
