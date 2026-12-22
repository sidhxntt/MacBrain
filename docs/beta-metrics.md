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

<!-- NUMBERS:eval-overall -->
<!-- NUMBERS:eval-by-category -->
<!-- NUMBERS:eval-by-connector -->
<!-- NUMBERS:eval-baseline-comparison -->

### Relevance gate on held-out questions

The gate is also measured on a held-out set of synthetic questions that was never shown to the people tuning it: general questions next to local notes on the same topic, personal questions with and without "my", and ambiguous ones. Targets: general-question leak rate at most 5%, personal-question recall at least 0.75, no added leaks on the real-data eval, and median intent-check latency at most 0.5 s.

<!-- NUMBERS:heldout-gate -->
<!-- NUMBERS:intent-latency -->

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
- Embedding coverage reaches every live chunk within each source's budget after a sync, without manual retries. <!-- NUMBERS:embedding-coverage -->
- A large developer folder indexes within a bounded number of chunks and peak memory. <!-- NUMBERS:folder-index-size -->
- Vector search over the whole index stays well under the responder's retrieval budget. <!-- NUMBERS:vector-search-latency -->

## Privacy gates

Release is blocked if a default flow sends content to a hosted service, indexes an unselected root, includes an excluded file, logs source content, or performs a mutating action without confirmation. Deletion and forget flows must be verified by querying after removal.

## Beta report

Each beta build records version, OS/hardware class, selected model profile, fixture result counts, real-data eval summary (counts and rates only), latency buckets, error categories, and privacy-test results. Reports exclude source text, prompts, responses, paths, identifiers, and raw telemetry unless the user explicitly exports a diagnostic bundle.
