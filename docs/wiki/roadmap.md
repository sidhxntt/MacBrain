# Roadmap and delivery status

## Foundations present in the repository

The codebase contains the native sidebar and activation policy, SQLite/migrations, source records and connector lifecycle, deterministic chunking, lexical-first/hybrid retrieval, evidence acceptance/citation validation, local chat/memory records, Ollama integration, local system routing, and connector/real-backend stress coverage. These are implemented foundations with focused tests, not a claim that every source or machine-dependent behavior has shipped as a polished release.

## Answer-accuracy work (December 2026)

Delivered on the `answer-accuracy` branch (plan: `docs/plans/2026-12-20-answer-accuracy.md`):

- Real-data eval harness (`make eval`, `make eval-prepared`) with a gitignored questions file.
- Retrieval: structural chunker v2, BM25F keyword ranking, Matryoshka 256-dimension vectors with task prefixes and headers, reciprocal rank fusion of keyword and vector candidates, batched and retried embedding with backfill and coverage.
- Relevance: a local intent check (personal or general) in front of the rule gate, with the rule gate as fallback; fresh retrieval for follow-ups; today's date in the prompt; a larger answer and token-aware budget; not-found replies instead of guesses.
- Typed connector queries for dates, people, and status, with a date-phrase resolver; a versioned response cache.
- Connectors: progress-based sync watchdog and backoff, calendar slicing, browser and Safari history with locked-database copies, full Mail bodies from `.emlx` including Trash, Messages `attributedBody`, folder size control.
- Citation support check with one corrective retry, citation markers stripped from history, and a deterministic not-found reply that names the scope.

Answer correct across batches on the same snapshot: baseline 28/55 (`BASELINE-7eab9bb`), follow-up fix 32/55 (`T2-c5d65a5`), prompt and budget fixes 36/55 (`T2T3-867f33b`), first integration 38/55 (`INTEG1-b8b3261`), prepared embeddings 39/55 (`INTEG2prep-1ee1f71`), typed queries 42/55 (`T10fix-38d25c3`), intent check 43/55 (`T8final-8c6a441`), final 43/55 (`FINALsnap-f56698e`, 4 answers now shown as excerpts by the citation support check). Leaks stayed at 0 in every merged batch. At full scale (`relaunch2-20261223`) the C5 merge scored 33/55 (`SCALEbase-b13e986`) and the round-1 head 32/55 (`SCALEfix-4f55d4d`), within noise of each other; scored with index-computed truths the round-1 head gives 33/55 (`SCALEderive-ff9a8d6`), the round-2 head 36/55 (`SCALEfix2-63e5c92`), the round-3 head 42/55 (`SCALEfix3-d6a9a4b`; 38/55 counting only citations of the expected item), the round-4 head 46/55 (`SCALEfix4-38508c2`; 42/55 by the expected-item rule), and the round-5 head 47/55 twice on the eval file revised on 2026-12-28 (`SCALEfix5-53f708c`; 43/55 by the expected-item rule). The unseen held-out v4 set (real documents) fails the relevance gate's leak targets (19/130 general, 8/20 generic-"I") at both the final head and f56698e; it is the main open item. Full table: `docs/plans/2026-12-20-answer-accuracy-report.md`.

## MVP hardening work

- Perform clean-machine onboarding, real Ollama/model setup, stream cancellation, and recovery acceptance.
- Exercise source selection, denial, revocation, pause/resume, deletion, and reauthorization on real macOS permissions.
- Run representative source corpora for indexing time, query latency, memory pressure, citation usefulness, and connector failure recovery.
- Re-tune gate thresholds (cosine 0.45 / 0.60 / 0.70 / 0.72) from the cosines the eval records, and re-measure Mail and Messages on a snapshot taken after the new build has re-synced them.
- Reranking for difficult queries, and a stronger answer to "personal or general" for questions the intent check mislabels.
- Verify multi-display/Spaces/focus behavior and package/sign/notarize the release path.
- Keep the acceptance corpus current as connector and retrieval behavior changes.

## Planned, not implemented promises

- Bundled MLX/MLX-LM or `llama.cpp` inference.
- Lower-latency filesystem observation beyond the current refresh model.
- Broader, maintained source integrations as each permission and storage format is validated.
- OCR/screenshots, richer editor/browser live context, email/calendar/reminder write actions, and coding-agent workflows.
- Any action that mutates another system, always behind a reviewable confirmation boundary.

The ordering is deliberate: reliable consent, committed local retrieval, source provenance, and graceful inference failure come before greater automation or data reach.
