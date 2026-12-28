# Roadmap and delivery status

## Foundations present in the repository

The codebase contains the native sidebar and activation policy, SQLite/migrations, source records and connector lifecycle, structural chunking, hybrid keyword and vector retrieval, the relevance gate, citation validation and support checks, typed read-only connector queries, local chat/memory records, Ollama integration, local system routing, and connector/real-backend stress coverage. These are implemented foundations with focused tests, not a claim that every source or machine-dependent behavior has shipped as a polished release. Each layer and its status is described in [Architecture](architecture.md).

## Answer-accuracy work (December 2026)

Delivered on the `answer-accuracy` branch (plan: `docs/plans/2026-12-20-answer-accuracy.md`). The branch is not yet merged into `main`; merging is the user's call.

- Real-data eval harness (`make eval`, `make eval-prepared`) with a gitignored questions file. It scores retrieval (hit@6, hit@16, MRR, evidence hit) and answers.
- Retrieval: structural chunker v2, BM25F keyword ranking, Matryoshka 256-dimension vectors with task prefixes and headers, reciprocal rank fusion of keyword and vector candidates, batched and retried embedding with backfill and coverage. Each vector carries an index identifier, so a change of embedding model or format re-embeds.
- Relevance: a local intent check (personal or general) in front of the rule gate, with the rule gate as fallback; fresh retrieval for follow-ups; today's date in the prompt; a larger answer and token-aware budget; not-found replies instead of guesses.
- Typed, read-only connector queries for dates, people, status, folders and photo types, with a date-phrase resolver. They list, count, or take newest, oldest or next. The model never writes SQL. A versioned response cache (pipeline version 11).
- Connectors: progress-based sync watchdog and backoff, calendar slicing, browser and Safari history with locked-database copies, full Mail bodies from `.emlx` including Trash, Messages `attributedBody`, folder size control, and folder sources that skip files Git ignores.
- Citation support check with one corrective retry, citation markers stripped from history, and a deterministic not-found reply that names the scope.
- Five full-scale rounds: retrieval at scale (rounds 1–2), the answer stage (3), dated and typed counts (4), and six small fixes (5).

Answer correct across batches on the same snapshot: baseline 28/55 (`BASELINE-7eab9bb`), follow-up fix 32/55 (`T2-c5d65a5`), prompt and budget fixes 36/55 (`T2T3-867f33b`), first integration 38/55 (`INTEG1-b8b3261`), prepared embeddings 39/55 (`INTEG2prep-1ee1f71`), typed queries 42/55 (`T10fix-38d25c3`), intent check 43/55 (`T8final-8c6a441`), final 43/55 (`FINALsnap-f56698e`, 4 answers now shown as excerpts by the citation support check). Leaks stayed at 0 in every merged batch.

At full scale (`relaunch2-20261223`, 207,651 chunks, all embedded) the C5 merge scored 33/55 (`SCALEbase-b13e986`) and the round-1 head 32/55 (`SCALEfix-4f55d4d`), within noise of each other. Scored with index-computed truths, the heads give: round 1 33/55 (`SCALEderive-ff9a8d6`), round 2 36/55 (`SCALEfix2-63e5c92`), round 3 42/55 (`SCALEfix3-d6a9a4b`; 38/55 counting only citations of the expected item), round 4 46/55 in six runs (`SCALEfix4-38508c2`; 42/55 by the expected-item rule), and round 5 47/55 twice (`SCALEfix5-53f708c`; 43/55 by the expected-item rule), with 0 leaks and citations supported 34/34 and 33/34. Read the round-5 gain with care: it is scored on an eval file revised on 2026-12-28, and 2 of its 4 gains come from those edits. On unchanged questions round 5 is about net −1.

Held-out gate sets at 53f708c: v1 and v2 are unchanged from round 4 (v1 still has 5/20 generic-"I" leaks against a ≤2/20 target), and v3 passed when used once at f56698e. The unseen held-out v4 set (real documents) fails the leak targets: 19/130 general (14.6%, target ≤5%) and 8/20 generic-"I", with personal recall 0.84. The same rows leak at f56698e, so the scale rounds did not cause it. It is the main open item. Full table: `docs/plans/2026-12-20-answer-accuracy-report.md`.

## MVP hardening work

- Fix the v4 gate result: the intent check labels many topic-near general questions personal (Hinglish, fragments, generic-"I"). Then measure on a fresh unseen set.
- Finish the answer-stage items round 5 left open: a corrective request for uncited replies (RC3), ordering own records by match strength, citation repair, a browser count route, and a folder name that should not narrow the scope.
- Perform clean-machine onboarding, real Ollama/model setup, stream cancellation, and recovery acceptance.
- Exercise source selection, denial, revocation, pause/resume, deletion, and reauthorization on real macOS permissions.
- Run representative source corpora for indexing time, query latency, memory pressure, citation usefulness, and connector failure recovery.
- Re-tune gate thresholds (cosine 0.45 / 0.60 / 0.70 / 0.72) from the cosines the eval records. Add eval questions for Calendar, folder sources and full mail bodies, which the eval does not cover.
- Reranking for difficult queries. It was not added: hit@6 and hit@16 are both 32/35 at round 5, so almost no right document waits between rank 7 and 16.
- Verify multi-display/Spaces/focus behavior and package/sign/notarize the release path.
- Keep the acceptance corpus current as connector and retrieval behavior changes.
- Add a local release gate (a Makefile target or pre-push hook running the tests, barrages and held-out sets against thresholds). There is no CI today.
- Mark retrieved text as data in the prompt and add indirect-injection eval cases.
- Either build or remove two claims in `docs/privacy.md:39`: that redaction happens before prompt assembly and logs, and that default exclusions cover credentials, SSH keys, environment files and token/config directories. The code has neither: folder sources index `.env` files and PEM keys and certificates.
- Pin models by digest and re-run the eval when the model changes. Re-embedding already follows a change of model name, not of weights.
- Give greetings and thanks a canned reply; today they reach the chat model once a day.
- Remove `ChatQueryIntentRouter` or wire it in. Production does not use it, yet the barrage's routing asserts check it.
- Give the load-sensitive tests injected clocks or wider bounds.

The full status of each agent layer is in the [architecture checklist](architecture.md#checklist).

## Planned, not implemented promises

- Bundled MLX/MLX-LM or `llama.cpp` inference.
- Lower-latency filesystem observation beyond the current 5-minute refresh (`docs/todos/hybrid-change-detection.md`).
- Broader, maintained source integrations as each permission and storage format is validated.
- OCR/screenshots, richer editor/browser live context, email/calendar/reminder write actions, and coding-agent workflows.
- Any action that mutates another system, always behind a reviewable confirmation boundary. The action layer is designed in `docs/todos/agentic-action-layer.md` (post-MVP Phase 6) but not built: there are no tools for the model, no write actions and no MCP.

The ordering is deliberate: reliable consent, committed local retrieval, source provenance, and graceful inference failure come before greater automation or data reach.
