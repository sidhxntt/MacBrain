# Roadmap and delivery status

## Foundations present in the repository

The codebase contains the native sidebar and activation policy, SQLite/migrations, source records and connector lifecycle, structural chunking, hybrid keyword and vector retrieval, the relevance gate, citation validation and support checks, typed read-only connector queries, local chat/memory records, Ollama integration, local system routing, and connector/real-backend stress coverage. These are implemented foundations with focused tests, not a claim that every source or machine-dependent behavior has shipped as a polished release. Each layer and its status is described in [Architecture](architecture.md).

## Answer-accuracy work (December 2026)

Delivered and merged into `main` (plan: `docs/plans/2026-12-20-answer-accuracy.md`).

- Real-data eval harness (`make eval`, `make eval-prepared`) with a gitignored questions file. It scores retrieval (hit@6, hit@16, MRR, evidence hit) and answers.
- Retrieval: structural chunker v2, BM25F keyword ranking, Matryoshka 256-dimension vectors with task prefixes and headers, reciprocal rank fusion of keyword and vector candidates, batched and retried embedding with backfill and coverage. Each vector carries an index identifier, so a change of embedding model or format re-embeds.
- Relevance: a local intent check (personal or general) in front of the rule gate, with the rule gate as fallback; fresh retrieval for follow-ups; today's date in the prompt; a larger answer and token-aware budget; not-found replies instead of guesses.
- Typed, read-only connector queries for dates, people, status, folders and photo types, with a date-phrase resolver. They list, count, or take newest, oldest or next. The model never writes SQL. A versioned response cache.
- Connectors: progress-based sync watchdog and backoff, calendar slicing, browser and Safari history with locked-database copies, full Mail bodies from `.emlx` including Trash, Messages `attributedBody`, folder size control, and folder sources that skip files Git ignores.
- Citation support check with one corrective retry, citation markers stripped from history, and a deterministic not-found reply that names the scope.
- Five full-scale rounds: retrieval at scale (rounds 1–2), the answer stage (3), dated and typed counts (4), and six small fixes (5).

Answer correct across batches on the same snapshot: baseline 28/55 (`BASELINE-7eab9bb`), follow-up fix 32/55 (`T2-c5d65a5`), prompt and budget fixes 36/55 (`T2T3-867f33b`), first integration 38/55 (`INTEG1-b8b3261`), prepared embeddings 39/55 (`INTEG2prep-1ee1f71`), typed queries 42/55 (`T10fix-38d25c3`), intent check 43/55 (`T8final-8c6a441`), final 43/55 (`FINALsnap-f56698e`, 4 answers now shown as excerpts by the citation support check). Leaks stayed at 0 in every merged batch.

At full scale (`relaunch2-20261223`, 207,651 chunks, all embedded) the C5 merge scored 33/55 (`SCALEbase-b13e986`) and the round-1 head 32/55 (`SCALEfix-4f55d4d`), within noise of each other. Scored with index-computed truths, the heads give: round 1 33/55 (`SCALEderive-ff9a8d6`), round 2 36/55 (`SCALEfix2-63e5c92`), round 3 42/55 (`SCALEfix3-d6a9a4b`; 38/55 counting only citations of the expected item), round 4 46/55 in six runs (`SCALEfix4-38508c2`; 42/55 by the expected-item rule), and round 5 47/55 twice (`SCALEfix5-53f708c`; 43/55 by the expected-item rule), with 0 leaks and citations supported 34/34 and 33/34. Read the round-5 gain with care: it is scored on an eval file revised on 2026-12-28, and 2 of its 4 gains come from those edits. On unchanged questions round 5 is about net −1.

Held-out sets at 53f708c: v2 and v3 passed, v1 missed one of its targets, and the then unseen v4 failed, with 19 of 130 general questions using local evidence. The close-out measures by another rule: an answer never uses a record that is not about the question, so a general question may use a record that is. Summary: `docs/plans/2026-12-20-answer-accuracy-report.md`.

## Close-out (January 2027)

Delivered on the branch `closeout`. The [close-out report](../plans/2026-12-31-closeout-report.md) has the reasons, the scores and what was tried and removed.

- **Conversations.** Whole exchanges in the history, follow-ups that reach past other topics, one corrective request for uncited answers, supported lines kept, and sources named instead of raw evidence. Fixed replies to greetings, thanks and "who are you?".
- **Right facts.** Dates, counts, next events and received or sent mail are read from the records. The record that holds every word of the question gets a place in the evidence. A record's own day is no event date.
- **Personal first.** Relevance orders the user's records and drops none. A general question reads a record only when it points at one.
- **Safety.** Credential files stay out of the index, known secrets are hidden everywhere, records are data, a paused or revoked source is not used.
- **Presentation.** Source chips, closed lists behind counts, contact names, chat titles, tables and lists, ratings.
- **Engineering.** Conversation eval, `make gate`, `make release`, model digests, tests that do not race the machine, a [runbook](../runbook.md), [operating rules](../operating-rules.md) and a [release checklist](../release-checklist.md).

At fcfe901: 52/55 single questions (47/55 before) and 127/143 conversation turns (43/143 before; 2 to 3 turns of the rise come from a corrected scorer). In 25 conversations nobody had worked with, **85/135** turns passed (63%; 92, or 68%, after a check by hand). See [Answer quality](answer-quality.md).

## MVP hardening work

- Lower the share of general questions that cite only unrelated records (13 of 150 on held-out v4, target at most 7). Ten of the 13 are general questions the intent check calls personal. Three rewordings of its prompt and two checks by the chat model were tried; none was better overall.
- Wrong facts that still carry a citation: a visited web page taken for the user's own booking, an older item of a series given as the latest, a promise taken for the result. Rules made of word lists did not solve these. They need a check of meaning, or a stronger local model.
- Follow-ups and counts in new conversations: 19 of 39 and 2 of 6 turns passed on the unseen set. A short follow-up often takes another record.
- Personal questions that name one of the user's projects: the right record is found for 5 of 13 on the unseen set v5. Of all 18 misses on v5, 12 were labelled general and got no record.
- Write new unseen sets before the next sign-off, as these are used up, and run v4 again: the last rule was removed after its last run.
- Perform clean-machine onboarding, real Ollama/model setup, stream cancellation, and recovery acceptance.
- Exercise source selection, denial, revocation, pause/resume, deletion, and reauthorization on real macOS permissions.
- Run representative source corpora for indexing time, query latency, memory pressure, citation usefulness, and connector failure recovery.
- Re-tune gate thresholds (cosine 0.45 / 0.60 / 0.70 / 0.72) from the cosines the eval records. Add single questions for Calendar, folder sources and full mail bodies; only the conversations cover some of them.
- Reranking for difficult queries. It was not added: hit@6 and hit@16 are both 33/35, so almost no right document waits between rank 7 and 16.
- Work through `docs/release-checklist.md`: a Developer ID build, a clean Mac, real permissions, multi-display/Spaces/focus. `make release` has only been used as a dry run.
- Run the held-out sets and a conversation threshold from the release gate, and the eval by itself when a model digest changes.
- Keep the acceptance corpus current as connector and retrieval behavior changes.
- Add more hostile records to the conversation eval; most injection cases are synthetic tests (`PromptInjectionTests`).
- Offer Retry for a question whose answer was stopped or dropped by leaving the chat.

The full status of each agent layer is in the [architecture checklist](architecture.md#checklist).

## Planned, not implemented promises

- Bundled MLX/MLX-LM or `llama.cpp` inference.
- Lower-latency filesystem observation beyond the current 5-minute refresh (`docs/todos/hybrid-change-detection.md`).
- Broader, maintained source integrations as each permission and storage format is validated.
- OCR/screenshots, richer editor/browser live context, email/calendar/reminder write actions, and coding-agent workflows.
- Any action that mutates another system, always behind a reviewable confirmation boundary. The action layer is designed in `docs/todos/agentic-action-layer.md` (post-MVP Phase 6) but not built: there are no tools for the model, no write actions and no MCP.

The ordering is deliberate: reliable consent, committed local retrieval, source provenance, and graceful inference failure come before greater automation or data reach.
