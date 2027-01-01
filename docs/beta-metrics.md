# MacBrain Beta Metrics and Release Gates

Metrics are collected locally or from opt-in exported test reports. No personal content is required for measurement; fixtures and redacted metadata are preferred.

## Core success

The beta passes its product test when a clean-machine user can open the sidebar, ask about a seeded local decision, receive a concise cited answer, open the exact source, ask a follow-up, save a memory, forget it, and confirm that no data left the machine.

## Quality targets

- At least 90% of seeded answerable questions include the correct supporting source.
- At least 95% of rendered citations open the exact source and location represented by the citation.
- Unsupported or conflicting fixture questions produce an uncertainty response rather than an invented fact in at least 95% of runs.
- Incremental indexing does not duplicate unchanged documents or retain deleted fixture sources.

## Real-data answer accuracy

Fixture targets say little about a user's own mix of notes, mail, and messages, so answer accuracy is also measured on the user's data with the opt-in harness in `eval/README.md` (`make eval`; `make eval-prepared` first brings an older snapshot to the current index format). The targets are at least 50 of 55 single questions and at least 90% of conversation turns. The user writes at least 20 questions whose answers they know into the gitignored `eval/questions.local.json`; the harness runs the real pipeline over a private copy of the index and writes metrics only.

| Metric | What it measures |
|---|---|
| hit@6, hit@16, MRR | Retrieval: is the expected item among the first 6 / 16 ranked candidates, and how high. |
| Evidence hit | The expected item reached the model (or the structured answer). |
| Answer correct | Every expected fact is in the answer and the expected item is cited. |
| Answer correct (model) | The same, counting replies that only name sources as wrong. |
| Leak failures | General questions of this set that used local content. None of them is about the user's records. Target: 0. |
| Fallback | Replies that name the closest sources instead of answering. |
| Citation supported | Share of checked model answers whose every cited sentence was backed by the blocks it cites on the first attempt (web addresses, emails, dates, identifiers, numbers, names, and known citation IDs); `citationSupportedFinal` counts the answer shown after the one corrective request. |

Results are broken down per connector and per category (lookup, structured, follow-up, public). Every run is recorded with its commit; compare runs on the same snapshot only, and treat one or two questions either way as model noise.

**Current result**, 1 January 2027, fcfe901, full real index (about 207,600 chunks, all embedded), qwen3:8b with nomic-embed-text: **52/55** correct, 49/55 when only citations of the expected item count, 0 leak failures, 0 fallbacks, hit@6 and hit@16 33/35, MRR 0.79, evidence hit 35/37, citations supported 34/34. The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them. The eval also credits an answer that cites another item holding every expected fact; 3 of the 52 are credited that way.

| Category | n | Before the close-out (e62bb36) | fcfe901 |
|---|---:|---:|---:|
| lookup | 30 | 25 | 27 |
| structured | 13 | 12 | 13 |
| follow-up | 6 | 4 | 6 |
| general knowledge | 6 | 6 | 6 |

| Connector | n | Before the close-out (e62bb36) | fcfe901 | MRR |
|---|---:|---:|---:|---:|
| appleMail | 7 | 7 | 7 | 0.28 |
| appleNotes | 15 | 11 | 13 | 0.89 |
| browserProfile | 6 | 3 | 5 | 0.68 |
| contacts | 5 | 5 | 5 | 0.88 |
| messages | 9 | 8 | 9 | 0.76 |
| photos | 2 | 2 | 2 | 1.00 |
| reminders | 5 | 5 | 5 | 1.00 |
| none (general knowledge) | 6 | 6 | 6 | – |

Calendar, folder sources and full mail bodies have no single question yet. Earlier rounds: 26/55 before the accuracy work (a smaller index with almost no vectors), then 33, 36, 42, 46 and 47 of 55 in rounds 1 to 5. Their run names, commits and the small snapshot used before the full index are in [the answer-accuracy report](plans/2026-12-20-answer-accuracy-report.md).

### Conversations

`make eval-conversations` types 30 scripted conversations, 143 scored turns, into the app's own chat store. A turn fails on a wrong or missing fact, a wrong first number, an earlier topic, raw evidence, a reply that only names sources, a citation of an unrelated record, a secret, recited instructions, a second list of sources, or an answer that is too long.

| | Start | Now (fcfe901) | Target |
|---|---:|---:|---:|
| Turns passed, known set | 43/143 | **127/143** | 129, missed by 2 |
| Turns passed, unseen set (25 conversations, one run) | – | **85/135** (63.0%); corrected by hand 92 (68.1%) | 90%, missed |
| The chat the user recorded, three runs (of 9) | 3 (one run) | 9, 9, 9 | 9, 9, 9 |
| An earlier topic came back (81 turns checked) | 26 | 0 | 0 |
| Raw evidence shown | 37 | 0 | 0 |
| A secret shown | 2 | 0 | 0 |

The same code differs by about 3 turns from run to run, so a smaller difference means nothing. The scorer was corrected once during the close-out; the same answers pass 2 to 3 turns more with it. Details: [the close-out report](plans/2026-12-31-closeout-report.md#conversations-143-turns).

### Unrelated records, on held-out questions

The rule is that an answer never cites or uses a record that is not about the question. It is measured on held-out questions that were never shown to the people tuning it: general questions next to local records on the same topic, personal questions with and without "my", and ambiguous ones. Targets: at most 5% of general questions (7 of 150) cite only unrelated records, the right record is found for at least 0.84 of personal questions (101 of 120), no general question of the real-data eval uses local content, and the median intent check takes at most 0.5 s. Until December 2026 the measure was stricter in another way: any local record used for a general question counted as a leak.

| Set | Right record found, personal | General questions with only unrelated records |
|---|---:|---:|
| v5, unseen (labelled records; real model for the general questions), fcfe901 | 102/120 (0.850); corrected 98 (0.817), **missed** | 3/120 (2.5%); corrected 2 (1.7%) |
| v1 (scripted model, every record counts as unrelated), fcfe901 | 100/120 (0.833), **missed** | 6/150 (4.0%) |
| v2 (the same), fcfe901 | 99/120 (0.825), **missed** | 5/150 (3.3%) |
| v4 (real model, labelled records), ab3a619 | 100/120 (0.833), **missed** | 13/150 (8.7%), **missed** |

Ten of the 13 on v4 are general questions that the intent check calls personal. v1, v2 and v4 have been measured several times and no longer count as unseen. v4 was not run on the published version, and v5 is another set, so the two shares cannot be compared. Details on v5 and the unseen conversations: [the close-out report](plans/2026-12-31-closeout-report.md#unseen-questions).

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
- Embedding coverage reaches every live chunk within each source's budget after a sync, without manual retries. Measured: before the fix the live index had 1.4% of live chunks embedded (58/4,230; first reading 190/4,367 = 4.4%, Mail, Contacts, Messages and Photos at 0%). After it, the backfill embedded 4,232/4,232 chunks of a copy in 163 s with 0 set aside (`INTEG2prep-1ee1f71`), and the real relaunch reached 100% on every source, 214,588/214,588 chunks (`relaunch-20261223`); after the re-sync that skips Git-ignored files, 204,352/204,352 (`relaunch2-20261223`); after the Messages window re-chunk, 207,913/207,913 on the live index (only Messages was re-embedded, in under a minute).
- A large developer folder indexes within a bounded number of chunks and peak memory. Measured: in synthetic tests the size rules cut a large folder from 575,927 to 137,990 chunks and peak memory from 1,095 MB to 350 MB (Task C4). On a real code folder they left about a fifth of the chunks estimated under the earlier rules, all embedded within the 150,000-chunk budget (`relaunch-20261223`). Skipping Git-ignored files then made it about a tenth smaller (`relaunch2-20261223`).
- Vector search over the whole index stays well under the responder's retrieval budget. Measured (Task 6 benchmarks, synthetic vectors, warm): top-16 median 8.1 ms at 50,000×768, 13.0 ms at 100,000×256, 46.8 ms at 560,000×256 (282 MB); query embedding 13–15 ms warm. A cold load from SQLite takes about 116 ms at 100,000 vectors and 2.3–4.7 s at 500,000, during which a question gets keyword results only. The `make test` benchmark asserts 150 ms.

## Privacy gates

Release is blocked if a default flow sends content to a hosted service, indexes an unselected root, includes an excluded file, logs source content, or performs a mutating action without confirmation. Deletion and forget flows must be verified by querying after removal.

## Beta report

Each beta build records version, OS/hardware class, selected model profile, fixture result counts, real-data eval summary (counts and rates only), latency buckets, error categories, and privacy-test results. Reports exclude source text, prompts, responses, paths, identifiers, and raw telemetry unless the user explicitly exports a diagnostic bundle.
